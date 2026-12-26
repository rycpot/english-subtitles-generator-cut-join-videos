import Foundation
import SubtitleCore

enum LogLevel {
    case info, warning, error, success, detail
}

enum AppPaths {
    static let appFolderName = "EnglishSubtitleMaker"

    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(appFolderName, isDirectory: true)
    }

    /// Work files for unfinished jobs (audio parts and Groq replies), kept so a
    /// job interrupted by the daily limit or a network drop can resume.
    static var cache: URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(appFolderName, isDirectory: true)
    }

    static var logs: URL {
        let base = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Logs", isDirectory: true).appendingPathComponent(appFolderName, isDirectory: true)
    }

    /// Bundled ffmpeg first, then common install locations.
    static func findFFmpeg() -> URL? { findTool("ffmpeg") }

    /// A bundled command-line tool (ffmpeg, ffprobe), else a common install location.
    static func findTool(_ name: String) -> URL? {
        var candidates: [URL] = []
        if let bundled = Bundle.main.url(forResource: name, withExtension: nil) {
            candidates.append(bundled)
        }
        let exeDir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
        candidates.append(exeDir.appendingPathComponent(name))
        for dir in ["/usr/local/bin", "/opt/homebrew/bin", "/opt/local/bin", "/usr/bin"] {
            candidates.append(URL(fileURLWithPath: dir).appendingPathComponent(name))
        }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) }
    }
}

/// Who turns a film's speech into text.
enum SpeechService: String, CaseIterable, Identifiable {
    case gemini = "Gemini"
    case groq = "Groq Whisper"
    var id: String { rawValue }
}

/// A service that needs a (free) key.
enum KeyedService {
    case groq, gemini
    var name: String { self == .groq ? "Groq" : "Gemini" }
    var keyPage: URL {
        URL(string: self == .groq ? "https://console.groq.com/keys" : "https://aistudio.google.com/apikey")!
    }
}

/// Each key is kept in a file only you can read (permissions 600) in
/// ~/Library/Application Support/EnglishSubtitleMaker. The Keychain would
/// re-prompt after every update of an unsigned app.
enum APIKeyStore {
    private static func fileURL(_ service: KeyedService) -> URL {
        AppPaths.support.appendingPathComponent(service == .groq ? "groq-api-key" : "gemini-api-key")
    }

    static func load(_ service: KeyedService) -> String? {
        guard let raw = try? String(contentsOf: fileURL(service), encoding: .utf8) else { return nil }
        let key = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return key.isEmpty ? nil : key
    }

    static func save(_ key: String, for service: KeyedService) throws {
        let fileURL = Self.fileURL(service)
        let fm = FileManager.default
        try fm.createDirectory(at: AppPaths.support, withIntermediateDirectories: true)
        try Data(key.utf8).write(to: fileURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }

    static func delete(_ service: KeyedService) {
        try? FileManager.default.removeItem(at: fileURL(service))
    }
}

enum PrefKeys {
    static let dialogueFocus = "dialogueFocus"
    static let speechService = "speechService"
    static let speechTranslator = "speechTranslator"
}

struct PipelineSettings {
    var service: SpeechService
    /// Translates what Gemini wrote down. (Groq's Whisper translates by itself.)
    var translator: TranslationEngine
    /// On 5.1/7.1 tracks, use only the centre channel, where dialogue is
    /// mixed, to keep music and effects from confusing the recogniser.
    var dialogueFocus: Bool

    var model: String { service == .gemini ? Gemini.model : Groq.defaultModel }

    static func current() -> PipelineSettings {
        let d = UserDefaults.standard
        return PipelineSettings(
            service: SpeechService(rawValue: d.string(forKey: PrefKeys.speechService) ?? "") ?? .gemini,
            translator: TranslationEngine(rawValue: d.string(forKey: PrefKeys.speechTranslator) ?? "") ?? .groq,
            dialogueFocus: d.object(forKey: PrefKeys.dialogueFocus) as? Bool ?? true)
    }
}
