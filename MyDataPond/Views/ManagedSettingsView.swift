import SwiftUI
import PondCore

/// Managed folders/files configuration (REQ-MI-5): the built-in
/// MyDataPond folders are always managed; user-picked local/remote
/// folders and individual files can be added and removed. Only the
/// currently connected drive is shown — never disconnected drives.
/// Removing a source stops managing it; files are not deleted.
struct ManagedSettingsView: View {
    @EnvironmentObject private var store: ManagedIndexStore

    private enum PickerKind: Identifiable {
        case localFolder
        case localFiles
        case remoteFolder
        case remoteFiles

        var id: String {
            switch self {
            case .localFolder: return "localFolder"
            case .localFiles: return "localFiles"
            case .remoteFolder: return "remoteFolder"
            case .remoteFiles: return "remoteFiles"
            }
        }

        var side: PondManagedSide {
            switch self {
            case .localFolder, .localFiles: return .local
            case .remoteFolder, .remoteFiles: return .remote
            }
        }

        var isFolder: Bool {
            switch self {
            case .localFolder, .remoteFolder: return true
            case .localFiles, .remoteFiles: return false
            }
        }
    }

    @State private var picker: PickerKind?

    var body: some View {
        List {
            Section {
                builtInRow(
                    name: "MyDataPond",
                    detail: "On this iPhone — always managed")
                ForEach(store.visibleSources(side: .local)) { source in
                    sourceRow(source)
                }
                addButtons(side: .local)
            } header: {
                Text("iPhone")
            } footer: {
                Text("Picked folders and files are indexed in place — they are not copied into MyDataPond. Removing one stops managing it; the files stay where they are.")
            }

            Section {
                if let info = store.connectedInfo {
                    if info.isManaged {
                        builtInRow(
                            name: "MyDataPond",
                            detail: "On \(info.name) — always managed")
                        ForEach(store.visibleSources(side: .remote)) { source in
                            sourceRow(source)
                        }
                        addButtons(side: .remote)
                    } else {
                        Label("\(info.name) is not managed yet. Manage it from Home first.",
                              systemImage: "externaldrive")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    Label("No drive connected.", systemImage: "externaldrive.badge.xmark")
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("USB Drive")
            } footer: {
                Text("Only the connected drive is shown. Its index lives in the hidden .my-data-pond folder; picked files stay in their original place on the drive.")
            }
        }
        .navigationTitle("Managed Folders & Files")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $picker) { kind in
            if kind.isFolder {
                FolderPicker { url in
                    add(side: kind.side, urls: [url])
                }
            } else {
                ImportPicker { urls in
                    add(side: kind.side, urls: urls)
                }
            }
        }
        .alert("Could not add", isPresented: errorBinding) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }

    private func builtInRow(name: String, detail: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: "folder.fill")
        }
        .badge("Built-in")
    }

    private func sourceRow(_ source: PickedSource) -> some View {
        HStack {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(source.displayName)
                    Text(source.isDirectory ? "Folder" : "File")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: source.isDirectory ? "folder" : "doc")
            }
            Spacer()
            Button(role: .destructive) {
                store.removeSource(id: source.id)
            } label: {
                Text("Remove")
            }
            .buttonStyle(.bordered)
        }
    }

    @ViewBuilder
    private func addButtons(side: PondManagedSide) -> some View {
        Button {
            picker = side == .local ? .localFolder : .remoteFolder
        } label: {
            Label("Add Folder…", systemImage: "folder.badge.plus")
        }
        Button {
            picker = side == .local ? .localFiles : .remoteFiles
        } label: {
            Label("Add Files…", systemImage: "doc.badge.plus")
        }
    }

    private func add(side: PondManagedSide, urls: [URL]) {
        var failures: [String] = []
        for url in urls {
            do {
                try store.addSource(side: side, pickedURL: url)
            } catch {
                failures.append(error.localizedDescription)
            }
        }
        if !failures.isEmpty {
            store.errorMessage = failures.joined(separator: "\n")
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )
    }
}
