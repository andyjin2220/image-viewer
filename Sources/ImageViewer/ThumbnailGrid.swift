import AppKit
import SwiftUI

/// Folder tiles (in folder mode) and thumbnails of the shown files.
/// Click selects, double-click (or Return) opens a file; double-clicking a folder goes into it.
struct ThumbnailGrid: View {
    @EnvironmentObject private var library: MediaLibrary
    let thumbSize: CGFloat

    private let spacing: CGFloat = 12
    private let padding: CGFloat = 16

    var body: some View {
        GeometryReader { geo in
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: thumbSize, maximum: thumbSize), spacing: spacing)],
                        alignment: .leading,
                        spacing: spacing,
                        pinnedViews: [.sectionHeaders]
                    ) {
                        if library.browseMode == .folder, !library.subfolders.isEmpty {
                            Section {
                                ForEach(library.subfolders, id: \.self) { folder in
                                    FolderTile(
                                        folder: folder,
                                        size: thumbSize,
                                        isPicked: library.isPicked(folder),
                                        isFocused: library.focusedFolder == folder,
                                        hasFlag: library.hasFlag(inside: folder)
                                    )
                                        .id(folder)
                                        .onTapGesture(count: 2) { library.enter(folder) }
                                        .simultaneousGesture(TapGesture().onEnded {
                                            library.peekFolder = nil
                                            if NSEvent.modifierFlags.contains(.command) {
                                                library.togglePick(folder: folder)
                                            } else {
                                                library.focus(folder: folder)
                                            }
                                        })
                                        .contextMenu {
                                            Button("열기") { library.enter(folder) }
                                            Button(library.isPicked(folder) ? "선택에서 빼기" : "선택에 넣기 (⌘ 클릭)") {
                                                library.togglePick(folder: folder)
                                            }
                                            Button("Finder에서 보기") { library.revealInFinder(folder) }
                                        }
                                }
                            } header: {
                                SectionHeader(title: "폴더", count: library.subfolders.count)
                            }
                        }

                        ForEach(library.sections) { section in
                            Section {
                                ForEach(section.range, id: \.self) { index in
                                    cell(at: index)
                                }
                            } header: {
                                SectionHeader(title: section.title, count: section.range.count)
                            }
                        }
                    }
                    .padding(padding)
                }
                .id(gridIdentity)
                .onAppear { scrollToSelection(proxy, anchor: .center, animated: false, later: true) }
                // While a picture is open the grid stays underneath, hidden, and keeps following,
                // so Esc lands on the same spot.
                .onChange(of: library.currentIndex) {
                    scrollToSelection(proxy, anchor: nil, animated: library.viewMode == .grid)
                }
                .onChange(of: library.focusedFolder) {
                    if library.focusedFolder != nil { scrollToSelection(proxy, anchor: nil, animated: true) }
                }
                .onChange(of: library.scrollRequest) {
                    scrollToSelection(proxy, anchor: .center, animated: false, later: true)
                }
                .onChange(of: library.viewMode) {
                    if library.viewMode == .grid { scrollToSelection(proxy, anchor: nil, animated: false, later: true) }
                }
            }
            .onChange(of: columnCount(for: geo.size.width), initial: true) { _, columns in
                library.gridColumns = columns
            }
        }
    }

    /// A new place starts scrolled to the top.
    private var gridIdentity: String {
        "\(library.browseMode)-\(library.currentFolder?.path ?? "")"
    }

    @ViewBuilder
    private func cell(at index: Int) -> some View {
        if library.items.indices.contains(index) {
            let item = library.items[index]
            ThumbnailCell(
                item: item,
                size: thumbSize,
                isSelected: library.focusedFolder == nil && index == library.currentIndex,
                isPicked: library.isPicked(item.url),
                isFlagged: library.isFlagged(item.url)
            )
                .id(item.id)
                .onTapGesture(count: 2) { library.open(index) }
                .simultaneousGesture(TapGesture().onEnded {
                    if NSEvent.modifierFlags.contains(.command) {
                        library.togglePick(item)
                    } else {
                        library.select(index)
                    }
                })
                .onAppear {
                    // Show the next page when the last rows come into view.
                    if index >= library.displayLimit - library.gridColumns * 3 { library.showMore() }
                }
                .contextMenu {
                    Button("열기") { library.open(index) }
                    Button(library.isPicked(item.url) ? "선택에서 빼기" : "선택에 넣기 (⌘ 클릭)") {
                        library.togglePick(item)
                    }
                    Button("Finder에서 보기") { library.revealInFinder(item.url) }
                }
        }
    }

    private func columnCount(for width: CGFloat) -> Int {
        max(1, Int((width - padding * 2 + spacing) / (thumbSize + spacing)))
    }

    /// Scrolls the selected folder tile or file into view. `later` waits for the grid to lay out first
    /// (after a folder was read or the grid was resized), so the jump lands on the right row.
    private func scrollToSelection(_ proxy: ScrollViewProxy, anchor: UnitPoint?, animated: Bool, later: Bool = false) {
        let scroll = {
            guard let id = library.focusedFolder ?? library.current?.id else { return }
            if animated {
                withAnimation(.easeInOut(duration: 0.15)) { proxy.scrollTo(id, anchor: anchor) }
            } else {
                proxy.scrollTo(id, anchor: anchor)
            }
        }
        if later { DispatchQueue.main.async(execute: scroll) } else { scroll() }
    }
}

