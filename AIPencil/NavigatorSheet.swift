import PDFKit
import SwiftUI

/// A line of a document's table of contents.
private struct OutlineEntry: Identifiable {
    let id = UUID()
    let level: Int
    let label: String
    let page: Int?
}

/// What the list of pages can do to the pages, and what it needs to know for it. The reading screen does
/// the work: it has to put away what it holds of the document first.
struct PageEditor {
    /// Changes whenever the pages have changed, and the small pictures are to be drawn anew.
    var version: UUID
    /// The paper pages are added in without asking; nil when one has to be chosen.
    var paper: PaperKind?
    /// Pages just deleted can be put back.
    var canUndo: Bool
    /// A page of this paper that becomes the page of this number (from zero).
    var add: (Int, PaperKind) -> Void
    var duplicate: ([Int]) -> Void
    var delete: ([Int]) -> Void
    var undo: () -> Void
}

/// Finding one's way about a document: its pages as small pictures, its table of contents, the pages
/// marked to come back to, and a search of its words.
struct NavigatorSheet: View {
    enum Tab: String, CaseIterable, Identifiable {
        case pages, outline, bookmarks, search

        var id: String { rawValue }

        var label: String {
            switch self {
            case .pages: return "쪽"
            case .outline: return "목차"
            case .bookmarks: return "책갈피"
            case .search: return "검색"
            }
        }
    }

    @ObservedObject var controller: ReaderController
    @Binding var bookmarks: [Int]
    /// Nil while reading only: the pages are then looked at and not changed.
    var editor: PageEditor?
    /// Picking pages to copy or delete several at once, and the pages picked.
    @State private var selecting = false
    @State private var picked = Set<Int>()
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab
    @State private var query: String
    @State private var hits: [SearchHit] = []
    @State private var searchedFor = ""
    @State private var outline: [OutlineEntry] = []
    /// The pages have changed since the table of contents was read.
    @State private var outlineStale = false
    /// Draws the small pictures of the pages, from a copy of the document of its own.
    @State private var thumbnails: ThumbnailSource?
    @FocusState private var typing: Bool

    private let columns = [GridItem(.adaptive(minimum: 120, maximum: 170), spacing: 18)]

