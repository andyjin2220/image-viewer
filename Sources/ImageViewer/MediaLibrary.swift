import AppKit
import Foundation

/// Name and extension filter. A plain value so it can be used off the main thread.
struct FileFilter: Sendable, Equatable {
    var text: String
    var extensions: Set<String>

    /// Extensions offered in the filter menu, with the spellings each one covers.
    static let choices: [(ext: String, covers: Set<String>)] = [
        ("png", ["png"]), ("jpg", ["jpg", "jpeg"]), ("gif", ["gif"]), ("psd", ["psd"]),
        ("clip", ["clip"]), ("mp4", ["mp4", "m4v"]), ("mov", ["mov"]), ("webp", ["webp"]),
        ("heic", ["heic", "heif"]), ("tif", ["tif", "tiff"]), ("bmp", ["bmp"]),
    ]

    var trimmedText: String { text.trimmingCharacters(in: .whitespaces) }
    var isActive: Bool { !trimmedText.isEmpty || !extensions.isEmpty }

    func matches(_ item: MediaItem) -> Bool {
        if !extensions.isEmpty {
            let ext = item.url.pathExtension.lowercased()
            let allowed = Self.choices.contains { extensions.contains($0.ext) && $0.covers.contains(ext) }
            if !allowed { return false }
        }
        let query = trimmedText
        if !query.isEmpty, !item.name.localizedCaseInsensitiveContains(query) { return false }
        return true
    }
}

/// A run of files shown as one section of the thumbnail grid.
struct ItemSection: Identifiable, Sendable {
    let id: String
    let title: String
    let range: Range<Int>
}

enum ViewMode {
    case grid
    case single
}

enum BrowseMode: Hashable {
    /// One folder at a time: its subfolders as folder tiles, then its own files. Nothing below is read.
    case folder
    /// Every file in the selected folders and all of their subfolders.
    case all
    /// Only what was ⌘-clicked: those files, plus every file inside the ⌘-clicked folders.
    case picked
}

enum SortKey: String, CaseIterable, Identifiable {
    case name, date, size

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "이름"
        case .date: "수정한 날짜"
        case .size: "크기"
        }
    }
}

enum FolderSortKey: String, CaseIterable, Identifiable {
    case name, date

    var id: String { rawValue }

    var title: String {
        switch self {
        case .name: "이름"
        case .date: "수정한 날짜"
        }
    }
}

/// How to order things. Sent to a background task, so it is a plain value.
struct SortSettings: Sendable, Equatable {
    var folderKey: FolderSortKey
    var folderAscending: Bool
    var fileKey: SortKey
    var fileAscending: Bool
}

/// A folder in the sidebar. Its subfolders are read only when the row is shown.
@MainActor
final class FolderNode: ObservableObject, Identifiable {
    let url: URL
    let isRoot: Bool
    /// nil until read.
    @Published private(set) var children: [FolderNode]?
    private var isLoading = false

    nonisolated var id: URL { url }
    var name: String { url.lastPathComponent }

    init(url: URL, isRoot: Bool) {
        self.url = url
        self.isRoot = isRoot
    }

    func loadChildren() async {
        guard children == nil, !isLoading else { return }
        isLoading = true
        let url = url
        let folders = await Task.detached(priority: .utility) { FileLister.subfolders(of: url) }.value
        children = folders.map { FolderNode(url: $0, isRoot: false) }
        isLoading = false
    }
}

/// The app's state: opened folders, what is shown, the selected file, ⌘-click picks, sorting and zoom.
@MainActor
final class MediaLibrary: ObservableObject {
    /// The grid shows this many more files each time you scroll near the end,
    /// so a folder with tens of thousands of files never builds them all at once.
    static let pageSize = 300

    @Published private(set) var rootFolders: [URL] = []
    @Published private(set) var rootNodes: [FolderNode] = []

    @Published var browseMode: BrowseMode = .folder {
        willSet { if newValue != browseMode { leavingPlace() } }
        didSet { if browseMode != oldValue { browseModeChanged() } }
    }

    /// Folder shown in folder mode; nil shows the opened folders themselves.
    @Published private(set) var currentFolder: URL?
    /// Folder tiles shown in folder mode, sorted.
    @Published private(set) var subfolders: [URL] = []

    /// Files in the current view, sorted. The single view moves through all of these.
    @Published private(set) var items: [MediaItem] = []
    /// How many of `items` the grid shows so far.
    @Published private(set) var displayLimit = MediaLibrary.pageSize
    /// Sections covering the shown part of `items`.
    @Published private(set) var sections: [ItemSection] = []
    @Published private(set) var isLoading = false

    /// Folders highlighted in the sidebar. In "all" mode, these are the folders gathered (empty = all).
    @Published private(set) var selectedFolders: Set<URL> = []

    /// ⌘-clicked files and folders. They stay picked while you move between folders.
    @Published private(set) var pickedFiles: [URL: MediaItem] = [:]
    @Published private(set) var pickedFolders: Set<URL> = []

