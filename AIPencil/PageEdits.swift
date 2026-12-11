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

    var errorDescription: String? {
        switch self {
        case .lastPage: return "문서에는 쪽이 하나는 남아 있어야 해요."
        case .cannotRewrite: return "이 쪽은 지울 수 없어요. 문서가 암호로 잠겨 있거나 손상됐을 수 있어요."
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
            try? fm.copyItem(at: listURL, to: kept.appendingPathComponent("pages.json"))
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
        DocFile.replaceAdded(listKept, of: pdfURL)

        let map = renumbering(without: goneSet, count: before)
        // Handwriting: the deleted pages' files are kept, the others take their new numbers.
        let drawings = DrawingStore(folder: folder)
        for page in gone {
            let from = drawings.file(page: page)
            if fm.fileExists(atPath: from.path) {
                try? fm.moveItem(at: from, to: kept.appendingPathComponent("ink-\(page).drawing"))
            }
        }
        drawings.renumber(map)
        // Formulas.
        let mathStore = MathStore(folder: folder)
        let formulas = mathStore.load()
        let formulasGone = formulas.filter { goneSet.contains($0.page) }
        if !formulasGone.isEmpty, let data = try? JSONEncoder().encode(formulasGone) {
            try? data.write(to: kept.appendingPathComponent("math.json"), options: .atomic)
        }
        if !formulas.isEmpty {
            var staying: [MathItem] = []
            for var item in formulas where !goneSet.contains(item.page) {
                item.page = map[item.page] ?? item.page
                staying.append(item)
            }
            mathStore.save(staying)
        }
        // Bookmarks.
        let bookmarkStore = BookmarkStore(folder: folder)
        let marked = bookmarkStore.load()
        let markedGone = marked.filter { goneSet.contains($0) }
        if !markedGone.isEmpty, let data = try? JSONEncoder().encode(markedGone) {
            try? data.write(to: kept.appendingPathComponent("bookmarks.json"), options: .atomic)
        }
        if !marked.isEmpty {
            bookmarkStore.save(marked.filter { !goneSet.contains($0) }.map { map[$0] ?? $0 })
        }
        // Questions, each with its files.
        let questionStore = QuestionStore(folder: folder)
        for var question in questionStore.load() {
            if goneSet.contains(question.page) {
                for file in questionStore.files(question.id) where fm.fileExists(atPath: file.path) {
                    try? fm.moveItem(at: file, to: kept.appendingPathComponent(file.lastPathComponent))
                }
            } else if let new = map[question.page], new != question.page {
                question.page = new
                questionStore.save(question)
            }
        }
        DebugLog.write("pages: \(gone.count) deleted of \(before) (\(gone.map { String($0 + 1) }.joined(separator: ", ")))")
        return (gone, before)
    }

    /// Puts back the pages [gone] that [delete] took out of a document that had [before] pages, with
    /// everything that was on them. What has been written on the other pages since stays. False when
    /// there is nothing kept to put back.
    static func restore(pages gone: [Int], before: Int, pdfURL: URL, folder: URL) -> Bool {
        let fm = FileManager.default
        let kept = stash(in: folder)
        guard fm.fileExists(atPath: kept.path) else { return false }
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

        // Every page that stayed goes back to the number it had.
        let goneSet = Set(gone)
        var back: [Int: Int] = [:]
        for (old, new) in renumbering(without: goneSet, count: before) {
            back[new] = old
        }
        let drawings = DrawingStore(folder: folder)
        drawings.renumber(back)
        for page in gone {
            let from = kept.appendingPathComponent("ink-\(page).drawing")
            if fm.fileExists(atPath: from.path) {
                let to = drawings.file(page: page)
                try? fm.removeItem(at: to)
                try? fm.moveItem(at: from, to: to)
            }
        }
        let mathStore = MathStore(folder: folder)
        var formulas: [MathItem] = []
        for var item in mathStore.load() {
            item.page = back[item.page] ?? item.page
            formulas.append(item)
        }
        if let data = try? Data(contentsOf: kept.appendingPathComponent("math.json")),
           let were = try? JSONDecoder().decode([MathItem].self, from: data) {
            formulas.append(contentsOf: were)
        }
        mathStore.save(formulas)
        let bookmarkStore = BookmarkStore(folder: folder)
        var marked = bookmarkStore.load().map { back[$0] ?? $0 }
        if let data = try? Data(contentsOf: kept.appendingPathComponent("bookmarks.json")),
           let were = try? JSONDecoder().decode([Int].self, from: data) {
            marked.append(contentsOf: were)
        }
        bookmarkStore.save(Array(Set(marked)))
        let questionStore = QuestionStore(folder: folder)
        for var question in questionStore.load() {
            if let old = back[question.page], old != question.page {
                question.page = old
                questionStore.save(question)
            }
        }
        let names = (try? fm.contentsOfDirectory(atPath: kept.path)) ?? []
        for name in names where name.hasPrefix("qa-") {
            let to = folder.appendingPathComponent(name)
            try? fm.removeItem(at: to)
            try? fm.moveItem(at: kept.appendingPathComponent(name), to: to)
        }
        try? fm.removeItem(at: kept)
        DebugLog.write("pages: \(gone.count) deleted pages put back, \(before) pages again")
        return true
    }

    /// What is written on page [from] (its handwriting and its formulas), written on page [to] as well.
    static func copyWriting(from: Int, to: Int, folder: URL) {
        let fm = FileManager.default
        let drawings = DrawingStore(folder: folder)
        let ink = drawings.file(page: from)
        if fm.fileExists(atPath: ink.path) {
            let target = drawings.file(page: to)
            try? fm.removeItem(at: target)
            try? fm.copyItem(at: ink, to: target)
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
            mathStore.save(formulas)
        }
    }
}

