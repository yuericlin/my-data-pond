import SwiftUI
import Photos
import PondCore

/// Settings (REQ-UI-1, REQ-MI-5, REQ-MI-10, REQ-MI-11): USB
/// Drive section first (status, connect/browse/manage/forget),
/// then managed folders/files configuration — the built-in
/// MyDataPond folders are always managed,
/// Photos is a built-in local source with a toggle (default on);
/// user-picked local/remote folders and individual files can be
/// added, toggled off/on (default on), and removed. Only the
/// currently connected drive is shown — never disconnected drives.
/// Toggling off or removing a source stops managing it; files are
/// not deleted.
struct ManagedSettingsView: View {
    @EnvironmentObject private var store: ManagedIndexStore
    @EnvironmentObject private var driveStore: DriveStore

    private enum PickerKind: Identifiable {
        case localFolder
        case localFiles
        case remoteFolder
        case remoteFiles
        case connectDrive

        var id: String {
            switch self {
            case .localFolder: return "localFolder"
            case .localFiles: return "localFiles"
            case .remoteFolder: return "remoteFolder"
            case .remoteFiles: return "remoteFiles"
            case .connectDrive: return "connectDrive"
            }
        }

        var side: PondManagedSide {
            switch self {
            case .localFolder, .localFiles: return .local
            case .remoteFolder, .remoteFiles, .connectDrive: return .remote
            }
        }

        var isFolder: Bool {
            switch self {
            case .localFolder, .remoteFolder, .connectDrive: return true
            case .localFiles, .remoteFiles: return false
            }
        }
    }

    @State private var picker: PickerKind?