    @Published var sort: SortSettings {
        didSet {
            guard sort != oldValue else { return }
            saveSort()
            subfolders = Self.sortedFolders(rawSubfolders, sort)
            rebuild(keepingCurrent: true)
        }
    }

    /// Shows only files whose name contains this text (any case).
    @Published var filterText = "" {
        didSet { if filterText != oldValue { rebuild(keepingCurrent: true) } }
    }

    /// Shows only these extensions (empty = all). "jpg" also covers "jpeg", "tif" covers "tiff", "heic" covers "heif".
    @Published var filterExtensions: Set<String> = [] {
        didSet { if filterExtensions != oldValue { rebuild(keepingCurrent: true) } }
    }

    var filter: FileFilter { FileFilter(text: filterText, extensions: filterExtensions) }
    var isFiltering: Bool { filter.isActive }

    func toggleFilterExtension(_ ext: String) {
        if filterExtensions.contains(ext) { filterExtensions.remove(ext) } else { filterExtensions.insert(ext) }
    }

    func clearFilter() {
        filterText = ""
        filterExtensions = []
    }

    /// In folder mode, gathers the filtered files from this folder and all of its subfolders.
    func gatherFilteredFromHere() {
        if let folder = currentFolder { selectedFolders = [folder] } else { selectedFolders = [] }
        browseMode = .all
    }

    @Published var viewMode: ViewMode = .grid {
        didSet {
            if viewMode == .grid {
                immersive = false
                stopSlideshow()
            } else {
                focusedFolder = nil
                peekFolder = nil
            }
        }
    }

    /// "Image only": hides the sidebar, toolbar and bars so the picture fills the window.
    /// Turned on automatically in full screen.
    @Published var immersive = false

    @Published var currentIndex: Int = 0 {
        didSet {
            if currentIndex != oldValue { zoom = nil }
            ensureDisplayed(currentIndex)
        }
    }

    /// A folder tile chosen in the grid (by click or arrow keys). While set, it is the selection instead of `current`.
    @Published private(set) var focusedFolder: URL?
    /// Bumped when the grid should scroll the selection into the middle (after opening a folder or a flag).
    @Published private(set) var scrollRequest = 0
    /// Folder tile whose contents preview is showing (mouse resting on it).
    @Published var peekFolder: URL?

    /// nil means "fit to window"; otherwise 1.0 is actual pixel size.
    @Published var zoom: CGFloat?
    /// Scale that fits the current image in the window. Kept up to date by the view.
    @Published var fitScale: CGFloat = 1
    /// Number of thumbnail columns, kept up to date by the grid so ↑/↓ can move by rows.
    var gridColumns: Int = 1

    /// Files as read, before sorting.
    private var rawItems: [MediaItem] = []
    private var rawSubfolders: [FolderEntry] = []
    private var loadTask: Task<Void, Never>?
    private var arrangeGeneration = 0
    private var openSingleWhenReady = false
    private var previewCache: [URL: FolderPreview] = [:]
    private var peekCache: [URL: FolderPeek] = [:]

    private static let savedFoldersKey = "savedFolders"
    private static let sortKey = "sortSettings.v2"

