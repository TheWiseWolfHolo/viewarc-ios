import SwiftUI
import ViewArcCore
import ViewArcPlaybackCore

struct SavedSubtitleMenu: View {
    let controller: PlaybackController

    var body: some View {
        let dialogue = controller.dialogue
        ForEach([PlaybackDialogue.Kind.text, .audio], id: \.self) { kind in
            if let lines = dialogue.tracks[kind], !lines.isEmpty {
                Button {
                    controller.useSavedTranslation(kind)
                } label: {
                    Label("\(kind.rawValue) · 仅使用缓存", systemImage: dialogue.selected == kind ? "checkmark" : "internaldrive")
                }
            }
        }
        if dialogue.selected != nil {
            Button("关闭已译字幕") { controller.useSavedTranslation(nil) }
        }
    }
}


@MainActor
struct DialoguePanel: View {
    let controller: PlaybackController
    let presentation: PlayerPresentation
    let seek: (Double) -> Void
    let recall: (ViewingMark) -> Void
    let toggle: () -> Void
    let close: () -> Void
    @State private var query = ""
    @State private var bookmarks = false
    @State private var marksWritable = true
    @State private var marks: [ViewingMark] = []
    @State private var lines: [Line] = []
    @State private var results: [Line] = []
    private struct TranslationConsent {
        let settings: AITranslationPreferences
        let documentID: String
        let count: Int
    }
    @State private var consent: TranslationConsent?
    @State private var correction: AITranslationCue?
    @State private var correctionText = ""
    @State private var editingTerms = false
    @State private var saving: DialogueLibrary.Record?
    @State private var savingLines = false
    @State private var terms = ""
    @State private var notice: String?
    @State private var following = true
    @State private var readingSubtitle = false

    private struct Line: Identifiable, Sendable {
        let id: Int
        let time: Double
        let text: String
        let translation: AITranslationCue?
        let subtitleTime: Double?
    }

    private var dialogue: PlaybackDialogue { controller.dialogue }
    private var subtitles: SubtitleController { controller.subtitles }
    private var marksKey: String { "viewarc.marks.v1." + presentation.formatKey }
    private var translated: [AITranslationCue] {
        if controller.aiTranslation.enabled { return controller.aiTranslation.timeline }
        if let kind = dialogue.selected { return dialogue.tracks[kind] ?? [] }
        return []
    }

    private func rebuild() {
        let scale = subtitles.timeScale
        let delay = subtitles.preferences.delaySeconds
        let translation = translated
        if let document = subtitles.document, translation.isEmpty || dialogue.selected == .text {
            // 译文可能只有一部分。始终保留完整的原文和定位时间。
            var byTime: [Double: AITranslationCue] = [:]
            for cue in translation { byTime[cue.startTime] = cue }
            var entries: [Line] = []
            entries.reserveCapacity(document.cues.count)
            for cue in document.cues {
                if let previous = entries.last, previous.subtitleTime == cue.start {
                    if previous.translation == nil {
                        entries[previous.id] = Line(id: previous.id, time: previous.time,
                            text: previous.text + "\n" + cue.text, translation: nil, subtitleTime: cue.start)
                    }
                    continue
                }
                let localized = byTime[cue.start]
                entries.append(.init(id: entries.count, time: cue.start * scale + delay,
                    text: localized?.displayText(bilingual: true) ?? cue.text,
                    translation: localized, subtitleTime: cue.start))
            }
            lines = entries
        } else {
            lines = translation.enumerated().map { index, cue in
                Line(id: index, time: cue.startTime, text: cue.displayText(bilingual: true), translation: cue, subtitleTime: nil)
            }
        }
        filter()
    }

    private func updateTranscript(_ previous: [AITranslationCue], _ next: [AITranslationCue]) {
        guard dialogue.selected == .text, next.count == previous.count + 1,
              let cue = next.last, cue.startTime > (previous.last?.startTime ?? -1) else { rebuild(); return }
        var lower = 0, upper = lines.count
        while lower < upper {
            let mid = (lower + upper) / 2
            if (lines[mid].subtitleTime ?? -1) < cue.startTime { lower = mid + 1 }
            else { upper = mid }
        }
        guard lower < lines.count, lines[lower].subtitleTime == cue.startTime else { rebuild(); return }
        let line = lines[lower]
        lines[lower] = Line(id: line.id, time: line.time, text: cue.displayText(bilingual: true),
                            translation: cue, subtitleTime: line.subtitleTime)
        filter()
    }

