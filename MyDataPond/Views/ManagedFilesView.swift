import SwiftUI
import Photos
import QuickLookThumbnailing
import UIKit
import PondCore

/// Managed Files main view (REQ-MI-3, REQ-MI-8, REQ-MI-9): keyword
/// search, horizontal sort bar (tap sorts, long-press filters the
/// column), top 100 with Load More, status pills, and
/// multi-selection with batch Copy to Drive / Move to Drive /
/// Bring Back from Drive.
struct ManagedFilesView: View {
    @EnvironmentObject private var store: ManagedIndexStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    @State private var searchText = ""
    @State private var sortField: PondManagedSortField = .name
    @State private var sortAscending = true
    @State private var limit = PondManagedIndex.pageSize
    @State private var selectedIDs: Set<String> = []
    @State private var previewURL: URL?
    @State private var previewAccessing: URL?
    /// Selection awaiting Move to Drive confirmation (REQ-MI-4:
    /// moving removes the iPhone copies, so it always confirms).
    @State private var pendingMoveIDs: Set<String>?
    /// REQ-MI-9: long-press column filters, AND-combined with the
    /// keyword search.
    @State private var columnFilter = PondManagedFilter()
    @State private var filterField: PondManagedSortField?

    private var filtered: [PondManagedEntry] {
        PondManagedIndex.sorted(
            PondManagedIndex.apply(
                columnFilter,
                to: PondManagedIndex.filter(store.entries, query: searchText)),
            by: sortField,
            ascending: sortAscending)
    }

    private var page: PondManagedIndex.Page {
        PondManagedIndex.page(filtered, limit: limit)
    }

    private var copyCount: Int {
        PondManagedIndex.copyToDriveEligible(store.entries, selectedIDs: selectedIDs).count
    }

    private var moveCount: Int {
        PondManagedIndex.moveToDriveEligible(store.entries, selectedIDs: selectedIDs).count
    }

    private var bringBackCount: Int {
        PondManagedIndex.bringBackEligible(store.entries, selectedIDs: selectedIDs).count
    }

    private var pendingMoveCount: Int {
        guard let pendingMoveIDs else { return 0 }
        return PondManagedIndex.moveToDriveEligible(
            store.entries, selectedIDs: pendingMoveIDs).count
    }

