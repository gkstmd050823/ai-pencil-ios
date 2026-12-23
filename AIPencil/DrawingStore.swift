import Foundation
import PencilKit

/// Handwriting on disk: one PencilKit drawing per page, in the document's own folder.
struct DrawingStore {
    let folder: URL

    private func url(page: Int) -> URL {
        folder.appendingPathComponent("ink-\(page).drawing")
    }

    func load(page: Int) -> PKDrawing? {
        let file = url(page: page)
        // (What the disk has refused is newer than what is on it.)
        if let waiting = Unsaved.ink.value(for: file) { return waiting }
        if let data = try? Data(contentsOf: file), let drawing = try? PKDrawing(data: data) { return drawing }
        if FileManager.default.fileExists(atPath: file.path) { Unreadable.found(file) }
        return nil
    }

    /// False when the disk refused it: it is then kept in memory and tried again (see [Unsaved]).
    @discardableResult
    func save(_ drawing: PKDrawing, page: Int) -> Bool {
        Unsaved.ink.save(drawing, to: url(page: page))
    }

    static func write(_ drawing: PKDrawing, to target: URL) throws {
        try Unreadable.beforeWriting(target)
        if drawing.strokes.isEmpty {
            // A page wiped clean leaves no file behind.
            if FileManager.default.fileExists(atPath: target.path) {
                try FileManager.default.removeItem(at: target)
            }
            return
        }
        try drawing.dataRepresentation().write(to: target, options: .atomic)
    }

    /// The file a page's handwriting is kept in.
    func file(page: Int) -> URL {
        url(page: page)
    }
}
