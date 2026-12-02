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
        var tracks: [Track] = []
        var selectedAudio: String?
        var selectedSubtitle: String?
        var subtitleText = ""
        var videoTrackCount = 0
        var stereo: VRStereoLayout?
        var hardwareDecode = false
        var droppedFrames: Int64?
        var renderFailure: MPVVideoOutput.RenderFailure?
    }

    // The render context must be destroyed on its queue before destroying the client.
    private struct Client: @unchecked Sendable { let handle: OpaquePointer }
    private let client: Client
    private let output: MPVVideoOutput
    private var closed = false
    private var state = Snapshot()
    private var tracksChanged = false

    private var handle: OpaquePointer { client.handle }

    init(localURL: URL, resume: Double, rate: Float) throws {
        guard let handle = mpv_create() else { throw Failure(code: -1) }
        client = Client(handle: handle)
        do {
            let options = [
                ("config", "no"), ("terminal", "no"), ("input-default-bindings", "no"),
                ("autoload-files", "no"), ("access-references", "no"), ("demuxer", "lavf"),
                ("vo", "libmpv"), ("hwdec", "videotoolbox-copy"), ("osd-level", "0"),
                ("pause", "yes"), ("speed", String(rate)), ("start", String(resume)),
                ("cache", "yes"), ("cache-secs", "20"), ("demuxer-max-bytes", "64MiB"),
                ("demuxer-max-back-bytes", "16MiB"), ("sub-visibility", "no")
            ]
            for (name, value) in options { try Self.check(mpv_set_option_string(handle, name, value)) }
            try Self.check(mpv_initialize(handle))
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

    func seek(to seconds: Double) {
        command(["seek", String(seconds), "absolute+exact"])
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
        while let pointer = mpv_wait_event(handle, 0) {
            let event = pointer.pointee
            if event.event_id == MPV_EVENT_NONE { break }
            switch event.event_id {
            case MPV_EVENT_FILE_LOADED:
                state.loaded = true
                tracksChanged = true
            case MPV_EVENT_VIDEO_RECONFIG:
                updateVideoSize()
            case MPV_EVENT_COMMAND_REPLY:
                if event.reply_userdata == 1, event.error < 0 { state.errorCode = event.error }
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
        if tracksChanged { loadTracks() }
        updateVideoSize()
        state.position = number("time-pos")
        state.duration = number("duration")
        state.cacheDuration = number("demuxer-cache-duration") ?? 0
        state.buffering = flag("paused-for-cache")
        state.seeking = flag("seeking")
        state.selectedAudio = identifier("aid")
        state.selectedSubtitle = identifier("sid")
        state.subtitleText = String((string("sub-text") ?? "").prefix(1_600))
        state.hardwareDecode = string("hwdec-current").map { $0 == "videotoolbox-copy" } ?? false
        state.droppedFrames = integer("frame-drop-count")
        state.renderFailure = output.renderFailure
        switch string("video-params/stereo-in") {
        case "sbs2l", "sbs2r": state.stereo = .sideBySide
        case "ab2l", "ab2r": state.stereo = .topBottom
        default: state.stereo = nil
        }
        return state
    }

    private func updateVideoSize() {
        guard let width = integer("dwidth"), let height = integer("dheight"), width > 0, height > 0 else { return }
        output.setSize(width: Int(width), height: Int(height))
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
    }

    private func updateSubtitleVisibility(for id: String?) {
        let track = state.tracks.first { $0.type == "sub" && $0.id == id }
        mpv_set_property_string(handle, "sub-visibility", track?.isTextSubtitle == false ? "yes" : "no")
    }

    private func identifier(_ property: String) -> String? { integer(property).map { String($0) } }

    private func integer(_ property: String) -> Int64? {
        var value: Int64 = 0
        return mpv_get_property(handle, property, MPV_FORMAT_INT64, &value) >= 0 ? value : nil
    }

    private func number(_ property: String) -> Double? {
        var value: Double = 0
        return mpv_get_property(handle, property, MPV_FORMAT_DOUBLE, &value) >= 0 && value.isFinite ? value : nil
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
