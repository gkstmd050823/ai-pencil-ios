import Foundation

/// Pages taking other numbers, as one change that is either done or not.
///
/// What is written on a page is kept under the page's number: a file of handwriting for each page, and
/// the page of every formula, bookmark and question. When pages are deleted, put back or put in, all of
/// that has to follow, in many small changes to the disk. An app that is stopped in the middle of them
/// (by a crash, or by the iPad) would leave the writing of one page on another. So what is going to be
/// done is written down first, in "page-moves.json" in the document's folder, and struck out when it is
/// done; a document that still has the note when the app starts is taken up where it was left
/// ([recover]). Every step looks at what is on disk before it changes it, so a change that is taken up
/// again does no step twice. (The steps and their order are those of tools/page_moves_sim.py, where they
/// are stopped at every point and taken up again.)
///
/// What it does not cover: the PDF and the list of added pages are written just before the note is, and
/// a stop between the two leaves the pages changed and the writing not yet moved.
///
/// A step the disk refuses (no room left) stops the change where it is, to be taken up again later; no
/// other change of pages is begun in the document until it has been ([ready]).
struct PageMoves: Codable {
    /// Each page that takes another number: the number it had, and the number it has from now on.
    var pairs: [[Int]]
    /// Pages that are deleted: what is written on them is put away in the folder "removed".
    var gone: [Int]
    /// Pages that are put back: what was put away comes back onto them.
    var back: [Int]
    /// The page every formula and every question was on before, by its identity.
    var formulas: [String: Int]
    var questions: [String: Int]
    /// The bookmarks there were before.
    var marks: [Int]
    /// How far it has come: 0 while handwriting is moved aside, 1 while everything is put in its new
    /// place, 2 while what was put away comes back.
    var stage = 0

    static func journal(in folder: URL) -> URL {
        folder.appendingPathComponent("page-moves.json")
    }

    private static func aside(_ page: Int, in folder: URL) -> URL {
        folder.appendingPathComponent("ink-moving-\(page).drawing")
    }

    // MARK: stopping, for the checks

    private struct Stopped: Error {}

    /// A change to the disk that could not be made (no room left on the iPad, most likely). The work
    /// stops there, with the note left where it is: every step looks before it changes anything, so
    /// the change is finished by taking it up again, when the app next starts or before the next change
    /// of pages. (Until 0.28.4 a step that failed was passed over, and the steps after it were done as
    /// if it had not: handwriting that could not be moved aside was then written over.)
    private struct Failed: Error {
        let what: String
    }

    /// For the checks only: how many changes to the disk are made before the work is stopped, and
    /// whether it is stopped as an app is that is ended, or as by a change that the disk refuses.
    private static var stopAfter: Int?
    private static var stopFailing = false
    private static var changes = 0
    /// Whether the last change was stopped by the checks before it was done.
    private(set) static var wasStopped = false

    /// For the checks only: the next change is stopped after [count] changes to the disk; nil, not at
    /// all. With [failing], the change after those is refused instead, as a full disk refuses one.
    static func stop(after count: Int?, failing: Bool = false) {
        stopAfter = count
        stopFailing = failing
        changes = 0
        wasStopped = false
    }

    private static func tick() throws {
        guard let limit = stopAfter else { return }
        if changes >= limit {
            wasStopped = true
            if stopFailing { throw Failed(what: "refused by the check") }
            throw Stopped()
        }
        changes += 1
    }

    /// One change to the disk: counted for the checks, and a change that cannot be made stops the work.
    private static func change(_ what: String, _ work: () throws -> Void) throws {
        try tick()
        do {
            try work()
        } catch {
            throw Failed(what: what + ": " + error.localizedDescription)
        }
    }

    private static func move(_ from: URL, _ to: URL) throws {
        try change("move " + from.lastPathComponent + " to " + to.lastPathComponent) {
            try FileManager.default.moveItem(at: from, to: to)
        }
    }

    private static func remove(_ url: URL) throws {
        try change("remove " + url.lastPathComponent) {
            // (Gone already is as good as removed.)
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
        }
    }

    private static func put(_ data: Data, _ url: URL) throws {
        try change("write " + url.lastPathComponent) {
            try data.write(to: url, options: .atomic)
        }
    }

    private func write(in folder: URL) throws {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try Self.put(data, Self.journal(in: folder))
    }

    // MARK: a change that could not be finished

    private static let lock = NSLock()
    /// The folders in which a change was left unfinished since the app started, with no note written.
    /// With the change as far as it had come, to be finished from here while the app still runs.
    private static var troubled: [String: PageMoves] = [:]

    private static func setTroubled(_ folder: URL, _ moves: PageMoves?) {
        lock.lock()
        troubled[folder.path] = moves
        lock.unlock()
    }

