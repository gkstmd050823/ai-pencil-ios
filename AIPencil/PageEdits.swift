import Foundation
import PDFKit
import PencilKit

/// Pages that were deleted from a document and can still be put back.
struct PageRemoval: Equatable {
    var doc: UUID
    /// The pages deleted, as they were numbered before (from zero), lowest first.
    var pages: [Int]
    /// How many pages the document had before.
    var countBefore: Int
}

enum PageEditError: LocalizedError {
    case lastPage
    case cannotRewrite
    /// An earlier change of page numbers is still unfinished (see [PageMoves.ready]).
    case unsettled
    /// The disk refuses what was last written on the pages (see [Unsaved.settle]).
    case unsaved

    var errorDescription: String? {
        switch self {
        case .lastPage: return "문서에는 쪽이 하나는 남아 있어야 해요."
        case .cannotRewrite: return "이 쪽은 지울 수 없어요. 문서가 암호로 잠겨 있거나 손상됐을 수 있어요."
        case .unsaved: return "필기를 저장하지 못해 쪽을 바꾸지 않았어요. 아이패드에 남은 공간을 확인해 주세요."
        case .unsettled: return "앞서 쪽 번호를 바꾸던 일이 끝나지 않았어요. 아이패드에 남은 공간을 확인하고 앱을 다시 열어 주세요."
        }
    }
}

/// Deleting pages of a document, and putting them back.
///
/// A page the reader added is on the list kept beside the PDF and is struck off it. A page of the PDF
/// itself is left out of a new file, which is made by copying the other pages as they are written
/// (see [PDFCopy]). What was on a deleted page (its handwriting, its formulas, its bookmark, the
/// questions asked on it) is moved into a folder of its own inside the document's, "removed", with the
/// PDF and the list as they were; from there it can all be put back until pages are next added or deleted.
enum PageEdits {
    static func stash(in folder: URL) -> URL {
        folder.appendingPathComponent("removed", isDirectory: true)
    }

    /// What was kept of the pages last deleted is thrown away: they can no longer be put back.
    static func forget(in folder: URL) {
        // (Still being filled: a deletion that was left halfway needs it to be finished.)
        if PageMoves.unfinished(in: folder) { return }
        try? FileManager.default.removeItem(at: stash(in: folder))
    }

    /// For each page that stays, the number it has once [gone] are out of a document of [count] pages.
    static func renumbering(without gone: Set<Int>, count: Int) -> [Int: Int] {
        var map: [Int: Int] = [:]
        var next = 0
        for old in 0..<max(count, 0) where !gone.contains(old) {
            map[old] = next
            next += 1
        }
        return map
    }

    /// Deletes the pages at [indices] (as shown, counted from zero) and says which went and how many
    /// pages there were. Nothing of the document may be open meanwhile.
    static func delete(_ indices: [Int], pdfURL: URL, folder: URL) throws -> (pages: [Int], before: Int) {
        let fm = FileManager.default
        guard Unsaved.settle(in: folder) else { throw PageEditError.unsaved }
        guard PageMoves.ready(in: folder) else { throw PageEditError.unsettled }
        guard let own = PDFDocument(url: pdfURL)?.pageCount, own > 0 else { throw ImportError.unreadable }
        let list = DocFile.addedPages(of: pdfURL)
        let layout = DocFile.layout(list, ownCount: own)
        let before = layout.count
        let gone = Array(Set(indices.filter { $0 >= 0 && $0 < before })).sorted()
        if gone.isEmpty { return ([], before) }
        guard gone.count < before else { throw PageEditError.lastPage }
        let goneSet = Set(gone)

        // Which of the PDF's own pages stay, and the added pages that stay, each at its new place.
        var ownKept: [Int] = []
        var listKept: [AddedPage] = []
        var ownNumber = 0
        var place = 0
        for (old, which) in layout.enumerated() {
            if !goneSet.contains(old) {
                if let which {
                    var page = list[which]
                    page.index = place
                    listKept.append(page)
                } else {
                    ownKept.append(ownNumber)
                }
                place += 1
            }
            if which == nil { ownNumber += 1 }
        }

        var newPDF: Data?
        if ownKept.isEmpty {
            // A PDF has to have a page: the first of the added pages becomes the file's own.
            let first = listKept.removeFirst()
            newPDF = Paper.data(first.paper, size: CGSize(width: first.width, height: first.height))
        } else if ownKept.count < own {
            do {
                let data = try Data(contentsOf: pdfURL, options: .mappedIfSafe)
                newPDF = try PDFCopy.join([PDFCopy.Part(data: data, pages: ownKept)], keepContents: true)
            } catch {
                DebugLog.write("pages: the file could not be written without the deleted pages (\(error))")
                throw PageEditError.cannotRewrite
            }
            guard let made = newPDF, PDFDocument(data: made)?.pageCount == ownKept.count else { throw PageEditError.cannotRewrite }
        }

        let kept = stash(in: folder)
        try? fm.removeItem(at: kept)
        try fm.createDirectory(at: kept, withIntermediateDirectories: true)
        let listURL = DocFile.listURL(for: pdfURL)
        if fm.fileExists(atPath: listURL.path) {
            do {
                try fm.copyItem(at: listURL, to: kept.appendingPathComponent("pages.json"))
            } catch {
                // (Without it the added pages could not be put back: nothing is deleted.)
                try? fm.removeItem(at: kept)
                throw ImportError.unwritable
            }
        }
        if let newPDF {
            // Written beside the file and then put in its place; the file as it was is kept.
            let beside = pdfURL.deletingLastPathComponent().appendingPathComponent("document.new.pdf")
            do {
                try newPDF.write(to: beside, options: .atomic)
                try fm.moveItem(at: pdfURL, to: kept.appendingPathComponent("document.pdf"))
                try fm.moveItem(at: beside, to: pdfURL)
            } catch {
                try? fm.removeItem(at: beside)
                // (Back as it was, if the file had already been moved away.)
                let moved = kept.appendingPathComponent("document.pdf")
                if !fm.fileExists(atPath: pdfURL.path), fm.fileExists(atPath: moved.path) {
                    try? fm.moveItem(at: moved, to: pdfURL)
                }
                try? fm.removeItem(at: kept)
                throw PageEditError.cannotRewrite
            }
        }
        do {
            try DocFile.replaceAdded(listKept, of: pdfURL)
        } catch {
            // The list as it was goes with the PDF as it was: that one comes back, and nothing is deleted.
            var asBefore = true
            let old = kept.appendingPathComponent("document.pdf")
            if newPDF != nil {
                let beside = pdfURL.deletingLastPathComponent().appendingPathComponent("document.new.pdf")
                do {
                    try fm.moveItem(at: pdfURL, to: beside)
                    try fm.moveItem(at: old, to: pdfURL)
                } catch {
                    asBefore = false
                    if !fm.fileExists(atPath: pdfURL.path) { try? fm.moveItem(at: beside, to: pdfURL) }
                }
                try? fm.removeItem(at: beside)
            }
            if asBefore { try? fm.removeItem(at: kept) }
            DebugLog.write("pages: the list of added pages could not be written (\(error.localizedDescription)); nothing is deleted")
            throw ImportError.unwritable
        }

        // What is written on the deleted pages (handwriting, formulas, bookmarks, the questions asked
        // there) is put away, and what is on the other pages takes their new numbers: as one change, taken
        // up again when the app next starts if it is stopped in the middle (see [PageMoves]).
        let map = renumbering(without: goneSet, count: before)
        PageMoves.carryOut(map, gone: gone, in: folder)
        DebugLog.write("pages: \(gone.count) deleted of \(before) (\(gone.map { String($0 + 1) }.joined(separator: ", ")))")
        return (gone, before)
    }

