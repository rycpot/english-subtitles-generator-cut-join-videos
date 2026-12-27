import CryptoKit
import Foundation
import SubtitleCore
import SwiftUI

/// Who translates the extracted subtitles.
enum TranslationEngine: String, CaseIterable, Identifiable {
    case groq = "Groq AI"
    case google = "Google Translate"
    var id: String { rawValue }
}

/// Saves a subtitle track that is inside a video as an .srt file, and can
/// then translate it to English.
@MainActor
final class ExtractorModel: ToolModel {
    struct Extracted {
        let url: URL
        let cues: [Cue]
        let stream: ProbeStream
    }

    @Published var file: URL?
    @Published var info: ProbeResult?
    @Published var loadFailed = false
    /// The chosen track (a stream index).
    @Published var track: Int?
    @Published var extracted: Extracted?
    @Published var engine = TranslationEngine(rawValue: UserDefaults.standard.string(forKey: "subtitleTranslator") ?? "") ?? .groq {
        didSet { UserDefaults.standard.set(engine.rawValue, forKey: "subtitleTranslator") }
    }

    init() {
        super.init(status: "Drop a video that has subtitles inside it.", channel: .extract)
    }

    var tracks: [ProbeStream] { info?.subtitles ?? [] }
    var chosen: ProbeStream? { tracks.first { $0.index == track && $0.isTextSubtitle } }

    func load(_ url: URL) {
        guard !isRunning else { return }
        file = url
        info = nil
        loadFailed = false
        track = nil
        extracted = nil
        lastOutputs = []
        progress = 0
        status = "Reading \(url.lastPathComponent)…"
        Task {
            let result = await probe(url, requireVideo: false)
            guard file == url else { return }   // another file was chosen meanwhile
            info = result
            loadFailed = result == nil
            track = result?.suggestedSubtitle?.index
            if result == nil {
                status = "Could not read \(url.lastPathComponent)."
            } else if tracks.isEmpty {
                status = "No subtitles inside this file."
            } else if track == nil {
                status = "None of its subtitle tracks can be saved as text."
            } else {
                status = tracks.count == 1 ? "Click Extract to save the subtitles."
                                           : "Pick one of the \(tracks.count) subtitle tracks and click Extract."
            }
            for (i, t) in tracks.enumerated() { log(.detail, "Subtitle track \(i + 1): \(t.subtitleLabel)") }
        }
    }

    func clear() {
        guard !isRunning else { return }
        file = nil
        info = nil
        extracted = nil
        lastOutputs = []
        progress = 0
        status = "Drop a video that has subtitles inside it."
    }

    func extract() {
        guard let file, let info, let stream = chosen,
              let number = tracks.firstIndex(where: { $0.index == stream.index }).map({ $0 + 1 }) else { return }
        extracted = nil
        let out = Self.uniqueURL(in: file.deletingLastPathComponent(),
                                 base: "\(Self.baseName(file)).\(stream.subtitleSuffix(number: number))", ext: "srt")
        start("Extracting subtitle track \(number) (\(stream.subtitleLabel)) of \(file.lastPathComponent)") { tools in
            let cues = try await tools.extractSubtitle(file, probe: info, stream: stream, to: out)
            await MainActor.run {
                self.log(.info, "\(cues.count) subtitle lines.")
                self.extracted = Extracted(url: out, cues: cues, stream: stream)
            }
            return [out]
        }
    }