    /// Whether a change of page numbers was begun in this document and not finished.
    static func unfinished(in folder: URL) -> Bool {
        if FileManager.default.fileExists(atPath: journal(in: folder).path) { return true }
        lock.lock()
        let left: Bool = troubled[folder.path] != nil
        lock.unlock()
        return left
    }

    /// Asked before the pages of a document are changed: a change left unfinished is finished first, and
    /// false is said when it still cannot be. (A new change begun over an unfinished one would write
    /// its note over the other's, and what was halfway would stay there.)
    static func ready(in folder: URL) -> Bool {
        // (Formulas the disk has refused still have their old page numbers: they are written first, or they
        // would be written over the renumbered ones after.)
        guard Unsaved.settle(in: folder) else { return false }
        let url = journal(in: folder)
        if !FileManager.default.fileExists(atPath: url.path) {
            lock.lock()
            let left: PageMoves? = troubled[folder.path]
            lock.unlock()
            guard var moves = left else { return true }
            return run(&moves, in: folder, fresh: true)
        }
        recover(in: folder, strays: false)
        let left: Bool = FileManager.default.fileExists(atPath: url.path)
        if left { DebugLog.write("pages: a change of page numbers is still unfinished; no other is begun") }
        return !left
    }

    // MARK: the changes

    /// Gives pages new numbers: [map] says, for each page that moves, the number it has from now on.
    /// What is written on the pages [gone] is put away first (the folder "removed" is there already);
    /// what was put away of the pages [back] is brought back after. False when it could not be finished
    /// (see [unfinished]).
    @discardableResult
    static func carryOut(_ map: [Int: Int], gone: [Int] = [], back: [Int] = [], in folder: URL) -> Bool {
        rescueStrays(in: folder)
        var pairs: [[Int]] = []
        for (old, new) in map where old != new {
            pairs.append([old, new])
        }
        pairs.sort { $0[0] < $1[0] }
        if pairs.isEmpty && gone.isEmpty && back.isEmpty { return true }
        var formulas: [String: Int] = [:]
        for item in MathStore(folder: folder).load() {
            formulas[item.id.uuidString] = item.page
        }
        var questions: [String: Int] = [:]
        for question in QuestionStore(folder: folder).load() {
            questions[question.id.uuidString] = question.page
        }
        let marks: [Int] = BookmarkStore(folder: folder).load()
        var moves = PageMoves(pairs: pairs, gone: gone.sorted(), back: back.sorted(), formulas: formulas, questions: questions, marks: marks)
        return run(&moves, in: folder, fresh: true)
    }

    /// After [count] pages were put in at [index] of a document that had [pageCount] pages: everything
    /// written on that page and on later ones moves that many pages later.
    @discardableResult
    static func shift(from index: Int, pageCount: Int, by count: Int = 1, in folder: URL) -> Bool {
        guard count > 0, index >= 0 else { return true }
        // (Up to the last page anything is written on, should that be past the pages there are.)
        var last = pageCount - 1
        for item in MathStore(folder: folder).load() {
            last = max(last, item.page)
        }
        for question in QuestionStore(folder: folder).load() {
            last = max(last, question.page)
        }
        for page in BookmarkStore(folder: folder).load() {
            last = max(last, page)
        }
        guard index <= last else { return true }
        var map: [Int: Int] = [:]
        for page in index...last {
            map[page] = page + count
        }
        return carryOut(map, in: folder)
    }

    /// Takes up a change that was left halfway, if there is one. With [strays], handwriting that an
    /// older version of the app left on its way to a page (it kept no note) is looked for as well. True
    /// when there was something to do.
    @discardableResult
    static func recover(in folder: URL, strays: Bool = true) -> Bool {
        let url = journal(in: folder)
        var did = false
        if let data = try? Data(contentsOf: url) {
            did = true
            if var moves = try? JSONDecoder().decode(PageMoves.self, from: data) {
                DebugLog.write("pages: a change of page numbers was left halfway (stage \(moves.stage), \(moves.pairs.count) pages moving): taken up again")
                run(&moves, in: folder, fresh: false)
            } else {
                DebugLog.write("pages: the note of a change of page numbers could not be read, and is dropped")
                try? FileManager.default.removeItem(at: url)
            }
        }
        let noteLeft: Bool = FileManager.default.fileExists(atPath: url.path)
        if strays, !noteLeft, rescueStrays(in: folder) { did = true }
        return did
    }

