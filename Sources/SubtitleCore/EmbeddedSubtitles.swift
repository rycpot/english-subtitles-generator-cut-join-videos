import Foundation

public enum LanguageTag {
    /// Three-letter codes that .mkv and .mp4 files use but Foundation doesn't know.
    private static let bibliographic = [
        "alb": "sq", "arm": "hy", "baq": "eu", "bur": "my", "chi": "zh", "cze": "cs", "dut": "nl",
        "fre": "fr", "geo": "ka", "ger": "de", "gre": "el", "ice": "is", "mac": "mk", "may": "ms",
        "per": "fa", "rum": "ro", "slo": "sk", "tib": "bo", "wel": "cy",
    ]

    /// "ger" → "German". Unknown codes come back as they are; nil when untagged.
    public static func name(_ code: String?) -> String? {
        guard let code = code?.lowercased(), !code.isEmpty, code != "und" else { return nil }
        let lookup = bibliographic[code] ?? code
        return Locale(identifier: "en").localizedString(forLanguageCode: lookup) ?? code
    }

    /// The code Google Translate uses: "fre" → "fr". Nil when untagged, unknown
    /// or English, so that Google works the language out by itself.
    public static func google(_ code: String?) -> String? {
        guard let code = code?.lowercased(), !isEnglish(code) else { return nil }
        if code.hasPrefix("zh-") { return code.contains("tw") || code.contains("hant") || code.contains("hk") ? "zh-TW" : "zh-CN" }
        let base = String(code.prefix { $0 != "-" && $0 != "_" })
        let short = bibliographic[base] ?? Locale.canonicalLanguageIdentifier(from: base)
        guard short.count == 2 else { return nil }
        return ["zh": "zh-CN", "nb": "no", "nn": "no", "he": "iw", "jv": "jw"][short] ?? short
    }

    public static func isEnglish(_ code: String?) -> Bool {
        guard let code = code?.lowercased() else { return false }
        return code == "en" || code == "eng" || code.hasPrefix("en-")
    }
}

public extension SubtitleCodecs {
    /// Subtitles stored as pictures: there is no text in them to save as .srt.
    static let pictures: Set<String> = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle", "xsub"]
}

public extension ProbeStream {
    /// True when the track can be saved as an .srt file.
    var isTextSubtitle: Bool { SubtitleCodecs.text.contains(codecName ?? "") }
    var isPictureSubtitle: Bool { SubtitleCodecs.pictures.contains(codecName ?? "") }
    var isEnglish: Bool { LanguageTag.isEnglish(tags?["language"]) }
    /// Only signs and foreign-language parts, not the whole dialogue.
    var isForced: Bool {
        disposition?["forced"] == 1 || tags?["title"]?.lowercased().contains("forced") == true
    }
    /// (The snake-case key conversion also renames dictionary keys.)
    private var isHearingImpaired: Bool {
        disposition?["hearingImpaired"] == 1 || disposition?["hearing_impaired"] == 1
    }

    /// "German · Full · subrip · default", for picking a subtitle track.
    var subtitleLabel: String {
        var parts = [LanguageTag.name(tags?["language"]) ?? "Unknown language"]
        if let title = tags?["title"], !title.isEmpty { parts.append(title) }
        if let codec = codecName {
            parts.append(["hdmv_pgs_subtitle": "PGS", "dvd_subtitle": "VobSub", "dvb_subtitle": "DVB",
                          "subrip": "SRT", "ass": "ASS", "ssa": "SSA", "mov_text": "MP4 text",
                          "webvtt": "WebVTT"][codec] ?? codec)
        }
        if disposition?["forced"] == 1 { parts.append("forced") }
        if isHearingImpaired { parts.append("hearing impaired") }
        if disposition?["default"] == 1 { parts.append("default") }
        return parts.joined(separator: " · ")
    }

    /// What goes between the movie's name and ".srt": "ger", "eng.forced", or
    /// "track 2" when the language isn't tagged.
    func subtitleSuffix(number: Int) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let code = String((tags?["language"] ?? "").lowercased().filter { allowed.contains($0) })
        let name = code.isEmpty || code == "und" ? "track \(number)" : code
        return name + (isForced ? ".forced" : "")
    }
}

public extension ProbeResult {
    /// The track to preselect: English if there is one (nothing to translate
    /// then), else the file's default, else the first. Forced tracks, which
    /// hold only a few lines, come last. Picture tracks are never suggested.
    var suggestedSubtitle: ProbeStream? {
        let usable = subtitles.filter(\.isTextSubtitle)
        let full = usable.filter { !$0.isForced }
        let pool = full.isEmpty ? usable : full
        return pool.first(where: \.isEnglish) ?? pool.first { $0.disposition?["default"] == 1 } ?? pool.first
    }
}

/// Reading and writing .srt text with its line breaks and timing kept.
public enum SRTFile {
    public static func parse(_ text: String) -> [Cue] {
        let lines = text.replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")
        var cues: [Cue] = []
        var current: (start: Double, end: Double, text: [String])?

        /// `beforeNext`: the last line is the next cue's number, not text.
        func finish(beforeNext: Bool) {
            guard var cue = current else { return }
            if beforeNext, let last = cue.text.last, Int(last.trimmingCharacters(in: .whitespaces)) != nil {
                cue.text.removeLast()
            }
            let kept = cue.text.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if !kept.isEmpty { cues.append(Cue(start: cue.start, end: cue.end, text: kept.joined(separator: "\n"))) }
            current = nil
        }

        for line in lines {
            if let (start, end) = times(line) {
                finish(beforeNext: true)
                current = (start, end, [])
            } else {
                current?.text.append(line)
            }
        }
        finish(beforeNext: false)
        return cues
    }

    /// "00:00:21,000 --> 00:00:23,000" (anything after the end time is ignored).
    private static func times(_ line: String) -> (Double, Double)? {
        guard let arrow = line.range(of: "-->") else { return nil }
        let end = line[arrow.upperBound...].split(separator: " ").first.map(String.init) ?? ""
        guard let s = TimeCode.parse(String(line[..<arrow.lowerBound])), let e = TimeCode.parse(end) else { return nil }
        return (s, e)
    }

    /// Writes cues exactly as given: no re-wrapping, no timing changes.
    public static func text(from cues: [Cue]) -> String {
        cues.enumerated().map { i, cue in
            "\(i + 1)\n\(SubtitleBuilder.timestamp(cue.start)) --> \(SubtitleBuilder.timestamp(cue.end))\n\(cue.text)\n\n"
        }.joined()
    }

    /// Cleans lines converted from styled formats (ASS, MP4 text): drops font
    /// names, sizes and colours, and shapes drawn with vector commands.
    public static func withoutStyling(_ cues: [Cue]) -> [Cue] {
        cues.compactMap { cue in
            let text = cue.text.replacingOccurrences(of: "</?font[^>]*>", with: "", options: .regularExpression)
            let bare = plain(text)
            if bare.isEmpty || bare.range(of: #"^m\s+-?[\d.]+\s+-?[\d.]+\s+[lbmns]\b"#, options: .regularExpression) != nil {
                return nil
            }
            return Cue(start: cue.start, end: cue.end, text: text)
        }
    }

    /// The words only: no <i> tags or {\an8} position codes.
    public static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: #"</?[a-zA-Z][^>]*>|\{\\[^}]*\}"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
