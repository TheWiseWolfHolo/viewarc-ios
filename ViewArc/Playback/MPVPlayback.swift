import AVFAudio
import Dispatch
import Foundation
import Libmpv
import QuartzCore
import UIKit
import ViewArcCore
import ViewArcPlaybackCore

// mpv copies the node before returning from its set calls. Reuse C strings for unchanged values.
private final class MPVShaderOptionMap {
    private var keys = MPVProjection.keys.map { strdup($0) }
    private var nodes = Array(repeating: mpv_node(), count: MPVProjection.keys.count)
    private var values = Array<String?>(repeating: nil, count: MPVProjection.keys.count)
    private var settings: VRSettings?

    deinit {
        for key in keys { free(key) }
        for node in nodes where node.format == MPV_FORMAT_STRING { free(node.u.string) }
    }

    func withMap(_ projection: MPVProjection, planeMode: Bool,
                 _ apply: (UnsafeMutablePointer<mpv_node>) -> Int32) -> Int32 {
        guard keys.allSatisfy({ $0 != nil }) else { return MPV_ERROR_NOMEM.rawValue }
        if settings != projection.settings {
            for (index, value) in projection.settingsValues.enumerated() {
                guard store(value, at: index) else { return MPV_ERROR_NOMEM.rawValue }
            }
            settings = projection.settings
        }
        for (index, value) in projection.viewportValues.enumerated() {
            guard store(value, at: MPVProjection.settingsKeys.count + index) else { return MPV_ERROR_NOMEM.rawValue }
        }
        guard store(planeMode ? "1" : "0", at: nodes.count - 1) else { return MPV_ERROR_NOMEM.rawValue }
        return keys.withUnsafeMutableBufferPointer { keys in
            nodes.withUnsafeMutableBufferPointer { nodes in
                var list = mpv_node_list()
                list.num = Int32(keys.count)
                list.keys = keys.baseAddress
                list.values = nodes.baseAddress
                return withUnsafeMutablePointer(to: &list) { pointer in
                    var node = mpv_node()
                    node.format = MPV_FORMAT_NODE_MAP
                    node.u.list = pointer
                    return apply(&node)
                }
            }
        }
    }

    private func store(_ value: String, at index: Int) -> Bool {
        if values[index] == value { return true }
        guard let string = strdup(value) else { return false }
        if nodes[index].format == MPV_FORMAT_STRING { free(nodes[index].u.string) }
        nodes[index].format = MPV_FORMAT_STRING
        nodes[index].u.string = string
        values[index] = value
        return true
    }
}

@MainActor
final class MPVPlayback {
    private struct PlaneAlignment: Equatable {
        let width: Int64
        let height: Int64

        init(settings: VRSettings) {
            if settings.projection == .cubemap3x2 || settings.projection == .eac360 {
                width = settings.stereo == .sideBySide ? 12 : 6
                height = settings.stereo == .topBottom ? 8 : 4
            } else {
                width = settings.projection == .dualFisheye360 && settings.stereo == .sideBySide ? 8 : 4
                height = 4
            }
        }
    }
    struct Failure: Error {
        let code: Int32
    }

    struct Track: Equatable {
        let type: String
        let id: String
        let streamIndex: Int?
        let title: String
        let codec: String
        let externalPath: String?

        var option: PlaybackTrack { PlaybackTrack(id: id, title: title) }
    }

    struct Snapshot: Equatable {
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
        var reversedStereo = false
        var framesPerSecond: Double?
        var bitrate: Double?
        var hdrTransfer: String?
        var hardwareDecode = false
        var hardwareFormat: String?
        var videoConfigured = false
        var projectingVideoPlanes = false
        var droppedFrames: Int64?
        var decoderWarnings = 0
        var audioWarnings = 0
        var videoWarnings = 0
        var subtitleError: Int32?
    }

