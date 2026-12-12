import Foundation
import Observation
import ViewArcPlaybackCore

struct ViewingMark: Codable, Identifiable {
    let id: UUID
    let seconds: Double
    let view: SpatialView?
    let format: VRVideoFormat?
    let eye: VREye?
    let title: String
}


/// 只读译文与联网生成分开。读取已有字幕无需创建服务连接或提取媒体音频。
@MainActor @Observable
final class PlaybackDialogue {
    enum Kind: String, Hashable { case audio = "已译音轨", text = "已译外挂" }

    struct Source: Equatable, Sendable {
        let media: AITranslationMedia?
        let choices: ViewingChoices
        let audio: Int?
        let documentID: String?
        let allowAudio: Bool
    }

    private struct SavedChoice: Codable {
        let timeline: AITranslationTimelineKey
        let bilingual: Bool
    }

    private func preferenceKey(for choices: ViewingChoices) -> String { "viewarc.translated." + choices.key }

    private func saveChoice() {
        guard let source else { return }
        let storage = preferenceKey(for: source.choices)
        guard let selected, let key = keys[selected] else {
            UserDefaults.standard.removeObject(forKey: storage)
            return
        }
        if let data = try? JSONEncoder().encode(SavedChoice(timeline: key, bilingual: bilingual)) {
            UserDefaults.standard.set(data, forKey: storage)
        }
    }

    func toggleBilingual() {
        bilingual.toggle()
        saveChoice()
    }

    private(set) var source: Source?
    private(set) var selected: Kind?
    private(set) var tracks: [Kind: [AITranslationCue]] = [:]
    private(set) var keys: [Kind: AITranslationTimelineKey] = [:]
    private(set) var translating = false
    private(set) var progress = ""
    private(set) var bilingual = AITranslationPreferences.load().bilingual
    var issue: String?
    @ObservationIgnored private var job: Task<Void, Never>?
    @ObservationIgnored private var generation = UUID()

    func reset() {
        stop()
        source = nil
        keys.removeAll()
        tracks.removeAll()
        selected = nil
        issue = nil
    }

    func select(_ kind: Kind?) {
        stop()
        selected = kind
        saveChoice()
    }

    func stop() {
        let pending = translating ? keys[.text] : nil
        generation = UUID()
        job?.cancel()
        if let pending {
            Task {
                do { try await AITranslationStorage.store.flush(for: pending) }
                catch { if keys[.text] == pending { issue = "部分译文未能保存到本机。" } }
            }
        }
        job = nil
        translating = false
        progress = ""
    }

    func load(_ next: Source, useSavedChoice: Bool) async {
        if next == source && !keys.isEmpty { return }
        let previous = source
        let oldSelection = selected
        reset()
        guard let language = try? AITranslationPreferences.load().languageCode() else { return }
        let id = generation
        source = next
        var targets: [Kind: AITranslationTimelineKey] = [:]
        if let media = next.media, next.allowAudio {
            targets[.audio] = .init(serverID: media.serverID, itemID: media.itemID, mediaSourceID: media.sourceID,
                                    audioStreamIndex: next.audio ?? -1, targetLanguage: language)
        }
        if let document = next.documentID {
            targets[.text] = .init(serverID: next.media?.serverID ?? "local", itemID: next.media?.itemID ?? next.choices.key,
                                  mediaSourceID: ThumbnailCacheKey.digest([next.choices.key, document]),
                                  audioStreamIndex: AITranslationTimelineKey.sidecarTrack, targetLanguage: language)
        }
        for (kind, key) in targets {
            do {
                let snapshot = try await AITranslationStorage.store.load(for: key)
                guard !Task.isCancelled, generation == id else { return }
                if !snapshot.cues.isEmpty { tracks[kind] = snapshot.cues }
            } catch {
                guard !Task.isCancelled, generation == id else { return }
                issue = "无法读取已译字幕，原文件已保留。"
            }
        }
        guard !Task.isCancelled, generation == id else { return }
        keys = targets
        guard useSavedChoice else { return }
        if previous?.choices == next.choices, let oldSelection, tracks[oldSelection] != nil,
           (oldSelection == .text ? previous?.documentID == next.documentID : previous?.audio == next.audio) {
            selected = oldSelection
        } else if let data = UserDefaults.standard.data(forKey: preferenceKey(for: next.choices)),
                  let saved = try? JSONDecoder().decode(SavedChoice.self, from: data),
                  let matching = targets.first(where: { $0.value == saved.timeline }), tracks[matching.key] != nil {
            selected = matching.key
            bilingual = saved.bilingual
        } else { bilingual = AITranslationPreferences.load().bilingual }
    }