/// "-pageCheck": a document is made up, pages of it are deleted and put back, and what is on disk is
/// looked at after each step. Every line of the app's notes that begins "page check: " and says FAILED
/// fails the build.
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

    static func run() {
        failed = 0
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("page-check-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let pdfURL = folder.appendingPathComponent("document.pdf")
        do {
            try sample(4).write(to: pdfURL)
            // Five pages: 1, 2, a lined page, 3, 4. Page N has N lines of handwriting; the lined page has 9.
            try DocFile.add(AddedPage(index: 2, paper: .lined, width: 400, height: 560), to: pdfURL)
        } catch {
            note("set up", false, "\(error)")
            DebugLog.write("page check: done, \(failed) failed")
            return
        }
        let drawings = DrawingStore(folder: folder)
        for (page, count) in [(0, 1), (1, 2), (2, 9), (3, 3), (4, 4)] {
            drawings.save(ink(count), page: page)
        }
        BookmarkStore(folder: folder).save([1, 3])
        let questions = QuestionStore(folder: folder)
        let onSecond = Question(page: 1, path: [0, 0, 10, 10], region: [0, 0, 10, 10], model: "check")
        let onFourth = Question(page: 3, path: [0, 0, 10, 10], region: [0, 0, 10, 10], model: "check")
        questions.save(onSecond)
        questions.save(onFourth)
        let mathStore = MathStore(folder: folder)
        mathStore.save([
            MathItem(page: 1, latex: "a", image: "a", x: 0, y: 0, width: 10, height: 10, red: 0, green: 0, blue: 0),
            MathItem(page: 4, latex: "b", image: "b", x: 0, y: 0, width: 10, height: 10, red: 0, green: 0, blue: 0),
        ])
        let madeUp: [String] = pages(pdfURL)
        note("made up", madeUp == ["page 1", "page 2", "lined", "page 3", "page 4"], madeUp.joined(separator: " | "))

        /// The pages of each question and formula, and the bookmarks, as one line.
        func state() -> String {
            let asked: [String] = QuestionStore(folder: folder).load().map { (question: Question) -> String in
                question.id == onSecond.id ? "q2@\(question.page)" : "q4@\(question.page)"
            }.sorted()
            let formulas: [String] = MathStore(folder: folder).load().map { (item: MathItem) -> String in "\(item.latex)@\(item.page)" }.sorted()
            let marked: [String] = BookmarkStore(folder: folder).load().map { (page: Int) -> String in String(page) }
            return (asked + formulas).joined(separator: " ") + " marks " + marked.joined(separator: ",")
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
        DebugLog.write("page check: done, \(failed) failed")
    }
}