    func translate() {
        guard let file, let extracted else { return }
        let engine = self.engine
        let apiKey = JobQueue.shared.apiKey
        if engine == .groq, apiKey == nil { return }
        let code = extracted.stream.tags?["language"]
        let language = LanguageTag.name(code)
        let out = Self.uniqueURL(in: file.deletingLastPathComponent(), base: "\(Self.baseName(file)).en", ext: "srt")
        start("Translating \(extracted.url.lastPathComponent) to English with \(engine.rawValue)") { tools in
            let translator = SubtitleTranslator(log: tools.log, progress: tools.progress)
            let cues: [Cue]
            if engine == .google {
                do {
                    cues = try await translator.translateWithGoogle(extracted.cues, language: LanguageTag.google(code))
                } catch let error as SubtitleError where error.code != .emptySubtitles {
                    // Google may drop its free widget at any time.
                    guard let apiKey else {
                        tools.log(.info, "If this keeps happening, choose Groq AI, which needs a free key.")
                        throw error
                    }
                    tools.log(.warning, "\(error.description). Using Groq instead…")
                    cues = try await translator.translateWithGroq(extracted.cues, language: language, apiKey: apiKey)
                }
            } else {
                do {
                    cues = try await translator.translateWithGroq(extracted.cues, language: language, apiKey: apiKey ?? "")
                } catch let error as SubtitleError where error.code == .rateLimitExhausted {
                    tools.log(.info, "Finished lines are kept, so you can translate again later. For a quick result now, choose Google Translate.")
                    throw error
                }
            }
            do {
                try SRTFile.text(from: cues).write(to: out, atomically: true, encoding: .utf8)
            } catch {
                throw SubtitleError(.writeFailed, "\(out.path): \(error.localizedDescription)")
            }
            return [out]
        }
    }

    private static func baseName(_ url: URL) -> String { url.deletingPathExtension().lastPathComponent }
}

/// Translates subtitles to English, keeping their times.
struct SubtitleTranslator {
    let log: (LogLevel, String) -> Void
    let progress: (Double, String) -> Void

    /// For lines heard by speech recognition. Uses the chosen service, and the other one when that isn't possible.
    func translate(_ cues: [Cue], languageCode: String?, engine: TranslationEngine, groqKey: String?) async throws -> [Cue] {
        let name = LanguageTag.name(languageCode)
        let google = LanguageTag.google(languageCode)
        guard let groqKey else {
            if engine == .groq { log(.info, "No Groq key is saved, so Google Translate does it.") }
            return try await translateWithGoogle(cues, language: google)
        }
        do {
            return engine == .groq ? try await translateWithGroq(cues, language: name, apiKey: groqKey, fromSpeech: true)
                                   : try await translateWithGoogle(cues, language: google)
        } catch let error as SubtitleError {
            log(.warning, "\(error.description). Using \(engine == .groq ? "Google Translate" : "Groq") instead…")
            return engine == .groq ? try await translateWithGoogle(cues, language: google)
                                   : try await translateWithGroq(cues, language: name, apiKey: groqKey, fromSpeech: true)
        }
    }

    func translateWithGoogle(_ cues: [Cue], language: String?) async throws -> [Cue] {
        let lines = SubtitleTranslation.lines(from: cues)
        guard !lines.isEmpty else { throw SubtitleError(.emptySubtitles) }
        progress(0.02, "Translating…")
        let rows = SubtitleTranslation.rows(lines)
        var results = [String?](repeating: nil, count: rows.count)
        // Two speakers go to Google together, so that it sees what is answered.
        do {
            let answers = try await GoogleTranslator().translate(lines.map(\.text), from: language) { done in
                progress(Double(done) / Double(lines.count) * 0.95, "Translated \(done) of \(lines.count) lines…")
            }
            results = zip(lines, answers).flatMap { SubtitleTranslation.usableRows($1, for: $0.text) }
        } catch let error as SubtitleError where language != nil && error.code == .nothingTranslated {
            log(.detail, "First try: \(error.description)")
        }
        // Rows Google skipped are tried once more, each on its own, and Google
        // guesses their language in case the file's label is wrong.
        let skipped = rows.indices.filter { results[$0] == nil && rows[$0].text.contains(where: \.isLetter) }
        if !skipped.isEmpty {
            do {
                let answers = try await GoogleTranslator().translate(
                    skipped.map { SubtitleTranslation.spoken(rows[$0].text) }, from: nil,
                    startTimeout: skipped.count == rows.count ? 25 : 8) { _ in }
                for (i, answer) in zip(skipped, answers) {
                    results[i] = SubtitleTranslation.usable(answer, for: rows[i].text)
                }
            } catch let error as SubtitleError {
                log(.detail, "Second try: \(error.description)")
            }
        }
        // Few lines back means Google stopped part-way: not worth saving.
        let translated = results.compactMap { $0 }.count
        guard translated * 2 >= rows.count else {
            throw SubtitleError(.nothingTranslated, "Google translated only \(translated) of \(rows.count) lines")
        }
        let same = rows.indices.filter { results[$0] == nil && rows[$0].text.contains(where: \.isLetter) }
        if let first = same.first {
            let examples = same.prefix(5).map { "“\(SubtitleTranslation.spoken(rows[$0].text))”" }.joined(separator: ", ")
            log(.info, "Google returned \(same.count) line\(same.count == 1 ? "" : "s") unchanged. Names are normal here; anything else is still in the original language. First at \(TimeCode.format(cues[rows[first].id].start)): \(examples)")
        }
        return SubtitleTranslation.apply(SubtitleTranslation.joinRows(rows, results), to: cues)
    }