private struct SectionHeader: View {
    let title: String
    let count: Int

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .lineLimit(1)
                .truncationMode(.head)
            Text("\(count)")
                .foregroundStyle(.secondary)
                .monospacedDigit()
            Spacer()
        }
        .font(.headline)
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .background(.bar)
    }
}

/// A folder shown as a tile, with the first image found inside as its picture.
struct FolderTile: View {
    @EnvironmentObject private var library: MediaLibrary
    let folder: URL
    let size: CGFloat
    let isPicked: Bool
    var isFocused = false
    var hasFlag = false

    @State private var preview: FolderPreview?
    @State private var image: CGImage?
    @State private var hoverTask: Task<Void, Never>?

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .bottomLeading) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.12))

                Group {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(.medium)
                            .aspectRatio(contentMode: .fill)
                            .frame(width: size, height: size)
                            .clipped()
                    } else if preview == nil {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "folder")
                            .font(.system(size: size * 0.3))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: size, height: size)

                HStack(spacing: 4) {
                    Image(systemName: "folder.fill")
                    if let preview {
                        if preview.fileCount > 0 { Text("사진 \(preview.fileCount)") }
                        if preview.folderCount > 0 { Text("폴더 \(preview.folderCount)") }
                    }
                }
                .font(.caption2.weight(.semibold))
                .padding(.horizontal, 6)
                .padding(.vertical, 3)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
                .foregroundStyle(.white)
                .padding(6)
            }
            .frame(width: size, height: size)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                if hasFlag { FlagBadge().padding(6) }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isFocused ? Color.accentColor : .clear, lineWidth: 3)
            )
            .overlay(PickMark(isPicked: isPicked))

            Text(folder.lastPathComponent)
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: size)
                .foregroundStyle(isFocused ? Color.primary : Color.primary.opacity(0.85))
        }
        .contentShape(Rectangle())
        // Resting the mouse on a folder shows what is inside.
        .onHover { inside in
            hoverTask?.cancel()
            if inside {
                hoverTask = Task {
                    try? await Task.sleep(for: .milliseconds(450))
                    guard !Task.isCancelled else { return }
                    library.peekFolder = folder
                }
            } else if library.peekFolder == folder {
                library.peekFolder = nil
            }
        }
        .onDisappear {
            hoverTask?.cancel()
            if library.peekFolder == folder { library.peekFolder = nil }
        }
        .popover(
            isPresented: Binding(
                get: { library.peekFolder == folder },
                set: { shown in if !shown, library.peekFolder == folder { library.peekFolder = nil } }
            ),
            arrowEdge: .trailing
        ) {
            FolderPeekView(folder: folder, hasFlag: hasFlag)
                .environmentObject(library)
        }
        .task(id: folder) {
            let result = await library.preview(for: folder)
            guard !Task.isCancelled else { return }
            preview = result
            if let url = result.imageURL {
                let thumb = await ThumbnailCache.shared.thumbnail(for: url)
                guard !Task.isCancelled else { return }
                image = thumb
            }
        }
    }
}

struct ThumbnailCell: View {
    let item: MediaItem
    let size: CGFloat
    let isSelected: Bool
    let isPicked: Bool
    var isFlagged = false

    @State private var image: CGImage?
    @State private var failed = false

    private static let plainExtensions: Set<String> = ["png", "jpg", "jpeg"]