    var body: some View {
        VStack(spacing: 0) {
            searchField
            sortBar
            if !selectedIDs.isEmpty {
                selectionBar
            }
            list
        }
        .navigationTitle("Managed Files")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    ManagedSettingsView()
                } label: {
                    Image(systemName: "gearshape")
                }
                .accessibilityLabel("Managed folders and files settings")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await store.refresh() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(store.isBusy)
                .accessibilityLabel("Refresh index")
            }
        }
        .overlay {
            if store.isBusy {
                ProgressView()
                    .padding()
                    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
        .refreshable { await store.refresh() }
        .onAppear { store.refreshIfNeeded() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                Task { await store.refresh() }
            }
        }
        .onChange(of: searchText) { _, _ in
            limit = PondManagedIndex.pageSize
        }
        .onChange(of: columnFilter) { _, _ in
            limit = PondManagedIndex.pageSize
        }
        .sheet(isPresented: filterSheetBinding) {
            if let filterField {
                ManagedFilterSheet(
                    field: filterField,
                    filter: $columnFilter,
                    entries: store.entries)
            }
        }
        .sheet(item: previewBinding) { item in
            QuickLookPreview(url: item.url)
                .ignoresSafeArea()
                .onDisappear {
                    previewAccessing?.stopAccessingSecurityScopedResource()
                    previewAccessing = nil
                }
        }
        .alert("Managed Files", isPresented: summaryBinding) {
            Button("OK", role: .cancel) { store.summaryMessage = nil }
        } message: {
            Text(store.summaryMessage ?? "")
        }
        .alert("Could not finish", isPresented: errorBinding) {
            Button("OK", role: .cancel) { store.errorMessage = nil }
        } message: {
            Text(store.errorMessage ?? "")
        }
        .confirmationDialog(
            "Move to Drive?",
            isPresented: moveConfirmationBinding,
            titleVisibility: .visible
        ) {
            Button("Move \(pendingMoveCount) File(s) to Drive", role: .destructive) {
                if let pendingMoveIDs {
                    Task { await store.moveToDrive(selectedIDs: pendingMoveIDs) }
                }
                pendingMoveIDs = nil
            }
            Button("Cancel", role: .cancel) { pendingMoveIDs = nil }
        } message: {
            Text("\(pendingMoveCount) file(s) will be removed from this iPhone. They will remain on the drive, and you can bring them back later.")
        }
    }

    // MARK: - Header controls

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search managed files", text: $searchText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal)
        .padding(.top, 8)
    }

    /// REQ-MI-3/REQ-MI-9: horizontal slide/tap sort bar. Tap sorts
    /// (tapping the active field flips direction); long-press opens
    /// that column's filter sheet. Changing sort or filter resets
    /// to the top 100. A funnel + count marks an active filter.
    private var sortBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(PondManagedSortField.allCases, id: \.self) { field in
                    sortButton(field)
                }
                if !columnFilter.isEmpty {
                    Button {
                        columnFilter = PondManagedFilter()
                    } label: {
                        Label("Clear Filters", systemImage: "line.3.horizontal.decrease.circle.fill")
                            .font(.subheadline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.red.opacity(0.15), in: Capsule())
                            .foregroundStyle(Color.red)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private func sortButton(_ field: PondManagedSortField) -> some View {
        let active = columnFilter.activeCount(for: field)
        return HStack(spacing: 4) {
            Text(field.label)
            if sortField == field {
                Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                    .imageScale(.small)
            }
            if active > 0 {
                Image(systemName: "line.3.horizontal.decrease.circle.fill")
                    .imageScale(.small)
                Text("\(active)")
            }
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            sortField == field ? Color.accentColor : Color.secondary.opacity(0.15),
            in: Capsule())
        .foregroundStyle(sortField == field ? Color.white : Color.primary)
        .contentShape(Capsule())
        // Tap and long-press are mutually exclusive here: a quick
        // tap sorts, holding opens the filter sheet, and a
        // horizontal drag scrolls the bar instead of either.
        .onTapGesture {
            if sortField == field {
                sortAscending.toggle()
            } else {
                sortField = field
                sortAscending = true
            }
            limit = PondManagedIndex.pageSize
        }
        .onLongPressGesture(minimumDuration: 0.45) {
            filterField = field
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(
            "\(field.label), sort\(active > 0 ? ", filter active" : "")")
        .accessibilityHint("Tap to sort. Long-press to filter.")
        .accessibilityAction(named: "Filter") { filterField = field }
    }

    /// REQ-MI-8: selection count, Select All (all filtered files,
    /// not just the visible page), Clear, and the three batch
    /// actions with eligible counts.
    private var selectionBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("\(selectedIDs.count) selected")
                    .font(.subheadline)
                    .fontWeight(.semibold)
                Spacer()
                Button("Select All \(filtered.count) Filtered") {
                    selectedIDs = Set(filtered.map(\.id))
                }
                .font(.subheadline)
                Button("Clear") {
                    selectedIDs = []
                }
                .font(.subheadline)
            }
            HStack(spacing: 12) {
                Button {
                    Task { await store.copyToDrive(selectedIDs: selectedIDs) }
                } label: {
                    Label("Copy to Drive \(copyCount)", systemImage: "arrow.up.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(copyCount == 0 || store.isBusy || !store.isDriveManaged)

                Button {
                    Task { await store.bringBack(selectedIDs: selectedIDs) }
                } label: {
                    Label("Bring Back \(bringBackCount)", systemImage: "arrow.down.doc")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(bringBackCount == 0 || store.isBusy || !store.isDriveConnected)
            }
            Button(role: .destructive) {
                pendingMoveIDs = selectedIDs
            } label: {
                Label("Move to Drive \(moveCount)", systemImage: "arrow.up.doc.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(moveCount == 0 || store.isBusy || !store.isDriveManaged)
            Text("Copy to Drive copies Local files to the drive's MyDataPond folder; Bring Back copies Remote files to the iPhone MyDataPond folder. Move to Drive also removes the iPhone copy. Ineligible files are skipped.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.08))
    }

    // MARK: - List

    private var list: some View {
        List {
            photosBanner
            if !store.isDriveConnected {
                Label("No drive connected — showing local files and last known drive state.",
                      systemImage: "externaldrive.badge.xmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if !store.isDriveManaged {
                Label("This drive is not managed yet. Manage it from Home to copy or move files to it and keep its index.",
                      systemImage: "externaldrive")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            if page.total == 0 && !store.isBusy {
                Text(searchText.isEmpty && columnFilter.isEmpty
                    ? "No managed files yet. Photos and the MyDataPond folders are managed automatically; add more folders or files in settings (gear)."
                    : "No managed files match the current search and filters.")
                    .foregroundStyle(.secondary)
            }

            ForEach(page.visible) { entry in
                row(for: entry)
                    .contentShape(Rectangle())
                    .onTapGesture { toggleSelection(entry) }
                    .contextMenu { menuItems(for: entry) }
            }

            if page.total > 0 {
                VStack(spacing: 8) {
                    Text("Showing \(page.visible.count) of \(page.total)")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if page.hasMore {
                        Button("Load More") {
                            limit = PondManagedIndex.nextLimit(
                                current: limit, total: page.total)
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity)
                .listRowSeparator(.hidden)
            }
        }
        .listStyle(.plain)
    }

    /// REQ-MI-10: when the Photos toggle is on but access is not
    /// full, say so in the list instead of prompting silently.
    /// Not-determined offers the one-time request; denied points
    /// to Settings; limited notes only selected items are indexed.
    @ViewBuilder
    private var photosBanner: some View {
        if store.managePhotos {
            switch store.photosAuthorization {
            case .notDetermined:
                VStack(alignment: .leading, spacing: 6) {
                    Label("Photos is a managed source, but MyDataPond does not have access yet. Allow access to index your photos and videos here.",
                          systemImage: "photo.on.rectangle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Allow Photos Access") {
                        Task { await store.requestPhotosAccess() }
                    }
                    .buttonStyle(.bordered)
                }
            case .denied, .restricted:
                VStack(alignment: .leading, spacing: 6) {
                    Label("Photos access is denied, so Photos items cannot be indexed. Allow it in Settings, or turn Photos off in Managed Files settings.",
                          systemImage: "photo.on.rectangle")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Button("Open Settings") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            openURL(url)
                        }
                    }
                    .buttonStyle(.bordered)
                }
            case .limited:
                Label("Limited Photos access — only the photos you selected are indexed.",
                      systemImage: "photo.on.rectangle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            case .authorized:
                EmptyView()
            @unknown default:
                EmptyView()
            }
        }
    }

    private func row(for entry: PondManagedEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
            // REQ-MI-12: thumbnail at the left of the row.
            ManagedThumbnailView(entry: entry)

            Image(systemName: selectedIDs.contains(entry.id)
                ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(selectedIDs.contains(entry.id)
                    ? Color.accentColor : Color.secondary)
                .font(.title3)
                .accessibilityLabel(selectedIDs.contains(entry.id) ? "Selected" : "Not selected")

            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.body)
                    .lineLimit(2)
                Text("\(entry.typeLabel) · \(PondFormat.byteSize(entry.size)) · \(entry.modified.formatted(date: .abbreviated, time: .shortened))")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text(entry.locationText)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer()
            statusPill(entry.status)
        }
        .padding(.vertical, 2)
    }

    private func statusPill(_ status: PondManagedStatus) -> some View {
        Text(status.label)
            .font(.caption)
            .fontWeight(.semibold)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(pillColor(status).opacity(0.18), in: Capsule())
            .foregroundStyle(pillColor(status))
    }

    private func pillColor(_ status: PondManagedStatus) -> Color {
        switch status {
        case .synced: return .green
        case .local: return .blue
        case .remote: return .orange
        case .missing: return .red
        }
    }

    @ViewBuilder
    private func menuItems(for entry: PondManagedEntry) -> some View {
        if entry.canCopyToDrive {
            Button {
                Task { await store.copyToDrive(selectedIDs: [entry.id]) }
            } label: {
                Label("Copy to Drive", systemImage: "arrow.up.doc")
            }
            .disabled(!store.isDriveManaged || store.isBusy)
        }
        if entry.canMoveToDrive {
            Button(role: .destructive) {
                pendingMoveIDs = [entry.id]
            } label: {
                Label("Move to Drive", systemImage: "arrow.up.doc.fill")
            }
            .disabled(!store.isDriveManaged || store.isBusy)
        }
        if entry.canBringBack {
            Button {
                Task { await store.bringBack(selectedIDs: [entry.id]) }
            } label: {
                Label("Bring Back from Drive", systemImage: "arrow.down.doc")
            }
            .disabled(!store.isDriveConnected || store.isBusy)
        }
        if entry.status != .missing {
            Button {
                preview(entry)
            } label: {
                Label("Preview", systemImage: "eye")
            }
        }
    }

    private func toggleSelection(_ entry: PondManagedEntry) {
        if selectedIDs.contains(entry.id) {
            selectedIDs.remove(entry.id)
        } else {
            selectedIDs.insert(entry.id)
        }
    }

    private func preview(_ entry: PondManagedEntry) {
        // REQ-MI-10: a Photos copy has no file URL; export the
        // original to a temp file for Quick Look.
        if entry.localPresent, entry.local?.kind == .photos {
            Task {
                if let url = await store.exportPhotosPreview(for: entry) {
                    previewAccessing = nil
                    previewURL = url
                } else {
                    store.errorMessage = "That Photos item could not be exported to preview."
                }
            }
            return
        }
        guard let target = store.previewTarget(for: entry) else {
            store.errorMessage = "That copy is not available to preview."
            return
        }
        previewAccessing = target.accessing
        previewURL = target.url
    }

    // MARK: - Bindings

    private struct PreviewItem: Identifiable {
        var url: URL
        var id: String { url.path }
    }

    private var previewBinding: Binding<PreviewItem?> {
        Binding(
            get: { previewURL.map { PreviewItem(url: $0) } },
            set: { if $0 == nil { previewURL = nil } }
        )
    }

    private var summaryBinding: Binding<Bool> {
        Binding(
            get: { store.summaryMessage != nil },
            set: { if !$0 { store.summaryMessage = nil } }
        )
    }

    private var moveConfirmationBinding: Binding<Bool> {
        Binding(
            get: { pendingMoveIDs != nil },
            set: { if !$0 { pendingMoveIDs = nil } }
        )
    }

    private var filterSheetBinding: Binding<Bool> {
        Binding(
            get: { filterField != nil },
            set: { if !$0 { filterField = nil } }
        )
    }

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )
    }
}

/// REQ-MI-12: square thumbnail at the left of a Managed Files
/// row. Photos entries load from PhotoKit; image/video/PDF files
/// from QuickLook thumbnailing at the present copy's URL; anything
/// else (non-media, Missing, unresolvable) shows a type icon in
/// the same square. Loads lazily per visible row (.task), cached
/// in memory; scanning does no thumbnail work.
private struct ManagedThumbnailView: View {
    var entry: PondManagedEntry

    @EnvironmentObject private var store: ManagedIndexStore
    @Environment(\.displayScale) private var displayScale
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 48
    @State private var image: UIImage?
    /// Key of the load currently shown; guards against a late
    /// callback landing on a reused row for another entry.
    @State private var loadedKey: String?

    /// Identity of what the thumbnail shows: entry, its copies,
    /// size/modified (a changed file re-loads), and a size bucket
    /// so Dynamic Type changes do not thrash the cache.
    private var cacheKey: String {
        let bucket = Int(side / 16)
        return [
            entry.id,
            String(entry.size),
            String(Int(entry.modified.timeIntervalSince1970)),
            entry.local?.sourceID ?? entry.local?.relativePath ?? "-",
            entry.remote?.relativePath ?? "-",
            String(bucket),
        ].joined(separator: "|")
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: 8)
                .fill(.quaternary)
                .frame(width: side, height: side)
                .overlay {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: side, height: side)
                    } else {
                        Image(systemName: placeholderIcon)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            if PondMedia.kind(forFileName: entry.name) == .video {
                Image(systemName: "play.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
                    .padding(2)
            }
        }
        .accessibilityHidden(true)
        .task(id: cacheKey) { load() }
    }

    private var placeholderIcon: String {
        switch PondMedia.kind(forFileName: entry.name) {
        case .image: return "photo"
        case .video: return "film"
        case nil:
            switch (entry.name as NSString).pathExtension.lowercased() {
            case "pdf": return "doc.richtext"
            case "mp3", "m4a", "wav", "aac", "flac": return "music.note"
            case "zip", "rar", "7z", "tar", "gz": return "archivebox"
            case "txt", "md", "rtf", "doc", "docx", "pages": return "doc.text"
            case "xls", "xlsx", "csv", "numbers": return "tablecells"
            case "ppt", "pptx", "key": return "rectangle.on.rectangle"
            default: return "doc"
            }
        }
    }

    @MainActor
    private func load() {
        let key = cacheKey
        if loadedKey != key { image = nil }
        loadedKey = key
        if let cached = ManagedThumbnailCache.shared.object(forKey: key as NSString) {
            image = cached
            return
        }
        // Photos copy present: PhotoKit thumbnail for the asset.
        // Network access stays off — a 100-row list must not start
        // an iCloud download storm; Photos keeps local thumbnails
        // for most assets, and the icon covers the rest.
        if entry.localPresent, entry.local?.kind == .photos,
           let assetID = entry.local?.sourceID {
            let fetched = PHAsset.fetchAssets(
                withLocalIdentifiers: [assetID], options: nil)
            guard let asset = fetched.firstObject else { return }
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.resizeMode = .fast
            options.isNetworkAccessAllowed = false
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(
                    width: side * displayScale,
                    height: side * displayScale),
                contentMode: .aspectFill,
                options: options
            ) { result, _ in
                // Opportunistic: degraded first, then final.
                guard let result else { return }
                Task { @MainActor in
                    guard loadedKey == key else { return }
                    image = result
                    ManagedThumbnailCache.shared.setObject(
                        result, forKey: key as NSString)
                }
            }
            return
        }
        // File copy: QuickLook thumbnail (image/video/PDF only).
        guard PondMedia.hasThumbnail(forFileName: entry.name),
              let target = store.previewTarget(for: entry)
        else { return }
        let request = QLThumbnailGenerator.Request(
            fileAt: target.url,
            size: CGSize(width: side, height: side),
            scale: displayScale,
            representationTypes: .thumbnail)
        QLThumbnailGenerator.shared.generateRepresentations(for: request) {
            representation, _, _ in
            let result = representation?.uiImage
            Task { @MainActor in
                target.accessing?.stopAccessingSecurityScopedResource()
                guard loadedKey == key, let result else { return }
                image = result
                ManagedThumbnailCache.shared.setObject(
                    result, forKey: key as NSString)
            }
        }
    }
}

/// REQ-MI-12: in-memory row-thumbnail cache (NSCache evicts under
/// memory pressure). Keyed by ManagedThumbnailView.cacheKey.
private enum ManagedThumbnailCache {
    static let shared: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 300
        return cache
    }()
}

/// REQ-MI-9: filter sheet for one sort-bar column, opened by
/// long-pressing its button. Edits apply live (the list behind
/// updates, paging resets to the top 100).
private struct ManagedFilterSheet: View {
    let field: PondManagedSortField
    @Binding var filter: PondManagedFilter
    let entries: [PondManagedEntry]
    @Environment(\.dismiss) private var dismiss

    // Time sheet state, seeded from the filter in init.
    @State private var timeMode: TimeMode
    @State private var singleDay: Date
    @State private var rangeFrom: Date
    @State private var rangeTo: Date
    // Size sheet state (decimal MB text; empty = unbounded).
    @State private var minMB: String
    @State private var maxMB: String

    private enum TimeMode: String, CaseIterable {
        case any = "Any Time"
        case day = "Single Day"
        case range = "Date Range"
    }

    init(field: PondManagedSortField, filter: Binding<PondManagedFilter>, entries: [PondManagedEntry]) {
        self.field = field
        self._filter = filter
        self.entries = entries
        let current = filter.wrappedValue
        let calendar = Calendar.current
        if let from = current.createdFrom, let to = current.createdTo,
           calendar.isDate(from, inSameDayAs: to) {
            _timeMode = State(initialValue: .day)
            _singleDay = State(initialValue: from)
        } else if current.createdFrom != nil || current.createdTo != nil {
            _timeMode = State(initialValue: .range)
            _singleDay = State(initialValue: Date())
        } else {
            _timeMode = State(initialValue: .any)
            _singleDay = State(initialValue: Date())
        }
        _rangeFrom = State(initialValue: current.createdFrom ?? Date())
        _rangeTo = State(initialValue: current.createdTo ?? Date())
        _minMB = State(initialValue: Self.mbText(current.minSize))
        _maxMB = State(initialValue: Self.mbText(current.maxSize))
    }

    private static func mbText(_ bytes: Int64?) -> String {
        guard let bytes else { return "" }
        let mb = Double(bytes) / 1_000_000
        return mb == mb.rounded() ? String(Int(mb)) : String(mb)
    }

    var body: some View {
        NavigationStack {
            Form {
                content
                Section {
                    Button("Clear This Filter", role: .destructive) {
                        clearThisFilter()
                    }
                    .disabled(filter.activeCount(for: field) == 0)
                    if !filter.isEmpty {
                        Button("Clear All Filters", role: .destructive) {
                            filter = PondManagedFilter()
                            timeMode = .any
                            minMB = ""
                            maxMB = ""
                        }
                    }
                }
            }
            .navigationTitle("Filter by \(field.label)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    @ViewBuilder
    private var content: some View {
        switch field {
        case .name:
            Section("Name Contains") {
                TextField("Substring", text: $filter.nameSubstring)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text("Case- and accent-insensitive substring match.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .type:
            checklist(
                title: "Types",
                options: PondManagedIndex.distinctTypes(entries),
                isSelected: { filter.types.contains($0) },
                toggle: { toggle($0, in: \.types) })
        case .time:
            Section("Created") {
                Picker("When", selection: $timeMode) {
                    ForEach(TimeMode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .onChange(of: timeMode) { _, _ in applyTime() }
                if timeMode == .day {
                    DatePicker("Day", selection: $singleDay, displayedComponents: .date)
                        .onChange(of: singleDay) { _, _ in applyTime() }
                } else if timeMode == .range {
                    DatePicker("From", selection: $rangeFrom, displayedComponents: .date)
                        .onChange(of: rangeFrom) { _, _ in applyTime() }
                    DatePicker("To", selection: $rangeTo, displayedComponents: .date)
                        .onChange(of: rangeTo) { _, _ in applyTime() }
                }
                Text("Files with no created date are hidden while a time filter is on.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .size:
            Section("Size (MB)") {
                TextField("Minimum MB", text: $minMB)
                    .keyboardType(.decimalPad)
                    .onChange(of: minMB) { _, _ in applySize() }
                TextField("Maximum MB", text: $maxMB)
                    .keyboardType(.decimalPad)
                    .onChange(of: maxMB) { _, _ in applySize() }
                Text("Leave a field empty for no limit. 1 MB = 1,000,000 bytes.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .status:
            checklist(
                title: "Status",
                options: PondManagedStatus.allCases.map { status in
                    (label: status.label,
                     count: entries.filter { $0.status == status }.count)
                },
                isSelected: { label in
                    PondManagedStatus.allCases.first { $0.label == label }
                        .map { filter.statuses.contains($0) } ?? false
                },
                toggle: { label in
                    guard let status = PondManagedStatus.allCases
                        .first(where: { $0.label == label }) else { return }
                    if filter.statuses.contains(status) {
                        filter.statuses.remove(status)
                    } else {
                        filter.statuses.insert(status)
                    }
                })
        case .location:
            checklist(
                title: "Locations",
                options: PondManagedIndex.distinctLocations(entries),
                isSelected: { filter.locations.contains($0) },
                toggle: { toggle($0, in: \.locations) })
        }
    }

    private func checklist(
        title: String,
        options: [(label: String, count: Int)],
        isSelected: @escaping (String) -> Bool,
        toggle: @escaping (String) -> Void
    ) -> some View {
        Section(title) {
            if options.isEmpty {
                Text("Nothing to filter by yet.")
                    .foregroundStyle(.secondary)
            }
            ForEach(options, id: \.label) { option in
                Button {
                    toggle(option.label)
                } label: {
                    HStack {
                        Image(systemName: isSelected(option.label)
                            ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(isSelected(option.label)
                                ? Color.accentColor : Color.secondary)
                        Text(option.label)
                            .foregroundStyle(Color.primary)
                        Spacer()
                        Text("\(option.count)")
                            .foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func toggle(
        _ label: String,
        in keyPath: WritableKeyPath<PondManagedFilter, Set<String>>
    ) {
        if filter[keyPath: keyPath].contains(label) {
            filter[keyPath: keyPath].remove(label)
        } else {
            filter[keyPath: keyPath].insert(label)
        }
    }

    private func applyTime() {
        let calendar = Calendar.current
        switch timeMode {
        case .any:
            filter.createdFrom = nil
            filter.createdTo = nil
        case .day:
            filter.createdFrom = calendar.startOfDay(for: singleDay)
            filter.createdTo = calendar.date(
                byAdding: DateComponents(day: 1, second: -1),
                to: calendar.startOfDay(for: singleDay))
        case .range:
            let from = calendar.startOfDay(for: min(rangeFrom, rangeTo))
            let toDay = calendar.startOfDay(for: max(rangeFrom, rangeTo))
            filter.createdFrom = from
            filter.createdTo = calendar.date(
                byAdding: DateComponents(day: 1, second: -1), to: toDay)
        }
    }

    private func applySize() {
        filter.minSize = Self.bytes(fromMBText: minMB)
        filter.maxSize = Self.bytes(fromMBText: maxMB)
    }

    private static func bytes(fromMBText text: String) -> Int64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let mb = Double(trimmed), mb >= 0 else {
            return nil
        }
        return Int64((mb * 1_000_000).rounded())
    }

    private func clearThisFilter() {
        switch field {
        case .name: filter.nameSubstring = ""
        case .type: filter.types = []
        case .time:
            filter.createdFrom = nil
            filter.createdTo = nil
            timeMode = .any
        case .size:
            filter.minSize = nil
            filter.maxSize = nil
            minMB = ""
            maxMB = ""
        case .status: filter.statuses = []
        case .location: filter.locations = []
        }
    }
}
