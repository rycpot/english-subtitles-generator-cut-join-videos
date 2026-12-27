import Foundation
import SubtitleCore

/// Talks to Google's Gemini API, with retries for its per-minute limits,
/// busy servers and flaky connections.
struct GeminiClient {
    let apiKey: String
    let log: (LogLevel, String) -> Void

    private static let maxRetries = 7

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 1200
        return URLSession(configuration: config)
    }()

    /// Checks the key with a cheap request. Returns nil if fine, else the error.
    func verifyKey() async -> SubtitleError? {
        var req = URLRequest(url: Gemini.modelURL)
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        do {
            let (data, response) = try await Self.session.data(for: req)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            return status == 200 ? nil : Self.error(status, Gemini.failure(from: data))
        } catch {
            return SubtitleError(.networkError, error.localizedDescription)
        }
    }

    /// Writes down what is said in one audio part.
    func transcribe(file: URL, mimeType: String) async throws -> Gemini.Transcript {
        let audio: Data
        do {
            audio = try Data(contentsOf: file)
        } catch {
            throw SubtitleError(.audioSplitFailed, "cannot read \(file.lastPathComponent): \(error.localizedDescription)")
        }
        let reply = try await send(try Gemini.requestBody(audio: audio, mimeType: mimeType))
        guard let transcript = Gemini.parse(reply) else {
            throw SubtitleError(.badResponse, String(decoding: reply.prefix(300), as: UTF8.self))
        }
        return transcript
    }

    private func send(_ body: Data) async throws -> Data {
        var req = URLRequest(url: Gemini.transcribeURL)
        req.httpMethod = "POST"
        req.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var retries = 0
        while true {
            try Task.checkCancellation()
            var problem = SubtitleError(.networkError)
            var wait = min(60, 5 * pow(2, Double(retries)))
            do {
                let (data, response) = try await Self.session.upload(for: req, from: body)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                if status == 200 { return data }
                let failure = Gemini.failure(from: data)
                problem = Self.error(status, failure)
                guard status == 429 && !failure.isDaily || status >= 500 else { throw problem }
                if let asked = failure.retryAfter { wait = min(120, asked + 1) }
            } catch let error as SubtitleError {
                throw error
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as URLError where error.code == .cancelled {
                throw CancellationError()
            } catch {
                problem = SubtitleError(.networkError, error.localizedDescription)
            }
            retries += 1
            if retries > Self.maxRetries { throw problem }
            log(.detail, "\(problem.description.prefix(160).trimmingCharacters(in: CharacterSet(charactersIn: ". "))). Trying again in \(GroqClient.describe(wait)) (\(retries)/\(Self.maxRetries))…")
            try await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
        }
    }

    private static func error(_ status: Int, _ failure: Gemini.Failure) -> SubtitleError {
        let message = "Google says: \(failure.message.isEmpty ? "HTTP \(status)" : failure.message)"
        switch status {
        case _ where failure.isBadKey, 401: return SubtitleError(.apiKeyInvalid, message)
        case 403: return SubtitleError(.apiForbidden, message)
        case 413: return SubtitleError(.fileTooLarge, message)
        case 429: return SubtitleError(.rateLimitExhausted, message)
        case 400..<500: return SubtitleError(.badRequest, message)
        default: return SubtitleError(.serverError, message)
        }
    }
}