    /// Through Groq, saving each finished batch so that a job stopped by the
    /// daily limit or a network drop continues where it was.
    func translateWithGroq(_ cues: [Cue], language: String?, apiKey: String, fromSpeech: Bool = false) async throws -> [Cue] {
        let lines = SubtitleTranslation.lines(from: cues)
        guard !lines.isEmpty else { throw SubtitleError(.emptySubtitles) }
        let saved = Self.savedFile(lines)
        let done = (try? JSONDecoder().decode([Int: String].self, from: Data(contentsOf: saved))) ?? [:]
        if !done.isEmpty { log(.info, "Resuming: \(done.count) of \(lines.count) lines already translated.") }
        let requests = SubtitleTranslation.batches(lines.filter { done[$0.id] == nil }).count
        // Measured on the free plan: a request about every 18 seconds.
        log(.info, "Sending \(lines.count - done.count) lines to Groq (\(SubtitleTranslation.model)). On its free plan this takes about \(max(1, (requests * 18 + 59) / 60)) min, because Groq limits the text per minute.")
        let started = Date()
        progress(max(0.01, Double(done.count) / Double(lines.count) * 0.98), "Translating…")

        let client = GroqClient(apiKey: apiKey, log: log, status: { progress(0, $0) })
        let english = try await SubtitleTranslation.translate(lines, language: language, fromSpeech: fromSpeech, done: done, progress: { soFar in
            progress(Double(soFar.count) / Double(lines.count) * 0.98, "Translated \(soFar.count) of \(lines.count) lines" + Self.timeLeft(since: started, done: soFar.count - done.count, left: lines.count - soFar.count) + "…")
            try? FileManager.default.createDirectory(at: AppPaths.cache, withIntermediateDirectories: true)
            try? JSONEncoder().encode(soFar).write(to: saved, options: .atomic)
        }, send: { try await client.translateText($0) })

        guard !english.isEmpty else { throw SubtitleError(.nothingTranslated) }
        reportMissing(lines, english, cues)
        try? FileManager.default.removeItem(at: saved)
        return SubtitleTranslation.apply(english, to: cues)
    }

    private func reportMissing(_ lines: [TranslationLine], _ english: [Int: String], _ cues: [Cue]) {
        let missing = lines.filter { english[$0.id] == nil }
        guard let first = missing.first else { return }
        log(.warning, "\(missing.count) line\(missing.count == 1 ? " was" : "s were") left as in the original, the first at \(TimeCode.format(cues[first.id].start)).")
    }

    /// ", about 3 min left", once enough is translated to tell.
    private static func timeLeft(since started: Date, done: Int, left: Int) -> String {
        guard done >= 3 * SubtitleTranslation.maxBatchLines, left > 0 else { return "" }
        let seconds = Date().timeIntervalSince(started) / Double(done) * Double(left)
        return seconds < 60 ? ", less than a minute left" : ", about \(Int((seconds / 60).rounded(.up))) min left"
    }

    private static func savedFile(_ lines: [TranslationLine]) -> URL {
        let identity = "v5 " + SubtitleTranslation.model + lines.map { "\n\($0.id) \($0.text)" }.joined()
        let hash = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined().prefix(16)
        return AppPaths.cache.appendingPathComponent("translation-\(hash).json")
    }
}

