import Dispatch
import Foundation
import Libmpv
import QuartzCore
import ViewArcCore

struct MPVSeekState {
    enum Outcome: Equatable { case completed, rejected(Int32) }

    private var requestID: UInt64?
    private var acknowledged = false
    private var observedSeek = false
    private var restarted = false
    private var rejection: Int32?

    var pending: Bool { requestID != nil }

    static func usesKeyframes(width: Int64?, height: Int64?) -> Bool {
        (width ?? 0) >= 3_840 || (height ?? 0) >= 2_160
    }

    static func flags(width: Int64?, height: Int64?) -> String {
        usesKeyframes(width: width, height: height) ? "absolute+keyframes" : "absolute+exact"
    }

    mutating func begin(_ id: UInt64) {
        self = Self()
        requestID = id
    }

    mutating func reply(id: UInt64, code: Int32) {
        guard requestID == id else { return }
        if code < 0 { rejection = code }
        else { acknowledged = true }
    }

    mutating func seekStarted() {
        // mpv queues an absolute seek, replies, then emits SEEK from the playloop.
        // Events before this request's reply can still belong to the previous seek.
        guard acknowledged else { return }
        observedSeek = true
        restarted = false
    }

    mutating func playbackRestarted() {
        if observedSeek { restarted = true }
    }

    mutating func takeOutcome(engineSeeking: Bool) -> Outcome? {
        if let rejection {
            self = Self()
            return .rejected(rejection)
        }
        guard acknowledged, restarted, !engineSeeking else { return nil }
        self = Self()
        return .completed
    }
}

@MainActor
final class MPVPlayback {
    struct Failure: Error {
        let code: Int32
    }

    struct Track {
        let type: String
        let id: String
        let streamIndex: Int?
        let title: String
        let isTextSubtitle: Bool

        var option: PlaybackTrack { PlaybackTrack(id: id, title: title) }
    }

    struct Snapshot {
        var loaded = false
        var ended = false
        var errorCode: Int32?
        var position: Double?
        var duration: Double?
        var cacheDuration = 0.0
        var buffering = false
        var seeking = false
        var paused = true
        var canSeek = false
        var seekCompleted = false
        var seekError: Int32?
        var decodedWidth: Int64?
        var decodedHeight: Int64?
        var tracks: [Track] = []
        var selectedAudio: String?
        var selectedSubtitle: String?
        var subtitleText = ""
        var videoTrackCount = 0
        var stereo: VRStereoLayout?
        var hardwareDecode = false
        var hardwareFormat: String?
        var videoConfigured = false
        var projectingVideoPlanes = false
        var droppedFrames: Int64?
    }

    private enum Property: UInt64, CaseIterable {
        case position, duration, cacheDuration, buffering, seeking, paused, seekable
        case audio, subtitle, subtitleText, hardwareDecode, droppedFrames, stereo
        case decodedWidth, decodedHeight, hardwareFormat, videoConfigured

        var observation: (name: String, format: mpv_format) {
            switch self {
            case .position: ("time-pos", MPV_FORMAT_DOUBLE)
            case .duration: ("duration", MPV_FORMAT_DOUBLE)
            case .cacheDuration: ("demuxer-cache-duration", MPV_FORMAT_DOUBLE)
            case .buffering: ("paused-for-cache", MPV_FORMAT_FLAG)
            case .seeking: ("seeking", MPV_FORMAT_FLAG)
            case .paused: ("pause", MPV_FORMAT_FLAG)
            case .seekable: ("seekable", MPV_FORMAT_FLAG)
            case .audio: ("aid", MPV_FORMAT_INT64)
            case .subtitle: ("sid", MPV_FORMAT_INT64)
            case .subtitleText: ("sub-text", MPV_FORMAT_STRING)
            case .hardwareDecode: ("hwdec-current", MPV_FORMAT_STRING)
            case .droppedFrames: ("frame-drop-count", MPV_FORMAT_INT64)
            case .stereo: ("video-params/stereo-in", MPV_FORMAT_STRING)
            case .decodedWidth: ("video-dec-params/w", MPV_FORMAT_INT64)
            case .decodedHeight: ("video-dec-params/h", MPV_FORMAT_INT64)
            case .hardwareFormat: ("video-dec-params/hw-pixelformat", MPV_FORMAT_STRING)
            case .videoConfigured: ("vo-configured", MPV_FORMAT_FLAG)
            }
        }
    }

