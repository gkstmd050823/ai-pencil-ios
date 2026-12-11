import Foundation
import PencilKit

/// Handwriting on disk: one PencilKit drawing per page, in the document's own folder.
struct DrawingStore {
    let folder: URL

    private func url(page: Int) -> URL {
        folder.appendingPathComponent("ink-\(page).drawing")
    }

    func load(page: Int) -> PKDrawing? {
        guard let data = try? Data(contentsOf: url(page: page)) else { return nil }
        return try? PKDrawing(data: data)
    }

    func save(_ drawing: PKDrawing, page: Int) {
        let target = url(page: page)
        if drawing.strokes.isEmpty {
            // A page wiped clean leaves no file behind.
            try? FileManager.default.removeItem(at: target)
            return
        }
        try? drawing.dataRepresentation().write(to: target, options: .atomic)
    }

    /// The file a page's handwriting is kept in.
    func file(page: Int) -> URL {
        url(page: page)
    }

    /// Gives pages new numbers: [map] says, for each page that stays, the number it has from now on.
    /// First aside and then into place, so that no file is moved onto one still waiting to move.
    func renumber(_ map: [Int: Int]) {
        let fm = FileManager.default
        var moving: [(from: URL, to: URL)] = []
        for (old, new) in map where old != new {
            let from = url(page: old)
            guard fm.fileExists(atPath: from.path) else { continue }
            let aside = folder.appendingPathComponent("ink-moving-\(new).drawing")
            try? fm.removeItem(at: aside)
            try? fm.moveItem(at: from, to: aside)
            moving.append((aside, url(page: new)))
        }
        for step in moving {
            try? fm.removeItem(at: step.to)
            try? fm.moveItem(at: step.from, to: step.to)
        }
    }

    /// After [count] pages were inserted at [index] of a document that had [pageCount] pages: the
    /// handwriting of that page and every later one moves that many pages later. From the last page down,
    /// so that no file is moved onto one still waiting to move.
    func shiftPages(from index: Int, pageCount: Int, by count: Int = 1) {
        guard index < pageCount, count > 0 else { return }
        for page in stride(from: pageCount - 1, through: index, by: -1) {
            let from = url(page: page)
            guard FileManager.default.fileExists(atPath: from.path) else { continue }
            let to = url(page: page + count)
            try? FileManager.default.removeItem(at: to)
            try? FileManager.default.moveItem(at: from, to: to)
        }
    }
}
