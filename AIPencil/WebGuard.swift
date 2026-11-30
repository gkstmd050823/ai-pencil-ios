import WebKit

/// Keeps the app's web views off the network.
///
/// What they show is the app's own pages and files the user brought in: an answer of Claude's, a formula, a
/// chapter of a book, a Word file being made into a PDF. None of it needs the network, and some of it is
/// written by strangers: a book or a document can name a picture on somebody's server, which was fetched
/// (telling that server the file was opened, and from where), and words in a document can be made to end
/// up in an answer. So every request to the network from inside a web view is turned away by a rule of
/// WebKit's own. Links the user taps are not loaded in a web view at all: they are handed to the browser.
enum WebGuard {
    private static let rules = """
    [{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}}]
    """

    private static var list: WKContentRuleList?
    private static var asked = false
    /// Web views made before the rules were ready: they are given them the moment they are.
    private static var waiting: [() -> WKWebView?] = []

    /// Has the rules made ready. Called when the app starts; safe to call again.
    static func prepare() {
        guard !asked else { return }
        asked = true
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "no-network", encodedContentRuleList: rules) { made, error in
            DispatchQueue.main.async {
                list = made
                DebugLog.write("web: the rule that keeps web views off the network: " + (made == nil ? "NOT made (" + String(describing: error) + ")" : "ready"))
                guard let made else { return }
                for holder in waiting {
                    holder()?.configuration.userContentController.add(made)
                }
                waiting = []
            }
        }
    }

    /// Puts [web] under the rules, now or as soon as they are ready.
    static func keep(_ web: WKWebView) {
        prepare()
        if let list {
            web.configuration.userContentController.add(list)
        } else {
            waiting.append { [weak web] in web }
        }
    }
}