    /// Puts back the pages [gone] that [delete] took out of a document that had [before] pages, with
    /// everything that was on them. What has been written on the other pages since stays. False when
    /// there is nothing kept to put back.
    static func restore(pages gone: [Int], before: Int, pdfURL: URL, folder: URL) -> Bool {
        let fm = FileManager.default
        let kept = stash(in: folder)
        guard fm.fileExists(atPath: kept.path), Unsaved.settle(in: folder), PageMoves.ready(in: folder) else { return false }
        let oldPDF = kept.appendingPathComponent("document.pdf")
        if fm.fileExists(atPath: oldPDF.path) {
            let aside = pdfURL.deletingLastPathComponent().appendingPathComponent("document.old.pdf")
            try? fm.removeItem(at: aside)
            do {
                try fm.moveItem(at: pdfURL, to: aside)
                try fm.moveItem(at: oldPDF, to: pdfURL)
                try? fm.removeItem(at: aside)
            } catch {
                if !fm.fileExists(atPath: pdfURL.path) { try? fm.moveItem(at: aside, to: pdfURL) }
                return false
            }
        }
        let listURL = DocFile.listURL(for: pdfURL)
        let oldList = kept.appendingPathComponent("pages.json")
        try? fm.removeItem(at: listURL)
        if fm.fileExists(atPath: oldList.path) {
            try? fm.moveItem(at: oldList, to: listURL)
        }

        // Every page that stayed goes back to the number it had, and what was put away comes back onto
        // the pages put back: as one change (see [PageMoves]), which also takes the folder away.
        let goneSet = Set(gone)
        var back: [Int: Int] = [:]
        for (old, new) in renumbering(without: goneSet, count: before) {
            back[new] = old
        }
        PageMoves.carryOut(back, back: gone, in: folder)
        DebugLog.write("pages: \(gone.count) deleted pages put back, \(before) pages again")
        return true
    }

    /// What is written on page [from] (its handwriting and its formulas), written on page [to] as well.
    /// False when the disk refused some of it.
    @discardableResult
    static func copyWriting(from: Int, to: Int, folder: URL) -> Bool {
        var whole = true
        let fm = FileManager.default
        let drawings = DrawingStore(folder: folder)
        let ink = drawings.file(page: from)
        if fm.fileExists(atPath: ink.path) {
            let target = drawings.file(page: to)
            try? fm.removeItem(at: target)
            if (try? fm.copyItem(at: ink, to: target)) == nil { whole = false }
        }
        let mathStore = MathStore(folder: folder)
        var formulas = mathStore.load()
        var copies: [MathItem] = []
        for item in formulas where item.page == from {
            var copy = item
            copy.id = UUID()
            copy.page = to
            // (A picture of its own: a formula that is deleted takes its picture with it.)
            let name = UUID().uuidString
            try? fm.copyItem(at: mathStore.imageURL(item.image), to: mathStore.imageURL(name))
            try? fm.copyItem(at: mathStore.drawingURL(item.image), to: mathStore.drawingURL(name))
            copy.image = name
            copies.append(copy)
        }
        if !copies.isEmpty {
            formulas.append(contentsOf: copies)
            if !mathStore.save(formulas) { whole = false }
        }
        return whole
    }
}