    init() {
        sort = Self.loadSort()
        let interval = UserDefaults.standard.double(forKey: Self.slideshowIntervalKey)
        slideshowInterval = interval > 0 ? interval : 3
        // The app opens at the top of the opened folders. Where you were last time is shown with flags instead.
        flags = Self.loadFlags()
        flaggedFiles = Set(flags.map { $0.file.standardizedFileURL.path })
        saveFlags()
        setRoots(Self.restoreSavedFolders())
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.leavingPlace() }
        }
    }

    var current: MediaItem? {
        items.indices.contains(currentIndex) ? items[currentIndex] : nil
    }

    var effectiveZoom: CGFloat { zoom ?? fitScale }

    var canGoUp: Bool { browseMode == .folder && currentFolder != nil }

    var hasPicks: Bool { !pickedFiles.isEmpty || !pickedFolders.isEmpty }

    // MARK: Opened folders

    func chooseFolders() {
        guard let urls = pickFolders(prompt: "열기") else { return }
        setRoots(urls)
    }

    func addFolders() {
        guard let urls = pickFolders(prompt: "추가") else { return }
        add(folders: urls)
    }

    func add(folders: [URL]) {
        setRoots(rootFolders + folders)
    }

    func removeRoot(_ url: URL) {
        removeRoots([url])
    }

    func removeRoots(_ urls: Set<URL>) {
        let paths = Set(urls.map(\.standardizedFileURL.path))
        setRoots(rootFolders.filter { !paths.contains($0.standardizedFileURL.path) })
    }

    func closeAllFolders() {
        setRoots([])
    }

    /// Opened folders among the sidebar selection (only those can be removed from the list).
    var selectedRoots: Set<URL> {
        Set(selectedFolders.filter { rootFolders.contains($0) })
    }

    private func pickFolders(prompt: String) -> [URL]? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = prompt
        panel.message = "볼 폴더를 고르세요. ⌘를 누른 채 클릭하면 여러 개를 고를 수 있어요."
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return nil }
        return panel.urls
    }

    private func setRoots(_ folders: [URL]) {
        var unique: [URL] = []
        for folder in folders.map(FileLister.normalized) where !unique.contains(folder) {
            unique.append(folder)
        }
        rootFolders = unique
        saveFolders(unique)

        let existing = Dictionary(uniqueKeysWithValues: rootNodes.map { ($0.url, $0) })
        rootNodes = unique.map { existing[$0] ?? FolderNode(url: $0, isRoot: true) }

        // Forget places and picks that are no longer under an opened folder.
        if let folder = currentFolder, !isUnderRoot(folder) { currentFolder = nil }
        selectedFolders = selectedFolders.filter(isUnderRoot)
        pickedFolders = pickedFolders.filter(isUnderRoot)
        pickedFiles = pickedFiles.filter { isUnderRoot($0.key) }
        previewCache = [:]
        peekCache = [:]
        if browseMode == .picked, !hasPicks {
            browseMode = .folder   // its didSet reloads
            return
        }
        refresh()
    }

    private func isUnderRoot(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return rootFolders.contains { FileLister.isSameOrInside(path, $0.standardizedFileURL.path) }
    }

    /// The opened folder that contains this folder (the deepest one, if they nest).
    private func root(for folder: URL) -> URL {
        let path = folder.standardizedFileURL.path
        return rootFolders
            .filter { FileLister.isSameOrInside(path, $0.standardizedFileURL.path) }
            .max { $0.path.count < $1.path.count } ?? folder
    }

    /// Saved as bookmarks, so they still open after being renamed or moved.
    private func saveFolders(_ folders: [URL]) {
        let bookmarks = folders.compactMap { try? $0.bookmarkData() }
        UserDefaults.standard.set(bookmarks, forKey: Self.savedFoldersKey)
    }

    private static func restoreSavedFolders() -> [URL] {
        guard let bookmarks = UserDefaults.standard.array(forKey: savedFoldersKey) as? [Data] else { return [] }
        return bookmarks.compactMap { data in
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &stale) else { return nil }
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return nil }
            return url
        }
    }

    private func saveSort() {
        let values: [String: Any] = [
            "folderKey": sort.folderKey.rawValue,
            "folderAscending": sort.folderAscending,
            "fileKey": sort.fileKey.rawValue,
            "fileAscending": sort.fileAscending,
        ]
        UserDefaults.standard.set(values, forKey: Self.sortKey)
    }

    private static func loadSort() -> SortSettings {
        let values = UserDefaults.standard.dictionary(forKey: sortKey) ?? [:]
        return SortSettings(
            folderKey: (values["folderKey"] as? String).flatMap(FolderSortKey.init(rawValue:)) ?? .name,
            folderAscending: values["folderAscending"] as? Bool ?? true,
            fileKey: (values["fileKey"] as? String).flatMap(SortKey.init(rawValue:)) ?? .name,
            fileAscending: values["fileAscending"] as? Bool ?? true
        )
    }

    // MARK: Sidebar and folder navigation

    /// A click on a sidebar folder. ⌘-click adds or removes it from the selection;
    /// selecting more than one folder gathers all of their files.
    func sidebarClick(_ url: URL, toggle: Bool) {
        leavingPlace()
        if toggle {
            if selectedFolders.contains(url) { selectedFolders.remove(url) } else { selectedFolders.insert(url) }
        } else {
            selectedFolders = [url]
        }

        if selectedFolders.count > 1 {
            if browseMode != .all { browseMode = .all } else { refresh() }
        } else if browseMode == .all {
            refresh()
        } else {
            currentFolder = selectedFolders.first
            if browseMode != .folder { browseMode = .folder } else { refresh() }
        }
    }

    /// Clears the sidebar selection: the opened folders (folder mode) or everything (all mode).
    func showEverything() {
        leavingPlace()
        selectedFolders = []
        currentFolder = nil
        if browseMode == .picked { browseMode = .folder } else { refresh() }
    }

    /// Opens a folder tile.
    func enter(_ folder: URL) {
        leavingPlace()
        peekFolder = nil
        currentFolder = folder
        selectedFolders = [folder]
        if browseMode != .folder { browseMode = .folder } else { refresh() }
    }

    /// Goes to the parent folder, with the folder you came from selected.
    func goUp() {
        guard browseMode == .folder, let folder = currentFolder else { return }
        leavingPlace()
        pendingSpot = .folder(folder)
        if rootFolders.contains(folder) {
            currentFolder = nil
            selectedFolders = []
        } else {
            let parent = FileLister.normalized(folder.deletingLastPathComponent())
            currentFolder = parent
            selectedFolders = [parent]
        }
        refresh()
    }

    private func browseModeChanged() {
        if browseMode == .folder {
            if selectedFolders.count == 1 {
                currentFolder = selectedFolders.first
            } else {
                selectedFolders = currentFolder.map { [$0] } ?? []
            }
        }
        refresh()
    }

    func refresh() {
        leavingPlace()
        movedHere = false
        arrivingKey = placeKey
        if pendingSpot == nil { pendingSpot = placeMemory[placeKey] }
        peekFolder = nil
        loadTask?.cancel()
        arrangeGeneration += 1
        viewMode = .grid
        displayLimit = Self.pageSize
        switch browseMode {
        case .folder:
            loadFolder()
        case .all:
            subfolders = []
            rawSubfolders = []
            let scope = selectedFolders.isEmpty ? rootFolders : Array(selectedFolders)
            gather(folders: scope, files: [])
        case .picked:
            subfolders = []
            rawSubfolders = []
            gather(folders: Array(pickedFolders), files: Array(pickedFiles.values))
        }
    }

    /// Reads just the one folder being looked at.
    private func loadFolder() {
        guard let folder = currentFolder else {
            rawSubfolders = rootFolders.map { FolderEntry(url: $0, modified: FileLister.modifiedDate(of: $0)) }
            subfolders = Self.sortedFolders(rawSubfolders, sort)
            rawItems = []
            isLoading = false
            rebuild(keepingCurrent: false)
            return
        }
        let root = root(for: folder)
        isLoading = true
        loadTask = Task {
            let (folders, files) = await Task.detached(priority: .userInitiated) {
                FileLister.list(folder, root: root)
            }.value
            guard !Task.isCancelled else { return }
            rawSubfolders = folders
            subfolders = Self.sortedFolders(folders, sort)
            rawItems = files
            isLoading = false
            rebuild(keepingCurrent: false)
        }
    }

    /// Reads folders and everything below them (plus some single files), showing files as they are found.
    /// While reading, new files are added at the end; they are sorted once, in the background, when reading ends.
    private func gather(folders: [URL], files: [MediaItem]) {
        rawItems = files
        items = filter.isActive ? files.filter(filter.matches) : files
        currentIndex = 0
        focusedFolder = nil
        updateSections()

        let targets = folders
            .sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
            .map { ScanTarget(folder: $0, root: root(for: $0)) }
        guard !targets.isEmpty else {
            isLoading = false
            rebuild(keepingCurrent: false)
            return
        }

        isLoading = true
        let skip = Set(files.map { $0.url.standardizedFileURL.path })
        loadTask = Task {
            for await batch in FileLister.scan(targets, skipping: skip) {
                guard !Task.isCancelled else { return }
                rawItems += batch
                items += filter.isActive ? batch.filter(filter.matches) : batch
                updateSections()
                openSingleIfRequested()
            }
            guard !Task.isCancelled else { return }
            isLoading = false
            rebuild(keepingCurrent: true)
        }
    }

    /// Folder tile preview, read once per folder.
    func preview(for folder: URL) async -> FolderPreview {
        if let cached = previewCache[folder] { return cached }
        let preview = await Task.detached(priority: .utility) { FileLister.preview(of: folder) }.value
        previewCache[folder] = preview
        return preview
    }

    /// What the hover preview of a folder tile shows, read once per folder.
    func peek(for folder: URL) async -> FolderPeek {
        if let cached = peekCache[folder] { return cached }
        let peek = await Task.detached(priority: .userInitiated) { FileLister.peek(of: folder) }.value
        peekCache[folder] = peek
        return peek
    }

    // MARK: ⌘-click picks

    func isPicked(_ url: URL) -> Bool {
        pickedFolders.contains(url) || pickedFiles[url] != nil
    }

    func togglePick(_ item: MediaItem) {
        if pickedFiles[item.url] != nil { pickedFiles[item.url] = nil } else { pickedFiles[item.url] = item }
    }

    func togglePick(folder: URL) {
        if pickedFolders.contains(folder) { pickedFolders.remove(folder) } else { pickedFolders.insert(folder) }
    }

    func clearPicks() {
        pickedFiles = [:]
        pickedFolders = []
        if browseMode == .picked { browseMode = .folder }
    }

    /// Gathers everything picked and opens it in the single view.
    func openPicked() {
        guard hasPicks else { return }
        openSingleWhenReady = true
        if browseMode != .picked { browseMode = .picked } else { refresh() }
        openSingleIfRequested()
    }

    private func openSingleIfRequested() {
        guard openSingleWhenReady, !items.isEmpty else { return }
        openSingleWhenReady = false
        currentIndex = 0
        viewMode = .single
    }

    // MARK: Sorting, paging and sections

    private var groupsByFolder: Bool { browseMode != .folder }

    /// Sorts in the background; only the finished order is handed to the views.
    private func rebuild(keepingCurrent: Bool) {
        arrangeGeneration += 1
        let generation = arrangeGeneration
        let keepID = keepingCurrent ? current?.id : nil
        let input = rawItems
        let settings = sort
        let group = groupsByFolder
        let filter = self.filter
        Task {
            let sorted = await Task.detached(priority: .userInitiated) {
                MediaLibrary.arrange(filter.isActive ? input.filter(filter.matches) : input, settings, groupByFolder: group)
            }.value
            guard generation == arrangeGeneration else { return }
            items = sorted
            if let keepID, let index = items.firstIndex(where: { $0.id == keepID }) {
                if index != currentIndex { currentIndex = index }
            } else {
                currentIndex = 0
            }
            if !keepingCurrent { focusedFolder = nil }
            if let folder = focusedFolder, !subfolders.contains(folder) { focusedFolder = nil }
            updateSections()
            arrived()
            openSingleIfRequested()
            if items.isEmpty { viewMode = .grid }
        }
    }

    nonisolated static func sortedFolders(_ folders: [FolderEntry], _ settings: SortSettings) -> [URL] {
        folders.sorted { a, b in
            let order: ComparisonResult
            switch settings.folderKey {
            case .name: order = a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent)
            case .date: order = compare(a.modified, b.modified)
            }
            if order == .orderedSame {
                return a.url.lastPathComponent.localizedStandardCompare(b.url.lastPathComponent) == .orderedAscending
            }
            return settings.folderAscending ? order == .orderedAscending : order == .orderedDescending
        }
        .map(\.url)
    }

    /// Orders folders by the folder setting and files inside each folder by the file setting.
    nonisolated static func arrange(_ items: [MediaItem], _ settings: SortSettings, groupByFolder: Bool) -> [MediaItem] {
        guard groupByFolder else { return sortedFiles(items, settings) }

        let groups = Dictionary(grouping: items, by: \.folder)
        let folders = groups.keys.map { folder in
            FolderEntry(
                url: folder,
                modified: settings.folderKey == .date ? FileLister.modifiedDate(of: folder) : .distantPast
            )
        }
        let orderedFolders: [URL]
        if settings.folderKey == .name {
            // Full path, so subfolders follow their parent folder.
            orderedFolders = folders.map(\.url).sorted {
                let order = $0.path.localizedStandardCompare($1.path)
                return settings.folderAscending ? order == .orderedAscending : order == .orderedDescending
            }
        } else {
            orderedFolders = sortedFolders(folders, settings)
        }

        var result: [MediaItem] = []
        result.reserveCapacity(items.count)
        for folder in orderedFolders {
            result += sortedFiles(groups[folder] ?? [], settings)
        }
        return result
    }

    nonisolated static func sortedFiles(_ items: [MediaItem], _ settings: SortSettings) -> [MediaItem] {
        items.sorted { a, b in
            let order: ComparisonResult
            switch settings.fileKey {
            case .name: order = a.name.localizedStandardCompare(b.name)
            case .date: order = compare(a.modified, b.modified)
            case .size: order = compare(a.size, b.size)
            }
            if order == .orderedSame {
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            return settings.fileAscending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    nonisolated private static func compare<T: Comparable>(_ a: T, _ b: T) -> ComparisonResult {
        a == b ? .orderedSame : (a < b ? .orderedAscending : .orderedDescending)
    }

    /// Called by the grid when its last rows come into view.
    func showMore() {
        guard displayLimit < items.count else { return }
        displayLimit += Self.pageSize
        updateSections()
    }

    /// Makes sure the grid includes this file (e.g. after moving far ahead in the single view).
    private func ensureDisplayed(_ index: Int) {
        guard index >= displayLimit else { return }
        displayLimit = (index / Self.pageSize + 2) * Self.pageSize
        updateSections()
    }

    private func updateSections() {
        let shown = min(displayLimit, items.count)
        guard shown > 0 else {
            sections = []
            return
        }
        guard groupsByFolder else {
            sections = [ItemSection(id: "files", title: "사진", range: 0..<shown)]
            return
        }
        var result: [ItemSection] = []
        var start = 0
        while start < shown {
            let folder = items[start].folder
            var end = start + 1
            while end < shown, items[end].folder == folder { end += 1 }
            result.append(ItemSection(
                id: "\(folder.path)#\(start)",
                title: FileLister.displayPath(of: folder, under: items[start].root),
                range: start..<end
            ))
            start = end
        }
        sections = result
    }

    /// Where the grid is, for the path bar in folder mode.
    var locationTitle: String {
        guard let folder = currentFolder else { return "열린 폴더" }
        return FileLister.displayPath(of: folder, under: root(for: folder))
    }

    // MARK: Navigation

    func select(_ index: Int) {
        guard items.indices.contains(index) else { return }
        focusedFolder = nil
        currentIndex = index
        movedHere = true
    }

    /// Selects a folder tile (click or arrow keys). Double-click, Return or ⌘↓ goes into it.
    func focus(folder: URL) {
        guard subfolders.contains(folder) else { return }
        focusedFolder = folder
        movedHere = true
    }

    func open(_ index: Int) {
        select(index)
        if current != nil { viewMode = .single }
    }

    func next() {
        guard !items.isEmpty else { return }
        select((currentIndex + 1) % items.count)
    }

    func previous() {
        guard !items.isEmpty else { return }
        select((currentIndex - 1 + items.count) % items.count)
    }

    func moveBy(_ offset: Int) {
        guard !items.isEmpty else { return }
        select(min(max(currentIndex + offset, 0), items.count - 1))
    }

    func first() {
        if viewMode == .grid, let folder = gridFolders.first { focus(folder: folder) } else { select(0) }
    }

    func last() {
        if items.isEmpty, let folder = gridFolders.last { focus(folder: folder) } else { select(items.count - 1) }
    }

    func toggleViewMode() {
        if viewMode == .grid, let folder = focusedFolder { return enter(folder) }
        guard current != nil else { return }
        viewMode = viewMode == .grid ? .single : .grid
    }

    /// Folder tiles in the grid, which arrow keys move through before the files.
    private var gridFolders: [URL] { browseMode == .folder ? subfolders : [] }

    /// Arrow keys in the grid. Folder tiles come first, then files; ↑/↓ move by rows,
    /// crossing between the folder rows and the file rows in the same column.
    private func gridStep(dx: Int, dy: Int) {
        let folders = gridFolders
        let fileCount = items.count
        let columns = max(1, gridColumns)
        let folderIndex = focusedFolder.flatMap { folders.firstIndex(of: $0) }

        if dx != 0 {
            // Left and right go through everything in order: folders, then files.
            let total = folders.count + fileCount
            guard total > 0 else { return }
            let position = folderIndex ?? (folders.count + currentIndex)
            let target = (position + dx + total) % total
            if target < folders.count { focus(folder: folders[target]) } else { select(target - folders.count) }
            return
        }

        if let index = folderIndex {
            let lastRow = (folders.count - 1) / columns
            if dy > 0 {
                if index + columns < folders.count {
                    focus(folder: folders[index + columns])
                } else if index / columns < lastRow {
                    focus(folder: folders[folders.count - 1])
                } else if fileCount > 0 {
                    select(min(index % columns, fileCount - 1))
                }
            } else if index >= columns {
                focus(folder: folders[index - columns])
            }
        } else if dy < 0, currentIndex < columns, !folders.isEmpty {
            let lastRowStart = ((folders.count - 1) / columns) * columns
            focus(folder: folders[min(lastRowStart + currentIndex, folders.count - 1)])
        } else if fileCount > 0 {
            moveBy(dy * columns)
        } else if let folder = folders.first {
            focus(folder: folder)
        }
    }

    // MARK: Remembering where you were in each place

    /// What is selected in the grid: a folder tile or a file.
    enum Spot: Equatable {
        case folder(URL)
        case file(URL)
    }

    /// The selection last seen in each place (mode + folder), so ⌘↑, Esc and going back land where you were.
    private var placeMemory: [String: Spot] = [:]
    /// The selection to restore once the place being opened has been read.
    private var pendingSpot: Spot?
    /// The place on screen, once it has been read.
    private var loadedPlaceKey: String?
    /// The place being read.
    private var arrivingKey: String?
    /// Whether you moved the selection yourself since arriving. Only then does leaving plant a flag.
    private var movedHere = false

    private var placeKey: String {
        switch browseMode {
        case .folder: "folder|" + (currentFolder?.standardizedFileURL.path ?? "")
        case .all: "all|" + selectedFolders.map(\.path).sorted().joined(separator: "|")
        case .picked: "picked"
        }
    }

    private var currentSpot: Spot? {
        if let folder = focusedFolder { return .folder(folder) }
        return current.map { .file($0.url) }
    }

    /// Called before the place changes: remembers the selection there and plants a flag on the file you were on.
    private func leavingPlace() {
        guard let key = loadedPlaceKey else { return }
        loadedPlaceKey = nil
        if let spot = currentSpot { placeMemory[key] = spot }
        if movedHere, let item = current { plantFlag(at: item) }
        movedHere = false
    }

    /// Called when the place being opened has been read: restores its selection and scrolls to it.
    private func arrived() {
        guard let key = arrivingKey else { return }
        arrivingKey = nil
        loadedPlaceKey = key

        let spot = pendingSpot
        pendingSpot = nil
        switch spot {
        case .folder(let url):
            if subfolders.contains(url) { focusedFolder = url }
        case .file(let url):
            let path = url.standardizedFileURL.path
            if let index = items.firstIndex(where: { $0.url.standardizedFileURL.path == path }) {
                focusedFolder = nil
                currentIndex = index
            }
        case nil:
            break
        }
        // A new folder starts on its first tile, at the top, rather than on the first file below the folders.
        if spot == nil || currentSpot != spot, focusedFolder == nil, currentIndex == 0, let folder = gridFolders.first {
            focusedFolder = folder
        }
        scrollRequest += 1
    }

    // MARK: Flags (where you left off)

    /// The file you were on when you last left each folder. Shown as flags on the folder tiles,
    /// the sidebar and the thumbnail, and listed in the flag menu, so you can go back when you like.
    @Published private(set) var flags: [PlaceFlag] = [] {
        didSet {
            flaggedFiles = Set(flags.map { $0.file.standardizedFileURL.path })
            saveFlags()
        }
    }
    private var flaggedFiles: Set<String> = []
    static let maxFlags = 20
    private static let flagsKey = "placeFlags"
    private static let oldLocationKey = "lastLocation"

    func isFlagged(_ file: URL) -> Bool {
        flaggedFiles.contains(file.standardizedFileURL.path)
    }

    /// Whether a flag is in this folder or anywhere below it.
    func hasFlag(inside folder: URL) -> Bool {
        let path = folder.standardizedFileURL.path
        return flags.contains { FileLister.isSameOrInside($0.folder.standardizedFileURL.path, path) }
    }

    private func plantFlag(at item: MediaItem) {
        let flag = PlaceFlag(file: item.url, root: item.root, date: Date())
        var list = flags.filter { $0.id != flag.id }
        list.insert(flag, at: 0)
        flags = Array(list.prefix(Self.maxFlags))
    }

    /// Opens the folder of a flag with its file selected.
    func goTo(_ flag: PlaceFlag) {
        guard FileManager.default.fileExists(atPath: flag.file.path) else {
            removeFlag(flag)
            return
        }
        let folder = flag.folder
        if !isUnderRoot(folder) {
            // The folder was taken off the list since; open it again.
            var isDir: ObjCBool = false
            let rootExists = FileManager.default.fileExists(atPath: flag.root.path, isDirectory: &isDir) && isDir.boolValue
            setRoots(rootFolders + [rootExists ? flag.root : folder])
        }
        leavingPlace()
        currentFolder = folder
        selectedFolders = [folder]
        pendingSpot = .file(flag.file)
        if browseMode != .folder { browseMode = .folder } else { refresh() }
    }

    func removeFlag(_ flag: PlaceFlag) {
        flags.removeAll { $0.id == flag.id }
    }

    func clearFlags() {
        flags = []
    }

    private func saveFlags() {
        let values: [[String: Any]] = flags.map {
            ["file": $0.file.path, "root": $0.root.path, "date": $0.date.timeIntervalSince1970]
        }
        UserDefaults.standard.set(values, forKey: Self.flagsKey)
    }

    private static func loadFlags() -> [PlaceFlag] {
        let defaults = UserDefaults.standard
        var flags: [PlaceFlag] = []
        for values in defaults.array(forKey: flagsKey) as? [[String: Any]] ?? [] {
            guard let file = values["file"] as? String, let root = values["root"] as? String else { continue }
            flags.append(PlaceFlag(
                file: URL(fileURLWithPath: file),
                root: FileLister.normalized(URL(fileURLWithPath: root)),
                date: Date(timeIntervalSince1970: values["date"] as? Double ?? 0)
            ))
        }
        // The earlier version reopened the last place at launch; keep that place as a flag instead.
        if let old = defaults.dictionary(forKey: oldLocationKey) {
            if flags.isEmpty, let file = old["file"] as? String {
                let url = URL(fileURLWithPath: file)
                let root = (old["folder"] as? String).map { URL(fileURLWithPath: $0) } ?? url.deletingLastPathComponent()
                flags.append(PlaceFlag(file: url, root: FileLister.normalized(root), date: Date()))
            }
            defaults.removeObject(forKey: oldLocationKey)
        }
        return flags
    }

    // MARK: Slideshow

    /// Seconds between pictures.
    @Published var slideshowInterval: Double {
        didSet {
            UserDefaults.standard.set(slideshowInterval, forKey: Self.slideshowIntervalKey)
            if isSlideshowRunning { restartSlideshowTimer() }
        }
    }
    @Published private(set) var isSlideshowRunning = false
    private var slideshowTask: Task<Void, Never>?
    private static let slideshowIntervalKey = "slideshowInterval"
    static let slideshowIntervals: [Double] = [1, 2, 3, 5, 10, 20]

    /// Plays from the selected file, picture only, moving on every few seconds. Loops at the end.
    func startSlideshow() {
        guard current != nil else { return }
        viewMode = .single
        immersive = true
        isSlideshowRunning = true
        restartSlideshowTimer()
    }

    func stopSlideshow() {
        slideshowTask?.cancel()
        slideshowTask = nil
        isSlideshowRunning = false
    }

    func toggleSlideshow() {
        if isSlideshowRunning { stopSlideshow() } else { startSlideshow() }
    }

    /// Restarts the countdown, e.g. after you move by hand, so each picture gets its full time.
    private func restartSlideshowTimer() {
        slideshowTask?.cancel()
        let interval = slideshowInterval
        slideshowTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self, self.isSlideshowRunning else { return }
                self.advanceSlideshow()
            }
        }
    }

    private func advanceSlideshow() {
        guard !items.isEmpty else { return stopSlideshow() }
        select((currentIndex + 1) % items.count)
    }

    // MARK: Zoom

    static let minZoom: CGFloat = 0.05
    static let maxZoom: CGFloat = 32

    func setZoom(_ value: CGFloat) {
        zoom = min(max(value, Self.minZoom), Self.maxZoom)
    }

    func zoomIn() { setZoom(effectiveZoom * 1.25) }
    func zoomOut() { setZoom(effectiveZoom / 1.25) }
    func zoomToFit() { zoom = nil }
    func zoomActualSize() { zoom = 1 }

    private var window: NSWindow? { NSApp.keyWindow ?? NSApp.mainWindow }

    var isFullScreen: Bool { window?.styleMask.contains(.fullScreen) ?? false }

    /// Full screen shows only the picture. Opens the selected file first when in the grid.
    func toggleFullScreen() {
        if !isFullScreen, viewMode == .grid, current != nil { viewMode = .single }
        window?.toggleFullScreen(nil)
    }

    /// Image only, inside the window.
    func toggleImmersive() {
        if immersive {
            immersive = false
        } else {
            guard current != nil else { return }
            viewMode = .single
            immersive = true
        }
    }

    /// Called when the window enters or leaves full screen (by key, menu or the green button).
    func fullScreenChanged(_ isFullScreen: Bool) {
        if isFullScreen {
            if current != nil {
                viewMode = .single
                immersive = true
            }
        } else {
            immersive = false
        }
    }

    func revealInFinder(_ url: URL? = nil) {
        guard let url = url ?? current?.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: Keyboard

    /// Keys without a menu shortcut. Returns true when the key was used.
    /// Arrow keys always move between files, even while the sidebar has focus.
    func handleKey(_ event: NSEvent) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .option, .control])
        if peekFolder != nil { peekFolder = nil }

        // ⌘↑ goes up: from a picture back to the thumbnails, from the thumbnails to the parent folder
        // (with the folder you came from selected). ⌘↓ goes into the selected folder or opens the selected file.
        if mods == .command, event.keyCode == 126 || event.keyCode == 125 {
            if NSApp.keyWindow?.firstResponder is NSText { return false }
            if event.keyCode == 126 {
                if viewMode == .single {
                    if isFullScreen { window?.toggleFullScreen(nil) }
                    viewMode = .grid
                } else if canGoUp {
                    goUp()
                } else {
                    return false
                }
            } else {
                guard viewMode == .grid else { return false }
                if let folder = focusedFolder { enter(folder) } else if current != nil { viewMode = .single } else { return false }
            }
            return true
        }
        guard mods.isEmpty else { return false }

        // Let the search field have every key while you type in it.
        if NSApp.keyWindow?.firstResponder is NSText { return false }

        let inGrid = viewMode == .grid
        switch event.keyCode {
        case 124: inGrid ? gridStep(dx: 1, dy: 0) : next()      // right arrow
        case 123: inGrid ? gridStep(dx: -1, dy: 0) : previous() // left arrow
        case 125: inGrid ? gridStep(dx: 0, dy: 1) : next()      // down arrow
        case 126: inGrid ? gridStep(dx: 0, dy: -1) : previous() // up arrow
        case 49:                                                // space
            if viewMode == .single, current?.kind == .video {
                NotificationCenter.default.post(name: .toggleVideoPlayback, object: nil)
            } else if inGrid {
                gridStep(dx: 1, dy: 0)
            } else {
                next()
            }
        case 121: next()                                        // page down
        case 116: previous()                                    // page up
        case 115: first()                                       // home
        case 119: last()                                        // end
        case 36, 76:                                            // return, enter
            toggleViewMode()
        case 51:                                                // delete (backspace)
            if inGrid, canGoUp { goUp() } else { return false }
        case 48:                                                // tab
            toggleImmersive()
        case 53:                                                // escape
            if isSlideshowRunning {
                stopSlideshow()
            } else if isFullScreen {
                window?.toggleFullScreen(nil)
            } else if immersive {
                immersive = false
            } else if viewMode == .single {
                viewMode = .grid
            } else {
                return false
            }
        // Letter and number keys are matched by their position on the keyboard, not by the
        // character typed, so they also work while the Korean input source is on (ㄹ = F, ㅗ = H).
        case 1: toggleSlideshow()                               // S
        case 3: toggleFullScreen()                              // F
        case 4: toggleImmersive()                               // H
        case 24, 69: if inGrid { return false } else { zoomIn() }       // = / +, keypad +
        case 27, 78: if inGrid { return false } else { zoomOut() }      // -, keypad -
        case 29, 82: if inGrid { return false } else { zoomToFit() }    // 0, keypad 0
        case 18, 83: if inGrid { return false } else { zoomActualSize() } // 1, keypad 1
        default:
            return false
        }
        if isSlideshowRunning { restartSlideshowTimer() }
        return true
    }
}
