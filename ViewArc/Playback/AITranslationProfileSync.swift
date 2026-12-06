import Foundation
import Observation

@MainActor @Observable
final class AITranslationProfileSync {
    enum Action {
        case reconcile, upload, download
    }

    enum Status: Equatable {
        case firstChoice, ready, conflict, error(String)

        var title: String {
            switch self {
            case .firstChoice: "请选择首次同步要使用的配置。"
            case .ready: "上次同步成功。"
            case .conflict: "两边的配置有不同改动，请选择要保留的版本。"
            case .error(let reason): reason
            }
        }
    }

    private struct Link: Codable {
        var destination: AITranslationSyncDestination
        var sharedRevision: String?
        var needsResolution: Bool?
        var automatic = false
    }

    static let shared = AITranslationProfileSync()
    private static let storageKey = "viewarc.ai-profile-sync.v1"
    private let transport = AITranslationSyncTransport()
    private var link: Link?
    private var editingPreferences: Set<UUID> = []
    private(set) var busy = false
    private(set) var status: Status = .firstChoice
    private(set) var appliedVersion: UInt64 = 0
    private(set) var preferenceVersion: UInt64 = 0

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.storageKey),
           let stored = try? JSONDecoder().decode(Link.self, from: data) {
            link = stored
            if stored.needsResolution == true { status = .conflict }
            else { status = stored.sharedRevision == nil ? .firstChoice : .ready }
        }
    }

    var destination: AITranslationSyncDestination? { link?.destination }
    var hasSharedVersion: Bool { link?.sharedRevision != nil }
    var needsResolution: Bool { link?.needsResolution == true }
    var isAutomatic: Bool { link?.automatic == true }
    var hasPendingPreferences: Bool { !editingPreferences.isEmpty }
    var shouldWatch: Bool { isAutomatic && hasSharedVersion && !needsResolution }

    func setAutomatic(_ value: Bool) {
        guard !busy, hasSharedVersion else { return }
        link?.automatic = value
        persistLink()
    }

    func preferencesDidChange() { preferenceVersion &+= 1 }

    func setPendingPreferences(_ pending: Bool, editor: UUID) {
        if pending { editingPreferences.insert(editor) }
        else { editingPreferences.remove(editor) }
    }

    func linkFiles(_ folder: URL) async {
        guard !busy, link == nil else { return }
        busy = true
        defer { busy = false }
        do { replaceLink(.files(bookmark: try await transport.bookmark(for: folder))) }
        catch { report(error) }
    }

    func linkWebDAV(address: String, username: String, password: String) async throws -> Bool {
        guard !busy, link == nil else { return false }
        busy = true
        defer { busy = false }
        let url = try await transport.connectWebDAV(address: address, username: username, password: password)
        replaceLink(.webDAV(url))
        return true
    }

    func linkS3(endpoint: String, bucket: String, region: String, objectKey: String,
                accessKeyID: String, secretAccessKey: String, sessionToken: String?) async throws -> Bool {
        guard !busy, link == nil else { return false }
        busy = true
        defer { busy = false }
        let location = try AITranslationS3Location(endpoint: endpoint, bucket: bucket, region: region, objectKey: objectKey)
        try await transport.connectS3(location, accessKeyID: accessKeyID, secretAccessKey: secretAccessKey, sessionToken: sessionToken)
        replaceLink(.s3(location))
        return true
    }

    func unlink() async {
        guard !busy, let link else { return }
        busy = true
        defer { busy = false }
        do {
            try await transport.removeCredentials(for: link.destination)
            self.link = nil
            status = .firstChoice
            persistLink()
        } catch { report(error) }
    }

    func synchronize(_ action: Action) async {
        guard !busy, !hasPendingPreferences, let link else { return }
        if case .reconcile = action, link.sharedRevision == nil || needsResolution { return }
        busy = true
        defer { busy = false }
        do {
            try Task.checkCancellation()
            let starting = AITranslationPreferences.load()
            let read = try await transport.read(link.destination)
            try Task.checkCancellation()
            let remote = read.remote
            let destination = read.refreshed ?? link.destination
            refreshDestination(read.refreshed)
            let remotePreferences: AITranslationPreferences?
            let remoteRevision: String?
            switch action {
            case .upload:
                remotePreferences = nil
                remoteRevision = remote.map { AITranslationSyncTransport.fingerprint($0.data) }
            case .download, .reconcile:
                do {
                    remotePreferences = try remote.map { try AITranslationProfile.decode($0.data) }
                    remoteRevision = try remotePreferences.map(Self.revision)
                } catch {
                    throw AITranslationSyncFailure.remoteProfile
                }
            }
            guard !hasPendingPreferences, AITranslationPreferences.load() == starting else {
                if case .reconcile = action { return }
                throw AITranslationSyncFailure.localChanged
            }

            switch action {
            case .download:
                guard let remotePreferences, let remoteRevision else { throw AITranslationSyncFailure.missing }
                try apply(remotePreferences, revision: remoteRevision)
            case .upload:
                let localData = try AITranslationProfile.encode(starting)
                let localRevision = AITranslationSyncTransport.fingerprint(localData)
                if localRevision != remoteRevision {
                    refreshDestination(try await transport.write(localData, to: destination, replacing: remote))
                }
                didSynchronize(revision: localRevision)
            case .reconcile:
                guard let sharedRevision = link.sharedRevision else { return }
                guard let remotePreferences, let remoteRevision else { throw AITranslationSyncFailure.changed }
                let localData = try AITranslationProfile.encode(starting)
                let localRevision = AITranslationSyncTransport.fingerprint(localData)
                if localRevision == remoteRevision {
                    didSynchronize(revision: localRevision)
                } else if localRevision == sharedRevision {
                    try apply(remotePreferences, revision: remoteRevision)
                } else if remoteRevision == sharedRevision {
                    refreshDestination(try await transport.write(localData, to: destination, replacing: remote))
                    didSynchronize(revision: localRevision)
                } else {
                    markConflict()
                }
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { report(error) }
        }
    }

    private func refreshDestination(_ destination: AITranslationSyncDestination?) {
        if let destination, link?.destination != destination {
            link?.destination = destination
            persistLink()
        }
    }

    private func replaceLink(_ destination: AITranslationSyncDestination) {
        link = Link(destination: destination)
        status = .firstChoice
        persistLink()
    }

    private func apply(_ next: AITranslationPreferences, revision: String) throws {
        if try next.save() { appliedVersion &+= 1 }
        didSynchronize(revision: revision)
    }

    private func didSynchronize(revision: String) {
        if link?.sharedRevision != revision || needsResolution {
            link?.sharedRevision = revision
            link?.needsResolution = nil
            persistLink()
        }
        status = .ready
    }

    private func markConflict() {
        if !needsResolution {
            link?.needsResolution = true
            persistLink()
        }
        status = .conflict
    }

    private static func revision(_ preferences: AITranslationPreferences) throws -> String {
        AITranslationSyncTransport.fingerprint(try AITranslationProfile.encode(preferences))
    }

    private func persistLink() {
        if let link, let data = try? JSONEncoder().encode(link) {
            UserDefaults.standard.set(data, forKey: Self.storageKey)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.storageKey)
        }
    }

    private func report(_ error: any Error) {
        if let failure = error as? AITranslationS3Failure {
            status = .error(failure.localizedDescription)
            return
        }
        let failure = (error as? AITranslationSyncFailure) ?? .profile
        if case .changed = failure { markConflict() }
        else { status = .error(failure.localizedDescription) }
    }
}