/// "-pageCheck": a document is made up, pages of it are deleted and put back, and what is on disk is
/// looked at after each step. Then the same changes are stopped after every change to the disk in turn
/// and taken up again, as the app does when it starts after being stopped. Every line of the app's notes
/// that begins "page check: " and says FAILED fails the build.
enum PageCheck {
    private static var failed = 0

    private static func note(_ name: String, _ passed: Bool, _ detail: String = "") {
        if !passed { failed += 1 }
        DebugLog.write("page check: \(name) \(passed ? "ok" : "FAILED")\(detail.isEmpty ? "" : " (\(detail))")")
    }

    /// A PDF of [count] pages that say "page 1", "page 2", ...
    private static func sample(_ count: Int) -> Data {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 560)
        return UIGraphicsPDFRenderer(bounds: bounds).pdfData { context in
            for number in 1...count {
                context.beginPage()
                let words = "page \(number)" as NSString
                words.draw(at: CGPoint(x: 40, y: 60), withAttributes: [.font: UIFont.systemFont(ofSize: 28)])
            }
        }
    }

    /// Handwriting of [lines] lines, so that a page's handwriting can be told from another's.
    private static func ink(_ lines: Int) -> PKDrawing {
        var strokes: [PKStroke] = []
        for line in 0..<lines {
            let y = CGFloat(100 + line * 12)
            let points = [
                PKStrokePoint(location: CGPoint(x: 40, y: y), timeOffset: 0, size: CGSize(width: 3, height: 3), opacity: 1, force: 1, azimuth: 0, altitude: 1),
                PKStrokePoint(location: CGPoint(x: 200, y: y), timeOffset: 0.1, size: CGSize(width: 3, height: 3), opacity: 1, force: 1, azimuth: 0, altitude: 1),
            ]
            strokes.append(PKStroke(ink: PKInk(.pen, color: .black), path: PKStrokePath(controlPoints: points, creationDate: Date())))
        }
        return PKDrawing(strokes: strokes)
    }

    /// What the pages say, in order: "page N" for the PDF's own, the paper's name for an added one.
    private static func pages(_ pdfURL: URL) -> [String] {
        guard let document = DocFile.open(pdfURL) else { return [] }
        let added = DocFile.addedPages(of: pdfURL)
        let layout = DocFile.layout(added, ownCount: document.pageCount - added.count)
        var out: [String] = []
        for index in 0..<document.pageCount {
            if index < layout.count, let which = layout[index] {
                out.append(added[which].paper.rawValue)
            } else {
                let text = document.page(at: index)?.string ?? ""
                out.append(text.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        return out
    }

    /// How many lines of handwriting each page has, for pages 0..<count.
    private static func lines(_ folder: URL, _ count: Int) -> [Int] {
        let store = DrawingStore(folder: folder)
        return (0..<count).map { store.load(page: $0)?.strokes.count ?? 0 }
    }

    /// The made-up document, in a folder of its own: five pages (1, 2, a lined page, 3, 4). Page N has N
    /// lines of handwriting and the lined page has 9; the second and fourth pages have a bookmark and a
    /// question each (the second page's with a conversation kept beside it); the second and the last have a formula.
    private static func makeUp(_ onSecond: Question, _ onFourth: Question) -> (folder: URL, pdfURL: URL)? {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("page-check-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let pdfURL = folder.appendingPathComponent("document.pdf")
        do {
            try sample(4).write(to: pdfURL)
            try DocFile.add(AddedPage(index: 2, paper: .lined, width: 400, height: 560), to: pdfURL)
        } catch {
            note("set up", false, "\(error)")
            return nil
        }
        let drawings = DrawingStore(folder: folder)
        for (page, count) in [(0, 1), (1, 2), (2, 9), (3, 3), (4, 4)] {
            drawings.save(ink(count), page: page)
        }
        BookmarkStore(folder: folder).save([1, 3])
        let questions = QuestionStore(folder: folder)
        questions.save(onSecond)
        questions.save(onFourth)
        let said: [[String: Any]] = [["role": "user", "content": "check"]]
        questions.saveMessages(said, for: onSecond.id)
        MathStore(folder: folder).save([
            MathItem(page: 1, latex: "a", image: "a", x: 0, y: 0, width: 10, height: 10, red: 0, green: 0, blue: 0),
            MathItem(page: 4, latex: "b", image: "b", x: 0, y: 0, width: 10, height: 10, red: 0, green: 0, blue: 0),
        ])
        return (folder, pdfURL)
    }

    /// The pages of each question and formula, and the bookmarks, as one line.
    private static func rest(_ folder: URL, _ second: UUID) -> String {
        let asked: [String] = QuestionStore(folder: folder).load().map { (question: Question) -> String in
            question.id == second ? "q2@\(question.page)" : "q4@\(question.page)"
        }.sorted()
        let formulas: [String] = MathStore(folder: folder).load().map { (item: MathItem) -> String in "\(item.latex)@\(item.page)" }.sorted()
        let marked: [String] = BookmarkStore(folder: folder).load().map { (page: Int) -> String in String(page) }
        return (asked + formulas).joined(separator: " ") + " marks " + marked.joined(separator: ",")
    }

    static func run() {
        failed = 0
        let fm = FileManager.default
        let onSecond = Question(page: 1, path: [0, 0, 10, 10], region: [0, 0, 10, 10], model: "check")
        let onFourth = Question(page: 3, path: [0, 0, 10, 10], region: [0, 0, 10, 10], model: "check")
        guard let made = makeUp(onSecond, onFourth) else {
            DebugLog.write("page check: done, \(failed) failed")
            return
        }
        let folder: URL = made.folder
        let pdfURL: URL = made.pdfURL
        let drawings = DrawingStore(folder: folder)
        let madeUp: [String] = pages(pdfURL)
        note("made up", madeUp == ["page 1", "page 2", "lined", "page 3", "page 4"], madeUp.joined(separator: " | "))

        /// The pages of each question and formula, and the bookmarks, as one line.
        func state() -> String {
            rest(folder, onSecond.id)
        }
        let whole = state()
        let allPages: [String] = ["page 1", "page 2", "lined", "page 3", "page 4"]
        let allLines: [Int] = [1, 2, 9, 3, 4]
        /// Everything is as it was made up.
        func asBefore() -> Bool {
            let samePages: Bool = pages(pdfURL) == allPages
            let sameLines: Bool = lines(folder, 5) == allLines
            let sameRest: Bool = state() == whole
            return samePages && sameLines && sameRest
        }

        // One of the file's own pages, with a bookmark, a question and a formula on it.
        do {
            let done = try PageEdits.delete([1], pdfURL: pdfURL, folder: folder)
            let which: Bool = done.pages == [1]
            note("delete an own page: which", which && done.before == 5)
            note("delete an own page: pages", pages(pdfURL) == ["page 1", "lined", "page 3", "page 4"], pages(pdfURL).joined(separator: " | "))
            note("delete an own page: handwriting", lines(folder, 5) == [1, 9, 3, 4, 0], "\(lines(folder, 5))")
            note("delete an own page: the rest", state() == "q4@2 b@3 marks 2", state())
            // Something written since, on what is now the second page.
            drawings.save(ink(7), page: 1)
            let back = PageEdits.restore(pages: done.pages, before: done.before, pdfURL: pdfURL, folder: folder)
            note("put back: done", back)
            note("put back: pages", pages(pdfURL) == allPages, pages(pdfURL).joined(separator: " | "))
            note("put back: handwriting, with what was written since", lines(folder, 5) == [1, 2, 7, 3, 4], "\(lines(folder, 5))")
            note("put back: the rest", state() == whole, state())
            note("put back: nothing kept any more", !fm.fileExists(atPath: PageEdits.stash(in: folder).path))
            drawings.save(ink(9), page: 2)
        } catch {
            note("delete an own page", false, "\(error)")
        }

        // The added page, and two pages at once.
        do {
            let done = try PageEdits.delete([2], pdfURL: pdfURL, folder: folder)
            note("delete an added page: pages", pages(pdfURL) == ["page 1", "page 2", "page 3", "page 4"], pages(pdfURL).joined(separator: " | "))
            note("delete an added page: handwriting", lines(folder, 5) == [1, 2, 3, 4, 0], "\(lines(folder, 5))")
            note("delete an added page: the rest", state() == "q2@1 q4@2 a@1 b@3 marks 1,2", state())
            _ = PageEdits.restore(pages: done.pages, before: done.before, pdfURL: pdfURL, folder: folder)
            note("put back an added page", asBefore(), state())

            let two = try PageEdits.delete([0, 3], pdfURL: pdfURL, folder: folder)
            note("delete two: pages", pages(pdfURL) == ["page 2", "lined", "page 4"], pages(pdfURL).joined(separator: " | "))
            note("delete two: handwriting", lines(folder, 5) == [2, 9, 4, 0, 0], "\(lines(folder, 5))")
            note("delete two: the rest", state() == "q2@0 a@0 b@2 marks 0", state())
            _ = PageEdits.restore(pages: two.pages, before: two.before, pdfURL: pdfURL, folder: folder)
            note("put back two", asBefore(), state())
        } catch {
            note("delete an added page, and two", false, "\(error)")
        }

        // Every page of the file itself: the added page is what is left, as the file's own page.
        do {
            let all = try PageEdits.delete([0, 1, 3, 4], pdfURL: pdfURL, folder: folder)
            let left = DocFile.open(pdfURL)?.pageCount ?? 0
            let noneAdded: Bool = DocFile.addedPages(of: pdfURL).isEmpty
            note("delete all the file's pages: one page left", left == 1 && noneAdded, "\(left) pages")
            note("delete all the file's pages: handwriting", lines(folder, 5) == [9, 0, 0, 0, 0], "\(lines(folder, 5))")
            _ = PageEdits.restore(pages: all.pages, before: all.before, pdfURL: pdfURL, folder: folder)
            note("put back all the file's pages", asBefore(), state())
        } catch {
            note("delete all the file's pages", false, "\(error)")
        }

        // The last page there is cannot be deleted.
        var refused = false
        do {
            _ = try PageEdits.delete([0, 1, 2, 3, 4], pdfURL: pdfURL, folder: folder)
        } catch {
            refused = true
        }
        note("every page at once is refused", refused && pages(pdfURL).count == 5)

        // A copy of a page's writing.
        PageEdits.copyWriting(from: 1, to: 7, folder: folder)
        let copied = MathStore(folder: folder).load().filter { $0.page == 7 }
        let copiedLines: Int = drawings.load(page: 7)?.strokes.count ?? 0
        let copiedFormula: Bool = copied.count == 1 && copied.first?.latex == "a"
        note("copy of a page's writing", copiedLines == 2 && copiedFormula)

        try? fm.removeItem(at: folder)
        stoppedHalfway(onSecond, onFourth, whole: whole)
        refusals(onSecond, onFourth)
        renamed(onSecond, onFourth)
        leftMeanwhile(onSecond, onFourth)
        strays(onSecond, onFourth)
        words(onSecond, onFourth)
        shelf()
        DebugLog.write("page check: done, \(failed) failed")
    }

    // MARK: stopped halfway

    /// Makes the document up, has [prepare] ready it, and then runs [change] stopped after no change to
    /// the disk, after one, after two, and so on until it runs to its end. After each stop the app takes
    /// the change up again as it does when it starts (itself stopped once on the way, and taken up once
    /// more), and [right] says whether the document is as it should be: it is told whether the note of
    /// the change had been written when it was stopped (if not, nothing may have moved). Says how many
    /// stops there were and which of them came out wrong.
    ///
    /// With [failing] the change is not stopped as an app is that is ended: the disk refuses the next
    /// change instead (as it does when it is full). The change must then be left with its note, known
    /// to be unfinished, and finished by being taken up again.
    private static func stops(
        _ onSecond: Question,
        _ onFourth: Question,
        failing: Bool = false,
        prepare: (URL, URL) -> Void,
        change: (URL, URL) -> Void,
        right: (URL, URL, Bool) -> Bool
    ) -> (count: Int, wrong: [Int]) {
        let fm = FileManager.default
        var count = 0
        var wrong: [Int] = []
        for limit in 0..<120 {
            guard let made = makeUp(onSecond, onFourth) else { return (count, [-1]) }
            prepare(made.folder, made.pdfURL)
            PageMoves.stop(after: limit, failing: failing)
            change(made.folder, made.pdfURL)
            let stopped: Bool = PageMoves.wasStopped
            PageMoves.stop(after: nil)
            if !stopped {
                // It ran to its end: every step has had its turn.
                try? fm.removeItem(at: made.folder)
                break
            }
            count += 1
            let noted: Bool = fm.fileExists(atPath: PageMoves.journal(in: made.folder).path)
            // (A change the disk refused is always left with its note, and is known to be unfinished.)
            let told: Bool = !failing || (noted && PageMoves.unfinished(in: made.folder))
            PageMoves.stop(after: 1)
            PageMoves.recover(in: made.folder)
            PageMoves.stop(after: nil)
            PageMoves.recover(in: made.folder)
            let noteGone: Bool = !fm.fileExists(atPath: PageMoves.journal(in: made.folder).path)
            let settled: Bool = !PageMoves.unfinished(in: made.folder)
            let good: Bool = right(made.folder, made.pdfURL, noted)
            if !(noteGone && good && told && settled) { wrong.append(limit) }
            try? fm.removeItem(at: made.folder)
        }
        return (count, wrong)
    }

    private static func stoppedHalfway(_ onSecond: Question, _ onFourth: Question, whole: String) {
        let fm = FileManager.default
        let second: UUID = onSecond.id
        let allLines: [Int] = [1, 2, 9, 3, 4]
        let afterRest = "q4@2 b@3 marks 2"

        // The second page deleted.
        let deletedRight: (URL, URL, Bool) -> Bool = { folder, _, noted in
            let found: [Int] = lines(folder, 5)
            let others: String = rest(folder, second)
            if !noted { return found == allLines && others == whole }
            // (Its question went with it, with the conversation kept beside it.)
            let kept = PageEdits.stash(in: folder)
            let names: [String] = (try? fm.contentsOfDirectory(atPath: kept.path)) ?? []
            let asked: Int = names.filter { $0.hasPrefix("qa-\(second.uuidString)") }.count
            let left: [String] = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
            let behind: Int = left.filter { $0.hasPrefix("qa-\(second.uuidString)") }.count
            return found == [1, 9, 3, 4, 0] && others == afterRest && asked == 2 && behind == 0
        }
        let deleting = stops(onSecond, onFourth, prepare: { _, _ in }, change: { folder, pdfURL in
            _ = try? PageEdits.delete([1], pdfURL: pdfURL, folder: folder)
        }, right: deletedRight)
        let deletingRight: Bool = deleting.count >= 10 && deleting.wrong.isEmpty
        note("deleting, stopped at each of \(deleting.count) steps and taken up again", deletingRight, "wrong after stop \(deleting.wrong)")

        // The same with each change refused by the disk in turn, as a full disk refuses it.
        let refusing = stops(onSecond, onFourth, failing: true, prepare: { _, _ in }, change: { folder, pdfURL in
            _ = try? PageEdits.delete([1], pdfURL: pdfURL, folder: folder)
        }, right: deletedRight)
        let refusingRight: Bool = refusing.count >= 10 && refusing.wrong.isEmpty
        note("deleting, each of \(refusing.count) steps refused by the disk in turn: left with its note, and finished after", refusingRight, "wrong after step \(refusing.wrong)")

        // A change left unfinished is finished before another is begun in the document.
        if let made = makeUp(onSecond, onFourth) {
            PageMoves.stop(after: 4, failing: true)
            _ = try? PageEdits.delete([1], pdfURL: made.pdfURL, folder: made.folder)
            PageMoves.stop(after: nil)
            let left: Bool = PageMoves.unfinished(in: made.folder)
            let ready: Bool = PageMoves.ready(in: made.folder)
            let finished: Bool = deletedRight(made.folder, made.pdfURL, true) && !PageMoves.unfinished(in: made.folder)
            note("a change left unfinished is finished before the next is begun", left && ready && finished)
            try? fm.removeItem(at: made.folder)
        }

        // The page put back, with something written since on what was the second page meanwhile.
        let puttingBack = stops(onSecond, onFourth, prepare: { folder, pdfURL in
            _ = try? PageEdits.delete([1], pdfURL: pdfURL, folder: folder)
            DrawingStore(folder: folder).save(ink(7), page: 1)
        }, change: { folder, pdfURL in
            _ = PageEdits.restore(pages: [1], before: 5, pdfURL: pdfURL, folder: folder)
        }, right: { folder, pdfURL, noted in
            let found: [Int] = lines(folder, 5)
            let others: String = rest(folder, second)
            if !noted { return found == [1, 7, 3, 4, 0] && others == afterRest }
            let allThere: Bool = pages(pdfURL).count == 5
            let nothingKept: Bool = !fm.fileExists(atPath: PageEdits.stash(in: folder).path)
            let talk: Bool = QuestionStore(folder: folder).loadMessages(for: second) != nil
            return found == [1, 2, 7, 3, 4] && others == whole && allThere && nothingKept && talk
        })
        let puttingBackRight: Bool = puttingBack.count >= 10 && puttingBack.wrong.isEmpty
        note("putting back, stopped at each of \(puttingBack.count) steps and taken up again", puttingBackRight, "wrong after stop \(puttingBack.wrong)")

        // Two pages put in after the first: everything from the second page on moves two pages later.
        let shifted = "q2@3 q4@5 a@3 b@6 marks 3,5"
        let puttingIn = stops(onSecond, onFourth, prepare: { _, _ in }, change: { folder, _ in
            PageMoves.shift(from: 1, pageCount: 5, by: 2, in: folder)
        }, right: { folder, _, noted in
            let found: [Int] = lines(folder, 7)
            let others: String = rest(folder, second)
            if !noted { return found == [1, 2, 9, 3, 4, 0, 0] && others == whole }
            return found == [1, 0, 0, 2, 9, 3, 4] && others == shifted
        })
        let puttingInRight: Bool = puttingIn.count >= 10 && puttingIn.wrong.isEmpty
        note("putting pages in, stopped at each of \(puttingIn.count) steps and taken up again", puttingInRight, "wrong after stop \(puttingIn.wrong)")
    }

    // MARK: a disk that refuses

    /// Handwriting and formulas the disk refuses are kept and shown, no page is moved while they are, and they
    /// go to disk when it takes them again. (The folder is closed to writing, which the system refuses as it
    /// does a write to a full disk.)
    private static func refusals(_ onSecond: Question, _ onFourth: Question) {
        let fm = FileManager.default
        func open(_ folder: URL, _ yes: Bool) {
            try? fm.setAttributes([.posixPermissions: yes ? 0o755 : 0o555], ofItemAtPath: folder.path)
        }
        func onDisk(_ folder: URL, _ page: Int) -> Int {
            let file = DrawingStore(folder: folder).file(page: page)
            guard let data = try? Data(contentsOf: file), let drawing = try? PKDrawing(data: data) else { return -1 }
            return drawing.strokes.count
        }
        if let made = makeUp(onSecond, onFourth) {
            let folder: URL = made.folder
            let drawings = DrawingStore(folder: folder)
            let formulas = MathStore(folder: folder)
            let before: [MathItem] = formulas.load()
            open(folder, false)
            let first: Bool = drawings.save(ink(5), page: 0)
            let second: Bool = formulas.save([])
            note("a refused save says so", !first && !second && onDisk(folder, 0) == 1)
            let shown: Bool = DrawingStore(folder: folder).load(page: 0)?.strokes.count == 5 && MathStore(folder: folder).load().isEmpty
            note("what was refused is what is read", shown && Unsaved.any)
            var why = ""
            do {
                _ = try PageEdits.delete([0], pdfURL: made.pdfURL, folder: folder)
            } catch {
                why = error.localizedDescription
            }
            let still: Bool = pages(made.pdfURL).count == 5 && drawings.load(page: 0)?.strokes.count == 5
            note("no page is deleted while writing is refused", why == PageEditError.unsaved.localizedDescription && still, why)
            open(folder, true)
            drawings.save(ink(6), page: 0)
            let settled: Bool = Unsaved.settle(in: folder)
            let whole: Bool = onDisk(folder, 0) == 6 && !fm.fileExists(atPath: folder.appendingPathComponent("math.json").path)
            note("it goes to disk when the disk takes it, the newest of it", settled && whole && !Unsaved.any, "\(onDisk(folder, 0)) lines, \(before.count) formulas before")

            // A document deleted while something of it is refused leaves nothing to be tried again.
            open(folder, false)
            drawings.save(ink(7), page: 0)
            let kept: Bool = Unsaved.any
            open(folder, true)
            try? fm.removeItem(at: folder)
            Unsaved.retryAll()
            note("nothing is kept of a document that is gone", kept && !Unsaved.any && !fm.fileExists(atPath: folder.path))
        }
        // The list of added pages refused, once the PDF has been written: the document is as it was.
        if let made = makeUp(onSecond, onFourth) {
            let folder: URL = made.folder
            let list = DocFile.listURL(for: made.pdfURL)
            let was: [String] = pages(made.pdfURL)
            try? fm.setAttributes([.immutable: true], ofItemAtPath: list.path)
            var refused = false
            do {
                _ = try PageEdits.delete([1], pdfURL: made.pdfURL, folder: folder)
            } catch {
                refused = true
            }
            let same: Bool = pages(made.pdfURL) == was && lines(folder, 5) == [1, 2, 9, 3, 4]
            note("a list that is refused deletes nothing", refused && same, pages(made.pdfURL).joined(separator: " | "))
            try? fm.setAttributes([.immutable: false], ofItemAtPath: list.path)
            try? fm.removeItem(at: folder)
        }
        // A file that cannot be read is copied, once, before it is written over.
        if let made = makeUp(onSecond, onFourth) {
            let folder: URL = made.folder
            let broken = Data("not a drawing".utf8)
            let drawings = DrawingStore(folder: folder)
            try? broken.write(to: drawings.file(page: 1))
            try? broken.write(to: folder.appendingPathComponent("math.json"))
            let nothing: Bool = drawings.load(page: 1) == nil && drawings.load(page: 1) == nil && MathStore(folder: folder).load().isEmpty
            drawings.save(ink(3), page: 1)
            MathStore(folder: folder).save([])
            let names: [String] = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("unreadable-") }
            let whole: Bool = names.allSatisfy { (try? Data(contentsOf: folder.appendingPathComponent($0))) == broken }
            note("a file that cannot be read is copied before it is written over", nothing && names.count == 2 && whole && onDisk(folder, 1) == 3, names.sorted().joined(separator: " "))
            try? fm.removeItem(at: folder)
        }
    }

    /// Two files that cannot be read, one taking the other's name as a page is deleted: each has its copy. And
    /// the list of added pages written beside the one there is, and put in its place.
    private static func renamed(_ onSecond: Question, _ onFourth: Question) {
        let fm = FileManager.default
        guard let made = makeUp(onSecond, onFourth) else { return }
        let folder: URL = made.folder
        let drawings = DrawingStore(folder: folder)
        let one = Data("not a drawing".utf8)
        let other = Data("nor is this one".utf8)
        try? one.write(to: drawings.file(page: 3))
        try? other.write(to: drawings.file(page: 4))
        _ = drawings.load(page: 3)
        _ = try? PageEdits.delete([0], pdfURL: made.pdfURL, folder: folder)
        _ = drawings.load(page: 3)
        drawings.save(ink(2), page: 3)
        let names: [String] = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { $0.hasPrefix("unreadable-") }
        let kept: [Data] = names.compactMap { try? Data(contentsOf: folder.appendingPathComponent($0)) }
        note("a file that takes another's name has a copy of its own", kept.contains(one) && kept.contains(other), names.sorted().joined(separator: " "))

        let list: [AddedPage] = DocFile.addedPages(of: made.pdfURL)
        let staged: URL? = try? DocFile.stage([], of: made.pdfURL)
        let waiting: Bool = !list.isEmpty && DocFile.addedPages(of: made.pdfURL).count == list.count
        let put: Bool = staged.map { DocFile.putStaged($0, of: made.pdfURL) } ?? false
        note("a list written beside is put in place", waiting && put && DocFile.addedPages(of: made.pdfURL).isEmpty)
        try? fm.removeItem(at: folder)
    }

    /// A deletion left halfway is finished though the document was left meanwhile (which forgets the pages
    /// deleted); and one whose note could not be written is finished while the app still runs.
    private static func leftMeanwhile(_ onSecond: Question, _ onFourth: Question) {
        let fm = FileManager.default
        var wrong: [Int] = []
        var halfway = 0
        for limit in 1..<12 {
            guard let made = makeUp(onSecond, onFourth) else { return }
            PageMoves.stop(after: limit, failing: true)
            _ = try? PageEdits.delete([1], pdfURL: made.pdfURL, folder: made.folder)
            PageMoves.stop(after: nil)
            if PageMoves.unfinished(in: made.folder) {
                halfway += 1
                PageEdits.forget(in: made.folder)
                let ready: Bool = PageMoves.ready(in: made.folder)
                let placed: Bool = lines(made.folder, 5) == [1, 9, 3, 4, 0]
                let others: Bool = rest(made.folder, onSecond.id) == "q4@2 b@3 marks 2"
                if !ready || PageMoves.unfinished(in: made.folder) || !placed || !others { wrong.append(limit) }
            }
            try? fm.removeItem(at: made.folder)
        }
        note("a deletion left halfway is finished after the document was left", halfway > 3 && wrong.isEmpty, "\(halfway) halfway, wrong \(wrong)")

        // (Closed to writing before anything is moved: neither the note nor a step can be written.)
        if let made = makeUp(onSecond, onFourth) {
            let folder: URL = made.folder
            try? fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
            let done: Bool = PageMoves.shift(from: 1, pageCount: 5, by: 2, in: folder)
            let left: Bool = PageMoves.unfinished(in: folder) && !PageMoves.ready(in: folder)
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            let ready: Bool = PageMoves.ready(in: folder) && !PageMoves.unfinished(in: folder)
            let moved: Bool = lines(folder, 7) == [1, 0, 0, 2, 9, 3, 4]
            note("a change with no note is finished while the app runs", !done && left && ready && moved, "\(lines(folder, 7))")
            try? fm.removeItem(at: folder)
        }
    }

    // MARK: the shelf's list

    /// The list of documents read when the app starts: one that cannot be read is not taken for an empty
    /// shelf (and written over). A copy of it is kept, what can be read of it is read, and the documents
    /// on no list are found by their folders.
    private static func shelf() {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("shelf-check-\(UUID().uuidString)", isDirectory: true)
        let first = UUID()
        let second = UUID()
        for id in [first, second] {
            let folder = root.appendingPathComponent(id.uuidString, isDirectory: true)
            try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try? sample(1).write(to: folder.appendingPathComponent("document.pdf"))
        }
        let index = root.appendingPathComponent("index.json")
        let one = "{\"id\":\"\(first.uuidString)\",\"title\":\"one\",\"pageCount\":1,\"addedAt\":0}"
        let two = "{\"id\":\"\(second.uuidString)\",\"title\":\"two\",\"pageCount\":1,\"addedAt\":0}"
        let nameless = "{\"id\":\"\(second.uuidString)\",\"pageCount\":1,\"addedAt\":0}"
        let elsewhere = "{\"id\":\"\(first.uuidString)\",\"title\":\"one\",\"pageCount\":1,\"addedAt\":0,\"folder\":\"\(UUID().uuidString)\"}"
        func copies() -> Int {
            let names: [String] = (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
            return names.filter { $0.hasPrefix("index.unreadable-") }.count
        }
        func put(_ words: String) {
            try? Data(words.utf8).write(to: index, options: .atomic)
        }

        put("[" + one + "," + two + "]")
        let whole: Library.Shelf = Library.readShelf(root: root)
        let wholeTitles: [String] = whole.docs.map { $0.title }
        let wholeListed: Bool = wholeTitles == ["one", "two"]
        let wholeUntouched: Bool = !whole.mended && copies() == 0
        note("shelf: a list that can be read is taken as it is", wholeListed && wholeUntouched, wholeTitles.joined(separator: " | "))

        put("[" + one + "," + nameless + "]")
        let part: Library.Shelf = Library.readShelf(root: root)
        let partTitles: [String] = part.docs.map { $0.title }
        let partListed: Bool = partTitles == ["one", "되찾은 문서 1"]
        let partSame: Bool = part.docs.count == 2 && part.docs[1].id == second
        let partMended: Bool = part.mended && part.found == 1
        let partCopied: Bool = copies() == 1
        note("shelf: an entry that cannot be read: the others are kept, and its document is found by its folder", partListed && partSame && partMended && partCopied, partTitles.joined(separator: " | "))

        put("{{{ not a list")
        let none: Library.Shelf = Library.readShelf(root: root)
        let noneIDs: Set<UUID> = Set(none.docs.map { $0.id })
        let wanted: Set<UUID> = [first, second]
        let noneFound: Bool = noneIDs == wanted && none.found == 2
        let noneCopied: Bool = none.mended && copies() >= 1
        note("shelf: a list that cannot be read at all: every document is found by its folder", noneFound && noneCopied, "\(none.docs.count) documents, \(copies()) copies")

        try? fm.removeItem(at: index)
        let gone: Library.Shelf = Library.readShelf(root: root)
        let goneFound: Bool = gone.docs.count == 2 && gone.found == 2
        note("shelf: no list, and documents there: found by their folders", goneFound && gone.mended)

        put("[" + elsewhere + "," + two + "]")
        let lost: Library.Shelf = Library.readShelf(root: root)
        let onShelf: Bool = lost.docs.count == 2 && lost.docs[0].folder == nil
        let lostMended: Bool = lost.mended && lost.found == 0
        note("shelf: a document in a folder that is not there lies on the shelf itself", onShelf && lostMended)

        try? fm.removeItem(at: root)
        let empty: Library.Shelf = Library.readShelf(root: root)
        let nothing: Bool = empty.docs.isEmpty && !empty.mended
        note("shelf: nothing there at all is an empty shelf", nothing)
    }

    /// Handwriting an older version of the app left on its way to a page, with no note of the move.
    private static func strays(_ onSecond: Question, _ onFourth: Question) {
        let fm = FileManager.default
        guard let made = makeUp(onSecond, onFourth) else { return }
        let folder: URL = made.folder
        // One on its way to a page with nothing on it (the eighth), one to a page that has handwriting (the first).
        try? ink(6).dataRepresentation().write(to: folder.appendingPathComponent("ink-moving-7.drawing"))
        try? ink(8).dataRepresentation().write(to: folder.appendingPathComponent("ink-moving-0.drawing"))
        let did: Bool = PageMoves.recover(in: folder)
        let store = DrawingStore(folder: folder)
        let placed: Bool = store.load(page: 7)?.strokes.count == 6
        let untouched: Bool = store.load(page: 0)?.strokes.count == 1
        let names: [String] = (try? fm.contentsOfDirectory(atPath: folder.path)) ?? []
        let apart: Int = names.filter { $0.hasPrefix("stray-") }.count
        let onTheWay: Int = names.filter { $0.hasPrefix("ink-moving-") }.count
        let right: Bool = did && placed && untouched && apart == 1 && onTheWay == 0
        note("handwriting left on its way is put on its page, or kept apart", right, names.sorted().joined(separator: " "))
        try? fm.removeItem(at: folder)
    }

    /// The text kept beside a document is the document's as it is now, also when a page has gone and another
    /// has come, and there are as many pages as before.
    private static func words(_ onSecond: Question, _ onFourth: Question) {
        guard let made = makeUp(onSecond, onFourth) else { return }
        let folder: URL = made.folder
        let pdfURL: URL = made.pdfURL
        func said() -> [String] {
            DocText.load(pdfURL: pdfURL, folder: folder).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        let before: [String] = said()
        let again: [String] = said()
        note("text of the pages", before == ["page 1", "page 2", "", "page 3", "page 4"] && again == before, before.joined(separator: " | "))
        do {
            _ = try PageEdits.delete([1], pdfURL: pdfURL, folder: folder)
            try DocFile.add(AddedPage(index: 0, paper: .blank, width: 400, height: 560), to: pdfURL)
            let after: [String] = said()
            note("text of the pages after one went and one came", after == ["", "page 1", "", "page 3", "page 4"], after.joined(separator: " | "))
        } catch {
            note("text of the pages after one went and one came", false, "\(error)")
        }
        try? FileManager.default.removeItem(at: folder)
    }
}
