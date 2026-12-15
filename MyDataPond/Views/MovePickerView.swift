import SwiftUI
import PondCore

/// Folder picker for Move (REQ-OP-3): browse folders under the same root,
/// excluding the item being moved and everything inside it.
struct MovePickerView: View {
    var root: URL
    var rootTitle: String
    var item: BrowserItem
    var onMove: (URL) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var currentFolder: URL
    @State private var folders: [BrowserItem] = []
    @State private var path: [URL] = []

    init(root: URL, rootTitle: String, item: BrowserItem, onMove: @escaping (URL) -> Void) {
        self.root = root
        self.rootTitle = rootTitle
        self.item = item
        self.onMove = onMove
        _currentFolder = State(initialValue: root)
    }

    private var currentTitle: String {
        currentFolder.path == root.path ? rootTitle : currentFolder.lastPathComponent
    }

    private var isCurrentParent: Bool {
        item.url.deletingLastPathComponent().path == currentFolder.path
    }

    var body: some View {
        NavigationStack {
            List {
                if !path.isEmpty {
                    Button {
                        path.removeLast()
                        currentFolder = path.last ?? root
                        load()
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                }
                ForEach(folders) { folder in
                    Button {
                        path.append(currentFolder)
                        currentFolder = folder.url
                        load()
                    } label: {
                        HStack {
                            Image(systemName: "folder.fill")
                                .foregroundStyle(.blue)
                            Text(folder.name)
                                .foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .foregroundStyle(.secondary)
                                .font(.footnote)
                        }
                    }
                }
                if folders.isEmpty {
                    Text("No subfolders here.")
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle(currentTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Move Here") {
                        onMove(currentFolder)
                        dismiss()
                    }
                    .disabled(isCurrentParent)
                }
            }
            .onAppear { load() }
        }
    }

    @MainActor private func load() {
        let folder = currentFolder
        let excluded = item.isDirectory ? item.url : nil
        Task {
            let found = await Task.detached(priority: .userInitiated) {
                FileOperations.subfolders(of: folder, excluding: excluded)
            }.value
            folders = found.sorted {
                PondSort.areInIncreasingOrder($0.entry, $1.entry, by: .name, ascending: true)
            }
        }
    }
}