    init(controller: ReaderController, bookmarks: Binding<[Int]>, editor: PageEditor? = nil, tab: Tab = .pages, query: String = "") {
        self.controller = controller
        _bookmarks = bookmarks
        self.editor = editor
        _tab = State(initialValue: tab)
        _query = State(initialValue: query)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("보기", selection: $tab) {
                    ForEach(Tab.allCases) { item in
                        Text(item.label).tag(item)
                    }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 20)
                .padding(.vertical, 10)
                Divider()
                switch tab {
                case .pages: pages
                case .outline: contents
                case .bookmarks: marked
                case .search: finder
                }
            }
            .navigationTitle("쪽 이동")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("닫기") { dismiss() }
                }
                ToolbarItem(placement: .cancellationAction) {
                    if editor != nil, tab == .pages, controller.pageCount > 0 {
                        Button(selecting ? "완료" : "선택") {
                            selecting.toggle()
                            picked = []
                        }
                    }
                }
            }
        }
        .onChange(of: editor?.version) {
            // The pages are others now: their pictures are drawn from the document as it is.
            thumbnails = controller.pdfURL.map { ThumbnailSource(url: $0) }
            picked = []
            // (What was found and the table of contents say where things were.)
            hits = []
            searchedFor = ""
            outlineStale = true
        }
        .onChange(of: tab) {
            selecting = false
            picked = []
            if outlineStale { readOutline() }
        }
        .onChange(of: controller.pageCount) {
            // (The table of contents was already on show when the pages changed: it is read again once the
            // document has been opened afresh, which is when the number of its pages is known.)
            if outlineStale, tab == .outline { readOutline() }
        }
        .onAppear {
            if thumbnails == nil, let url = controller.pdfURL {
                thumbnails = ThumbnailSource(url: url)
            }
            if outline.isEmpty { readOutline() }
            if tab == .search, !query.isEmpty { find() }
        }
    }

    private func go(_ page: Int) {
        controller.go(toPage: page)
        dismiss()
    }

    private func readOutline() {
        guard let document = controller.document else { return }
        var list: [OutlineEntry] = []
        if let root = document.outlineRoot { Self.flatten(root, level: 0, document: document, into: &list) }
        outline = list
        outlineStale = false
    }

    private static func flatten(_ node: PDFOutline, level: Int, document: PDFDocument, into list: inout [OutlineEntry]) {
        for index in 0..<node.numberOfChildren {
            guard let child = node.child(at: index) else { continue }
            // (A line can lead to a page that is not in the document any more; its number is then no page's.)
            let place = child.destination?.page.map { document.index(for: $0) }
            let page = place.flatMap { (0..<document.pageCount).contains($0) ? $0 : nil }
            list.append(OutlineEntry(level: level, label: child.label ?? "", page: page))
            if level < 6 { flatten(child, level: level + 1, document: document, into: &list) }
        }
    }

    // MARK: pages

    private var pages: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: columns, spacing: 18) {
                    ForEach(0..<controller.pageCount, id: \.self) { index in
                        pageCell(index)
                            .id(index)
                    }
                    if let editor, !selecting {
                        addCell(editor)
                    }
                }
                .padding(20)
            }
            .onAppear {
                proxy.scrollTo(controller.pageIndex, anchor: .center)
            }
        }
        .safeAreaInset(edge: .bottom) {
            if let editor {
                if selecting {
                    pickedBar(editor)
                } else if editor.canUndo {
                    undoBar(editor)
                }
            }
        }
    }

    /// One page of the list. Touched, it is gone to, or (picking pages) picked; held, it offers what can
    /// be done with it.
    @ViewBuilder
    private func pageCell(_ index: Int) -> some View {
        let cell = Button {
            if selecting {
                if picked.contains(index) { picked.remove(index) } else { picked.insert(index) }
            } else {
                go(index)
            }
        } label: {
            PageThumbnail(
                source: thumbnails, index: index,
                current: index == controller.pageIndex, marked: bookmarks.contains(index),
                picked: selecting ? picked.contains(index) : nil
            )
            // (A page that has become another page is drawn anew.)
            .id("\(index) \(editor?.version.uuidString ?? "")")
        }
        .buttonStyle(.plain)
        if let editor, !selecting {
            cell.contextMenu {
                addButtons("앞에 추가", at: index, editor)
                addButtons("뒤에 추가", at: index + 1, editor)
                Button {
                    editor.duplicate([index])
                } label: {
                    Label("복제", systemImage: "plus.square.on.square")
                }
                if controller.pageCount > 1 {
                    Divider()
                    Button(role: .destructive) {
                        editor.delete([index])
                    } label: {
                        Label("삭제", systemImage: "trash")
                    }
                }
            }
        } else {
            cell
        }
    }

    /// Adds a page of the document's paper at once; where no paper has been chosen, offers the papers.
    @ViewBuilder
    private func addButtons(_ title: String, at place: Int, _ editor: PageEditor) -> some View {
        if let paper = editor.paper {
            Button {
                editor.add(place, paper)
            } label: {
                Label(title, systemImage: "plus")
            }
        } else {
            Menu {
                ForEach(PaperKind.allCases) { kind in
                    Button(kind.label) { editor.add(place, kind) }
                }
            } label: {
                Label(title, systemImage: "plus")
            }
        }
    }

    /// After the last page: a page more.
    @ViewBuilder
    private func addCell(_ editor: PageEditor) -> some View {
        let face = VStack(spacing: 6) {
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.primary.opacity(0.25), style: StrokeStyle(lineWidth: 1.2, dash: [5, 4]))
                .aspectRatio(0.72, contentMode: .fit)
                .overlay {
                    Image(systemName: "plus")
                        .font(.system(size: 24, weight: .medium))
                        .foregroundStyle(.secondary)
                }
            Text(" ")
                .font(.caption)
        }
        .contentShape(Rectangle())
        .accessibilityLabel("쪽 추가")
        if let paper = editor.paper {
            Button {
                editor.add(controller.pageCount, paper)
            } label: {
                face
            }
            .buttonStyle(.plain)
        } else {
            Menu {
                ForEach(PaperKind.allCases) { kind in
                    Button(kind.label) { editor.add(controller.pageCount, kind) }
                }
            } label: {
                face
            }
            .buttonStyle(.plain)
        }
    }

    /// Picking pages: what is done with the ones picked.
    private func pickedBar(_ editor: PageEditor) -> some View {
        let chosen = !picked.isEmpty
        let everyPage = picked.count >= controller.pageCount
        return HStack(spacing: 0) {
            Button {
                let pages = picked.sorted()
                selecting = false
                picked = []
                editor.duplicate(pages)
            } label: {
                Label("복제", systemImage: "plus.square.on.square")
                    .frame(maxWidth: .infinity)
            }
            .disabled(!chosen)
            Text(chosen ? "\(picked.count)쪽" : "쪽을 고르세요")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
            Button(role: .destructive) {
                let pages = picked.sorted()
                selecting = false
                picked = []
                editor.delete(pages)
            } label: {
                Label("삭제", systemImage: "trash")
                    .frame(maxWidth: .infinity)
            }
            // (A document keeps at least one page.)
            .disabled(!chosen || everyPage)
        }
        .padding(.vertical, 12)
        .background(.bar)
    }

    private func undoBar(_ editor: PageEditor) -> some View {
        HStack(spacing: 14) {
            Text("쪽을 지웠어요")
                .font(.subheadline)
            Button("되돌리기") {
                editor.undo()
            }
            .font(.subheadline.weight(.semibold))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.08), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.12), radius: 6, y: 2)
        .padding(.bottom, 10)
    }

    // MARK: table of contents

    @ViewBuilder
    private var contents: some View {
        if outline.isEmpty {
            empty("list.bullet.indent", "이 문서에는 목차가 없어요", "목차는 PDF에 들어 있을 때만 보여요.")
        } else {
            List(outline) { entry in
                Button {
                    if let page = entry.page { go(page) }
                } label: {
                    HStack {
                        Text(entry.label)
                            .font(entry.level == 0 ? .body.weight(.semibold) : .body)
                            .foregroundStyle(.primary)
                            .padding(.leading, CGFloat(entry.level) * 18)
                        Spacer(minLength: 12)
                        if let page = entry.page {
                            Text("\(page + 1)")
                                .font(.callout.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .disabled(entry.page == nil)
            }
            .listStyle(.plain)
        }
    }

    // MARK: bookmarks

    @ViewBuilder
    private var marked: some View {
        if bookmarks.isEmpty {
            empty("bookmark", "책갈피가 아직 없어요", "문서 화면의 ⋯ 메뉴에서 \"이 쪽에 책갈피\"를 누르면 여기에 모여요.")
        } else {
            List {
                ForEach(bookmarks.sorted(), id: \.self) { page in
                    Button {
                        go(page)
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "bookmark.fill")
                                .foregroundStyle(.tint)
                            Text("\(page + 1)쪽")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.primary)
                            Text(firstLine(of: page))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            bookmarks.removeAll { $0 == page }
                        } label: {
                            Label("지우기", systemImage: "bookmark.slash")
                        }
                    }
                }
            }
            .listStyle(.plain)
        }
    }

    private func firstLine(of page: Int) -> String {
        let text = controller.document?.page(at: page)?.string ?? ""
        return text.split(whereSeparator: \.isNewline).first.map(String.init) ?? ""
    }

    // MARK: search

    private var finder: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("문서 안에서 찾을 말", text: $query)
                    .focused($typing)
                    .submitLabel(.search)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit(find)
                if !query.isEmpty {
                    Button {
                        query = ""
                        hits = []
                        searchedFor = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityLabel("지우기")
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            if searchedFor.isEmpty {
                empty("text.magnifyingglass", "문서의 글에서 찾아요", "찾을 말을 넣고 키보드의 검색을 누르세요.")
                    .onAppear { if query.isEmpty { typing = true } }
            } else if hits.isEmpty {
                empty("magnifyingglass", "\"\(searchedFor)\"에 맞는 곳이 없어요", "스캔한 문서처럼 글자 정보가 없는 PDF에서는 찾을 수 없어요.")
            } else {
                List {
                    Section("\(hits.count)곳") {
                        ForEach(hits) { hit in
                            Button {
                                controller.show(hit)
                                dismiss()
                            } label: {
                                HStack(alignment: .top, spacing: 12) {
                                    Text("\(hit.page + 1)쪽")
                                        .font(.footnote.weight(.semibold))
                                        .foregroundStyle(.tint)
                                        .frame(minWidth: 44, alignment: .leading)
                                    Text(hit.snippet)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                }
                            }
                        }
                    }
                }
                .listStyle(.plain)
            }
        }
    }

    private func find() {
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return }
        typing = false
        hits = controller.search(words)
        searchedFor = words
    }

    private func empty(_ symbol: String, _ title: String, _ detail: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 34))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.headline)
            Text(detail)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A page as a small picture, with its number under it.
