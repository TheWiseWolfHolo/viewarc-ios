import SwiftUI
import UIKit
import ViewArcCore

struct PersonPortrait: View {
    let model: AppModel
    let account: JellyfinAccount
    let personID: String
    let name: String
    let tag: String?
    var diameter: CGFloat = 84
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: UIImage?

    private var reference: ImageReference? {
        guard let tag, !tag.isEmpty else { return nil }
        return ImageReference(itemID: personID, kind: .primary, tag: tag, index: nil, blurHash: nil)
    }

    private var width: Int { Int((diameter * displayScale).rounded(.up)) }

    var body: some View {
        let reference = reference
        let width = width
        let cached = reference.flatMap { model.thumbnails.cachedImage(for: account, reference: $0, width: width) }
        GeometryReader { geometry in
            ZStack {
                if let image = cached ?? loaded {
                    Image(uiImage: image)
                        .resizable().scaledToFill()
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .top)
                } else {
                    Circle()
                        .fill(LinearGradient(colors: [.indigo.opacity(0.68), .teal.opacity(0.62)],
                                             startPoint: .topLeading, endPoint: .bottomTrailing))
                    Text(String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)))
                        .font(.system(size: diameter * 0.37, weight: .semibold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: diameter, height: diameter)
            .clipShape(Circle())
            .overlay { Circle().strokeBorder(ArcTheme.strokeHairline) }
        }
        .frame(width: diameter, height: diameter)
        .accessibilityHidden(true)
        .task(id: PortraitRequest(reference: reference, width: width)) {
            loaded = cached
            guard let reference, cached == nil else { return }
            do {
                let image = try await model.thumbnails.image(client: model.client, account: account, reference: reference, width: width)
                guard !Task.isCancelled, model.isCurrent(account) else { return }
                loaded = image
            } catch is CancellationError {
                return
            } catch {
                model.handle(error, account: account)
            }
        }
    }

    private struct PortraitRequest: Hashable {
        let reference: ImageReference?
        let width: Int
    }
}

@MainActor
struct CastShelf: View {
    let model: AppModel
    let account: JellyfinAccount
    let people: [MediaPerson]

    private var ordered: [MediaPerson] {
        var ids = Set<String>()
        let prioritized = people.filter { $0.kind?.caseInsensitiveCompare("Actor") == .orderedSame }
            + people.filter { $0.kind?.caseInsensitiveCompare("Actor") != .orderedSame }
        return prioritized.filter { ids.insert($0.id).inserted }
    }

    @ViewBuilder var body: some View {
        if !ordered.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ArcSectionHeader(title: "演职员")
                    if ordered.count > 20 {
                        NavigationLink("查看全部") {
                            ScrollView {
                                LazyVGrid(columns: [GridItem(.adaptive(minimum: 94), spacing: 14)], spacing: 18) {
                                    ForEach(ordered) { person in card(person) }
                                }
                                .padding(16)
                            }
                            .navigationTitle("演职员")
                        }.font(.subheadline).frame(minHeight: 44)
                    }
                }
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(Array(ordered.prefix(20))) { person in card(person) }
                    }
                }
                .scrollIndicators(.hidden)
            }
        }
    }

    private func card(_ person: MediaPerson) -> some View {
        NavigationLink {
            PersonDetailView(model: model, account: account, personID: person.id, name: person.name, initialTag: person.primaryImageTag)
        } label: {
            VStack(spacing: 5) {
                PersonPortrait(model: model, account: account, personID: person.id, name: person.name, tag: person.primaryImageTag)
                Text(person.name).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(role(for: person)).font(.caption).foregroundStyle(ArcTheme.textSecondary).lineLimit(2)
            }
            .multilineTextAlignment(.center)
            .frame(width: 94, alignment: .top)
        }
        .buttonStyle(.plain)
    }

    private func role(for person: MediaPerson) -> String {
        if let role = person.role?.trimmingCharacters(in: .whitespacesAndNewlines), !role.isEmpty { return role }
        return switch person.kind?.lowercased() {
        case "actor", "gueststar": "演员"
        case "director": "导演"
        case "writer": "编剧"
        case "producer": "制片"
        case "composer": "作曲"
        default: person.kind ?? "演职员"
        }
    }
}
