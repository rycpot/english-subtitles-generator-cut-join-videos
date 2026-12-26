import CryptoKit
import Foundation
import SubtitleCore
import SwiftUI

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
        guard let file, let extracted, let apiKey = JobQueue.shared.apiKey else { return }
        let language = LanguageTag.name(extracted.stream.tags?["language"])
        let out = Self.uniqueURL(in: file.deletingLastPathComponent(), base: "\(Self.baseName(file)).en", ext: "srt")
        start("Translating \(extracted.url.lastPathComponent) to English") { tools in
            let cues = try await SubtitleTranslator(apiKey: apiKey, log: tools.log, progress: tools.progress)
                .translate(extracted.cues, language: language)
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

/// Runs a translation through Groq, saving each finished batch so that a job
/// stopped by the daily limit or a network drop continues where it was.
struct SubtitleTranslator {
    let apiKey: String
    let log: (LogLevel, String) -> Void
    let progress: (Double, String) -> Void

    func translate(_ cues: [Cue], language: String?) async throws -> [Cue] {
        let lines = SubtitleTranslation.lines(from: cues)
        guard !lines.isEmpty else { throw SubtitleError(.emptySubtitles) }
        let saved = Self.savedFile(lines)
        let done = (try? JSONDecoder().decode([Int: String].self, from: Data(contentsOf: saved))) ?? [:]
        if !done.isEmpty { log(.info, "Resuming: \(done.count) of \(lines.count) lines already translated.") }
        let requests = SubtitleTranslation.batches(lines.filter { done[$0.id] == nil }).count
        log(.info, "Sending \(lines.count - done.count) lines to Groq (\(SubtitleTranslation.model)) in \(requests) request\(requests == 1 ? "" : "s").")
        progress(max(0.01, Double(done.count) / Double(lines.count) * 0.98), "Translating…")

        let client = GroqClient(apiKey: apiKey, log: log, status: { progress(0, $0) })
        let english = try await SubtitleTranslation.translate(lines, language: language, done: done, progress: { soFar in
            progress(Double(soFar.count) / Double(lines.count) * 0.98, "Translated \(soFar.count) of \(lines.count) lines…")
            try? FileManager.default.createDirectory(at: AppPaths.cache, withIntermediateDirectories: true)
            try? JSONEncoder().encode(soFar).write(to: saved, options: .atomic)
        }, send: { try await client.translateText($0) })

        guard !english.isEmpty else { throw SubtitleError(.nothingTranslated) }
        let missing = lines.filter { english[$0.id] == nil }
        if !missing.isEmpty {
            log(.warning, "\(missing.count) line\(missing.count == 1 ? "" : "s") could not be translated and stay\(missing.count == 1 ? "s" : "") in the original language, the first at \(TimeCode.format(cues[missing[0].id].start)).")
        }
        try? FileManager.default.removeItem(at: saved)
        return SubtitleTranslation.apply(english, to: cues)
    }

    private static func savedFile(_ lines: [TranslationLine]) -> URL {
        let identity = SubtitleTranslation.model + lines.map { "\n\($0.id) \($0.text)" }.joined()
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
            if queue.apiKey == nil { APIKeyBar(tab: .extract) }
            Card {
                VStack(alignment: .leading, spacing: 10) {
                    SectionTitle("2 · Translate to English (optional)")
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
                             : "Uses your free Groq key. Timing stays the same; saved as \"Movie.en.srt\".")
                            .font(.system(size: 11))
                            .foregroundColor(Theme.textFaint)
                        Spacer()
                        Button("Translate to English") { model.translate() }
                            .buttonStyle(PillButtonStyle(prominent: !extracted.stream.isEnglish))
                            .disabled(model.isRunning || queue.apiKey == nil)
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