    private final class WakeSignal: @unchecked Sendable {
        let source = DispatchSource.makeUserDataAddSource(queue: .main)

        init() { source.activate() }
    }

    private static let wakeup: @convention(c) (UnsafeMutableRawPointer?) -> Void = { context in
        guard let context else { return }
        Unmanaged<WakeSignal>.fromOpaque(context).takeUnretainedValue().source.add(data: 1)
    }

    // gpu-next owns the swapchain and can touch the layer until mpv_terminate_destroy returns.
    private struct Client: @unchecked Sendable {
        let handle: OpaquePointer
        let layer: CAMetalLayer

        func destroy() {
            withExtendedLifetime(layer) { mpv_terminate_destroy(handle) }
        }
    }
    private let client: Client
    private let wakeSignal = WakeSignal()
    private let sourceWidth: Int64?
    private let sourceHeight: Int64?
    private var closed = false
    private var state = Snapshot()
    private var tracksChanged = false
    private var seekState = MPVSeekState()
    private var commandID: UInt64 = 1
    private var engineSeeking = false
    private var projection: String
    private var lastProjection: String
    private var fullSizeVideoPlanes = false
    private var submittedPlaneMode = false
    private var planeModeReplyID: UInt64?

    private var handle: OpaquePointer { client.handle }

    init(localURL: URL, resume: Double, rate: Float, stream: MediaStreamInfo?, layer: CAMetalLayer,
         shader: URL, projection: String) throws {
        guard let handle = mpv_create() else { throw Failure(code: -1) }
        client = Client(handle: handle, layer: layer)
        sourceWidth = stream?.width.map { Int64($0) }
        sourceHeight = stream?.height.map { Int64($0) }
        self.projection = projection
        lastProjection = projection + ",viewarc_plane_mode=0"
        do {
            var window = Int64(UInt(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
            try Self.check(mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &window))
            let options = [
                ("config", "no"), ("terminal", "no"), ("input-default-bindings", "no"),
                ("autoload-files", "no"), ("access-references", "no"), ("demuxer", "lavf"),
                ("vo", "gpu-next"), ("gpu-api", "vulkan"), ("gpu-context", "moltenvk"),
                ("hwdec", "videotoolbox"), ("hwdec-software-fallback", "no"), ("osd-level", "0"),
                ("glsl-shaders", shader.path), ("glsl-shader-opts", lastProjection),
                ("keepaspect", "no"), ("video-rotate", "no"),
                ("target-colorspace-hint", "yes"), ("target-colorspace-hint-mode", "source"),
                ("pause", "yes"), ("speed", String(rate)), ("start", String(resume)),
                ("hr-seek", MPVSeekState.usesKeyframes(width: sourceWidth, height: sourceHeight) ? "no" : "default"),
                ("cache", "yes"), ("cache-secs", "20"), ("demuxer-max-bytes", "128MiB"),
                ("demuxer-max-back-bytes", "16MiB"), ("sub-visibility", "no")
            ]
            for (name, value) in options { try Self.check(mpv_set_option_string(handle, name, value)) }
            try Self.check(mpv_initialize(handle))
            for property in Property.allCases {
                let (name, format) = property.observation
                try Self.check(mpv_observe_property(handle, property.rawValue, name, format))
            }
        } catch {
            closed = true
            wakeSignal.source.cancel()
            client.destroy()
            throw error
        }
        let result = command(["loadfile", localURL.absoluteString], reply: 1)
        if result < 0 {
            close()
            throw Failure(code: result)
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        mpv_set_wakeup_callback(handle, nil, nil)
        wakeSignal.source.cancel()
        let client = client
        DispatchQueue.global(qos: .userInitiated).async { client.destroy() }
    }

    deinit {
        if !closed {
            let client = client
            mpv_set_wakeup_callback(client.handle, nil, nil)
            wakeSignal.source.cancel()
            DispatchQueue.global(qos: .userInitiated).async { client.destroy() }
        }
    }

    func startEvents(_ handler: @escaping @MainActor (MPVPlayback) -> Void) {
        wakeSignal.source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                if let self, !self.closed { handler(self) }
            }
        }
        mpv_set_wakeup_callback(handle, Self.wakeup, Unmanaged.passUnretained(wakeSignal).toOpaque())
    }

