import SwiftUI
import UniformTypeIdentifiers
import PondCore

enum BrowserKind {
    case drive
    case local
}

/// Shared folder browser for the USB drive and the on-iPhone folder
/// (REQ-BR-1...REQ-BR-4, REQ-OP-1...REQ-OP-4, REQ-CP-1...REQ-CP-3).
struct FolderBrowserView: View {
    var folder: URL
    var root: URL
    var rootTitle: String
    var title: String
    var kind: BrowserKind

    @EnvironmentObject private var driveStore: DriveStore
    @Environment(\.scenePhase) private var scenePhase

    @State private var items: [BrowserItem] = []
    @State private var searchText = ""
    @State private var searchResults: [BrowserItem] = []
    @State private var isSearching = false
    @State private var searchTask: Task<Void, Never>?
    @State private var sortField: SortField = .name
    @State private var sortAscending = true
    @State private var isBusy = false
    @State private var errorMessage: String?

    @State private var renameTarget: BrowserItem?
    @State private var renameText = ""
    @State private var deleteTarget: BrowserItem?
    @State private var moveTarget: BrowserItem?
    @State private var previewItem: BrowserItem?
    @State private var infoMessage: String?
    @State private var showNewFolder = false
    @State private var newFolderName = ""
    @State private var showImporter = false

