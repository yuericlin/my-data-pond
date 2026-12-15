import SwiftUI
import PondCore

/// Home screen: drive card / connect empty state, plus the remembered
/// iPhone locations, Photos and the MyDataPond folder
/// (REQ-DR-3, REQ-PH-1, REQ-UI-1).
struct HomeView: View {
    @EnvironmentObject private var driveStore: DriveStore
    @Environment(\.scenePhase) private var scenePhase
    @State private var showFolderPicker = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                Section("Managed Files") {
                    NavigationLink {
                        ManagedFilesView()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Managed Files")
                                Text("All indexed files — Local, Remote, or Synced. Search, select, copy, move, or bring back.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "list.bullet.rectangle")
                        }
                    }
                }
                Section("USB Drive") {
                    driveSection
                }
                Section("iPhone") {
                    NavigationLink {
                        PhotosView()
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Photos")
                                Text("Copy photos and videos to your drive.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "photo.on.rectangle")
                        }
                    }
                    NavigationLink {
                        FolderBrowserView(
                            folder: driveStore.localRoot,
                            root: driveStore.localRoot,
                            rootTitle: "MyDataPond",
                            title: "MyDataPond",
                            kind: .local
                        )
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("MyDataPond")
                                Text("Files copied here also appear in the Files app.")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "iphone")
                        }
                    }
                }
            }
            .navigationTitle("My Data Pond")
            .sheet(isPresented: $showFolderPicker) {
                FolderPicker { url in
                    do {
                        try driveStore.connect(to: url)
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            }
            .alert("Manage this drive with My Data Pond?", isPresented: managePromptBinding) {
                Button("Manage") { manage() }
                Button("Not Now", role: .cancel) { driveStore.declineManage() }
            } message: {
                Text("Creates a hidden .my-data-pond folder on the drive so My Data Pond recognizes and manages it. Your files are not changed.")
            }
            .alert("Could not connect", isPresented: errorBinding) {
                Button("OK", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active {
                    driveStore.recheck()
                }
            }
        }
    }

    @ViewBuilder
    private var driveSection: some View {
        switch driveStore.state {
        case .noDrive:
            VStack(alignment: .leading, spacing: 12) {
                Label("No drive connected", systemImage: "externaldrive.badge.questionmark")
                    .font(.headline)
                Text("Plug a USB-C thumb drive into your iPhone, tap Connect Drive, then select the drive itself (its root folder). MyDataPond remembers it, so next time it reconnects on its own.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    showFolderPicker = true
                } label: {
                    Label("Connect Drive", systemImage: "externaldrive.badge.plus")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.vertical, 4)

        case .connected(let info):
            NavigationLink {
                FolderBrowserView(
                    folder: info.root,
                    root: info.root,
                    rootTitle: info.name,
                    title: info.name,
                    kind: .drive
                )
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    Label(info.name, systemImage: "externaldrive.fill")
                        .font(.headline)
                    if info.totalCapacity > 0 {
                        ProgressView(
                            value: PondFormat.capacityFraction(
                                used: info.totalCapacity - info.freeCapacity,
                                total: info.totalCapacity
                            )
                        )
                        Text("\(PondFormat.byteSize(info.freeCapacity)) free of \(PondFormat.byteSize(info.totalCapacity))")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Capacity unavailable")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    if info.isManaged {
                        Label("Managed by My Data Pond", systemImage: "checkmark.seal.fill")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.vertical, 4)
            }
            if !info.isManaged {
                HStack {
                    Label("Not managed", systemImage: "externaldrive")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Manage") { manage() }
                        .buttonStyle(.bordered)
                }
            }
            Button(role: .destructive) {
                driveStore.forgetDrive()
            } label: {
                Label("Forget This Drive", systemImage: "externaldrive.badge.minus")
            }

        case .unavailable(let name):
            VStack(alignment: .leading, spacing: 12) {
                Label("\(name) is not connected", systemImage: "externaldrive.badge.xmark")
                    .font(.headline)
                Text("Plug the drive back in and return to MyDataPond, or select it again.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button {
                    showFolderPicker = true
                } label: {
                    Label("Select Drive Again", systemImage: "externaldrive.badge.plus")
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(.vertical, 4)
            Button(role: .destructive) {
                driveStore.forgetDrive()
            } label: {
                Label("Forget This Drive", systemImage: "externaldrive.badge.minus")
            }
        }
    }

    private func manage() {
        do {
            try driveStore.manageDrive()
        } catch {
            // Do not loop the ask-once prompt on failure; the Manage
            // button on the drive card remains for retrying.
            driveStore.declineManage()
            errorMessage = error.localizedDescription
        }
    }

    /// REQ-DR-6: ask once per unmanaged drive.
    private var managePromptBinding: Binding<Bool> {
        Binding(
            get: {
                if case .connected(let info) = driveStore.state {
                    return info.needsManagePrompt
                }
                return false
            },
            set: { _ in }
        )
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }
}