    func updateProjection(_ projection: String) {
        self.projection = projection
        applyProjection()
    }

    private func applyProjection() {
        let parameters = projection + ",viewarc_plane_mode=\(fullSizeVideoPlanes ? 1 : 0)"
        guard parameters != lastProjection else { return }
        let changesMode = fullSizeVideoPlanes != submittedPlaneMode
        let reply = changesMode ? commandID + 1 : 0
        let result = parameters.withCString { value in
            var value: UnsafePointer<CChar>? = value
            return mpv_set_property_async(handle, reply, "glsl-shader-opts", MPV_FORMAT_STRING, &value)
        }
        if result >= 0 {
            lastProjection = parameters
            if changesMode {
                commandID = reply
                submittedPlaneMode = fullSizeVideoPlanes
                planeModeReplyID = reply
                state.projectingVideoPlanes = false
            }
        }
    }

    func setPaused(_ paused: Bool) { mpv_set_property_string(handle, "pause", paused ? "yes" : "no") }
    func setRate(_ rate: Float) { mpv_set_property_string(handle, "speed", String(rate)) }

    func seek(to seconds: Double) -> Int32 {
        commandID += 1
        let flags = MPVSeekState.flags(width: state.decodedWidth ?? sourceWidth, height: state.decodedHeight ?? sourceHeight)
        let result = command(["seek", String(seconds), flags], reply: commandID)
        if result >= 0 { seekState.begin(commandID) }
        return result
    }

    func selectAudio(_ id: String) {
        mpv_set_property_string(handle, "aid", id)
    }

    func selectSubtitle(_ id: String?) {
        mpv_set_property_string(handle, "sid", id ?? "no")
        updateSubtitleVisibility(for: id)
    }

    func applyRequestedTracks(_ route: PlaybackRoute) -> String? {
        if let index = route.audioStreamIndex,
           let track = state.tracks.first(where: { $0.type == "audio" && $0.streamIndex == index }) {
            selectAudio(track.id)
        }
        if let index = route.subtitleStreamIndex {
            guard let track = state.tracks.first(where: { $0.type == "sub" && $0.streamIndex == index }) else {
                return "原片中未找到所选字幕。"
            }
            selectSubtitle(track.id)
        } else {
            updateSubtitleVisibility(for: state.selectedSubtitle)
        }
        if let index = route.audioStreamIndex,
           !state.tracks.contains(where: { $0.type == "audio" && $0.streamIndex == index }) {
            return "原片中未找到所选音轨，正在使用默认音轨。"
        }
        return nil
    }

