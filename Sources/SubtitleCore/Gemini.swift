import Foundation

/// One recognised word with its time in seconds. `text` includes the spaces
/// and punctuation around it, so joining the words gives back the transcript.
public struct TimedWord: Codable, Equatable {
    public var text: String
    public var start: Double
    public var end: Double
    public init(text: String, start: Double, end: Double) {
        self.text = text
        self.start = start
        self.end = end
    }
}

/// Google's Gemini Transcribe: writes down what is said, in the language it is
/// said in, with a time for every word. It does not translate.
public enum Gemini {
    public static let model = "gemini-transcribe-1"
    public static let modelURL = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model)")!
    public static let transcribeURL = URL(string: modelURL.absoluteString + ":generateContent")!
    /// Audio per request. Google allows more, but the free plan counts tokens
    /// per minute (15 min of audio is about 22,500 of 100,000), and a failed
    /// part costs less when it is short.
    public static let partLength: Double = 900
    public static let minPartLength: Double = 600

    public static func requestBody(audio: Data, mimeType: String) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "contents": [["role": "user", "parts": [["inlineData": ["mimeType": mimeType, "data": audio.base64EncodedString()]]]]],
            "generationConfig": ["audioTranscriptionConfig": ["wordTimestamp": true]],
        ] as [String: Any])
    }

    // MARK: Reply

    /// What one part of the film came back as; also saved to resume a job.
    public struct Transcript: Codable, Equatable {
        public var words: [TimedWord]
        /// Letters heard per language code, e.g. ["fr-FR": 5120].
        public var languages: [String: Int]
        /// Why Google stopped early or refused the audio, if it did.
        public var problem: String?
        public init(words: [TimedWord], languages: [String: Int], problem: String? = nil) {
            self.words = words
            self.languages = languages
            self.problem = problem
        }
    }

    private struct Reply: Decodable {
        struct Candidate: Decodable { let content: Content?; let finishReason: String? }
        struct Content: Decodable { let parts: [Part]? }
        struct Part: Decodable { let text: String?; let audioTranscription: Transcription? }
        struct Transcription: Decodable { let text: String?; let languageCode: String?; let words: [Word]? }
        struct Word: Decodable { let word: String?; let startOffset: String?; let endOffset: String? }
        struct Feedback: Decodable { let blockReason: String? }
        let candidates: [Candidate]?
        let promptFeedback: Feedback?
    }

    /// Nil when the reply can't be read or has text without any times.
    public static func parse(_ data: Data) -> Transcript? {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: data),
              reply.candidates != nil || reply.promptFeedback != nil else { return nil }
        var result = Transcript(words: [], languages: [:])
        let candidate = reply.candidates?.first
        var hasText = false
        for part in candidate?.content?.parts ?? [] {
            let text = part.audioTranscription?.text ?? part.text ?? ""
            if text.contains(where: \.isLetter) { hasText = true }
            let words = (part.audioTranscription?.words ?? []).filter { $0.word?.isEmpty == false }
            let pieces = split(text, at: words.map { $0.word ?? "" })
            for (word, piece) in zip(words, pieces) {
                let previous = result.words.last
                guard let start = seconds(word.startOffset) ?? previous?.end ?? seconds(word.endOffset) else { continue }
                let from = max(start, previous?.start ?? 0)
                // A word that "lasts" longer than this includes a pause after it.
                let end = min(max(seconds(word.endOffset) ?? from, from + 0.05), from + 2)
                result.words.append(TimedWord(text: piece, start: from, end: end))
            }
            if let code = part.audioTranscription?.languageCode, !code.isEmpty {
                result.languages[code, default: 0] += words.reduce(0) { $0 + ($1.word?.count ?? 0) }
            }
        }
        if hasText, result.words.isEmpty { return nil }
        if let reason = reply.promptFeedback?.blockReason ?? candidate?.finishReason, reason != "STOP" {
            result.problem = reason
        }
        return result
    }

    /// "12.340s" → 12.34
    static func seconds(_ offset: String?) -> Double? {
        guard let offset, offset.hasSuffix("s") else { return nil }
        return Double(offset.dropLast())
    }

    /// Cuts the transcript in front of each word, so that every word keeps the
    /// punctuation and spaces next to it. Falls back to the bare words when
    /// they don't appear in the text in order.
    static func split(_ text: String, at words: [String]) -> [String] {
        var starts: [String.Index] = []
        var cursor = text.startIndex
        for word in words {
            guard let found = text.range(of: word, range: cursor..<text.endIndex),
                  text.distance(from: cursor, to: found.lowerBound) <= 20 else { return words.map { " " + $0 } }
            var start = found.lowerBound
            while start > cursor, "¿¡\"“«‹([{-–—「『".contains(text[text.index(before: start)]) { start = text.index(before: start) }
            starts.append(start)
            cursor = found.upperBound
        }
        return starts.indices.map { i in
            let piece = String(text[starts[i]..<(i + 1 < starts.count ? starts[i + 1] : text.endIndex)])
            return i == 0 ? " " + piece : piece
        }
    }

    // MARK: Subtitles

    /// Groups words into subtitles: a new one starts after a pause, after a
    /// sentence, or when it gets too long to read.
    public static func cues(from words: [TimedWord]) -> [Cue] {
        var cues: [Cue] = []
        var current: [TimedWord] = []

        func close(_ count: Int) {
            let words = current.prefix(count)
            current.removeFirst(count)
            guard let first = words.first, let last = words.last else { return }
            let text = SubtitleBuilder.cleaned(words.map(\.text).joined())
            // "[Music]" and the like, and lone punctuation.
            guard text.contains(where: \.isLetter) || text.contains(where: \.isNumber),
                  text.range(of: #"^[\[(][^\])]*[\])]$"#, options: .regularExpression) == nil else { return }
            cues.append(Cue(start: first.start, end: last.end, text: text))
        }

        for word in words {
            if let first = current.first, let last = current.last {
                let gap = word.start - last.end
                let text = current.map(\.text).joined()
                let limit = maxLength(text)
                // The answer to a question is usually another speaker's.
                let isQuestion = text.trimmingCharacters(in: .whitespaces).last.map { "?？؟".contains($0) } ?? false
                if gap > 0.8 || isQuestion || (endsSentence(last.text) && (gap > 0.15 || last.end - first.start >= 1.2)) {
                    close(current.count)
                } else if word.end - first.start > 6.5 || text.count + word.text.count > limit {
                    // Prefer to break after a comma.
                    let comma = current.lastIndex { word in
                        word.text.trimmingCharacters(in: .whitespaces).last.map { ",;:،、，；：".contains($0) } ?? false
                    }
                    if let comma, comma + 1 >= current.count * 2 / 5 {
                        close(comma + 1)
                    } else {
                        close(current.count)
                    }
                }
            }
            current.append(word)
        }
        close(current.count)
        return cues
    }

    /// Groups the subtitles that share a sentence, so that it is translated as a
    /// whole: given only a part, the model completes it and the next lines slip.
    /// Joins across short pauses too; `spread` puts them back.
    public static func sentences(_ cues: [Cue]) -> [[Cue]] {
        var out: [[Cue]] = []
        for cue in cues {
            if let group = out.last, let first = group.first, let last = group.last,
               let word = last.text.split(separator: " ").last, !endsSentence(String(word)),
               cue.start - last.end <= 2, cue.end - first.start <= 20,
               group.reduce(cue.text.count, { $0 + $1.text.count }) < 3 * maxLength(cue.text) {
                out[out.count - 1].append(cue)
            } else {
                out.append([cue])
            }
        }
        return out
    }

    /// A group as one line to translate.
    public static func joined(_ group: [Cue]) -> Cue {
        Cue(start: group.first?.start ?? 0, end: group.last?.end ?? 0, text: group.map(\.text).joined(separator: " "))
    }

    /// Shares the English of a group between the stretches of speech in it, so
    /// that a pause stays a pause. `SubtitleBuilder.polished` splits long ones.
    public static func spread(_ english: String, over group: [Cue]) -> [Cue] {
        var spans: [Cue] = []
        for cue in group {
            if let last = spans.last, cue.start - last.end <= 0.8 {
                spans[spans.count - 1] = joined([last, cue])
            } else {
                spans.append(cue)
            }
        }
        let words = english.split(whereSeparator: \.isWhitespace).map(String.init)
        guard spans.count > 1, words.count >= 3 * spans.count else {
            return [Cue(start: group.first?.start ?? 0, end: group.last?.end ?? 0, text: english)]
        }
        let spoken = Double(spans.reduce(0) { $0 + $1.text.count })
        let length = Double(words.reduce(0) { $0 + $1.count })
        var pieces = [[String]](repeating: [], count: spans.count)
        var span = 0
        var limit = Double(spans[0].text.count) / spoken
        var position = 0.0
        for word in words {
            while span + 1 < spans.count, (position + Double(word.count) / 2) / length > limit {
                span += 1
                limit += Double(spans[span].text.count) / spoken
            }
            pieces[span].append(word)
            position += Double(word.count)
        }
        return zip(spans, pieces).filter { !$1.isEmpty }.map { Cue(start: $0.start, end: $0.end, text: $1.joined(separator: " ")) }
    }

    private static let abbreviations: Set<String> = ["mr.", "mrs.", "ms.", "dr.", "st.", "m.", "mme.", "sr.", "sra.", "prof."]

    private static func endsSentence(_ word: String) -> Bool {
        let text = word.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"”»')]」』")))
        guard let last = text.last, ".?!…。？！।؟".contains(last) else { return false }
        return !abbreviations.contains(text.lowercased())
    }

    /// Longest line in the original language. Asian scripts say more per
    /// character, so their lines must be shorter for the English to fit.
    private static func maxLength(_ text: String) -> Int {
        func share(_ ranges: [ClosedRange<UInt32>]) -> Double {
            let scalars = text.unicodeScalars
            return Double(scalars.filter { c in ranges.contains { $0.contains(c.value) } }.count) / Double(max(1, scalars.count))
        }
        if share([0x3040...0x30FF, 0x3400...0x9FFF, 0x0E00...0x0E7F]) > 0.5 { return 30 }
        if share([0xAC00...0xD7AF]) > 0.5 { return 38 }
        return SubtitleBuilder.maxLineLength * SubtitleBuilder.maxLines
    }

    /// The film's main language, or nil if unknown, and whether it is
    /// (nearly) all English already.
    public static func language(of transcripts: [Transcript]) -> (code: String?, english: Bool) {
        var total: [String: Int] = [:]
        for transcript in transcripts { total.merge(transcript.languages, uniquingKeysWith: +) }
        let all = total.values.reduce(0, +)
        let foreign = total.filter { !LanguageTag.isEnglish($0.key) }
        guard all > 0 else { return (nil, false) }
        if Double(foreign.values.reduce(0, +)) < 0.05 * Double(all) { return ("en", true) }
        return (foreign.max { ($0.value, $1.key) < ($1.value, $0.key) }?.key, false)
    }

    // MARK: Errors

    public struct Failure: Equatable {
        public var message: String
        /// How long Google asks to wait.
        public var retryAfter: Double?
        /// The free requests of the day are used up.
        public var isDaily: Bool
        public var isBadKey: Bool
    }

    public static func failure(from data: Data) -> Failure {
        struct Envelope: Decodable {
            struct Body: Decodable { let message: String?; let details: [Detail]? }
            struct Detail: Decodable { let reason: String?; let retryDelay: String?; let violations: [Violation]? }
            struct Violation: Decodable { let quotaId: String? }
            let error: Body?
        }
        guard let error = (try? JSONDecoder().decode(Envelope.self, from: data))?.error else {
            return Failure(message: String(decoding: data.prefix(300), as: UTF8.self), retryAfter: nil, isDaily: false, isBadKey: false)
        }
        let details = error.details ?? []
        return Failure(message: error.message ?? "",
                       retryAfter: details.compactMap { seconds($0.retryDelay) }.first,
                       isDaily: details.contains { $0.violations?.contains { $0.quotaId?.contains("PerDay") == true } == true },
                       isBadKey: details.contains { $0.reason == "API_KEY_INVALID" })
    }
}