// MARK: - View

struct ExtractorView: View {
    @ObservedObject var model: ExtractorModel
    @EnvironmentObject var queue: JobQueue

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let file = model.file {
                Card {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                SectionTitle("1 · Extract")
                                Text(file.lastPathComponent)
                                    .font(.system(size: 13, weight: .medium))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            Button("Change…") { model.clear() }.buttonStyle(.pillSmall).disabled(model.isRunning)
                        }
                        trackList
                        HStack {
                            Text("Saved next to the video, e.g. \"Movie.ger.srt\".")
                                .font(.system(size: 11))
                                .foregroundColor(Theme.textFaint)
                            Spacer()
                            Button("Extract") { model.extract() }
                                .buttonStyle(.pillProminent)
                                .disabled(model.isRunning || model.chosen == nil)
                        }
                    }
                }
                if let extracted = model.extracted { translateCard(extracted) }
            } else {
                SmallDropArea(title: "Drop a video to extract its subtitles", allowsMultiple: false) { urls in
                    if let url = urls.first { model.load(url) }
                }
            }
            ToolProgress(model: model)
        }
    }

    @ViewBuilder private var trackList: some View {
        if model.info == nil {
            note(model.loadFailed ? "Could not read this file. See the log below." : "Reading subtitle tracks…",
                 warning: model.loadFailed)
        } else if model.tracks.isEmpty {
            note("This video has no subtitles inside it. The Subtitles tab can create English ones from the audio.", warning: true)
        } else {
            if model.tracks.count > 5 {
                ScrollView { rows }.frame(height: 130)
            } else {
                rows
            }
            if model.tracks.contains(where: { !$0.isTextSubtitle }) {
                note("Greyed-out tracks are stored as pictures or in a format without readable text, so they can't be saved as .srt.",
                     warning: false)
            }
        }
    }

    private var rows: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(model.tracks.enumerated()), id: \.element.index) { i, t in
                Button { model.track = t.index } label: {
                    HStack(spacing: 8) {
                        Image(systemName: model.track == t.index ? "largecircle.fill.circle" : "circle")
                            .foregroundColor(model.track == t.index ? Theme.mint : Theme.textFaint)
                        Text("Track \(i + 1) · \(t.subtitleLabel)")
                            .font(.system(size: 12))
                            .lineLimit(1)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!t.isTextSubtitle || model.isRunning)
                .opacity(t.isTextSubtitle ? 1 : 0.45)
            }
        }
    }

    private func translateCard(_ extracted: ExtractorModel.Extracted) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            if model.engine == .groq, queue.apiKey == nil { APIKeyBar(service: .groq, tab: .extract) }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        SectionTitle("2 · Translate to English (optional)")
                        Spacer()
                        Picker("", selection: $model.engine) {
                            ForEach(TranslationEngine.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 240)
                        .disabled(model.isRunning)
                    }
                    Text("\(extracted.url.lastPathComponent) · \(extracted.cues.count) lines")
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(Array(extracted.cues.prefix(3).enumerated()), id: \.offset) { _, cue in
                            Text("\(TimeCode.format(cue.start.rounded(.down)))  \(SubtitleBuilder.cleaned(SRTFile.plain(cue.text)))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(Theme.textSecondary)
                                .lineLimit(1)
                        }
                    }
                    HStack {
                        Text(extracted.stream.isEnglish
                             ? "This track is already tagged English, so it probably needs no translation."
                             : model.engine == .google
                                ? "Takes seconds and needs no key, but makes more mistakes."
                                : "Best quality; a film takes several minutes. Uses your free Groq key.")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.textFaint)
                        Spacer()
                        Button("Translate to English") { model.translate() }
                            .buttonStyle(PillButtonStyle(prominent: !extracted.stream.isEnglish))
                            .disabled(model.isRunning || (model.engine == .groq && queue.apiKey == nil))
                    }
                }
            }
        }
    }

    private func note(_ text: String, warning: Bool) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(warning ? Theme.warning : Theme.textFaint)
            .fixedSize(horizontal: false, vertical: true)
    }
}