    func sample() -> Snapshot {
        state.seekCompleted = false
        state.seekError = nil
        var videoReconfigured = false
        while let pointer = mpv_wait_event(handle, 0) {
            let event = pointer.pointee
            if event.event_id == MPV_EVENT_NONE { break }
            switch event.event_id {
            case MPV_EVENT_FILE_LOADED:
                state.loaded = true
                tracksChanged = true
                videoReconfigured = true
            case MPV_EVENT_VIDEO_RECONFIG:
                videoReconfigured = true
            case MPV_EVENT_PROPERTY_CHANGE:
                if let property = Property(rawValue: event.reply_userdata),
                   let value = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee {
                    applyProperty(property, value: value)
                }
            case MPV_EVENT_COMMAND_REPLY:
                if event.reply_userdata == 1, event.error < 0 { state.errorCode = event.error }
                seekState.reply(id: event.reply_userdata, code: event.error)
            case MPV_EVENT_SET_PROPERTY_REPLY:
                if event.reply_userdata == planeModeReplyID {
                    if event.error >= 0 { state.projectingVideoPlanes = submittedPlaneMode }
                    planeModeReplyID = nil
                }
            case MPV_EVENT_SEEK:
                seekState.seekStarted()
            case MPV_EVENT_PLAYBACK_RESTART:
                seekState.playbackRestarted()
            case MPV_EVENT_END_FILE:
                if let end = event.data?.assumingMemoryBound(to: mpv_event_end_file.self).pointee {
                    state.ended = end.reason == MPV_END_FILE_REASON_EOF
                    if end.reason == MPV_END_FILE_REASON_ERROR { state.errorCode = end.error }
                }
            default:
                break
            }
        }
        guard state.loaded, !state.ended, state.errorCode == nil else { return state }
        if videoReconfigured {
            fullSizeVideoPlanes = supportsFullSizePlanes()
            applyProjection()
        }
        switch seekState.takeOutcome(engineSeeking: engineSeeking) {
        case .completed: state.seekCompleted = true
        case let .rejected(code): state.seekError = code
        case nil: break
        }
        if state.seekCompleted || state.seekError != nil {
            // A restart event can arrive before the observed position has been delivered to this client.
            var seconds: Double = 0
            if mpv_get_property(handle, "time-pos", MPV_FORMAT_DOUBLE, &seconds) >= 0, seconds.isFinite {
                state.position = seconds
            }
        }
        if tracksChanged { loadTracks() }
        state.seeking = engineSeeking || seekState.pending
        return state
    }

    private func applyProperty(_ property: Property, value: mpv_event_property) {
        let data = value.data
        let integer = value.format == MPV_FORMAT_INT64 ? data?.assumingMemoryBound(to: Int64.self).pointee : nil
        let number = value.format == MPV_FORMAT_DOUBLE ? data?.assumingMemoryBound(to: Double.self).pointee : nil
        let flag = value.format == MPV_FORMAT_FLAG && data?.assumingMemoryBound(to: Int32.self).pointee == 1
        let rawString = value.format == MPV_FORMAT_STRING ? data?.assumingMemoryBound(to: UnsafePointer<CChar>?.self).pointee : nil
        let string = rawString.flatMap { String(validatingCString: $0) }
        switch property {
        case .position: if let number, number.isFinite { state.position = number }
        case .duration: if let number, number.isFinite { state.duration = number }
        case .cacheDuration:
            if let number, number.isFinite { state.cacheDuration = number }
            else { state.cacheDuration = 0 }
        case .buffering: state.buffering = flag
        case .seeking:
            engineSeeking = flag
        case .paused: state.paused = flag
        case .seekable: state.canSeek = flag
        case .audio: state.selectedAudio = integer.map { String($0) }
        case .subtitle: state.selectedSubtitle = integer.map { String($0) }
        case .subtitleText: state.subtitleText = String((string ?? "").prefix(1_600))
        case .hardwareDecode: state.hardwareDecode = string == "videotoolbox"
        case .droppedFrames: state.droppedFrames = integer
        case .stereo:
            switch string {
            case "sbs2l", "sbs2r": state.stereo = .sideBySide
            case "ab2l", "ab2r": state.stereo = .topBottom
            default: state.stereo = nil
            }
        case .decodedWidth: state.decodedWidth = integer
        case .decodedHeight: state.decodedHeight = integer
        case .hardwareFormat: state.hardwareFormat = string
        case .videoConfigured: state.videoConfigured = flag
        }
    }