    var body: some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.secondary.opacity(0.08))

                Group {
                    if let image {
                        Image(decorative: image, scale: 1)
                            .resizable()
                            .interpolation(.medium)
                            .aspectRatio(contentMode: .fit)
                            .padding(4)
                    } else if failed {
                        Image(systemName: "photo")
                            .font(.title)
                            .foregroundStyle(.secondary)
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if item.kind == .video, image != nil {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: max(size * 0.2, 18)))
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .black.opacity(0.5))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                }

                let ext = item.url.pathExtension.lowercased()
                if !Self.plainExtensions.contains(ext) {
                    Text(ext.uppercased())
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 3))
                        .foregroundStyle(.white)
                        .padding(6)
                }
            }
            .frame(width: size, height: size)
            .overlay(alignment: .bottomLeading) {
                if isFlagged { FlagBadge().padding(6) }
            }
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(isSelected ? Color.accentColor : .clear, lineWidth: 3)
            )
            .overlay(PickMark(isPicked: isPicked))

            Text(item.name)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: size)
                .foregroundStyle(isSelected ? Color.primary : Color.secondary)
        }
        .contentShape(Rectangle())
        .help(item.displayPath)
        .task(id: item.url) {
            failed = false
            let result = await ThumbnailCache.shared.thumbnail(for: item.url)
            guard !Task.isCancelled else { return }
            image = result
            failed = result == nil
        }
    }
}

/// Check mark and tint on a ⌘-clicked tile.
private struct PickMark: View {
    let isPicked: Bool

    var body: some View {
        if isPicked {
            ZStack(alignment: .topLeading) {
                RoundedRectangle(cornerRadius: 8)
                    .fill(Color.accentColor.opacity(0.18))
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color.accentColor, lineWidth: 3)
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .padding(6)
            }
            .allowsHitTesting(false)
        }
    }
}

/// Marks where you left off: the file itself, and the folders that lead to it.
struct FlagBadge: View {
    var body: some View {
        Image(systemName: "flag.fill")
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .padding(4)
            .background(Color.orange, in: Circle())
            .shadow(radius: 1)
            .help("최근에 본 위치")
            .allowsHitTesting(false)
    }
}

/// The hover preview of a folder: some pictures inside it and its subfolders.
struct FolderPeekView: View {
    @EnvironmentObject private var library: MediaLibrary
    let folder: URL
    let hasFlag: Bool

    @State private var peek: FolderPeek?

    private let cell: CGFloat = 76
    private let columnCount = 4

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill")
                    .foregroundStyle(Color.accentColor)
                Text(folder.lastPathComponent)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if hasFlag {
                    Image(systemName: "flag.fill").foregroundStyle(.orange)
                }
            }

            if let peek {
                Text(summary(peek))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if peek.files.isEmpty {
                    Text("볼 수 있는 파일이 없어요")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .frame(width: grid, height: 60)
                } else {
                    LazyVGrid(
                        columns: Array(repeating: GridItem(.fixed(cell), spacing: 6), count: columnCount),
                        alignment: .leading,
                        spacing: 6
                    ) {
                        ForEach(peek.files, id: \.self) { url in
                            PeekThumbnail(url: url, size: cell)
                        }
                    }
                    if peek.includesSubfolders {
                        Text("하위 폴더의 사진도 함께 보여요")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }

                if !peek.subfolders.isEmpty {
                    Divider()
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(peek.subfolders.prefix(6), id: \.self) { name in
                            Label(name, systemImage: "folder")
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                        if peek.subfolders.count > 6 {
                            Text("외 \(peek.subfolders.count - 6)개")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .font(.caption)
                }
            } else {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: grid, height: 80)
            }

            Text("두 번 클릭해서 들어가기")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .frame(width: grid + 24, alignment: .leading)
        .task(id: folder) {
            peek = await library.peek(for: folder)
        }
    }

    private var grid: CGFloat { cell * CGFloat(columnCount) + 6 * CGFloat(columnCount - 1) }

    private func summary(_ peek: FolderPeek) -> String {
        var parts: [String] = []
        parts.append("사진 \(peek.fileCount)개")
        if !peek.subfolders.isEmpty { parts.append("폴더 \(peek.subfolders.count)개") }
        return parts.joined(separator: " · ")
    }
}

private struct PeekThumbnail: View {
    let url: URL
    let size: CGFloat
    @State private var image: CGImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 5)
                .fill(Color.secondary.opacity(0.1))
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipped()
            } else {
                ProgressView().controlSize(.mini)
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .task(id: url) {
            image = await ThumbnailCache.shared.thumbnail(for: url)
        }
    }
}
