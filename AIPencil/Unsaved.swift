import PencilKit
import SwiftUI

/// Values that go to disk, one file each, and are kept here when the disk refuses them (no room left on the
/// iPad, most likely) until it takes them.
///
/// Until 0.29.1 a refused save was passed over: the writing was on the screen, and gone when the document was
/// closed. It is kept here and not by the page view, so that it outlives the document being closed; whoever
/// reads the file asks here first ([value]).
final class Unwritten<Value> {
    private let write: (Value, URL) throws -> Void
    /// One write at a time, so that a value tried again is never written over a newer one.
    private let writing = NSLock()
    /// Held for the look at [held] alone, never while the disk is at work: the main thread asks too.
    private let guarding = NSLock()
    private var held: [String: (url: URL, value: Value)] = [:]

    init(write: @escaping (Value, URL) throws -> Void) {
        self.write = write
    }

    /// Writes [value], or keeps it when that is refused. True when it is on disk.
    @discardableResult
    func save(_ value: Value, to url: URL) -> Bool {
        writing.lock()
        let done: Bool = put(value, url)
        writing.unlock()
        return done
    }

    /// What [url] should hold and does not yet.
    func value(for url: URL) -> Value? {
        guarding.lock()
        defer { guarding.unlock() }
        return held[url.path]?.value
    }

    var isEmpty: Bool {
        guarding.lock()
        defer { guarding.unlock() }
        return held.isEmpty
    }

    /// Tries again what is kept of the files in [folder], or of all. True when none of it is left.
    @discardableResult
    func retry(in folder: URL? = nil) -> Bool {
        if isEmpty { return true }
        writing.lock()
        defer { writing.unlock() }
        var all = true
        for entry in entries(in: folder) {
            let done: Bool = put(entry.value, entry.url)
            if !done { all = false }
        }
        return all
    }

    /// The document is deleted: nothing of it is wanted any more.
    func forget(in folder: URL) {
        for entry in entries(in: folder) { keep(nil, entry.url) }
    }

    private func entries(in folder: URL?) -> [(url: URL, value: Value)] {
        guarding.lock()
        defer { guarding.unlock() }
        let every = Array(held.values)
        guard let folder else { return every }
        return every.filter { $0.url.deletingLastPathComponent().path == folder.path }
    }

    /// (With [writing] locked.)
    private func put(_ value: Value, _ url: URL) -> Bool {
        do {
            try write(value, url)
            keep(nil, url)
            return true
        } catch {
            // (A document deleted meanwhile has nowhere to write to, and wants nothing written.)
            if !FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path) {
                keep(nil, url)
                return true
            }
            if self.value(for: url) == nil {
                DebugLog.write("unsaved: \(url.lastPathComponent) was refused and is kept in memory (\(error.localizedDescription))")
            }
            keep(value, url)
            return false
        }
    }

    private func keep(_ value: Value?, _ url: URL) {
        guarding.lock()
        let before: Bool = held.isEmpty
        if let value {
            held[url.path] = (url, value)
        } else {
            held.removeValue(forKey: url.path)
        }
        let after: Bool = held.isEmpty
        guarding.unlock()
        if before != after { Unsaved.changed() }
    }
}

/// The handwriting and the formulas the disk has refused.
enum Unsaved {
    static let ink = Unwritten<PKDrawing>(write: { (drawing: PKDrawing, url: URL) in
        try DrawingStore.write(drawing, to: url)
    })
    static let math = Unwritten<[MathItem]>(write: { (items: [MathItem], url: URL) in
        try MathStore(folder: url.deletingLastPathComponent()).write(items)
    })

    static var any: Bool { !ink.isEmpty || !math.isEmpty }

    /// Asked before the pages of a document take other numbers: what is kept is kept under a page's old
    /// number. True when all of the document's writing is on disk.
    static func settle(in folder: URL) -> Bool {
        let first: Bool = ink.retry(in: folder)
        let second: Bool = math.retry(in: folder)
        return first && second
    }

    static func retryAll() {
        ink.retry()
        math.retry()
    }

    static func forget(in folder: URL) {
        ink.forget(in: folder)
        math.forget(in: folder)
    }

    private static let lock = NSLock()
    private static var waiting = false

    /// There is something to try again, or nothing any more: the screen is told, and the trying is seen to.
    static func changed() {
        DispatchQueue.main.async { UnsavedState.shared.on = any }
        retryLater()
    }

    private static func retryLater() {
        guard any else { return }
        lock.lock()
        let already: Bool = waiting
        waiting = true
        lock.unlock()
        if already { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
            lock.lock()
            waiting = false
            lock.unlock()
            retryAll()
            retryLater()
        }
    }
}

/// Files of handwriting or formulas that are there and cannot be read. What is written next on such a page
/// would take the file's place, so a copy of it is made first, under a name of its own.
enum Unreadable {
    private static let lock = NSLock()
    /// The files found so, and whether the copy has been made.
    private static var copied: [String: Bool] = [:]

    static func found(_ url: URL) {
        lock.lock()
        defer { lock.unlock() }
        if copied[url.path] == true { return }
        copied[url.path] = copy(url)
    }

    /// Refuses the write while there is no copy.
    static func beforeWriting(_ url: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let done = copied[url.path] else { return }
        if !done {
            guard copy(url) else { throw CocoaError(.fileWriteUnknown) }
        }
        copied.removeValue(forKey: url.path)
    }

    /// (Named by when the file was last written: read again the next time the app runs, it is not copied again.)
    private static func copy(_ url: URL) -> Bool {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return true }
        let facts: [FileAttributeKey: Any] = (try? fm.attributesOfItem(atPath: url.path)) ?? [:]
        let written: Double = (facts[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let name = "unreadable-\(Int(written))-" + url.lastPathComponent
        let target = url.deletingLastPathComponent().appendingPathComponent(name)
        if fm.fileExists(atPath: target.path) { return true }
        do {
            try fm.copyItem(at: url, to: target)
            DebugLog.write("unsaved: \(url.lastPathComponent) cannot be read; a copy is kept as \(name)")
            return true
        } catch {
            return false
        }
    }
}

/// Whether something is waiting for the disk, for the screen.
final class UnsavedState: ObservableObject {
    static let shared = UnsavedState()
    @Published var on = false
}

/// Said over whatever is on screen for as long as the disk refuses what was written.
struct UnsavedNotice: View {
    @ObservedObject private var state = UnsavedState.shared

    var body: some View {
        if state.on {
            HStack(spacing: 14) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("필기를 저장하지 못하고 있어요")
                        .font(.subheadline.weight(.semibold))
                    Text("아이패드에 남은 공간을 확인해 주세요. 저장될 때까지 앱을 닫지 마세요.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                Button("다시 저장") {
                    DispatchQueue.global(qos: .userInitiated).async { Unsaved.retryAll() }
                }
                .font(.subheadline.weight(.semibold))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
            .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
            // (Clear of the reading screen's top bar and of the tool bar under it.)
            .padding(.top, 126)
            .padding(.horizontal, 16)
        }
    }
}