    private func filter() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        results = term.isEmpty ? lines : lines.filter { $0.text.localizedCaseInsensitiveContains(term) }
    }

    private var current: Int? {
        let time = controller.sliderPosition + 0.15
        var lo = 0, hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= time { lo = mid + 1 } else { hi = mid }
        }
        return lo > 0 ? lo - 1 : nil
    }

    var body: some View {
        panel
            .background(.regularMaterial)
            .environment(\.colorScheme, .dark)
            .onAppear {
                if let data = UserDefaults.standard.data(forKey: marksKey) {
                    do { marks = try JSONDecoder().decode([ViewingMark].self, from: data) }
                    catch { marksWritable = false; notice = "书签暂时无法读取，原记录已保留。" }
                }
                terms = presentation.input.choices?.glossary.joined(separator: "\n") ?? ""
                rebuild()
            }
            .onChange(of: subtitles.document?.contentID) { _, _ in consent = nil; rebuild() }
            .onChange(of: subtitles.preferences.delaySeconds) { _, _ in rebuild() }
            .onChange(of: subtitles.timeScale) { _, _ in rebuild() }
            .onChange(of: dialogue.selected) { _, _ in rebuild() }
            .onChange(of: translated) { old, new in updateTranscript(old, new) }
            .onChange(of: query) { _, _ in filter() }
            .confirmationDialog("保存到本机对白库？", isPresented: Binding(
                get: { saving != nil }, set: { if !$0 { saving = nil } }
            ), titleVisibility: .visible, presenting: saving) { record in
                Button("保存 \(record.lines.count) 句") {
                    let scope = presentation.input.translationMedia?.serverID
                    savingLines = true
                    Task {
                        defer { savingLines = false }
                        do {
                            try await DialogueLibrary.shared.save(record, account: scope)
                            notice = "已保存，可在本机对白库中检索。"
                        } catch { notice = "无法保存对白，请检查存储空间和字幕大小。" }
                    }
                }
            } message: { _ in
                Text("保存当前版本的片名、时间和对白副本，替换该版本上次保存的内容。后续修订需要重新保存。")
            }
            .confirmationDialog("翻译这份外挂字幕？", isPresented: Binding(
                get: { consent != nil }, set: { if !$0 { consent = nil } }
            ), titleVisibility: .visible, presenting: consent) { request in
                Button("开始联网翻译") {
                    guard let document = subtitles.document, document.contentID == request.documentID else {
                        notice = "字幕已经变化，请重新确认。"
                        return
                    }
                    controller.setAITranslationEnabled(false)
                    dialogue.translate(document, using: request.settings)
                }
            } message: { request in
                let host = URL(string: request.settings.textTranslation.address)?.host ?? "已配置的文本接口"
                let scope = request.settings.includeMediaVocabulary ? "字幕、上下文、影片信息和词表" : "字幕及上下文"
                Text("将向 \(host) 逐句发送\(scope)，最多 \(request.count) 次请求，可能产生费用。不会上传音频或视频，可随时停止。")
            }
            .alert("修订译文", isPresented: Binding(get: { correction != nil }, set: { if !$0 { correction = nil } }),
                   presenting: correction) { cue in
                TextField("译文", text: $correctionText)
                Button("保存") {
                    let value = correctionText.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { await dialogue.correct(cue, translation: value) }
                }
                Button("取消", role: .cancel) {}
            }
            .sheet(isPresented: $editingTerms) {
                NavigationStack {
                    Form {
                        Section {
                            TextEditor(text: $terms).frame(minHeight: 160)
                        } footer: {
                            Text("每行一条，最多 12 条，每条最多 100 字。开启「发送影片词表」后，下次翻译时会附上这些词。")
                        }
                    }
                    .navigationTitle(presentation.input.choices?.series == nil ? "本片词表" : "本剧词表")
                    .toolbar {
                        Button("保存") {
                            presentation.input.choices?.setGlossary(terms)
                            editingTerms = false
                        }
                    }
                }
            }
    }

    private var dialogueMenu: some View {
        Menu {
            SavedSubtitleMenu(controller: controller)
            if dialogue.selected != nil {
                Button(dialogue.bilingual ? "仅显示译文" : "显示双语") { dialogue.toggleBilingual() }
                if let kind = dialogue.selected, let key = dialogue.keys[kind] {
                    ShareLink(item: TranslationSRT(key: key, bilingual: dialogue.bilingual,
                                                   timeScale: kind == .text ? subtitles.timeScale : 1,
                                                   delay: kind == .text ? subtitles.preferences.delaySeconds : 0),
                                  preview: SharePreview("译文.srt")) { Label("导出译文", systemImage: "square.and.arrow.up") }
                }
            }
            if subtitles.document != nil {
                if dialogue.translating {
                    Button("停止翻译") { dialogue.stop() }
                } else {
                    Button("翻译外挂字幕…") {
                        if let document = subtitles.document {
                            consent = .init(settings: .load(), documentID: document.contentID, count: document.cues.count)
                        }
                    }.disabled(dialogue.keys[.text] == nil)
                }
                Button("恢复原始字幕时间") { subtitles.resetTiming(); controller.refreshSubtitleAppearance() }
            }
            Button("编辑词表") { editingTerms = true }
            Button("保存到本机对白库…", systemImage: "text.badge.plus") {
                let item = presentation.input.translationMedia == nil ? nil : presentation.item.id
                saving = .init(key: presentation.formatKey, itemID: item, title: presentation.title,
                               lines: lines.map { .init(time: $0.time, text: $0.text) })
            }.disabled(lines.isEmpty || savingLines)
            Button("保存当前位置") { addMark() }.disabled(!controller.canSeek)
        } label: { Image(systemName: "ellipsis.circle").frame(width: 44, height: 44) }
        .accessibilityLabel("对白选项")
    }

    private var panel: some View {
        VStack(spacing: 6) {
            HStack(spacing: 8) {
                Picker("内容", selection: $bookmarks) {
                    Text("对白").tag(false)
                    Text("书签").tag(true)
                }.pickerStyle(.segmented)
                dialogueMenu
                Button(action: close) { Image(systemName: "xmark").frame(width: 44, height: 44) }
                    .accessibilityLabel("关闭对白面板")
            }
            if dialogue.translating {
                HStack {
                    Text("正在联网翻译字幕 · \(dialogue.progress)").font(.footnote)
                    Spacer()
                    Button("停止") { dialogue.stop() }
                }
            } else if let kind = dialogue.selected, dialogue.tracks[kind]?.isEmpty == false {
                Text("仅使用本机译文 · 缺少译文时显示原字幕").font(.footnote).foregroundStyle(.secondary)
            }
            if let issue = dialogue.issue ?? notice {
                Button { dialogue.issue = nil; notice = nil } label: {
                    Label(issue, systemImage: "xmark.circle").font(.footnote)
                }.foregroundStyle(ArcTheme.warning)
            }
            if bookmarks {
                markList
            } else {
                if controller.canReadSubtitle {
                    Button(readingSubtitle ? "正在读取…" : "读取当前外挂对白") {
                        readingSubtitle = true
                        Task {
                            defer { readingSubtitle = false }
                            do { try await controller.readSubtitleForDialogue() }
                            catch is CancellationError { return }
                            catch { notice = "无法解析当前外挂。播放器会继续显示原字幕。" }
                        }
                    }.disabled(readingSubtitle)
                }
                TextField("搜索本片对白", text: $query)
                    .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                script
            }
            transport
        }
        .padding(.horizontal, 14).padding(.vertical, 6)
        .tint(.white)
    }

    private var script: some View {
        let active = current
        return ScrollViewReader { reader in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 4) {
                    if results.isEmpty {
                        Text(lines.isEmpty ? "载入文字外挂字幕或选择已译字幕后，可以在这里搜索和重听对白。" : "没有匹配的对白")
                            .foregroundStyle(.secondary).padding(.vertical)
                    }
                    ForEach(results) { line in
                        Button { play(line) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 10) {
                                Text(arcTime(line.time)).font(ArcTheme.timecode).foregroundStyle(.secondary)
                                Text(line.text).font(.callout).multilineTextAlignment(.leading)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 6)
                            .background(active == line.id ? ArcTheme.surfacePillSelected : Color.clear, in: .rect(cornerRadius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .id(line.id)
                        .contextMenu {
                            Button("从这句播放") { play(line) }
                            if let cue = line.subtitleTime {
                                Button("这句从现在开始") { align(cue, second: false) }
                                if subtitles.hasAlignmentPoint {
                                    Button("用这句校正时间漂移") { align(cue, second: true) }
                                }
                            }
                            if let cue = line.translation, dialogue.selected != nil, !dialogue.translating {
                                Button("修订译文") { correctionText = cue.translated; correction = cue }
                            }
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .onScrollPhaseChange { _, phase in if phase == .interacting { following = false } }
            .onChange(of: active, initial: true) { _, id in
                if let id, query.isEmpty, following { reader.scrollTo(id, anchor: .center) }
            }
            .onChange(of: following) { _, follow in
                if follow, let active { reader.scrollTo(active, anchor: .center) }
            }
        }
    }

    private func align(_ cue: Double, second: Bool) {
        guard subtitles.align(cue: cue, to: controller.position, second: second) else {
            notice = "校准超出范围。两句需相隔至少 30 秒，起始偏移需在 10 秒内。"
            return
        }
        controller.refreshSubtitleAppearance()
        notice = second ? "已校正时间漂移" : "已校准。可再选后面一句校正漂移。"
    }

    private func play(at offset: Int) {
        guard lines.indices.contains(offset) else { return }
        play(lines[offset])
    }

    private func play(_ line: Line) {
        guard controller.canSeek else { return }
        following = true
        seek(max(0, line.time - 0.15))
        if !controller.isPlaying && controller.status != .ended && controller.isAwaitingSeek { toggle() }
    }

    private var transport: some View {
        let index = current ?? -1
        return HStack(spacing: 5) {
            Button(action: toggle) {
                Image(systemName: controller.isPlaying ? "pause.fill" : "play.fill").frame(width: 44, height: 44)
            }.accessibilityLabel(controller.isPlaying ? "暂停" : "播放")
            if !bookmarks {
                Button { play(at: index - 1) } label: { Text("上一句").frame(minWidth: 44, minHeight: 44) }
                    .disabled(index <= 0 || !controller.canSeek)
                Button { play(at: index) } label: { Text("重听").frame(minWidth: 44, minHeight: 44) }
                    .disabled(index < 0 || !controller.canSeek)
                Button { play(at: index + 1) } label: { Text("下一句").frame(minWidth: 44, minHeight: 44) }
                    .disabled(index + 1 >= lines.count || !controller.canSeek)
                if !following || !query.isEmpty {
                    Button { query = ""; following = true } label: {
                        Image(systemName: "location.fill").frame(width: 44, height: 44)
                    }.accessibilityLabel("跟随播放")
                }
            } else { Button("添加书签") { addMark() }.disabled(!controller.canSeek || controller.isAwaitingSeek) }
        }.frame(maxWidth: .infinity)
    }

    private var markList: some View {
        List {
            if marks.isEmpty { Text("保存时间和当前全景取景，随时回到这里。").foregroundStyle(.secondary) }
            ForEach(marks) { mark in
                Button {
                    guard controller.canSeek else { return }
                    recall(mark)
                    close()
                } label: {
                    Label("\(arcTime(mark.seconds))  \(mark.title)", systemImage: mark.view == nil ? "bookmark" : "viewfinder")
                        .lineLimit(2)
                }.disabled(!controller.canSeek)
            }
            .onDelete { offsets in
                guard marksWritable else { return }
                marks.remove(atOffsets: offsets)
                saveMarks()
            }
        }.listStyle(.plain).scrollContentBackground(.hidden)
    }

    private func addMark() {
        guard marksWritable else { notice = "原记录无法读取，暂时不能添加书签。"; return }
        guard controller.canSeek, !controller.isAwaitingSeek else { return }
        let settings = controller.vrSettings
        let view = settings.projection == .flat ? nil : VRStateController.shared.currentView(settings: settings)
        let title = controller.displayedSubtitleText
        marks.append(.init(id: UUID(), seconds: controller.position, view: view,
                           format: view == nil ? nil : VRVideoFormat(settings: settings), eye: settings.eye,
                           title: title.isEmpty ? settings.projection.title : String(title.prefix(80))))
        marks.sort { $0.seconds < $1.seconds }
        saveMarks()
        bookmarks = true
    }

    private func saveMarks() {
        do { UserDefaults.standard.set(try JSONEncoder().encode(marks), forKey: marksKey) }
        catch { notice = "无法保存书签。" }
    }
}