    private var isSearchActive: Bool {
        !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var displayedItems: [BrowserItem] {
        let source = isSearchActive ? searchResults : items
        return source.sorted {
            PondSort.areInIncreasingOrder($0.entry, $1.entry, by: sortField, ascending: sortAscending)
        }
    }

    var body: some View {
        List {
            if displayedItems.isEmpty && !isBusy && !isSearching {
                PondEmptyStateView(
                    icon: isSearchActive ? "magnifyingglass" : "folder",
                    title: isSearchActive ? "No matches" : "Empty folder",
                    detail: isSearchActive
                        ? "Nothing in this folder or its subfolders matches."
                        : "There are no files here yet.")
            }
            ForEach(displayedItems) { item in
                row(for: item)
                    .contextMenu { menuItems(for: item) }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            deleteTarget = item
                        } label: {
                            Label("Delete", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .leading, allowsFullSwipe: false) {
                        Button {
                            startRename(item)
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .tint(.blue)
                    }
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "Search this folder and subfolders")
        .toolbar { toolbarContent }
        .overlay {
            if isBusy || isSearching {
                ProgressView()
                    .padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .refreshable { await load() }
        .onAppear { Task { await load() } }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await load() }
            }
        }
        .onChange(of: searchText) { _, _ in scheduleSearch() }
        .sheet(item: $previewItem) { item in
            QuickLookPreview(url: item.url)
                .ignoresSafeArea()
        }
        .sheet(item: $moveTarget) { item in
            MovePickerView(root: root, rootTitle: rootTitle, item: item) { destination in
                perform {
                    try FileOperations.move(item: item, toFolder: destination)
                }
            }
        }
        .sheet(isPresented: $showImporter) {
            ImportPicker { urls in
                importFiles(urls)
            }
        }
        .alert("Rename", isPresented: renameBinding) {
            TextField("Name", text: $renameText)
            Button("Cancel", role: .cancel) { renameTarget = nil }
            Button("Rename") { commitRename() }
        }
        .alert("New Folder", isPresented: $showNewFolder) {
            TextField("Folder name", text: $newFolderName)
            Button("Cancel", role: .cancel) {}
            Button("Create") { commitNewFolder() }
        }
        .confirmationDialog(
            deleteTitle,
            isPresented: deleteBinding,
            titleVisibility: .visible
        ) {
            Button("Delete", role: .destructive) { commitDelete() }
            Button("Cancel", role: .cancel) { deleteTarget = nil }
        } message: {
            Text("This permanently deletes it. There is no trash on a USB drive.")
        }
        .alert("Something went wrong", isPresented: errorBinding) {
            Button("OK", role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert("Photos", isPresented: infoBinding) {
            Button("OK", role: .cancel) { infoMessage = nil }
        } message: {
            Text(infoMessage ?? "")
        }
    }

    // MARK: - Rows and menus

    @ViewBuilder
    private func row(for item: BrowserItem) -> some View {
        if item.isDirectory {
            NavigationLink {
                FolderBrowserView(
                    folder: item.url,
                    root: root,
                    rootTitle: rootTitle,
                    title: item.name,
                    kind: kind
                )
            } label: {
                rowLabel(for: item)
            }
        } else {
            Button {
                previewItem = item
            } label: {
                rowLabel(for: item)
            }
            .buttonStyle(.plain)
        }
    }

    private func rowLabel(for item: BrowserItem) -> some View {
        HStack(spacing: 12) {
            Image(systemName: iconName(for: item))
                .font(.title3)
                .foregroundStyle(item.isDirectory ? .blue : .secondary)
                .frame(minWidth: 28)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .lineLimit(1)
                Text(subtitle(for: item))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func menuItems(for item: BrowserItem) -> some View {
        if !item.isDirectory {
            Button {
                previewItem = item
            } label: {
                Label("Preview", systemImage: "eye")
            }
            ShareLink(item: item.url) {
                Label("Share", systemImage: "square.and.arrow.up")
            }
            if let kind = mediaKind(for: item) {
                Button {
                    saveToPhotos(item, kind: kind)
                } label: {
                    Label("Save to Photos", systemImage: "photo.badge.plus")
                }
            }
        }
        Button {
            startRename(item)
        } label: {
            Label("Rename", systemImage: "pencil")
        }
        Button {
            moveTarget = item
        } label: {
            Label("Move", systemImage: "folder")
        }
        if kind == .drive {
            Button {
                copyToLocal(item)
            } label: {
                Label("Copy to MyDataPond", systemImage: "iphone")
            }
        } else {
            Button {
                copyToDrive(item)
            } label: {
                Label("Copy to Drive", systemImage: "externaldrive")
            }
            .disabled(driveStore.connectedRoot == nil)
        }
        Button(role: .destructive) {
            deleteTarget = item
        } label: {
            Label("Delete", systemImage: "trash")
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            Menu {
                Picker("Sort by", selection: $sortField) {
                    Text("Name").tag(SortField.name)
                    Text("Date").tag(SortField.date)
                    Text("Size").tag(SortField.size)
                }
                Divider()
                Button {
                    sortAscending.toggle()
                } label: {
                    Label(
                        sortAscending ? "Ascending" : "Descending",
                        systemImage: sortAscending ? "arrow.up" : "arrow.down"
                    )
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
            Menu {
                Button {
                    newFolderName = ""
                    showNewFolder = true
                } label: {
                    Label("New Folder", systemImage: "folder.badge.plus")
                }
                Button {
                    showImporter = true
                } label: {
                    Label("Import from \(PondDevice.name)", systemImage: "square.and.arrow.down")
                }
            } label: {
                Image(systemName: "plus")
            }
        }
    }

    private func iconName(for item: BrowserItem) -> String {
        if item.isDirectory { return "folder.fill" }
        switch item.url.pathExtension.lowercased() {
        case "jpg", "jpeg", "png", "gif", "heic", "heif", "webp", "tiff":
            return "photo"
        case "mov", "mp4", "m4v", "avi", "mkv":
            return "film"
        case "mp3", "m4a", "wav", "aac", "flac":
            return "music.note"
        case "pdf":
            return "doc.richtext"
        case "zip", "rar", "7z", "tar", "gz":
            return "archivebox"
        case "txt", "md", "rtf", "doc", "docx", "pages":
            return "doc.text"
        case "xls", "xlsx", "csv", "numbers":
            return "tablecells"
        case "ppt", "pptx", "key":
            return "rectangle.on.rectangle"
        default:
            return "doc"
        }
    }

    private func subtitle(for item: BrowserItem) -> String {
        let date = item.entry.modified.formatted(date: .abbreviated, time: .shortened)
        if let relative = item.relativePath, isSearchActive {
            let parent = (relative as NSString).deletingLastPathComponent
            if !parent.isEmpty {
                return parent
            }
        }
        if item.isDirectory {
            return "Folder · \(date)"
        }
        return "\(PondFormat.byteSize(item.entry.size)) · \(date)"
    }

    // MARK: - Bindings for alerts

    private var renameBinding: Binding<Bool> {
        Binding(
            get: { renameTarget != nil },
            set: { if !$0 { renameTarget = nil } }
        )
    }

    private var deleteBinding: Binding<Bool> {
        Binding(
            get: { deleteTarget != nil },
            set: { if !$0 { deleteTarget = nil } }
        )
    }

    private var infoBinding: Binding<Bool> {
        Binding(
            get: { infoMessage != nil },
            set: { if !$0 { infoMessage = nil } }
        )
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    private var deleteTitle: String {
        guard let target = deleteTarget else { return "Delete?" }
        return target.isDirectory
            ? "Delete folder “\(target.name)” and everything in it?"
            : "Delete “\(target.name)”?"
    }

    // MARK: - Loading and search

    @MainActor private func load() async {
        let folder = folder
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try FileOperations.list(folder: folder)
            }.value
            items = loaded
        } catch {
            errorMessage = "Could not read this folder: \(error.localizedDescription)"
        }
    }

    @MainActor private func scheduleSearch() {
        searchTask?.cancel()
        guard isSearchActive else {
            searchResults = []
            isSearching = false
            return
        }
        let query = searchText
        let folder = folder
        isSearching = true
        searchTask = Task {
            try? await Task.sleep(nanoseconds: 300_000_000)
            if Task.isCancelled { return }
            let results = await Task.detached(priority: .userInitiated) {
                FileOperations.search(folder: folder, query: query)
            }.value
            if Task.isCancelled { return }
            searchResults = results
            isSearching = false
        }
    }

    // MARK: - Operations

    /// Run a blocking mutation off the main thread, then reload.
    @MainActor private func perform(_ operation: @escaping @Sendable () throws -> Void) {
        isBusy = true
        Task {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try operation()
                }.value
                await load()
                if isSearchActive { scheduleSearch() }
            } catch {
                errorMessage = error.localizedDescription
            }
            isBusy = false
        }
    }

    @MainActor private func startRename(_ item: BrowserItem) {
        renameText = item.name
        renameTarget = item
    }

    @MainActor private func commitRename() {
        guard let target = renameTarget else { return }
        let newName = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renameTarget = nil
        guard PondNaming.isValidName(newName) else {
            errorMessage = "That name is not valid. Names cannot be empty or contain “/” or “:”."
            return
        }
        perform {
            try FileOperations.rename(item: target, to: newName)
        }
    }

    @MainActor private func commitNewFolder() {
        let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard PondNaming.isValidName(name) else {
            errorMessage = "That name is not valid. Names cannot be empty or contain “/” or “:”."
            return
        }
        let folder = folder
        perform {
            try FileOperations.createFolder(named: name, in: folder)
        }
    }

    @MainActor private func commitDelete() {
        guard let target = deleteTarget else { return }
        deleteTarget = nil
        perform {
            try FileOperations.delete(item: target)
        }
    }

    @MainActor private func copyToLocal(_ item: BrowserItem) {
        let destination = driveStore.localRoot
        perform {
            try FileOperations.copy(source: item.url, isDirectory: item.isDirectory, toFolder: destination)
        }
    }

    @MainActor private func copyToDrive(_ item: BrowserItem) {
        guard let destination = driveStore.connectedRoot else {
            errorMessage = "No drive is connected."
            return
        }
        perform {
            try FileOperations.copy(source: item.url, isDirectory: item.isDirectory, toFolder: destination)
        }
    }

    /// REQ-PH-5: Save to Photos is offered only for image/movie files
    /// (UTType conformance, mirrored by the PondCore table).
    private func mediaKind(for item: BrowserItem) -> PondMediaKind? {
        guard !item.isDirectory,
              let kind = PondMedia.kind(forFileName: item.name),
              let type = UTType(filenameExtension: item.url.pathExtension) else {
            return nil
        }
        switch kind {
        case .image:
            return type.conforms(to: .image) ? .image : nil
        case .video:
            return type.conforms(to: .movie) ? .video : nil
        }
    }

    /// REQ-PH-4: add this file to the Photos library.
    @MainActor private func saveToPhotos(_ item: BrowserItem, kind: PondMediaKind) {
        isBusy = true
        Task {
            do {
                try await PhotosService.saveToPhotos(
                    fileURL: item.url,
                    isVideo: kind == .video
                )
                infoMessage = "Saved “\(item.name)” to Photos."
            } catch {
                errorMessage = error.localizedDescription
            }
            isBusy = false
        }
    }

    @MainActor private func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        let folder = folder
        perform {
            for url in urls {
                try FileOperations.importCopy(pickedURL: url, toFolder: folder)
            }
        }
    }
}
