import Foundation

/// Spaces out chat requests so that they stay inside Groq's tokens per minute,
/// instead of sending them too early and being refused.
///
/// Groq's allowance refills steadily, and a request counts with its prompt plus
/// the longest reply it allows. Each reply says how much is left.
public final class TokenPacer {
    private let maxReply: Double
    private var limit = 0.0
    private var remaining = 0.0
    private var updated = Date.distantPast
    /// Learned from the last reply; differs a lot between languages.
    private var tokensPerByte = 0.35

    public init(maxReply: Int) { self.maxReply = Double(maxReply) }

    /// Seconds to wait before sending a request of this size; 0 while unknown.
    public func delay(bytes: Int, now: Date = Date()) -> Double {
        guard limit > 0 else { return 0 }
        let needed = min(limit, Double(bytes) * tokensPerByte + maxReply)
        let perSecond = limit / 60
        let available = min(limit, remaining + max(0, now.timeIntervalSince(updated)) * perSecond)
        return max(0, (needed - available) / perSecond)
    }

    /// Takes the limits from a reply's headers and its token count.
    public func update(limit: String?, remaining: String?, reply: Data, bytes: Int, now: Date = Date()) {
        guard let limit = limit.flatMap(Double.init), limit > 0, let remaining = remaining.flatMap(Double.init) else { return }
        self.limit = limit
        self.remaining = remaining
        updated = now
        struct Reply: Decodable {
            struct Usage: Decodable { let prompt_tokens: Int }
            let usage: Usage?
        }
        if bytes > 0, let used = (try? JSONDecoder().decode(Reply.self, from: reply))?.usage?.prompt_tokens, used > 0 {
            tokensPerByte = Double(used) / Double(bytes)
        }
    }
}