    private enum Property: UInt64, CaseIterable {
        case position, duration, cacheDuration, buffering, seeking, paused, seekable
        case audio, subtitle, subtitleText, hardwareDecode, droppedFrames, stereo
        case decodedWidth, decodedHeight, hardwareFormat, videoConfigured, trackCount, framesPerSecond, bitrate, transfer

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
            case .stereo: ("video-dec-params/stereo-in", MPV_FORMAT_STRING)
            case .decodedWidth: ("video-dec-params/w", MPV_FORMAT_INT64)
            case .decodedHeight: ("video-dec-params/h", MPV_FORMAT_INT64)
            case .hardwareFormat: ("video-dec-params/hw-pixelformat", MPV_FORMAT_STRING)
            case .videoConfigured: ("vo-configured", MPV_FORMAT_FLAG)
            case .trackCount: ("track-list/count", MPV_FORMAT_INT64)
            case .framesPerSecond: ("estimated-vf-fps", MPV_FORMAT_DOUBLE)
            case .bitrate: ("video-bitrate", MPV_FORMAT_DOUBLE)
            case .transfer: ("video-dec-params/gamma", MPV_FORMAT_STRING)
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
        let layer: MPVMetalLayer
        let wakeSignal: WakeSignal

        func destroy() {
            withExtendedLifetime((layer, wakeSignal)) { mpv_terminate_destroy(handle) }
        }
    }
    private let client: Client
    private var wakeSignal: WakeSignal { client.wakeSignal }
    private let sourceWidth: Int64?
    private let sourceHeight: Int64?
    private var closed = false
    private var state = Snapshot()
    private var tracksChanged = false
    private var seekState = MPVSeekState()
    private var commandID: UInt64 = 1
    private var engineSeeking = false
    private let shaderOptionMap = MPVShaderOptionMap()
    private var lastProjection: MPVProjection?
    private var lastProjectionTime: CFTimeInterval?
    private var motionDropWindow: (started: CFTimeInterval, count: Int64)?
    private var prioritizeVideoUntil: CFTimeInterval = 0
    private var fullSizeVideoPlanes = false
    private var submittedPlaneMode = false
    private var projectionReplyID: UInt64?
    private var surfaceSize: CGSize
    private var pendingSurfaceSize: CGSize?
    private var usesLabeledVideoOutput = false
    private var resizeRequest: (reply: UInt64, size: CGSize)?
    private let shader: URL
    private var projectionEnabled: Bool
    private var displayFPS: Int
    private var planeAlignment: PlaneAlignment
    private var extendedDisplay: Bool
    private var wideDisplay: Bool
    private var audioOnly = false
    private var subtitleAddReplies: Set<UInt64> = []
    private var pendingSubtitleError: Int32?
    private var sidecarStreamIDs: [String: Int] = [:]

    private var handle: OpaquePointer { client.handle }
    var selectedSubtitleTrackID: String? { state.selectedSubtitle }
    var currentSubtitleText: String { state.subtitleText }

