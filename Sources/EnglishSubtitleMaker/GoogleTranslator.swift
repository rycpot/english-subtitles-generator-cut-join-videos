import AppKit
import SubtitleCore
import WebKit

/// Translates subtitle lines with Google's website translator: the lines are
/// put on a small web page and Google's own script translates that page, as it
/// does on any website that embeds it. Free and without a key, but Google no
/// longer supports the widget, so callers need a fallback.
@MainActor
final class GoogleTranslator: NSObject, WKNavigationDelegate {
    /// Finished (or stuck) when no further line arrives for this long.
    private static let stallTimeout: TimeInterval = 5

    /// The widget only translates what is on screen, so the lines are stacked
    /// on top of each other: all of them are then "visible" at once.
    private static let page = """
        <!DOCTYPE html><html><head><meta charset="utf-8"><style>
        body { margin: 0 }
        #lines div { position: absolute; top: 0; left: 0; white-space: nowrap; font-size: 10px }
        </style></head><body><div id="widget"></div><div id="lines"></div><script>
        var failed = false, lastPick = 0, options = { autoDisplay: false };
        function widgetReady() { new google.translate.TranslateElement(options, 'widget'); }
        function start(lines, language) {
          if (language) { options.pageLanguage = language; }
          var box = document.getElementById('lines');
          lines.forEach(function (text) {
            var div = document.createElement('div');
            text.split('\\n').forEach(function (row, i) {
              if (i > 0) { div.appendChild(document.createElement('br')); }
              div.appendChild(document.createTextNode(row));
            });
            box.appendChild(div);
          });
          var script = document.createElement('script');
          script.src = 'https://translate.google.com/translate_a/element.js?cb=widgetReady';
          script.onerror = function () { failed = true; };
          document.head.appendChild(script);
          return true;
        }
        function isDone(div) { return div.querySelector('font') !== null; }
        function poll() {
          var translated = /translated-/.test(document.documentElement.className);
          var menu = document.querySelector('select.goog-te-combo');
          if (!translated && menu && menu.options.length > 1 && Date.now() - lastPick > 3000) {
            lastPick = Date.now();
            menu.value = 'en';
            menu.dispatchEvent(new Event('change', { bubbles: true }));
          }
          var divs = Array.from(document.querySelectorAll('#lines > div'));
          return JSON.stringify({ failed: failed, menu: menu !== null, done: divs.filter(isDone).length });
        }
        function results() {
          var divs = Array.from(document.querySelectorAll('#lines > div'));
          return JSON.stringify(divs.map(function (d) {
            if (!isDone(d)) { return null; }
            d.querySelectorAll('br').forEach(function (br) { br.replaceWith('\\n'); });
            return d.textContent;
          }));
        }
        </script></body></html>
        """

    private struct State: Decodable {
        let failed: Bool
        let menu: Bool
        let done: Int
    }

    private var loaded: CheckedContinuation<Void, Error>?

    /// The English for each text, or nil where Google left it alone. Rows of one
    /// text are translated together and stay separate rows. Without a
    /// language Google guesses it line by line, which fails on very short ones.
    /// Gives up when nothing is translated within `startTimeout` seconds.
    func translate(_ texts: [String], from language: String?, startTimeout: TimeInterval = 25,
                   progress: (Int) -> Void) async throws -> [String?] {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let frame = NSRect(x: 0, y: 0, width: 480, height: 240)
        let web = WKWebView(frame: frame, configuration: config)
        web.navigationDelegate = self
        // WebKit pauses pages that aren't in an on-screen window, so for these few
        // seconds the page sits in a see-through one that ignores the mouse.
        let window = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.level = .floating
        window.alphaValue = 0.01
        window.ignoresMouseEvents = true
        window.contentView = web
        window.orderFrontRegardless()
        defer {
            web.navigationDelegate = nil
            web.stopLoading()
            window.close()
        }

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            loaded = continuation
            web.loadHTMLString(Self.page, baseURL: URL(string: "http://localhost/"))
        }
        let list = String(decoding: try JSONEncoder().encode(texts), as: UTF8.self)
        _ = try await run("start(\(list), '\(language ?? "")')", in: web)

        var done = 0
        var lastChange = Date()
        while true {
            try await Task.sleep(nanoseconds: 250_000_000)
            let state = try JSONDecoder().decode(State.self, from: Data(try await run("poll()", in: web).utf8))
            if state.failed { throw SubtitleError(.networkError, "Google Translate could not be loaded") }
            if state.done > done {
                done = state.done
                lastChange = Date()
                progress(done)
            }
            let idle = Date().timeIntervalSince(lastChange)
            if done == texts.count, idle > 0.5 { break }
            if done > 0, idle > Self.stallTimeout { break }
            if done == 0, idle > startTimeout {
                throw SubtitleError(.nothingTranslated, state.menu ? "Google Translate did not answer" : "Google Translate did not start")
            }
        }
        return try JSONDecoder().decode([String?].self, from: Data(try await run("results()", in: web).utf8))
    }

    private func run(_ script: String, in web: WKWebView) async throws -> String {
        try await withCheckedThrowingContinuation { continuation in
            web.evaluateJavaScript(script) { value, error in
                if let error {
                    continuation.resume(throwing: SubtitleError(.nothingTranslated, error.localizedDescription))
                } else {
                    continuation.resume(returning: value as? String ?? "")
                }
            }
        }
    }

    private func finishLoading(_ error: Error?) {
        let continuation = loaded
        loaded = nil
        if let error {
            continuation?.resume(throwing: SubtitleError(.networkError, error.localizedDescription))
        } else {
            continuation?.resume()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finishLoading(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finishLoading(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoading(error)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        finishLoading(SubtitleError(.nothingTranslated, "the page stopped"))
    }
}
