import SwiftUI
import Photos
import UIKit

/// Photos browser (REQ-PH-1...REQ-PH-3): Recents and user albums as a
/// thumbnail grid, multi-select, copy originals to the drive or to the
/// MyDataPond folder. Authorization is asked once; iOS remembers it.
struct PhotosView: View {
    @EnvironmentObject private var driveStore: DriveStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .body) private var gridMinimum: CGFloat = 100

    @State private var status: PHAuthorizationStatus = PhotosService.readWriteStatus()
    @State private var albums: [PhotoAlbumInfo] = []
    @State private var selectedAlbum: PhotoAlbumInfo?
    @State private var fetchResult: PHFetchResult<PHAsset>?
    @State private var selection: Set<String> = []
    @State private var isBusy = false
    @State private var showDrivePicker = false
    @State private var errorMessage: String?
    @State private var infoMessage: String?

    private var canBrowse: Bool {
        status == .authorized || status == .limited
    }

    var body: some View {
        Group {
            switch status {
            case .authorized, .limited:
                browser
            case .denied, .restricted:
                deniedView
            case .notDetermined:
                ProgressView("Asking for Photos access…")
            @unknown default:
                deniedView
            }
        }
        .navigationTitle("Photos")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbarContent }
        .overlay {
            if isBusy {
                ProgressView()
                    .padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .sheet(isPresented: $showDrivePicker) {
            if let root = driveStore.connectedRoot {
                MovePickerView(
                    root: root,
                    rootTitle: driveName,
                    confirmTitle: "Copy Here"
                ) { destination in
                    copySelection(to: destination)
                }
            }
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
        .task { await prepare() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // The user may have changed access in Settings.
                let refreshed = PhotosService.readWriteStatus()
                if refreshed != status {
                    status = refreshed
                    if canBrowse { loadAlbums() }
                }
            }
        }
    }

    // MARK: - Browser

    private var browser: some View {
        VStack(spacing: 0) {
            if status == .limited {
                limitedBanner
            }
            albumBar
            Divider()
            if let fetchResult, fetchResult.count > 0 {
                ScrollView {
                    LazyVGrid(
                        columns: [GridItem(.adaptive(minimum: gridMinimum), spacing: 2)],
                        spacing: 2
                    ) {
                        ForEach(0..<fetchResult.count, id: \.self) { index in
                            let asset = fetchResult.object(at: index)
                            PhotoThumbnailCell(
                                asset: asset,
                                isSelected: selection.contains(asset.localIdentifier)
                            ) {
                                toggle(asset.localIdentifier)
                            }
                        }
                    }
                }
                .refreshable { loadAlbums() }
            } else {
                Spacer()
                Text("No photos or videos here.")
                    .foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private var albumBar: some View {
        HStack {
            Menu {
                ForEach(albums) { album in
                    Button {
                        select(album)
                    } label: {
                        if album.id == selectedAlbum?.id {
                            Label("\(album.title) (\(album.count))", systemImage: "checkmark")
                        } else {
                            Text("\(album.title) (\(album.count))")
                        }
                    }
                }
            } label: {
                Label(selectedAlbum?.title ?? "Recents", systemImage: "rectangle.stack")
                    .font(.headline)
            }
            Spacer()
            if !selection.isEmpty {
                Button("Clear") { selection = [] }
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private var limitedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.circle")
            Text("Limited access: only the photos you selected are shown. Change this in Settings > Privacy & Security > Photos > MyDataPond.")
                .font(.footnote)
            Spacer()
            Button("Settings") { openSettings() }
                .font(.footnote)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.thinMaterial)
    }

    private var deniedView: some View {
        VStack(spacing: 12) {
            Image(systemName: "photo.on.rectangle.angled")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("Photos access is off")
                .font(.headline)
            Text("MyDataPond needs permission to read your Photos library so it can copy photos and videos to your drive. Allow access in Settings > Privacy & Security > Photos > MyDataPond.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button {
                openSettings()
            } label: {
                Label("Open Settings", systemImage: "gear")
            }
            .buttonStyle(.borderedProminent)
        }
        .padding()
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .bottomBar) {
            if canBrowse {
                Text(selection.isEmpty ? "Tap to select" : "\(selection.count) selected")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Spacer()
                Menu {
                    Button {
                        copySelection(to: driveStore.localRoot)
                    } label: {
                        Label("Copy to MyDataPond", systemImage: "iphone")
                    }
                    Button {
                        showDrivePicker = true
                    } label: {
                        Label("Copy to Drive…", systemImage: "externaldrive")
                    }
                    .disabled(driveStore.connectedRoot == nil)
                    if driveStore.connectedRoot == nil {
                        Text("Connect a USB drive to copy there.")
                    }
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
                .disabled(selection.isEmpty || isBusy)
            }
        }
    }

    // MARK: - Actions

    private var driveName: String {
        if case .connected(let info) = driveStore.state {
            return info.name
        }
        return "USB Drive"
    }

    @MainActor private func prepare() async {
        if status == .notDetermined {
            status = await PhotosService.requestReadWrite()
        }
        if canBrowse {
            loadAlbums()
        }
    }

    @MainActor private func loadAlbums() {
        albums = PhotosService.albums()
        let keep = selectedAlbum.flatMap { current in
            albums.first { $0.id == current.id }
        }
        select(keep ?? albums.first)
    }

    @MainActor private func select(_ album: PhotoAlbumInfo?) {
        selectedAlbum = album
        selection = []
        fetchResult = album.map { PhotosService.assets(in: $0) }
    }

    @MainActor private func toggle(_ id: String) {
        if selection.contains(id) {
            selection.remove(id)
        } else {
            selection.insert(id)
        }
    }

    @MainActor private func copySelection(to destination: URL) {
        let ids = Array(selection)
        guard !ids.isEmpty else { return }
        isBusy = true
        Task {
            do {
                let copied = try await PhotosService.copyAssets(withIDs: ids, toFolder: destination)
                selection = []
                infoMessage = copied == 1
                    ? "Copied 1 item to \(destination.lastPathComponent)."
                    : "Copied \(copied) items to \(destination.lastPathComponent)."
            } catch {
                errorMessage = error.localizedDescription
            }
            isBusy = false
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            openURL(url)
        }
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )
    }

    private var infoBinding: Binding<Bool> {
        Binding(
            get: { infoMessage != nil },
            set: { if !$0 { infoMessage = nil } }
        )
    }
}

/// One thumbnail with selection checkmark and video duration (REQ-PH-2).
private struct PhotoThumbnailCell: View {
    var asset: PHAsset
    var isSelected: Bool
    var onTap: () -> Void

    @State private var image: UIImage?

    var body: some View {
        Button(action: onTap) {
            ZStack(alignment: .topTrailing) {
                Rectangle()
                    .fill(.quaternary)
                    .aspectRatio(1, contentMode: .fit)
                    .overlay {
                        if let image {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Image(systemName: asset.mediaType == .video ? "film" : "photo")
                                .foregroundStyle(.secondary)
                        }
                    }
                    .clipped()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(isSelected ? .blue : .white)
                    .shadow(radius: 2)
                    .padding(4)
                if asset.mediaType == .video {
                    VStack {
                        Spacer()
                        HStack {
                            Text(durationText)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .shadow(radius: 2)
                            Spacer()
                        }
                    }
                    .padding(4)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(asset.mediaType == .video ? "Video" : "Photo")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .task(id: asset.localIdentifier) { loadThumbnail() }
    }

    private var durationText: String {
        let total = Int(asset.duration.rounded())
        return "\(total / 60):\(String(format: "%02d", total % 60))"
    }

    private func loadThumbnail() {
        image = nil
        let requestedID = asset.localIdentifier
        let options = PHImageRequestOptions()
        options.deliveryMode = .opportunistic
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 300, height: 300),
            contentMode: .aspectFill,
            options: options
        ) { result, _ in
            // Opportunistic delivery may call back more than once
            // (degraded thumbnail first, then the full one).
            guard let result else { return }
            Task { @MainActor in
                // The cell may have been reused for another asset.
                if asset.localIdentifier == requestedID {
                    image = result
                }
            }
        }
    }
}