    /// Handwriting left under the name it has while it moves, with no note of the move: put on the page
    /// it was going to if nothing is there, and kept apart (never thrown away) if something is.
    @discardableResult
    static func rescueStrays(in folder: URL) -> Bool {
        let fm = FileManager.default
        let names: [String] = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        let head = "ink-moving-"
        let tail = ".drawing"
        var found = false
        for name in names where name.hasPrefix(head) && name.hasSuffix(tail) {
            found = true
            let from = folder.appendingPathComponent(name)
            let number = String(name.dropFirst(head.count).dropLast(tail.count))
            if let page = Int(number) {
                let to = DrawingStore(folder: folder).file(page: page)
                if !fm.fileExists(atPath: to.path) {
                    try? fm.moveItem(at: from, to: to)
                    DebugLog.write("pages: handwriting left on its way to page \(page + 1) is put there")
                    continue
                }
            }
            let apart = folder.appendingPathComponent("stray-\(UUID().uuidString.prefix(8))-\(name)")
            try? fm.moveItem(at: from, to: apart)
            DebugLog.write("pages: handwriting left on its way to a page that has other handwriting is kept apart (\(apart.lastPathComponent))")
        }
        return found
    }

    @discardableResult
    private static func run(_ moves: inout PageMoves, in folder: URL, fresh: Bool) -> Bool {
        Unreadable.forget(in: folder)
        // Whether the note of the change is on disk.
        var noted = !fresh
        do {
            if fresh {
                do {
                    try moves.write(in: folder)
                    noted = true
                } catch let failed as Failed {
                    // The pages themselves are changed already, so the writing has to follow them all
                    // the same: without the note, as before there were notes, and stopping at the first
                    // step that cannot be done.
                    DebugLog.write("pages: the note of a change of page numbers could not be written (\(failed.what)); the change is made without it")
                }
            }
            try moves.finish(in: folder, noted: noted)
            setTroubled(folder, nil)
            return true
        } catch is Stopped {
            // (The checks, stopping it as an app is stopped that is ended.)
            return false
        } catch {
            let why: String = (error as? Failed)?.what ?? error.localizedDescription
            DebugLog.write("pages: a change of page numbers could not be finished (\(why)), stage \(moves.stage); it is taken up again when the app next starts")
            Diagnostics.shared.step("page numbers left halfway")
            if !noted, let data = try? JSONEncoder().encode(moves) {
                // (With how far it had come, so that it can be taken up from there.)
                noted = (try? data.write(to: journal(in: folder), options: .atomic)) != nil
            }
            setTroubled(folder, noted ? nil : moves)
            return false
        }
    }

    // MARK: the steps

    private mutating func finish(in folder: URL, noted: Bool) throws {
        let fm = FileManager.default
        let drawings = DrawingStore(folder: folder)
        let kept = PageEdits.stash(in: folder)
        var map: [Int: Int] = [:]
        for pair in pairs where pair.count == 2 {
            map[pair[0]] = pair[1]
        }
        let goneSet = Set(gone)
        if !gone.isEmpty, !fm.fileExists(atPath: kept.path) {
            try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        }

        if stage == 0 {
            // The handwriting of the deleted pages is put away; the rest is moved aside, each file under
            // the number it is going to, so that none is moved onto one still waiting to move.
            for page in gone {
                let from = drawings.file(page: page)
                let to = kept.appendingPathComponent("ink-\(page).drawing")
                let there: Bool = fm.fileExists(atPath: from.path)
                let putAway: Bool = fm.fileExists(atPath: to.path)
                if there && !putAway { try Self.move(from, to) }
            }
            for pair in pairs where pair.count == 2 {
                let from = drawings.file(page: pair[0])
                let aside = Self.aside(pair[1], in: folder)
                let there: Bool = fm.fileExists(atPath: from.path)
                let moved: Bool = fm.fileExists(atPath: aside.path)
                if there && !moved { try Self.move(from, aside) }
            }
            stage = 1
            if noted { try write(in: folder) }
        }
        if stage == 1 {
            for pair in pairs where pair.count == 2 {
                let aside = Self.aside(pair[1], in: folder)
                guard fm.fileExists(atPath: aside.path) else { continue }
                let to = drawings.file(page: pair[1])
                if fm.fileExists(atPath: to.path) { try Self.remove(to) }
                try Self.move(aside, to)
            }
            try placeFormulas(map, goneSet, folder: folder, kept: kept)
            try placeMarks(map, goneSet, folder: folder, kept: kept)
            try placeQuestions(map, goneSet, folder: folder, kept: kept)
            if !back.isEmpty {
                stage = 2
                if noted { try write(in: folder) }
            }
        }
        if stage == 2, fm.fileExists(atPath: kept.path) {
            try putBack(folder: folder, kept: kept)
        }
        if noted { try Self.remove(Self.journal(in: folder)) }
    }

