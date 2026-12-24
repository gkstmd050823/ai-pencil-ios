import WebKit

/// Whether a web view whose process the system ended is to load its page again. WebKit gives up by itself on
/// a page that keeps ending its process, but not where the app loads the page again of its own accord: one
/// that needs more memory than there is would then be loaded and ended without end. Three times a minute.
struct WebRevival {
    private var times: [TimeInterval] = []

    mutating func allowed(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        times.removeAll { now - $0 > 60 }
        guard times.count < 3 else { return false }
        times.append(now)
        return true
    }
}

/// Keeps the app's web views off the network.
///
/// What they show is the app's own pages and files the user brought in: an answer of Claude's, a formula, a
/// chapter of a book, a Word file being made into a PDF. None of it needs the network, and some of it is
/// written by strangers: a book or a document can name a picture on somebody's server, which was fetched
/// (telling that server the file was opened, and from where), and words in a document can be made to end
/// up in an answer. So every request to the network from inside a web view is turned away by a rule of
/// WebKit's own. Links the user taps are not loaded in a web view at all: they are handed to the browser.
///
/// The rules take a moment to be made ready when the app starts, and nothing is loaded before they are:
/// every load the app starts in a web view goes through [load], which holds it until then. Should the
/// rules not be made at all, the load stays held (the web view shows nothing) and the making is tried again.
///
/// Used from the main thread only, which the compiler sees to: what is kept here is shared by every web view.
@MainActor
enum WebGuard {
    private static let rules = """
    [{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^wss?://"},"action":{"type":"block"}},
     {"trigger":{"url-filter":"^ftp://"},"action":{"type":"block"}}]
    """

    private static var list: WKContentRuleList?
    private static var asking = false
    private static var tries = 0
    /// Loads asked for before the rules were ready: each starts the moment its web view has them.
    private static var waiting: [(web: () -> WKWebView?, start: (WKWebView) -> Void)] = []
    /// The web views that have the rules.
    private static let kept = NSHashTable<WKWebView>.weakObjects()

    /// Has the rules made ready. Called when the app starts; safe to call again.
    static func prepare() {
        guard list == nil, !asking else { return }
        asking = true
        tries += 1
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "no-network", encodedContentRuleList: rules) { compiled, error in
            let why: String = error.map { String(describing: $0) } ?? "no reason given"
            Task { @MainActor in
                WebGuard.settle(compiled, why)
            }
        }
    }

    /// The rules have been made, or could not be.
    private static func settle(_ made: WKContentRuleList?, _ why: String) {
        asking = false
        list = made
        guard let made else {
            DebugLog.write("web: the rule that keeps web views off the network: NOT made (\(why)), try \(tries); \(waiting.count) loads are held")
            // Tried again shortly, a few times; after that, whenever a load is next asked for.
            if tries < 4 {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    prepare()
                }
            }
            return
        }
        DebugLog.write("web: the rule that keeps web views off the network: ready" + (waiting.isEmpty ? "" : ", \(waiting.count) loads were held for it"))
        let held = waiting
        waiting = []
        for entry in held {
            guard let web = entry.web() else { continue }
            give(made, to: web)
            entry.start(web)
        }
    }

    /// Starts a load in [web] once it is under the rules: now, or as soon as they are ready.
    static func load(_ web: WKWebView, _ start: @escaping (WKWebView) -> Void) {
        if let list {
            give(list, to: web)
            start(web)
            return
        }
        waiting.append((web: { [weak web] in web }, start: start))
        prepare()
    }

    private static func give(_ made: WKContentRuleList, to web: WKWebView) {
        if kept.contains(web) { return }
        web.configuration.userContentController.add(made)
        kept.add(web)
    }
}
