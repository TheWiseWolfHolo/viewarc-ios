import CoreVideo
import Foundation
import Libmpv
import ViewArcCore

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
        var droppedFrames: Int64?
        var outputPoolDrops = 0
        var renderFailure: MPVVideoOutput.RenderFailure?
    }

    private enum Property: UInt64, CaseIterable {
        case position, duration, cacheDuration, buffering, seeking, paused, seekable
        case audio, subtitle, subtitleText, hardwareDecode, droppedFrames, stereo
        case decodedWidth, decodedHeight, displayWidth, displayHeight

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
            case .displayWidth: ("dwidth", MPV_FORMAT_INT64)
            case .displayHeight: ("dheight", MPV_FORMAT_INT64)
            }
        }
    }

    private struct SeekRequest {
        let id: UInt64
        var accepted = false
        var started = false
    }

    // The render context must be destroyed on its queue before destroying the client.
    private struct Client: @unchecked Sendable { let handle: OpaquePointer }
    private let client: Client
    private let output: MPVVideoOutput
    private var closed = false
    private var state = Snapshot()
    private var tracksChanged = false
    private var seekRequest: SeekRequest?
    private var commandID: UInt64 = 1
    private var engineSeeking = false
    private var displayWidth: Int64?
    private var displayHeight: Int64?
    private var outputSize: (width: Int, height: Int)?

    private var handle: OpaquePointer { client.handle }

    init(localURL: URL, resume: Double, rate: Float) throws {
        guard let handle = mpv_create() else { throw Failure(code: -1) }
        client = Client(handle: handle)
        do {
            let options = [
                ("config", "no"), ("terminal", "no"), ("input-default-bindings", "no"),
                ("autoload-files", "no"), ("access-references", "no"), ("demuxer", "lavf"),
                ("vo", "libmpv"), ("hwdec", "videotoolbox-copy"), ("osd-level", "0"),
                ("sws-fast", "yes"), ("sws-scaler", "bilinear"),
                ("pause", "yes"), ("speed", String(rate)), ("start", String(resume)),
                ("cache", "yes"), ("cache-secs", "20"), ("demuxer-max-bytes", "64MiB"),
                ("demuxer-max-back-bytes", "16MiB"), ("sub-visibility", "no")
            ]
            for (name, value) in options { try Self.check(mpv_set_option_string(handle, name, value)) }
            try Self.check(mpv_initialize(handle))
            for property in Property.allCases {
                let (name, format) = property.observation
                try Self.check(mpv_observe_property(handle, property.rawValue, name, format))
            }
            output = try MPVVideoOutput(handle: handle)
        } catch {
            mpv_terminate_destroy(handle)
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
        setPaused(true)
        let client = client
        output.close { mpv_terminate_destroy(client.handle) }
    }

    deinit {
        if !closed {
            let client = client
            output.close { mpv_terminate_destroy(client.handle) }
        }
    }

    func takeFrame() -> CVPixelBuffer? { output.takeFrame() }

    func setPaused(_ paused: Bool) { mpv_set_property_string(handle, "pause", paused ? "yes" : "no") }
    func setRate(_ rate: Float) { mpv_set_property_string(handle, "speed", String(rate)) }

    func seek(to seconds: Double) -> Int32 {
        commandID += 1
        let result = command(["seek", String(seconds), "absolute+exact"], reply: commandID)
        if result >= 0 { seekRequest = SeekRequest(id: commandID) }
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
        while let pointer = mpv_wait_event(handle, 0) {
            let event = pointer.pointee
            if event.event_id == MPV_EVENT_NONE { break }
            switch event.event_id {
            case MPV_EVENT_FILE_LOADED:
                state.loaded = true
                tracksChanged = true
            case MPV_EVENT_PROPERTY_CHANGE:
                if let property = Property(rawValue: event.reply_userdata),
                   let value = event.data?.assumingMemoryBound(to: mpv_event_property.self).pointee {
                    applyProperty(property, value: value)
                }
            case MPV_EVENT_COMMAND_REPLY:
                if event.reply_userdata == 1, event.error < 0 { state.errorCode = event.error }
                if event.reply_userdata == seekRequest?.id {
                    if event.error < 0 {
                        state.seekError = event.error
                        seekRequest = nil
                    } else {
                        seekRequest?.accepted = true
                    }
                }
            case MPV_EVENT_SEEK:
                if seekRequest?.accepted == true { seekRequest?.started = true }
            case MPV_EVENT_PLAYBACK_RESTART:
                if seekRequest?.started == true {
                    state.seekCompleted = true
                    seekRequest = nil
                }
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
        if state.seekCompleted || state.seekError != nil {
            // A restart event can arrive before the observed position has been delivered to this client.
            var seconds: Double = 0
            if mpv_get_property(handle, "time-pos", MPV_FORMAT_DOUBLE, &seconds) >= 0, seconds.isFinite {
                state.position = seconds
            }
        }
        if tracksChanged { loadTracks() }
        updateVideoSize()
        state.seeking = engineSeeking || seekRequest != nil
        state.renderFailure = output.renderFailure
        state.outputPoolDrops = output.skippedFrames
        return state
    }

    private func updateVideoSize() {
        guard let width = displayWidth.flatMap(Int.init(exactly:)), let height = displayHeight.flatMap(Int.init(exactly:)),
              width > 0, height > 0, outputSize?.width != width || outputSize?.height != height else { return }
        outputSize = (width, height)
        output.setSize(width: width, height: height)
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
        case .seeking: engineSeeking = flag
        case .paused: state.paused = flag
        case .seekable: state.canSeek = flag
        case .audio: state.selectedAudio = integer.map { String($0) }
        case .subtitle: state.selectedSubtitle = integer.map { String($0) }
        case .subtitleText: state.subtitleText = String((string ?? "").prefix(1_600))
        case .hardwareDecode: state.hardwareDecode = string == "videotoolbox-copy"
        case .droppedFrames: state.droppedFrames = integer
        case .stereo:
            switch string {
            case "sbs2l", "sbs2r": state.stereo = .sideBySide
            case "ab2l", "ab2r": state.stereo = .topBottom
            default: state.stereo = nil
            }
        case .decodedWidth: state.decodedWidth = integer
        case .decodedHeight: state.decodedHeight = integer
        case .displayWidth: displayWidth = integer
        case .displayHeight: displayHeight = integer
        }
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
