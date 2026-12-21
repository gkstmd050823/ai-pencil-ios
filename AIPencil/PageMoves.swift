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

    /// For the checks only: how many changes to the disk are made before the work is stopped.
    private static var stopAfter: Int?
    private static var changes = 0
    /// Whether the last change was stopped by the checks before it was done.
    private(set) static var wasStopped = false

    /// For the checks only: the next change is stopped after [count] changes to the disk; nil, not at all.
    static func stop(after count: Int?) {
        stopAfter = count
        changes = 0
        wasStopped = false
    }

    private static func tick() throws {
        guard let limit = stopAfter else { return }
        if changes >= limit { throw Stopped() }
        changes += 1
    }

    private static func move(_ from: URL, _ to: URL) throws {
        try tick()
        try? FileManager.default.moveItem(at: from, to: to)
    }

    private static func remove(_ url: URL) throws {
        try tick()
        try? FileManager.default.removeItem(at: url)
    }

    private static func put(_ data: Data, _ url: URL) throws {
        try tick()
        try? data.write(to: url, options: .atomic)
    }

    private func write(in folder: URL) throws {
        guard let data = try? JSONEncoder().encode(self) else { return }
        try Self.put(data, Self.journal(in: folder))
    }

    // MARK: the changes

    /// Gives pages new numbers: [map] says, for each page that moves, the number it has from now on.
    /// What is written on the pages [gone] is put away first (the folder "removed" is there already);
    /// what was put away of the pages [back] is brought back after.
    static func carryOut(_ map: [Int: Int], gone: [Int] = [], back: [Int] = [], in folder: URL) {
        rescueStrays(in: folder)
        var pairs: [[Int]] = []
        for (old, new) in map where old != new {
            pairs.append([old, new])
        }
        pairs.sort { $0[0] < $1[0] }
        if pairs.isEmpty && gone.isEmpty && back.isEmpty { return }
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
        run(&moves, in: folder, fresh: true)
    }

    /// After [count] pages were put in at [index] of a document that had [pageCount] pages: everything
    /// written on that page and on later ones moves that many pages later.
    static func shift(from index: Int, pageCount: Int, by count: Int = 1, in folder: URL) {
        guard count > 0, index >= 0 else { return }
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
        guard index <= last else { return }
        var map: [Int: Int] = [:]
        for page in index...last {
            map[page] = page + count
        }
        carryOut(map, in: folder)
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

    private static func run(_ moves: inout PageMoves, in folder: URL, fresh: Bool) {
        do {
            if fresh { try moves.write(in: folder) }
            try moves.finish(in: folder)
        } catch {
            // (Only the checks stop it: nothing else here throws.)
            wasStopped = true
        }
    }

    // MARK: the steps

    private mutating func finish(in folder: URL) throws {
        let fm = FileManager.default
        let drawings = DrawingStore(folder: folder)
        let kept = PageEdits.stash(in: folder)
        var map: [Int: Int] = [:]
        for pair in pairs where pair.count == 2 {
            map[pair[0]] = pair[1]
        }
        let goneSet = Set(gone)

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
            try write(in: folder)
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
                try write(in: folder)
            }
        }
        if stage == 2, fm.fileExists(atPath: kept.path) {
            try putBack(folder: folder, kept: kept)
        }
        try Self.remove(Self.journal(in: folder))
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
            try Self.tick()
            store.save(staying)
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
            try Self.tick()
            store.save(staying)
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
                try Self.move(file, kept.appendingPathComponent(file.lastPathComponent))
            }
        }
        for question in store.load() {
            guard let was = questions[question.id.uuidString], let new = map[was] else { continue }
            if question.page == new { continue }
            var placed = question
            placed.page = new
            try Self.tick()
            store.save(placed)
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
                try Self.tick()
                store.save(all)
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
                try Self.tick()
                store.save(both)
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
