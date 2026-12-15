import SwiftUI
import PondCore

/// Managed Files main view (REQ-MI-3, REQ-MI-8): keyword search,
/// horizontal sort bar, top 100 with Load More, status pills, and
/// multi-selection with batch Copy to Drive / Move to Drive /
/// Bring Back from Drive.
struct ManagedFilesView: View {
    @EnvironmentObject private var store: ManagedIndexStore
    @Environment(\.scenePhase) private var scenePhase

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

    private var filtered: [PondManagedEntry] {
        PondManagedIndex.sorted(
            PondManagedIndex.filter(store.entries, query: searchText),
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

    /// REQ-MI-3: horizontal slide/tap sort bar. Tapping the active
    /// field flips direction; changing sort resets to the top 100.
    private var sortBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(PondManagedSortField.allCases, id: \.self) { field in
                    Button {
                        if sortField == field {
                            sortAscending.toggle()
                        } else {
                            sortField = field
                            sortAscending = true
                        }
                        limit = PondManagedIndex.pageSize
                    } label: {
                        HStack(spacing: 4) {
                            Text(field.label)
                            if sortField == field {
                                Image(systemName: sortAscending ? "arrow.up" : "arrow.down")
                                    .imageScale(.small)
                            }
                        }
                        .font(.subheadline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            sortField == field ? Color.accentColor : Color.secondary.opacity(0.15),
                            in: Capsule())
                        .foregroundStyle(sortField == field ? Color.white : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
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
                Text(searchText.isEmpty
                    ? "No managed files yet. Files in the MyDataPond folders are managed automatically; add more folders or files in settings (gear)."
                    : "No managed files match “\(searchText)”.")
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

    private func row(for entry: PondManagedEntry) -> some View {
        HStack(alignment: .top, spacing: 12) {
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

    private var errorBinding: Binding<Bool> {
        Binding(
            get: { store.errorMessage != nil },
            set: { if !$0 { store.errorMessage = nil } }
        )
    }
}