    func caption(at position: Double, subtitles: SubtitleController) -> String? {
        guard let selected, let cues = tracks[selected] else { return nil }
        let time = selected == .text ? (position - subtitles.preferences.delaySeconds) / subtitles.timeScale : position
        return AITranslationCue.active(in: cues, at: time)?.displayText(bilingual: bilingual)
    }

    func updateAudio(_ cues: [AITranslationCue], key: AITranslationTimelineKey?) {
        guard let key, key == keys[.audio], !cues.isEmpty else { return }
        tracks[.audio] = cues
    }

    func correct(_ cue: AITranslationCue, translation: String) async {
        guard !translating, let selected, let key = keys[selected] else { return }
        do {
            let saved = try await AITranslationStorage.store.correct(cue, translation: translation, for: key)
            guard keys[selected] == key else { return }
            tracks[selected] = saved.cues
        } catch { issue = "无法保存这句译文。" }
    }

    /// 由用户确认后才启动。每次只发一条原文，沿用已配置的文本翻译接口。
    func translate(_ document: SidecarSubtitleDocument, using settings: AITranslationPreferences) {
        guard let source, source.documentID == document.contentID, let key = keys[.text],
              !translating, let language = try? settings.languageCode(), key.targetLanguage == language.lowercased() else {
            issue = "当前字幕或目标语言已变化，请重新选择字幕。"
            return
        }
        select(.text)
        let id = generation
        issue = nil
        translating = true
        let terms = settings.includeMediaVocabulary ? source.choices.glossary + (source.media?.words ?? []) : []
        job = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == id { self.translating = false; self.job = nil }
            }
            do {
                let provider = try await settings.subtitleTranslator()
                let store = AITranslationStorage.store
                let existing = try await store.load(for: key)
                var covered: [Double: AITranslationCue] = [:]
                for line in existing.cues { covered[line.startTime] = line }
                var context: [LiveTranslationResult] = []
                var index = 0
                while index < document.cues.count {
                    try Task.checkCancellation()
                    guard self.generation == id else { return }
                    let cue = document.cues[index]
                    var end = cue.end
                    var pieces = [cue.text]
                    index += 1
                    while index < document.cues.count, document.cues[index].start == cue.start {
                        pieces.append(document.cues[index].text)
                        end = max(end, document.cues[index].end)
                        index += 1
                    }
                    self.progress = "\(index) / \(document.cues.count)"
                    let text = pieces.joined(separator: "\n")
                    if let saved = covered[cue.start] {
                        context.append(.init(source: text, translated: saved.translated))
                        if context.count > 4 { context.removeFirst() }
                        continue
                    }
                    guard !text.isEmpty else { continue }
                    let translation = try await provider.translate(text, targetLanguage: key.targetLanguage,
                                                                  context: context, vocabulary: terms)
                    try Task.checkCancellation()
                    guard self.generation == id else { return }
                    guard !translation.isEmpty else { throw LiveTranslationError.invalidResponse }
                    context.append(.init(source: text, translated: translation))
                    if context.count > 4 { context.removeFirst() }
                    let line = AITranslationCue(startTime: cue.start, endTime: end, source: text, translated: translation)
                    let saved = try await store.appendSubtitle(line, for: key)
                    guard self.generation == id else { return }
                    self.tracks[.text] = saved.cues
                }
                try await store.flush(for: key)
                if self.generation == id { self.progress = "已完成" }
            } catch is CancellationError { return }
            catch {
                guard self.generation == id else { return }
                self.issue = "翻译已停止。请检查文本翻译接口、额度和存储空间，重新开始会跳过已保存的句子。"
            }
        }
    }
}