struct PageThumbnail: View {
    let source: ThumbnailSource?
    let index: Int
    let current: Bool
    var marked = false
    /// Picking pages: whether this one is picked. Nil when pages are not being picked.
    var picked: Bool?
    @State private var picture: UIImage?

    var body: some View {
        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                ZStack {
                    Color(uiColor: .secondarySystemBackground)
                    if let picture {
                        Image(uiImage: picture)
                            .resizable()
                            .scaledToFit()
                    }
                }
                if marked {
                    Image(systemName: "bookmark.fill")
                        .font(.system(size: 17))
                        .foregroundStyle(.tint)
                        .padding(.trailing, 8)
                        .offset(y: -2)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let picked {
                    Image(systemName: picked ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 22))
                        .foregroundStyle(picked ? Color.accentColor : Color.secondary)
                        .background(Circle().fill(Color(uiColor: .systemBackground)).padding(2))
                        .padding(7)
                }
            }
            .aspectRatio(0.72, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(current ? Color.accentColor : Color.primary.opacity(0.12), lineWidth: current ? 2.5 : 1))
            .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
            Text("\(index + 1)")
                .font(.caption.weight(current ? .bold : .regular).monospacedDigit())
                .foregroundStyle(current ? Color.accentColor : Color.secondary)
        }
        .task(id: "\(index) \(source == nil)") {
            guard picture == nil, let source else { return }
            // Drawn off the main thread: a grid of pages scrolling by asks for many of these at once.
            // One that has scrolled out of the grid before its turn came is not drawn.
            let wanted = Ticket()
            let number = wanted.current
            picture = await withTaskCancellationHandler {
                await source.picture(of: index, size: CGSize(width: 340, height: 480)) { wanted.current == number }
            } onCancel: {
                wanted.next()
            }
        }
    }
}
