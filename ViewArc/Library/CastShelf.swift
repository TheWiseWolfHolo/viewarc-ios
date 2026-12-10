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
    @Environment(\.colorScheme) private var colorScheme
    @State private var loaded: (request: PortraitRequest, image: UIImage)?

    private var reference: ImageReference? {
        guard let tag, !tag.isEmpty else { return nil }
        return ImageReference(itemID: personID, kind: .primary, tag: tag, index: nil, blurHash: nil)
    }

    private var width: Int { Int((diameter * displayScale).rounded(.up)) }

    var body: some View {
        let reference = reference
        let width = width
        let request = PortraitRequest(accountID: account.profile.id, reference: reference, width: width)
        let cached = reference.flatMap { model.thumbnails.cachedImage(for: account, reference: $0, width: width) }
        ZStack {
            if let image = cached ?? (loaded?.request == request ? loaded?.image : nil) {
                Image(uiImage: image)
                    .resizable().scaledToFill()
                    .frame(width: diameter, height: diameter, alignment: .top)
            } else {
                Circle()
                    .fill(LinearGradient(colors: [ArcTheme.accent.opacity(colorScheme == .dark ? 0.28 : 0.16),
                                                  ArcTheme.vrTint.opacity(colorScheme == .dark ? 0.32 : 0.18)],
                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                Text(String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(1)))
                    .font(.system(size: diameter * 0.37, weight: .semibold))
                    .foregroundStyle(ArcTheme.textPrimary)
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .overlay {
            Circle().strokeBorder(colorScheme == .dark ? AnyShapeStyle(ArcTheme.cardSpecularBorder) : AnyShapeStyle(ArcTheme.strokeHairline),
                                  lineWidth: 0.5)
        }
        .shadow(color: colorScheme == .light ? ArcTheme.cardShadow : .clear, radius: 6, x: 0, y: 2)
        .accessibilityHidden(true)
        .task(id: request) {
            if let cached { loaded = (request, cached); return }
            if loaded?.request == request { return }
            loaded = nil
            guard let reference else { return }
            do {
                let image = try await model.thumbnails.image(client: model.client, account: account, reference: reference, width: width)
                guard !Task.isCancelled, model.isCurrent(account) else { return }
                loaded = (request, image)
            } catch is CancellationError {
                return
            } catch {
                model.handle(error, account: account)
            }
        }
    }

    private struct PortraitRequest: Hashable {
        let accountID: String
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
                    Spacer()
                    if ordered.count > 20 {
                        NavigationLink("查看全部", value: CatalogRoute.cast(people: ordered))
                            .font(.subheadline).frame(minHeight: 44)
                    }
                }
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(Array(ordered.prefix(20))) { person in card(person) }
                    }
                    .scrollTargetLayout()
                }
                .scrollTargetBehavior(.viewAligned(limitBehavior: .never)).scrollIndicators(.hidden).scrollClipDisabled()
            }
        }
    }

    private func card(_ person: MediaPerson) -> some View {
        NavigationLink(value: CatalogRoute.person(id: person.id, name: person.name, initial: nil, tag: person.primaryImageTag)) {
            VStack(spacing: 5) {
                PersonPortrait(model: model, account: account, personID: person.id, name: person.name, tag: person.primaryImageTag)
                Text(person.name).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(role(for: person)).font(.caption).foregroundStyle(ArcTheme.textSecondary).lineLimit(2)
            }
            .multilineTextAlignment(.center)
            .frame(width: 94, alignment: .top)
        }
        .buttonStyle(ArcCardPressStyle())
    }

}

@MainActor
struct CastDirectoryView: View {
    let model: AppModel
    let account: JellyfinAccount
    let people: [MediaPerson]

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(people) { person in
                    NavigationLink(value: CatalogRoute.person(id: person.id, name: person.name, initial: nil, tag: person.primaryImageTag)) {
                        HStack(spacing: 12) {
                            PersonPortrait(model: model, account: account, personID: person.id, name: person.name,
                                           tag: person.primaryImageTag, diameter: 56)
                            VStack(alignment: .leading, spacing: 4) {
                                Text(person.name).font(.headline)
                                Text(role(for: person)).font(.subheadline).foregroundStyle(ArcTheme.textSecondary)
                            }
                            Spacer(minLength: 0)
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(ArcTheme.textTertiary)
                                .accessibilityHidden(true)
                        }
                        .padding(.vertical, 8).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    if person.id != people.last?.id {
                        Rectangle().fill(ArcTheme.strokeHairline).frame(height: 0.5).padding(.leading, 68)
                    }
                }
            }.padding(.horizontal, 16)
        }
        .navigationTitle("演职员")
        .background(ArcPalette.background)
    }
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