    /// Formulas: those of the deleted pages are put away, the others take their new page. One file
    /// holds them all, so each of the two is written in one go.
    private func placeFormulas(_ map: [Int: Int], _ goneSet: Set<Int>, folder: URL, kept: URL) throws {
        let store = MathStore(folder: folder)
        let now: [MathItem] = store.load()
        if now.isEmpty { return }
        var went: [MathItem] = []
        var staying: [MathItem] = []
        for item in now {
            let was: Int? = formulas[item.id.uuidString]
            if let was, goneSet.contains(was) {
                went.append(item)
                continue
            }
            var placed = item
            if let was, let new = map[was] { placed.page = new }
            staying.append(placed)
        }
        if !went.isEmpty, let data = try? JSONEncoder().encode(went) {
            try Self.put(data, kept.appendingPathComponent("math.json"))
        }
        if staying != now {
            try Self.change("write the formulas") { try store.write(staying) }
        }
    }

    /// Bookmarks, reckoned from what they were before (so that doing it again changes nothing).
    private func placeMarks(_ map: [Int: Int], _ goneSet: Set<Int>, folder: URL, kept: URL) throws {
        if marks.isEmpty { return }
        let store = BookmarkStore(folder: folder)
        let went: [Int] = marks.filter { goneSet.contains($0) }
        if !went.isEmpty, let data = try? JSONEncoder().encode(went) {
            try Self.put(data, kept.appendingPathComponent("bookmarks.json"))
        }
        var staying: [Int] = []
        for page in marks where !goneSet.contains(page) {
            staying.append(map[page] ?? page)
        }
        staying.sort()
        if staying != store.load() {
            try Self.change("write the bookmarks") { try store.write(staying) }
        }
    }

    /// Questions, each in files of its own: those of the deleted pages are put away with all their
    /// files, the others take their new page.
    private func placeQuestions(_ map: [Int: Int], _ goneSet: Set<Int>, folder: URL, kept: URL) throws {
        if questions.isEmpty { return }
        let fm = FileManager.default
        let store = QuestionStore(folder: folder)
        // (By the identities noted before, not by what can still be read: a question whose first file
        // has gone already still has others to follow it.)
        for (key, was) in questions where goneSet.contains(was) {
            guard let id = UUID(uuidString: key) else { continue }
            for file in store.files(id) where fm.fileExists(atPath: file.path) {
                let to = kept.appendingPathComponent(file.lastPathComponent)
                // (One of the same name put away before is older than the one still here.)
                if fm.fileExists(atPath: to.path) { try Self.remove(to) }
                try Self.move(file, to)
            }
        }
        for question in store.load() {
            guard let was = questions[question.id.uuidString], let new = map[was] else { continue }
            if question.page == new { continue }
            var placed = question
            placed.page = new
            try Self.change("write a question") { try store.write(placed) }
        }
    }

    /// What was put away of the pages put back comes out of the folder "removed", and the folder goes.
    private func putBack(folder: URL, kept: URL) throws {
        let fm = FileManager.default
        let drawings = DrawingStore(folder: folder)
        for page in back {
            let from = kept.appendingPathComponent("ink-\(page).drawing")
            guard fm.fileExists(atPath: from.path) else { continue }
            let to = drawings.file(page: page)
            if fm.fileExists(atPath: to.path) { try Self.remove(to) }
            try Self.move(from, to)
        }
        let mathURL = kept.appendingPathComponent("math.json")
        if let data = try? Data(contentsOf: mathURL) {
            let were: [MathItem] = (try? JSONDecoder().decode([MathItem].self, from: data)) ?? []
            let store = MathStore(folder: folder)
            var all: [MathItem] = store.load()
            let have = Set(all.map { $0.id })
            let missing: [MathItem] = were.filter { !have.contains($0.id) }
            if !missing.isEmpty {
                all.append(contentsOf: missing)
                let whole: [MathItem] = all
                try Self.change("write the formulas put back") { try store.write(whole) }
            }
            try Self.remove(mathURL)
        }
        let marksURL = kept.appendingPathComponent("bookmarks.json")
        if let data = try? Data(contentsOf: marksURL) {
            let were: [Int] = (try? JSONDecoder().decode([Int].self, from: data)) ?? []
            let store = BookmarkStore(folder: folder)
            let now: [Int] = store.load()
            let both: [Int] = Array(Set(now).union(were)).sorted()
            if both != now {
                try Self.change("write the bookmarks put back") { try store.write(both) }
            }
            try Self.remove(marksURL)
        }
        let names: [String] = (try? fm.contentsOfDirectory(atPath: kept.path)) ?? []
        for name in names where name.hasPrefix("qa-") {
            let to = folder.appendingPathComponent(name)
            if fm.fileExists(atPath: to.path) { try Self.remove(to) }
            try Self.move(kept.appendingPathComponent(name), to)
        }
        try Self.remove(kept)
    }
}