    init(localURL: URL, resume: Double, rate: Float, stream: MediaStreamInfo?, layer: MPVMetalLayer,
         shader: URL, projection: MPVProjection, startingDisplayFPS: Int,
         extendedDisplay: Bool = true, wideDisplay: Bool = true, preciseStart: Bool = false) throws {
        guard let handle = mpv_create() else { throw Failure(code: -1) }
        client = Client(handle: handle, layer: layer, wakeSignal: WakeSignal())
        sourceWidth = stream?.width.map { Int64($0) }
        sourceHeight = stream?.height.map { Int64($0) }
        self.shader = shader
        let projectionEnabled = projection.settings.usesMetal
        self.projectionEnabled = projectionEnabled
        displayFPS = startingDisplayFPS
        planeAlignment = PlaneAlignment(settings: projection.settings)
        surfaceSize = layer.drawableSize
        self.extendedDisplay = extendedDisplay
        self.wideDisplay = wideDisplay
        lastProjection = projection
        let largerMemory = UIDevice.current.userInterfaceIdiom == .pad
            && ProcessInfo.processInfo.physicalMemory >= 7 * 1024 * 1024 * 1024
        let allowsSoftwareDecode = (sourceWidth.map { $0 <= 3_840 } ?? false)
            && (sourceHeight.map { $0 <= 2_160 } ?? false)
        do {
            var window = Int64(UInt(bitPattern: Unmanaged.passUnretained(layer).toOpaque()))
            try Self.check(mpv_set_option(handle, "wid", MPV_FORMAT_INT64, &window))
            let shaderCache = URL.cachesDirectory.appending(path: "ViewArc-MPVShaders", directoryHint: .isDirectory)
            let options = [
                ("config", "no"), ("terminal", "no"), ("input-default-bindings", "no"),
                ("autoload-files", "no"), ("access-references", "no"), ("demuxer", "lavf"),
                ("vo", "gpu-next"), ("gpu-api", "vulkan"), ("gpu-context", "moltenvk"),
                ("hwdec", "videotoolbox"), ("hwdec-software-fallback", allowsSoftwareDecode ? "yes" : "no"), ("osd-level", "0"),
                ("glsl-shaders", projectionEnabled ? shader.path : ""),
                ("keepaspect", projectionEnabled ? "no" : "yes"), ("video-rotate", projectionEnabled ? "no" : "0"),
                ("scale", "bilinear"), ("cscale", "bilinear"), ("dscale", "bilinear"), ("dither-depth", "no"),
                ("deband", "no"), ("correct-downscaling", "no"), ("sigmoid-upscaling", "no"),
                ("audio-buffer", "0.5"), ("audio-exclusive", "yes"),
                ("audio-channels", AVAudioSession.sharedInstance().maximumOutputNumberOfChannels <= 2 ? "stereo" : "auto-safe"),
                ("video-sync", "audio"), ("framedrop", "vo"),
                // The measured display rate bounds paused redraws. Media playback uses the audio clock on ProMotion.
                ("display-fps-override", String(displayFPS)), ("interpolation", "no"), ("swapchain-depth", "2"),
                ("target-colorspace-hint", extendedDisplay ? "yes" : "no"), ("target-colorspace-hint-mode", "source"),
                ("tone-mapping", "spline"), ("target-prim", extendedDisplay ? "auto" : (wideDisplay ? "display-p3" : "bt.709")),
                ("target-trc", extendedDisplay ? "auto" : "srgb"),
                ("gpu-shader-cache-dir", shaderCache.path),
                ("pause", "yes"), ("speed", String(rate)), ("start", String(resume)),
                ("hr-seek", preciseStart ? "yes" :
                    (MPVSeekState.usesKeyframes(width: sourceWidth, height: sourceHeight) ? "no" : "default")),
                ("cache", "yes"), ("cache-secs", largerMemory ? "30" : "20"),
                ("demuxer-max-bytes", largerMemory ? "256MiB" : "128MiB"),
                ("demuxer-max-back-bytes", largerMemory ? "64MiB" : "32MiB"),
                ("cache-pause-wait", largerMemory ? "3" : "2"), ("cache-pause-initial", "yes"),
                ("sub-visibility", "no"), ("blend-subtitles", "no"), ("sub-font-provider", "auto"),
                ("embeddedfonts", "yes"), ("sub-font", "PingFang SC"), ("volume-max", "250")
            ]
            for (name, value) in options { try Self.check(mpv_set_option_string(handle, name, value)) }
            if localURL.isFileURL {
                try Self.check(mpv_set_option_string(handle, "demuxer-lavf-o", "protocol_whitelist=file"))
            }
            if projectionEnabled {
                try Self.check(shaderOptionMap.withMap(projection, planeMode: false) {
                    mpv_set_option(handle, "glsl-shader-opts", MPV_FORMAT_NODE, $0)
                })
            }
            try Self.check(mpv_initialize(handle))
            try Self.check(mpv_request_log_messages(handle, "warn"))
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
        let result = command(["loadfile", localURL.isFileURL ? localURL.path : localURL.absoluteString], reply: 1)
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
            client.wakeSignal.source.cancel()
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

    func updateProjection(_ projection: MPVProjection, playing: Bool, timestamp: CFTimeInterval) {
        let enabled = projection.settings.usesMetal
        let alignment = PlaneAlignment(settings: projection.settings)
        if planeAlignment != alignment {
            planeAlignment = alignment
            fullSizeVideoPlanes = supportsFullSizePlanes()
        }
        if projectionEnabled != enabled {
            projectionEnabled = enabled
            setProperty("glsl-shaders", enabled ? shader.path : "")
            setProperty("keepaspect", enabled ? "no" : "yes")
            setProperty("video-rotate", enabled ? "no" : "0")
            lastProjection = nil
            if !enabled { state.projectingVideoPlanes = false }
        }
        let aspect = Float(surfaceSize.width / surfaceSize.height)
        let outputProjection = MPVProjection(settings: projection.settings, rotation: projection.rotation,
                                             aspect: aspect, fieldOfView: projection.fieldOfView)
        applyProjection(outputProjection, playing: playing, timestamp: timestamp)
    }

    func resizeSurface(to size: CGSize) {
        pendingSurfaceSize = size
        resizeSurfaceWhenReady()
    }

    private func resizeSurfaceWhenReady() {
        guard !closed, resizeRequest == nil, let size = pendingSurfaceSize else { return }
        if size == surfaceSize {
            pendingSurfaceSize = nil
            return
        }
        guard state.loaded, !state.ended, state.errorCode == nil,
              state.videoConfigured else { return }
        if !state.canSeek {
            pendingSurfaceSize = nil
            surfaceSize = size
            client.layer.setViewportDrawableSize(size)
            lastProjection = nil
            return
        }
        // UPDATE_VO seeks back to the current position. Keep it separate from a user seek.
        guard !engineSeeking, !seekState.pending else { return }
        pendingSurfaceSize = nil
        client.layer.setViewportDrawableSize(size)
        // MPVKit's MoltenVK context reads drawableSize during VO reconfiguration. An
        // object label changes the option while selecting the same gpu-next backend.
        let output = usesLabeledVideoOutput ? "gpu-next" : "@viewarc-resize:gpu-next"
        let reply = commandID + 1
        if setProperty("options/vo", output, reply: reply) >= 0 {
            commandID = reply
            resizeRequest = (reply, size)
        } else {
            client.layer.setViewportDrawableSize(surfaceSize)
            state.videoWarnings += 1
        }
    }

    func setDisplayRefreshRate(_ fps: Int) {
        guard fps != displayFPS else { return }
        displayFPS = fps
        setProperty("display-fps-override", String(fps))
    }

    func setDisplay(extended enabled: Bool, wideGamut: Bool) {
        guard extendedDisplay != enabled || wideDisplay != wideGamut else { return }
        extendedDisplay = enabled
        wideDisplay = wideGamut
        setProperty("target-colorspace-hint", enabled ? "yes" : "no")
        setProperty("target-prim", enabled ? "auto" : (wideGamut ? "display-p3" : "bt.709"))
        setProperty("target-trc", enabled ? "auto" : "srgb")
    }

    private func applyProjection(_ projection: MPVProjection, playing: Bool, timestamp: CFTimeInterval) {
        guard projectionEnabled, projectionReplyID == nil, resizeRequest == nil else { return }
        let mapping = projection.settings.projection
        let planeMode = fullSizeVideoPlanes && mapping != .flat && mapping != .curvedCinema && mapping != .cylindrical180
        let changesMode = planeMode != submittedPlaneMode
        if !changesMode, let lastProjection, !projection.layoutChanged(from: lastProjection) {
            guard projection.poseChanged(from: lastProjection, playing: playing) else { return }
            if playing, let lastProjectionTime {
                let updatesPerSecond = projectionUpdatesPerSecond(at: timestamp, since: lastProjectionTime)
                if timestamp - lastProjectionTime < 1 / updatesPerSecond - 0.001 { return }
            }
        }
        let reply = commandID + 1
        let result = shaderOptionMap.withMap(projection, planeMode: planeMode) {
            mpv_set_property_async(handle, reply, "glsl-shader-opts", MPV_FORMAT_NODE, $0)
        }
        if result >= 0 {
            lastProjection = projection
            lastProjectionTime = timestamp
            commandID = reply
            submittedPlaneMode = planeMode
            projectionReplyID = reply
            if changesMode { state.projectingVideoPlanes = false }
        }
    }

    private func projectionUpdatesPerSecond(at timestamp: CFTimeInterval, since lastUpdate: CFTimeInterval) -> Double {
        let normalRate = min(45, max(24, state.framesPerSecond ?? 30))
        // mpv 0.41 resets the frame queue per pose change. Give video a little more
        // time only when repeated VO drops accompany continuous viewport updates.
        guard normalRate > 30, !state.buffering, !state.seeking,
              timestamp - lastUpdate <= 0.1, let count = state.droppedFrames else {
            motionDropWindow = nil
            prioritizeVideoUntil = 0
            return normalRate
        }
        if let window = motionDropWindow, timestamp - window.started < 0.25, count >= window.count {
            if count - window.count >= 2 {
                prioritizeVideoUntil = timestamp + 0.5
                motionDropWindow = (timestamp, count)
            }
        } else {
            motionDropWindow = (timestamp, count)
        }
        return timestamp < prioritizeVideoUntil ? 30 : normalRate
    }

    func setPaused(_ paused: Bool) {
        if paused {
            motionDropWindow = nil
            prioritizeVideoUntil = 0
        }
        setProperty("pause", paused ? "yes" : "no")
    }
    func setRate(_ rate: Float) { setProperty("speed", String(rate)) }

    @discardableResult
    func setProperty(_ name: String, _ value: String, reply: UInt64 = 0) -> Int32 {
        value.withCString { pointer in
            var pointer: UnsafePointer<CChar>? = pointer
            return mpv_set_property_async(handle, reply, name, MPV_FORMAT_STRING, &pointer)
        }
    }

    func setAudioOnly(_ enabled: Bool) {
        guard audioOnly != enabled else { return }
        audioOnly = enabled
        setProperty("vid", enabled ? "no" : "auto")
    }
    func reloadAudio() { command(["ao-reload"]) }
    func setSpeechEnhancement(_ enabled: Bool) {
        if enabled { command(["af", "add", "@viewarc-speech:lavfi=[acompressor=threshold=0.1:ratio=3:attack=10:release=100]"]) }
        else { command(["af", "remove", "@viewarc-speech"]) }
    }

    func seek(to seconds: Double, precise: Bool = false) -> (id: UInt64, code: Int32) {
        commandID += 1
        let flags = precise ? "absolute+exact" : MPVSeekState.flags(width: state.decodedWidth ?? sourceWidth, height: state.decodedHeight ?? sourceHeight)
        let result = command(["seek", String(seconds), flags], reply: commandID)
        if result >= 0 { seekState.begin(commandID) }
        return (commandID, result)
    }

    func expireSeek(id: UInt64) -> Bool {
        guard seekState.expire(id: id) else { return false }
        resizeSurfaceWhenReady()
        return true
    }

    func selectAudio(_ id: String) {
        setProperty("aid", id)
    }

    func selectSubtitle(_ id: String?) {
        setProperty("sid", id ?? "no")
    }

    func reloadSubtitle(_ id: String) { command(["sub-reload", id]) }

    func addSubtitle(_ url: URL, streamIndex: Int? = nil) {
        let path = url.isFileURL ? url.path : url.absoluteString
        if let track = state.tracks.first(where: { $0.externalPath == path }) {
            selectSubtitle(track.id)
            return
        }
        if let streamIndex { sidecarStreamIDs[path] = streamIndex }
        commandID += 1
        let result = command(["sub-add", path, "select"], reply: commandID)
        if result >= 0 { subtitleAddReplies.insert(commandID) }
        else {
            sidecarStreamIDs.removeValue(forKey: path)
            pendingSubtitleError = result
            wakeSignal.source.add(data: 1)
        }
    }

    func applyRequestedTracks(_ route: PlaybackRoute) -> String? {
        if let index = route.audioStreamIndex,
           let track = state.tracks.first(where: { $0.type == "audio" && $0.streamIndex == index }) {
            selectAudio(track.id)
        }
        if let index = route.subtitleStreamIndex, index < 0 {
            selectSubtitle(nil)
        } else if let index = route.subtitleStreamIndex, route.subtitleDelivery != .external {
            guard let track = state.tracks.first(where: { $0.type == "sub" && $0.streamIndex == index }) else {
                return "原片中未找到所选字幕。"
            }
            selectSubtitle(track.id)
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
        state.subtitleError = pendingSubtitleError
        pendingSubtitleError = nil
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
                if subtitleAddReplies.remove(event.reply_userdata) != nil {
                    if event.error < 0 { state.subtitleError = event.error }
                    else { tracksChanged = true }
                }
                seekState.reply(id: event.reply_userdata, code: event.error)
            case MPV_EVENT_LOG_MESSAGE:
                if let message = event.data?.assumingMemoryBound(to: mpv_event_log_message.self).pointee,
                   let prefix = message.prefix {
                    let component = String(cString: prefix)
                    if component.hasPrefix("vd") { state.decoderWarnings += 1 }
                    else if component.hasPrefix("ao") || component.hasPrefix("ad") { state.audioWarnings += 1 }
                    else if component.hasPrefix("vo") { state.videoWarnings += 1 }
                }
            case MPV_EVENT_SET_PROPERTY_REPLY:
                if event.reply_userdata == projectionReplyID {
                    if event.error >= 0 { state.projectingVideoPlanes = projectionEnabled && submittedPlaneMode }
                    else { state.videoWarnings += 1 }
                    projectionReplyID = nil
                } else if let resizeRequest, event.reply_userdata == resizeRequest.reply {
                    self.resizeRequest = nil
                    if event.error >= 0 {
                        surfaceSize = resizeRequest.size
                        usesLabeledVideoOutput.toggle()
                    } else {
                        client.layer.setViewportDrawableSize(surfaceSize)
                        state.videoWarnings += 1
                    }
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
        resizeSurfaceWhenReady()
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
            state.reversedStereo = string == "sbs2r" || string == "ab2r"
        case .decodedWidth: state.decodedWidth = integer
        case .decodedHeight: state.decodedHeight = integer
        case .hardwareFormat: state.hardwareFormat = string
        case .videoConfigured: state.videoConfigured = flag
        case .trackCount: tracksChanged = true
        case .framesPerSecond: state.framesPerSecond = number.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        case .bitrate: state.bitrate = number.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
        case .transfer: state.hdrTransfer = string == "pq" ? "PQ" : string == "hlg" ? "HLG" : nil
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
              width.isMultiple(of: planeAlignment.width), height.isMultiple(of: planeAlignment.height),
              integers["rotate"] == 0 else { return false }
        if integers["crop-w"] == nil, integers["crop-h"] == nil { return true }
        return integers["crop-x"] == 0 && integers["crop-y"] == 0
            && integers["crop-w"] == width && integers["crop-h"] == height
    }

    private func loadTracks() {
        tracksChanged = false
        var node = mpv_node()
        guard mpv_get_property(handle, "track-list", MPV_FORMAT_NODE, &node) >= 0 else { return }
        defer { mpv_free_node_contents(&node) }
        guard node.format == MPV_FORMAT_NODE_ARRAY, let list = node.u.list?.pointee else { return }
        var tracks: [Track] = []
        var videos = 0
        var audio: String?
        var subtitle: String?
        if let values = list.values {
            for index in 0..<min(1_024, max(0, Int(list.num))) {
                let entry = values[index]
                guard entry.format == MPV_FORMAT_NODE_MAP, let fields = entry.u.list?.pointee,
                      let keys = fields.keys, let values = fields.values else { continue }
                var attributes: [String: mpv_node] = [:]
                for field in 0..<max(0, Int(fields.num)) {
                    if let key = keys[field] { attributes[String(cString: key)] = values[field] }
                }
                func string(_ key: String) -> String? {
                    guard let attribute = attributes[key], attribute.format == MPV_FORMAT_STRING,
                          let pointer = attribute.u.string else { return nil }
                    return String(validatingCString: pointer)
                }
                func integer(_ key: String) -> Int64? {
                    guard let attribute = attributes[key], attribute.format == MPV_FORMAT_INT64 else { return nil }
                    return attribute.u.int64
                }
                guard let type = string("type") else { continue }
                if type == "video" {
                    if attributes["albumart"]?.u.flag != 1 { videos += 1 }
                    continue
                }
                guard (type == "audio" || type == "sub"), let id = integer("id") else { continue }
                let identifier = String(id)
                if integer("main-selection") == 0 {
                    if type == "audio" { audio = identifier }
                    else { subtitle = identifier }
                }
                let title = string("title") ?? string("lang") ?? "\(type == "audio" ? "音轨" : "字幕") \(identifier)"
                let path = type == "sub" ? string("external-filename") : nil
                let streamIndex: Int?
                if let path { streamIndex = sidecarStreamIDs[path] }
                else { streamIndex = integer("ff-index").flatMap { $0 >= 0 ? Int(exactly: $0) : nil } }
                tracks.append(.init(type: type, id: identifier, streamIndex: streamIndex,
                                    title: String(title.prefix(150)), codec: string("codec") ?? "", externalPath: path))
            }
        }
        state.tracks = tracks
        state.videoTrackCount = videos
        state.selectedAudio = audio
        state.selectedSubtitle = subtitle
    }

    @discardableResult
    private func command(_ args: [String], reply: UInt64 = 0) -> Int32 {
        let strings = args.map { strdup($0) }
        defer { for string in strings { free(string) } }
        guard strings.allSatisfy({ $0 != nil }) else { return -1 }
        var argv: [UnsafePointer<CChar>?] = strings.map { $0.map { UnsafePointer($0) } }
        argv.append(nil)
        return argv.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return -1 }
            return mpv_command_async(handle, reply, base)
        }
    }

    private static func check(_ code: Int32) throws {
        if code < 0 { throw Failure(code: code) }
    }
}