    private func supportsFullSizePlanes() -> Bool {
        var node = mpv_node()
        guard mpv_get_property(handle, "video-out-params", MPV_FORMAT_NODE, &node) >= 0 else { return false }
        defer { mpv_free_node_contents(&node) }
        guard node.format == MPV_FORMAT_NODE_MAP, let map = node.u.list?.pointee,
              let keys = map.keys, let values = map.values else { return false }
        var integers: [String: Int64] = [:]
        var pixelFormat: String?
        for index in 0..<Int(map.num) {
            guard let key = keys[index] else { continue }
            let name = String(cString: key)
            let value = values[index]
            if value.format == MPV_FORMAT_INT64 {
                integers[name] = value.u.int64
            } else if name == "hw-pixelformat", value.format == MPV_FORMAT_STRING, let string = value.u.string {
                pixelFormat = String(cString: string)
            }
        }
        guard let pixelFormat, ["nv12", "p010", "p010le", "p010be"].contains(pixelFormat),
              let width = integers["w"], let height = integers["h"],
              MPVSeekState.usesKeyframes(width: width, height: height), width > 0, height > 0,
              width.isMultiple(of: 4), height.isMultiple(of: 4), integers["rotate"] == 0 else { return false }
        if integers["crop-w"] == nil, integers["crop-h"] == nil { return true }
        return integers["crop-x"] == 0 && integers["crop-y"] == 0
            && integers["crop-w"] == width && integers["crop-h"] == height
    }

    private func loadTracks() {
        tracksChanged = false
        let count = max(0, integer("track-list/count") ?? 0)
        var tracks: [Track] = []
        state.videoTrackCount = 0
        for index in 0..<count {
            let key = "track-list/\(index)"
            guard let type = string("\(key)/type") else { continue }
            if type == "video" {
                if !flag("\(key)/albumart") { state.videoTrackCount += 1 }
                continue
            }
            guard (type == "audio" || type == "sub"), let id = integer("\(key)/id") else { continue }
            let title = string("\(key)/title") ?? string("\(key)/lang") ?? "\(type == "audio" ? "音轨" : "字幕") \(id)"
            let streamIndex = integer("\(key)/ff-index").flatMap { $0 >= 0 ? Int(exactly: $0) : nil }
            let codec = string("\(key)/codec") ?? ""
            let bitmap = codec.hasPrefix("dvd_subtitle") || codec.hasPrefix("dvb_subtitle")
                || codec == "hdmv_pgs_subtitle" || codec == "xsub"
            tracks.append(.init(type: type, id: String(id), streamIndex: streamIndex,
                                title: String(title.prefix(150)), isTextSubtitle: !bitmap))
        }
        state.tracks = tracks
        state.selectedAudio = integer("aid").map { String($0) }
        state.selectedSubtitle = integer("sid").map { String($0) }
    }

    private func updateSubtitleVisibility(for id: String?) {
        let track = state.tracks.first { $0.type == "sub" && $0.id == id }
        mpv_set_property_string(handle, "sub-visibility", track?.isTextSubtitle == false ? "yes" : "no")
    }

    private func integer(_ property: String) -> Int64? {
        var value: Int64 = 0
        return mpv_get_property(handle, property, MPV_FORMAT_INT64, &value) >= 0 ? value : nil
    }

    private func flag(_ property: String) -> Bool {
        var value: Int32 = 0
        return mpv_get_property(handle, property, MPV_FORMAT_FLAG, &value) >= 0 && value != 0
    }

    private func string(_ property: String) -> String? {
        guard let value = mpv_get_property_string(handle, property) else { return nil }
        defer { mpv_free(value) }
        return String(validatingCString: value)
    }

    @discardableResult
    private func command(_ args: [String], reply: UInt64 = 0) -> Int32 {
        let strings = args.map { strdup($0) }
        defer { for string in strings { free(string) } }
        guard strings.allSatisfy({ $0 != nil }) else { return -1 }
        var argv: [UnsafePointer<CChar>?] = strings.map { $0.map { UnsafePointer($0) } }
        argv.append(nil)
        return argv.withUnsafeMutableBufferPointer { mpv_command_async(handle, reply, $0.baseAddress!) }
    }

    private static func check(_ code: Int32) throws {
        if code < 0 { throw Failure(code: code) }
    }
}