    var body: some View {
        List {
            Section {
                driveStatusRow
                driveActions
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
                        Label("\(info.name) is not managed yet. Use Manage Drive above to index it and copy or move files to it.",
                              systemImage: "externaldrive")
                            .foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("USB Drive")
            } footer: {
                Text("Only the connected drive is shown. Its index lives in the hidden .my-data-pond folder; picked files stay in their original place on the drive. Turning a pick off stops managing it without deleting anything. Forget This Drive only clears the remembered connection.")
            }

            Section {
                builtInRow(
                    name: "MyDataPond",
                    detail: "On this iPhone — always managed")
                photosRow
                ForEach(store.visibleSources(side: .local)) { source in
                    sourceRow(source)
                }
                addButtons(side: .local)
            } header: {
                Text("iPhone")
            } footer: {
                Text("Photos and picked folders/files are indexed in place — they are not copied into MyDataPond. Turning a source off or removing a pick stops managing it; nothing is deleted, and files already on the drive become Remote. Turning it back on rescans it.")
            }
        }
        .onAppear { store.refreshPhotosAuthorization() }
        .navigationTitle("Managed Folders & Files")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $picker) { kind in
            if kind == .connectDrive {
                FolderPicker { url in
                    do {
                        try driveStore.connect(to: url)
                        Task { await store.refresh() }
                    } catch {
                        store.errorMessage = error.localizedDescription
                    }
                }
            } else if kind.isFolder {
                FolderPicker { url in
                    add(side: kind.side, urls: [url])
                }
            } else {
                ImportPicker { urls in
                    add(side: kind.side, urls: urls)
                }
            }
        }
        .alert("Could not finish", isPresented: errorBinding) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
    }


    // MARK: - USB Drive (REQ-UI-1, REQ-DR-1...REQ-DR-6)

    @ViewBuilder
    private var driveStatusRow: some View {
        switch driveStore.state {
        case .noDrive:
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("No drive connected")
                    Text("Plug in a USB-C thumb drive, then connect it and select the drive itself (its root folder).")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "externaldrive.badge.xmark")
            }
        case .unavailable(let name):
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(name) is not connected")
                    Text("Plug the drive back in, or select it again.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "externaldrive.badge.xmark")
            }
        case .connected(let info):
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text(info.name)
                    Text(driveDetail(info))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "externaldrive.fill")
            }
        }
    }

    private func driveDetail(_ info: DriveStore.DriveInfo) -> String {
        let managed = info.isManaged
            ? "Managed by My Data Pond" : "Not managed"
        guard info.totalCapacity > 0 else { return managed }
        return "\(PondFormat.byteSize(info.freeCapacity)) free of \(PondFormat.byteSize(info.totalCapacity)) · \(managed)"
    }

    @ViewBuilder
    private var driveActions: some View {
        switch driveStore.state {
        case .noDrive:
            Button {
                picker = .connectDrive
            } label: {
                Label("Connect Drive",
                      systemImage: "externaldrive.badge.plus")
            }
        case .unavailable:
            Button {
                picker = .connectDrive
            } label: {
                Label("Select Drive Again",
                      systemImage: "externaldrive.badge.plus")
            }
            forgetButton
        case .connected(let info):
            NavigationLink {
                FolderBrowserView(
                    folder: info.root,
                    root: info.root,
                    rootTitle: info.name,
                    title: info.name,
                    kind: .drive)
            } label: {
                Label("Browse Drive", systemImage: "externaldrive")
            }
            if !info.isManaged {
                Button {
                    manageDrive()
                } label: {
                    Label("Manage Drive", systemImage: "checkmark.seal")
                }
            }
            forgetButton
        }
    }

    private var forgetButton: some View {
        Button(role: .destructive) {
            driveStore.forgetDrive()
            Task { await store.refresh() }
        } label: {
            Label("Forget This Drive",
                  systemImage: "externaldrive.badge.minus")
        }
    }

    private func manageDrive() {
        do {
            try driveStore.manageDrive()
            Task { await store.refresh() }
        } catch {
            // Do not loop the ask-once prompt on failure; Manage
            // Drive here remains for retrying.
            driveStore.declineManage()
            store.errorMessage = error.localizedDescription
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

    /// REQ-MI-10: Photos built-in source, toggle default ON. The
    /// detail line reflects the current authorization state.
    private var photosRow: some View {
        Toggle(isOn: Binding(
            get: { store.managePhotos },
            set: { store.setManagePhotos($0) }
        )) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Photos")
                    Text(photosDetail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "photo.on.rectangle")
            }
        }
        .badge("Built-in")
    }

    private var photosDetail: String {
        guard store.managePhotos else {
            return "Off — Photos items are not in Managed Files"
        }
        switch store.photosAuthorization {
        case .authorized:
            return "All photos and videos, indexed in place"
        case .limited:
            return "Limited access — only the photos you selected are indexed"
        case .notDetermined:
            return "Allow Photos access in Managed Files to index your library"
        case .denied, .restricted:
            return "Access denied — allow it in Settings > Privacy & Security > Photos"
        @unknown default:
            return "Indexed in place"
        }
    }

    /// REQ-MI-11: each picked source gets a toggle (default on),
    /// like Photos. Off drops its entries from Managed Files
    /// without deleting files or forgetting the pick; Remove
    /// forgets the pick entirely.
    private func sourceRow(_ source: PickedSource) -> some View {
        HStack {
            Toggle(isOn: Binding(
                get: { source.enabled },
                set: { store.setSourceEnabled(id: source.id, on: $0) }
            )) {
                Label {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(source.displayName)
                        Text(sourceDetail(source))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } icon: {
                    Image(systemName: source.isDirectory ? "folder" : "doc")
                }
            }
            Button(role: .destructive) {
                store.removeSource(id: source.id)
            } label: {
                Text("Remove")
            }
            .buttonStyle(.bordered)
        }
    }

    private func sourceDetail(_ source: PickedSource) -> String {
        let kind = source.isDirectory ? "Folder" : "File"
        guard source.enabled else {
            return "\(kind) · Off — not in Managed Files"
        }
        let count = store.fileCount(for: source)
        let files = count == 1 ? "1 file" : "\(count) files"
        // Remote picks know their drive-relative path; show it
        // when it says more than the name alone.
        if let path = source.relativePath, path != source.displayName {
            return "\(kind) · \(files) · \(path)"
        }
        return "\(kind) · \(files)"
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
