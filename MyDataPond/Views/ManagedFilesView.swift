import SwiftUI
import Photos
import QuickLookThumbnailing
import UIKit
import PondCore

/// Managed Files root view (REQ-UI-1, REQ-MI-3, REQ-MI-8,
/// REQ-MI-9): keyword
/// search, horizontal sort bar (tap sorts, long-press filters the
/// column), top 100 with Load More, status pills, and
/// multi-selection with batch Copy to Drive / Move to Drive /
/// Bring Back from Drive.
struct ManagedFilesView: View {
    @EnvironmentObject private var store: ManagedIndexStore
    @EnvironmentObject private var driveStore: DriveStore
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL

    @State private var searchText = ""
    @State private var mode: PondMode = .archive
    @State private var sortField: PondManagedSortField = .size
    @State private var sortAscending = false
    @State private var limit = PondManagedIndex.pageSize
    @State private var selectedIDs: Set<String> = []
    @State private var previewAccessing: URL?
    /// One sheet at a time (filter / drive picker / preview):
    /// stacked .sheet modifiers on one view are unreliable.
    @State private var activeSheet: ActiveSheet?
    /// Selection awaiting Move to Drive confirmation (REQ-MI-4:
    /// moving removes the iPhone copies, so it always confirms).
    @State private var pendingMoveIDs: Set<String>?
    /// REQ-MI-13: list order captured when Move was tapped, so
    /// the job processes files in the order shown then even if
    /// the sort/search changes while confirming.
    @State private var pendingMoveOrderIDs: [String] = []
    @State private var pendingDeleteIDs: Set<String>?
    @State private var duplicatesMode = false
    @State private var pendingMerge: [[PondManagedEntry]]?
    /// REQ-MI-9: long-press column filters, AND-combined with the
    /// keyword search.
    @State private var columnFilter = PondManagedFilter()
    /// True once the user changes filter/sort in the current
    /// mode; defaults apply only before that.
    @State private var modeStateChosen = false
    /// Suppresses saving while a default/remembered state is
    /// being applied programmatically.
    @State private var applyingModeState = false
    /// Drive connect flow, moved from the old Home view
    /// (REQ-UI-1): folder picker sheet + connect error alert.
    @State private var connectErrorMessage: String?
    @AppStorage("hasSeenWelcome") private var hasSeenWelcome = false
    @State private var showWelcome = false
    @State private var showModePopover = false
    @ScaledMetric(relativeTo: .footnote) private var countDotSize: CGFloat = 8

    private enum ActiveSheet: Identifiable {
        case filter(PondManagedSortField)
        case folderPicker
        case preview(URL)

        var id: String {
            switch self {
            case .filter(let field): return "filter-\(field.rawValue)"
            case .folderPicker: return "folderPicker"
            case .preview(let url): return "preview-\(url.path)"
            }
        }
    }

    private var filtered: [PondManagedEntry] {
        // Missing (orphan) entries are never shown or counted.
        PondManagedIndex.sorted(
            PondManagedIndex.apply(
                columnFilter,
                to: PondManagedIndex.filter(
                    store.entries.filter { $0.status != .missing },
                    query: searchText)),
            by: sortField,
            ascending: sortAscending)
    }

    /// REQ-MI-13: full filtered+sorted list order (all filtered
    /// entries, not just the visible page) handed to batch
    /// actions so transfers process files in list order.
    private var listOrderIDs: [String] { filtered.map(\.id) }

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

    // Body split into typed layers: one giant modifier chain
    // timed out the type-checker in CI (line 159).
    var body: some View { welcomeContent }

    /// First-run welcome, shown once and skippable; reopenable
    /// from Settings > About.
    private var welcomeContent: some View {
        dialogContent
        .sheet(isPresented: $showWelcome) {
            OnboardingView {
                hasSeenWelcome = true
                showWelcome = false
            }
        }
        .task {
            if !hasSeenWelcome { showWelcome = true }
        }
    }

    /// One canvas: contents change per mode, title is the
    /// mode word, mode pill sits top-left.
    private var coreContent: some View {
        modeContent
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                modeMenu
            }
            if mode.showsFiles {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await store.refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(store.isBusy)
                    .accessibilityLabel("Refresh")
                }
            }
        }
        .overlay {
            if store.isBusy && store.activeTransfer == nil {
                VStack(spacing: 8) {
                    ProgressView()
                    Text(store.activityMessage ?? "Working…")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding()
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    @ViewBuilder
    private var modeContent: some View {
        if mode == .settings {
            VStack(spacing: 0) {
                transferCard
                ManagedSettingsView()
            }
        } else {
            fileContent
        }
    }

    private var fileContent: some View {
        VStack(spacing: 0) {
            capacityLine
            driveBanner
                .padding(.horizontal)
                .padding(.top, 4)
            sortBar
            searchField
            .padding(.bottom, 8)
            countLine
            if !selectedIDs.isEmpty {
                selectionBar
            }
            transferCard
            if duplicatesMode {
                duplicatesList
            } else {
                list
            }
        }
    }

    private var observedContent: some View {
        coreContent
        .task { restoreMode(); store.refreshIfNeeded() }
        .onChange(of: sortField) { userChangedModeState() }
        .onChange(of: sortAscending) { userChangedModeState() }
        .onChange(of: columnFilter) { userChangedModeState() }
        .onChange(of: store.entries.count) { _, _ in
            reapplyDefaultIfUnchosen()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // No rescan on return; only drive presence.
                driveStore.recheck()
            }
        }
        .onChange(of: searchText) { _, _ in
            limit = PondManagedIndex.pageSize
        }
        .onChange(of: columnFilter) { _, _ in
            limit = PondManagedIndex.pageSize
        }
    }

    private var sheetContent: some View {
        observedContent
        .confirmationDialog(
            "Merge duplicates?",
            isPresented: Binding(
                get: { pendingMerge != nil },
                set: { if !$0 { pendingMerge = nil } }),
            titleVisibility: .visible
        ) {
            Button("Keep Oldest, Delete Extras", role: .destructive) {
                if let pendingMerge {
                    Task { await store.mergeDuplicates(groups: pendingMerge) }
                }
                pendingMerge = nil
            }
            Button("Cancel", role: .cancel) { pendingMerge = nil }
        } message: {
            Text("Oldest copy in each group is kept. Extra copies are deleted from \(PondDevice.name) and drive.")
        }
        .sheet(item: $activeSheet) { sheet in
            switch sheet {
            case .filter(let field):
                ManagedFilterSheet(
                    field: field,
                    filter: $columnFilter,
                    entries: store.entries)
            case .folderPicker:
                FolderPicker { url in
                    do {
                        try driveStore.connect(to: url)
                        Task { await store.refresh() }
                    } catch {
                        connectErrorMessage = error.localizedDescription
                    }
                }
            case .preview(let url):
                QuickLookPreview(url: url)
                    .ignoresSafeArea()
                    .onDisappear {
                        previewAccessing?.stopAccessingSecurityScopedResource()
                        previewAccessing = nil
                    }
            }
        }
    }

    private var dialogContent: some View {
        sheetContent
        // One alert modifier for every alert this view can show
        // (manage prompt, connect error, action summary, error):
        // stacked .alert modifiers on one view are unreliable.
        .alert(alertTitle, isPresented: alertBinding) {
            alertButtons
        } message: {
            Text(alertMessage)
        }
        .confirmationDialog(
            "Migrate to Drive?",
            isPresented: moveConfirmationBinding,
            titleVisibility: .visible
        ) {
            Button("Migrate \(pendingMoveCount) File(s) to Drive", role: .destructive) {
                if let pendingMoveIDs {
                    let orderIDs = pendingMoveOrderIDs
                    Task {
                        await store.moveToDrive(
                            selectedIDs: pendingMoveIDs, orderedIDs: orderIDs)
                    }
                }
                pendingMoveIDs = nil
                pendingMoveOrderIDs = []
            }
            Button("Cancel", role: .cancel) {
                pendingMoveIDs = nil
                pendingMoveOrderIDs = []
            }
        } message: {
            Text("\(pendingMoveCount) file(s) will be removed from this \(PondDevice.name). They stay on the drive and can be retrieved later.")
        }
        .confirmationDialog(
            "Delete?",
            isPresented: Binding(
                get: { pendingDeleteIDs != nil },
                set: { if !$0 { pendingDeleteIDs = nil } }),
            titleVisibility: .visible
        ) {
            ForEach(deleteOptions, id: \.label) { option in
                Button(option.label, role: .destructive) {
                    if let pendingDeleteIDs {
                        let ids = pendingDeleteIDs
                        selectedIDs = []
                        Task {
                            await store.deleteSelected(
                                selectedIDs: ids, scope: option.scope)
                        }
                    }
                    pendingDeleteIDs = nil
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteIDs = nil
            }
        } message: {
            Text("\(pendingDeleteIDs?.count ?? 0) file(s) selected. This cannot be undone.")
        }
    }

    // MARK: - Header controls

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Search files", text: $searchText)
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
    }

    /// REQ-MI-3/REQ-MI-9: horizontal slide/tap sort bar. Tap sorts
    /// (tapping the active field flips direction); long-press opens
    /// that column's filter sheet. Changing sort or filter resets
    /// to the top 100. A funnel + count marks an active filter.

    /// Top-left mode pill: one icon, one word per mode.
    /// Custom popover (not Menu) so Duplicates can show the
    /// copy icon with a find-glass overlay and the selected
    /// mode a checkmark.
    private var modeMenu: some View {
        Button {
            showModePopover = true
        } label: {
            HStack(spacing: 6) {
                modeIcon(mode)
                Text(mode.label)
                Image(systemName: "chevron.up.chevron.down")
                    .imageScale(.small)
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.accentColor, in: Capsule())
            .foregroundStyle(Color.white)
        }
        .accessibilityLabel("Mode: \(mode.label)")
        .popover(isPresented: $showModePopover) {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(PondMode.allCases, id: \.self) { candidate in
                    Button {
                        showModePopover = false
                        switchMode(to: candidate)
                    } label: {
                        HStack(spacing: 10) {
                            modeIcon(candidate)
                                .frame(minWidth: 28)
                            Text(candidate.label)
                            Spacer()
                            if candidate == mode {
                                Image(systemName: "checkmark")
                            }
                        }
                        .font(.body)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(8)
            .frame(minWidth: 220)
            .presentationCompactAdaptation(.popover)
        }
    }

    @ViewBuilder
    private func modeIcon(_ candidate: PondMode) -> some View {
        switch candidate {
        case .archive:
            Image(systemName: "archivebox")
        case .duplicates:
            // Copy icon with find glass, as before.
            ZStack(alignment: .bottomTrailing) {
                Image(systemName: "doc.on.doc")
                Image(systemName: "magnifyingglass")
                    .font(.caption2)
                    .offset(x: 6, y: 6)
            }
            .padding(.trailing, 4)
        case .retrieve:
            Image(systemName: "arrow.down.doc")
        case .settings:
            Image(systemName: "gearshape")
        }
    }

    /// Visible Location-tree root paths, for mode defaults.
    private var locationRoots: [String] {
        PondManagedIndex.locationTree(store.entries).map(\.path)
    }

    private func applyModeState(_ state: PondModeState) {
        applyingModeState = true
        sortField = state.sortField
        sortAscending = state.ascending
        columnFilter = state.filter
        // onChange fires after this returns; clear next runloop.
        DispatchQueue.main.async { applyingModeState = false }
    }

    private func switchMode(to newMode: PondMode) {
        guard newMode != mode else { return }
        if mode.showsFiles, modeStateChosen { saveModeState() }
        mode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: "pond.mode")
        duplicatesMode = newMode == .duplicates
        limit = PondManagedIndex.pageSize
        // Settings carries no filter/sort state.
        guard newMode.showsFiles else {
            modeStateChosen = false
            return
        }
        let roots = locationRoots
        if let saved = loadModeState(newMode) {
            modeStateChosen = true
            applyModeState(saved.sanitized(roots: roots))
        } else {
            modeStateChosen = false
            applyModeState(newMode.defaultState(roots: roots))
        }
        if duplicatesMode {
            Task { await store.findDuplicates() }
        }
    }

    private func userChangedModeState() {
        guard mode.showsFiles, !applyingModeState else { return }
        modeStateChosen = true
        saveModeState()
    }

    /// Before the user chooses in this mode, defaults track
    /// the visible roots (entries/drive may arrive after the
    /// mode was applied). Once chosen, never re-applied.
    private func reapplyDefaultIfUnchosen() {
        guard mode.showsFiles, !modeStateChosen,
              loadModeState(mode) == nil else { return }
        let state = mode.defaultState(roots: locationRoots)
        if state.filter.locations != columnFilter.locations {
            applyModeState(state)
        }
    }

    private func saveModeState() {
        guard mode.showsFiles else { return }
        let state = PondModeState(
            sortField: sortField, ascending: sortAscending,
            filter: columnFilter)
        if let data = try? JSONEncoder().encode(state) {
            UserDefaults.standard.set(
                data, forKey: "pond.modeState.\(mode.rawValue)")
        }
    }

    private func loadModeState(_ mode: PondMode) -> PondModeState? {
        guard let data = UserDefaults.standard.data(
            forKey: "pond.modeState.\(mode.rawValue)")
        else { return nil }
        return try? JSONDecoder().decode(PondModeState.self, from: data)
    }

    /// Restore remembered mode/state once at launch.
    private func restoreMode() {
        let saved = UserDefaults.standard.string(forKey: "pond.mode")
            .flatMap(PondMode.init(rawValue:)) ?? .archive
        mode = saved
        duplicatesMode = saved == .duplicates
        // Settings carries no filter/sort state.
        guard saved.showsFiles else {
            modeStateChosen = false
            return
        }
        let roots = locationRoots
        if let state = loadModeState(saved) {
            modeStateChosen = true
            applyModeState(state.sanitized(roots: roots))
        } else {
            modeStateChosen = false
            applyModeState(saved.defaultState(roots: roots))
        }
        if duplicatesMode {
            Task { await store.findDuplicates() }
        }
    }

    private var sortBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                HStack(spacing: 0) {
                    ForEach(PondManagedSortField.allCases, id: \.self) { field in
                        sortButton(field)
                    }
                }
                .padding(4)
                .background(Color.secondary.opacity(0.15), in: Capsule())

                if !columnFilter.isEmpty {
                    Button {
                        columnFilter = PondManagedFilter()
                    } label: {
                        Label("Clear", systemImage: "line.3.horizontal.decrease.circle.fill")
                            .font(.subheadline)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 10)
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
            sortField == field ? Color.accentColor : Color.clear,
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
            activeSheet = .filter(field)
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(
            "\(field.label), sort\(active > 0 ? ", filter active" : "")")
        .accessibilityHint("Tap to sort. Long-press to filter.")
        .accessibilityAction(named: "Filter") { activeSheet = .filter(field) }
    }


    /// REQ-DR-8: drive capacity in the main view too — name,
    /// mini segmented bar, free of total. Hidden with no drive
    /// connected (the banner covers that state).
    @ViewBuilder
    private var capacityLine: some View {
        VStack(alignment: .leading, spacing: 8) {
            capacityRow(
                icon: "iphone",
                name: "\(PondDevice.name) · \(store.entries.filter(\.localPresent).count) files",
                total: driveStore.localCapacity.total,
                free: driveStore.localCapacity.free,
                managed: PondManagedIndex.managedLocalBytes(store.entries))
            if let info = store.connectedInfo {
                capacityRow(
                    icon: "externaldrive",
                    name: "\(info.name) · \(store.entries.filter(\.remotePresent).count) files",
                    total: info.totalCapacity,
                    free: info.freeCapacity,
                    managed: info.isManaged
                        ? PondManagedIndex.managedRemoteBytes(store.entries)
                        : 0)
            }
        }
        .padding(.horizontal)
        .padding(.top, 8)
    }

    @ViewBuilder
    private func capacityRow(
        icon: String, name: String,
        total: Int64, free: Int64, managed: Int64
    ) -> some View {
        if let segments = PondFormat.capacitySegments(
            total: total, free: free, managed: managed) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Image(systemName: icon)
                    Text(name)
                        .fontWeight(.semibold)
                    Spacer()
                    Text("\(PondFormat.byteSize(segments.freeBytes)) free of \(PondFormat.byteSize(segments.totalBytes))")
                        .foregroundStyle(.secondary)
                }
                .font(.footnote)
                CapacityBar(segments: segments)
                HStack(spacing: 12) {
                    legendDot(
                        CapacityBar.managedColor,
                        "Managed \(PondFormat.byteSize(segments.managedBytes))")
                    legendDot(
                        CapacityBar.otherColor,
                        "Other \(PondFormat.byteSize(segments.otherBytes))")
                    legendDot(
                        CapacityBar.freeColor,
                        "Free \(PondFormat.byteSize(segments.freeBytes))")
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                "\(name) storage: \(PondFormat.byteSize(segments.usedBytes)) used of \(PondFormat.byteSize(segments.totalBytes)), \(PondFormat.byteSize(segments.freeBytes)) free.")
        }
    }


    private func legendDot(_ color: Color, _ text: String) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(color)
                .frame(width: countDotSize, height: countDotSize)
            Text(text)
        }
    }

    private var countOrder: [PondManagedStatus] {
        [.local, .synced, .iCloud, .syncedICloud, .remote]
    }

    private func countLabel(_ status: PondManagedStatus) -> String {
        switch status {
        case .local: return "\(PondDevice.name) Offline"
        case .iCloud: return "iCloud"
        case .remote: return "Drive Only"
        default: return status.label
        }
    }

    private var deleteOptions: [(label: String, scope: PondDeleteScope)] {
        let selected = store.entries.filter {
            pendingDeleteIDs?.contains($0.id) == true
        }
        let hasLocalOnly = selected.contains {
            $0.localPresent && !$0.remotePresent
        }
        let hasDriveOnly = selected.contains {
            !$0.localPresent && $0.remotePresent
        }
        let hasSynced = selected.contains {
            $0.localPresent && $0.remotePresent
        }
        let kinds = [hasLocalOnly, hasDriveOnly, hasSynced]
            .filter { $0 }.count
        if kinds > 1 {
            return [
                ("Delete from \(PondDevice.name)", .device),
                ("Delete from Drive", .drive),
                ("Delete Both \(PondDevice.name) and Drive", .both),
            ]
        }
        if hasDriveOnly {
            return [("Delete from Drive", .drive)]
        }
        if hasSynced {
            return [("Delete Both \(PondDevice.name) and Drive", .both)]
        }
        return [("Delete from \(PondDevice.name)", .device)]
    }

    /// Total + showing + status breakdown counts, always
    /// visible (not only during selection).
    private var countLine: some View {
        let visible = store.entries.filter { $0.status != .missing }
        // Detached drive: Archived counts back as the phone
        // copy alone (Offline / iCloud); Archived rows hide.
        let driveConnected = store.connectedInfo != nil
        let counts = Dictionary(
            grouping: visible,
            by: { $0.effectiveStatus(driveConnected: driveConnected) }
        ).mapValues(\.count)
        return VStack(alignment: .leading, spacing: 4) {
            Text("\(visible.count) files · Showing \(page.visible.count) of \(page.total)")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
            HStack(spacing: 12) {
                ForEach(countOrder.filter {
                    store.connectedInfo != nil
                        || $0 == .local || $0 == .iCloud
                }, id: \.self) { status in
                    HStack(spacing: 4) {
                        Circle()
                            .fill(pillColor(status))
                            .frame(
                                width: countDotSize,
                                height: countDotSize)
                        Text("\(countLabel(status)) \(counts[status] ?? 0)")
                            .monospacedDigit()
                    }
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    // MARK: - Transfer progress / resume (REQ-MI-13)

    /// Progress card for a running job: action, byte bar,
    /// files/bytes counts, current file with thumbnail, speed
    /// and ETA, failed/skipped so far, Pause/Cancel. Pause and
    /// Cancel take effect after the current file finishes.
    @ViewBuilder
    private var transferCard: some View {
        if let active = store.activeTransfer {
            let job = active.job
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label(job.action.label, systemImage: "arrow.up.arrow.down")
                        .font(.headline)
                    Spacer()
                    Text("\(Int((job.fractionComplete * 100).rounded()))%")
                        .font(.headline)
                        .monospacedDigit()
                }
                ProgressView(value: job.fractionComplete)
                Text("\(job.processedFiles) of \(job.totalFiles) files · \(PondFormat.byteSize(job.processedBytes)) of \(PondFormat.byteSize(job.totalBytes))")
                    .font(.subheadline)
                    .monospacedDigit()
                if let current = active.currentEntry {
                    HStack(spacing: 10) {
                        ManagedThumbnailView(entry: current)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(current.name)
                                .font(.subheadline)
                                .lineLimit(1)
                            Text(PondFormat.byteSize(current.size))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                    }
                }
                if active.currentFetchingFromiCloud {
                    // REQ-MI-15: current original fetching from
                    // iCloud — why a session can be slow.
                    Label(
                        "Fetching from iCloud…",
                        systemImage: "icloud.and.arrow.down")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    if let rate = active.rate.bytesPerSecond {
                        Text("\(PondFormat.byteSize(Int64(rate)))/s")
                            .monospacedDigit()
                    }
                    if let eta = active.rate.etaText(
                        remainingBytes: job.remainingBytes) {
                        Text(eta)
                    }
                    if job.failedCount > 0 {
                        Text("\(job.failedCount) failed")
                            .foregroundStyle(.red)
                    }
                    if job.skippedCount > 0 {
                        Text("\(job.skippedCount) skipped")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .font(.footnote)
                if let lastFailure = job.failureDetails.last {
                    Text(lastFailure)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .lineLimit(3)
                }
                HStack(spacing: 12) {
                    Button {
                        store.pauseTransfer()
                    } label: {
                        Label(
                            active.pauseRequested ? "Pausing…" : "Pause",
                            systemImage: "pause.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(active.pauseRequested || active.cancelRequested)
                    Button(role: .destructive) {
                        store.cancelTransfer()
                    } label: {
                        Label(
                            active.cancelRequested ? "Cancelling…" : "Cancel",
                            systemImage: "xmark.circle")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .disabled(active.cancelRequested)
                }
                Text("Pause or cancel takes effect after the current file finishes. Completed files are kept.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding()
            .background(
                Color.secondary.opacity(0.08),
                in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    /// Paused/unfinished job banner: Resume when its drive is
    /// connected, guidance otherwise; Discard always available.
    @ViewBuilder
    private var resumeBanner: some View {
        if store.activeTransfer == nil, let job = store.pendingJob {
            VStack(alignment: .leading, spacing: 6) {
                Label(
                    store.canResumePendingJob
                        ? "Resume \(job.action.label) — \(job.remainingFiles) file(s) remaining (\(job.processedFiles) of \(job.totalFiles) done)."
                        : "\(job.action.label) is paused with \(job.remainingFiles) file(s) remaining. Connect \(job.driveName) to resume.",
                    systemImage: "pause.circle")
                    .font(.footnote)
                HStack(spacing: 12) {
                    Button("Resume") {
                        Task { await store.resumePendingJob() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!store.canResumePendingJob || store.isBusy)
                    Button("Discard", role: .destructive) {
                        store.discardPendingJob()
                    }
                    .buttonStyle(.bordered)
                    .disabled(store.isBusy)
                }
            }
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
            // One pill split Copy | Move, one pill Bring Back.
            HStack(spacing: 0) {
                Button {
                    let orderIDs = listOrderIDs
                    Task {
                        await store.copyToDrive(
                            selectedIDs: selectedIDs, orderedIDs: orderIDs)
                    }
                } label: {
                    actionLabel(
                        from: "iphone", to: "externaldrive",
                        title: "Archive")
                        .background(
                            Color.accentColor,
                            in: Capsule())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .disabled(copyCount == 0 || store.isBusy || !store.isDriveManaged)
                .opacity(copyCount == 0 || store.isBusy || !store.isDriveManaged ? 0.4 : 1)
                .accessibilityLabel("Archive to Drive \(copyCount)")

                Button(role: .destructive) {
                    pendingMoveIDs = selectedIDs
                    pendingMoveOrderIDs = listOrderIDs
                } label: {
                    actionLabel(
                        from: "iphone", to: "externaldrive",
                        title: "Migrate")
                }
                .buttonStyle(.plain)
                .disabled(moveCount == 0 || store.isBusy || !store.isDriveManaged)
                .opacity(moveCount == 0 || store.isBusy || !store.isDriveManaged ? 0.4 : 1)
                .accessibilityLabel("Migrate to Drive \(moveCount)")
            }
            .padding(4)
            .background(Color.secondary.opacity(0.15), in: Capsule())

            HStack(spacing: 8) {
                Button {
                    let orderIDs = listOrderIDs
                    Task {
                        await store.bringBack(
                            selectedIDs: selectedIDs, orderedIDs: orderIDs)
                    }
                } label: {
                    actionLabel(
                        from: "iphone", to: "externaldrive",
                        title: "Retrieve", arrow: "arrow.left")
                }
                .buttonStyle(.plain)
                .padding(4)
                .background(Color.secondary.opacity(0.15), in: Capsule())
                .disabled(bringBackCount == 0 || store.isBusy || !store.isDriveConnected)
                .opacity(bringBackCount == 0 || store.isBusy || !store.isDriveConnected ? 0.4 : 1)
                .accessibilityLabel("Retrieve from Drive \(bringBackCount)")

                Button(role: .destructive) {
                    pendingDeleteIDs = selectedIDs
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "trash")
                        Text("Delete")
                            .fontWeight(.semibold)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.plain)
                .foregroundStyle(.red)
                .padding(4)
                .background(Color.red.opacity(0.15), in: Capsule())
                .disabled(store.isBusy)
                .accessibilityLabel("Delete \(selectedIDs.count)")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Color.secondary.opacity(0.08))
    }

    /// Direction icons instead of wording: source device, arrow,
    /// destination device, action name. No count — the selection
    /// count above already shows it (VoiceOver labels keep the
    /// eligible count).
    private func actionLabel(
        from source: String, to destination: String,
        title: String, arrow: String = "arrow.right"
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: source)
            Image(systemName: arrow)
                .font(.caption)
            Image(systemName: destination)
            Text(title)
                .fontWeight(.semibold)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }

    // MARK: - List

    private var list: some View {
        List {
            resumeBanner
            photosBanner

            if page.total == 0 && !store.isBusy {
                if searchText.isEmpty && columnFilter.isEmpty {
                    PondEmptyStateView(
                        icon: "tray",
                        title: "No files yet",
                        detail: "Photos and the MyDataPond folder appear here automatically. Add more in Settings (gear).")
                } else {
                    PondEmptyStateView(
                        icon: "magnifyingglass",
                        title: "No matches",
                        detail: "Nothing matches the current search and filters.",
                        actionTitle: "Clear Search & Filters") {
                        searchText = ""
                        columnFilter = PondManagedFilter()
                    }
                }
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

    private var duplicatesList: some View {
        List {
            if store.duplicateGroups.isEmpty && !store.isBusy {
                PondEmptyStateView(
                    icon: "checkmark.circle",
                    title: "No duplicates",
                    detail: "Every file here is a single copy.")
            }
            ForEach(
                Array(store.duplicateGroups.enumerated()),
                id: \.offset
            ) { _, group in
                Section {
                    ForEach(
                        Array(group.enumerated()), id: \.element.id
                    ) { index, entry in
                        HStack(alignment: .top, spacing: 12) {
                            ManagedThumbnailView(entry: entry)
                                .contentShape(Rectangle())
                                .onTapGesture { preview(entry) }
                                .accessibilityLabel(
                                    "Preview \(entry.name)")
                            VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text(entry.name)
                                    .fontWeight(.semibold)
                                Spacer()
                                Text(index == 0 ? "Keep" : "Delete")
                                    .font(.caption)
                                    .foregroundStyle(
                                        index == 0 ? Color.green : Color.red)
                            }
                            Text("\(entry.status.label) · \(PondFormat.byteSize(entry.size)) · \((entry.created ?? entry.modified).formatted(date: .abbreviated, time: .shortened))")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            Text(entry.locationLabels.joined(separator: "\n"))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            }
                        }
                    }
                    Button("Merge This Group") {
                        pendingMerge = [group]
                    }
                } header: {
                    Text("\(group.count) copies · \(PondFormat.byteSize(group.first?.size ?? 0)) each")
                }
            }
            if store.duplicateGroups.count > 1 {
                Button("Merge All Groups", role: .destructive) {
                    pendingMerge = store.duplicateGroups
                }
            }
        }
        .listStyle(.plain)
    }

    // MARK: - Drive banners (REQ-UI-1)

    /// No drive: banner with the connect action (REQ-DR-1/4).
    /// Connected but unmanaged: a small note only — after the
    /// ask-once prompt is declined, Manage lives in Settings (gear) so
    /// the list does not nag (REQ-DR-6).
    @ViewBuilder
    private var driveBanner: some View {
        switch driveStore.state {
        case .noDrive:
            VStack(alignment: .leading, spacing: 6) {
                Label("No drive connected. Plug in a USB-C thumb drive, tap Connect Drive, and select the drive itself. The app remembers it.",
                      systemImage: "externaldrive.badge.xmark")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Connect Drive") { activeSheet = .folderPicker }
                    .buttonStyle(.borderedProminent)
            }
        case .unavailable:
            HStack(spacing: 12) {
                Image(systemName: "externaldrive.badge.xmark")
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Drive not connected")
                Button("Select Drive Again") { activeSheet = .folderPicker }
                    .buttonStyle(.borderedProminent)
            }
        case .connected(let info) where !info.isManaged:
            Label("This drive is not managed yet. Use Manage Drive in Settings (gear, top left) to archive files to it.",
                  systemImage: "externaldrive")
                .font(.footnote)
                .foregroundStyle(.secondary)
        case .connected:
            EmptyView()
        }
    }

    private func manageDrive() {
        do {
            try driveStore.manageDrive()
            Task { await store.refresh() }
        } catch {
            // Do not loop the ask-once prompt on failure; Manage
            // Drive in settings remains for retrying.
            driveStore.declineManage()
            connectErrorMessage = error.localizedDescription
        }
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
                    Label("Allow Photos access to show and archive your photos and videos here. Nothing leaves this \(PondDevice.name) except copies you archive to your drive.",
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
                    Label("Photos access is denied, so photos cannot be shown here. Allow it in Settings, or turn Photos off in Settings.",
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
                Label("Limited Photos access — only the photos you selected are shown.",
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
            // REQ-MI-12: thumbnail at the left of the row;
            // tapping it previews instead of selecting.
            ManagedThumbnailView(entry: entry)
                .contentShape(Rectangle())
                .onTapGesture { preview(entry) }
                .accessibilityLabel("Preview \(entry.name)")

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
                Text(entry.pairedSize.map {
                        "\(entry.typeLabel) \(PondFormat.byteSize(entry.size)) + MOV \(PondFormat.byteSize($0)) · \((entry.created ?? entry.modified).formatted(date: .abbreviated, time: .shortened))"
                    } ?? "\(entry.typeLabel) · \(PondFormat.byteSize(entry.size)) · \((entry.created ?? entry.modified).formatted(date: .abbreviated, time: .shortened))")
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
        case .iCloud: return .purple
        case .syncedICloud: return .teal
        }
    }

    @ViewBuilder
    private func menuItems(for entry: PondManagedEntry) -> some View {
        if entry.canCopyToDrive {
            Button {
                let orderIDs = listOrderIDs
                Task {
                    await store.copyToDrive(
                        selectedIDs: [entry.id], orderedIDs: orderIDs)
                }
            } label: {
                Label("Archive to Drive", systemImage: "arrow.up.doc")
            }
            .disabled(!store.isDriveManaged || store.isBusy)
        }
        if entry.canMoveToDrive {
            Button(role: .destructive) {
                pendingMoveIDs = [entry.id]
                pendingMoveOrderIDs = listOrderIDs
            } label: {
                Label("Migrate to Drive", systemImage: "arrow.up.doc.fill")
            }
            .disabled(!store.isDriveManaged || store.isBusy)
        }
        if entry.canBringBack {
            Button {
                let orderIDs = listOrderIDs
                Task {
                    await store.bringBack(
                        selectedIDs: [entry.id], orderedIDs: orderIDs)
                }
            } label: {
                Label("Retrieve from Drive", systemImage: "arrow.down.doc")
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
                    activeSheet = .preview(url)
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
        activeSheet = .preview(target.url)
    }

    // MARK: - Alert

    private enum ActiveAlert {
        case managePrompt
        case connectError
        case summary
        case error
    }

    private var activeAlert: ActiveAlert? {
        if case .connected(let info) = driveStore.state,
           info.needsManagePrompt {
            return .managePrompt
        }
        if connectErrorMessage != nil { return .connectError }
        if store.summaryMessage != nil { return .summary }
        if store.errorMessage != nil { return .error }
        return nil
    }

    private var alertTitle: String {
        switch activeAlert {
        case .managePrompt: return "Manage this drive with My Data Pond?"
        case .connectError: return "Could not connect"
        case .summary: return mode.label
        case .error: return "Could not finish"
        case nil: return ""
        }
    }

    private var alertMessage: String {
        switch activeAlert {
        case .managePrompt:
            return "My Data Pond will recognize this drive and manage files on it. Your files are not changed."
        case .connectError: return connectErrorMessage ?? ""
        case .summary: return store.summaryMessage ?? ""
        case .error: return store.errorMessage ?? ""
        case nil: return ""
        }
    }

    @ViewBuilder
    private var alertButtons: some View {
        switch activeAlert {
        case .managePrompt:
            Button("Manage") { manageDrive() }
            Button("Not Now", role: .cancel) { driveStore.declineManage() }
        case .connectError:
            Button("OK", role: .cancel) { connectErrorMessage = nil }
        case .summary:
            Button("OK", role: .cancel) { store.summaryMessage = nil }
        case .error:
            Button("OK", role: .cancel) { store.errorMessage = nil }
        case nil:
            Button("OK", role: .cancel) {}
        }
    }

    private var alertBinding: Binding<Bool> {
        Binding(
            get: { activeAlert != nil },
            set: { presented in
                // Button actions clear their own state; dismissal
                // of the manage prompt must not decline it here
                // (Manage / Not Now decide), so only message
                // alerts are cleared on dismiss.
                guard !presented else { return }
                switch activeAlert {
                case .connectError: connectErrorMessage = nil
                case .summary: store.summaryMessage = nil
                case .error: store.errorMessage = nil
                case .managePrompt, nil: break
                }
            }
        )
    }

    private var moveConfirmationBinding: Binding<Bool> {
        Binding(
            get: { pendingMoveIDs != nil },
            set: { if !$0 { pendingMoveIDs = nil } }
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
            let targetSize = CGSize(
                width: side * displayScale,
                height: side * displayScale)
            Task {
                guard let result = await ManagedThumbnailLoader
                    .photoThumbnail(assetID: assetID, targetSize: targetSize),
                      loadedKey == key
                else { return }
                image = result
                ManagedThumbnailCache.shared.setObject(
                    result, forKey: key as NSString)
            }
            return
        }
        // File copy: QuickLook thumbnail (image/video/PDF only).
        guard PondMedia.hasThumbnail(forFileName: entry.name),
              let target = store.previewTarget(for: entry)
        else { return }
        let size = CGSize(width: side, height: side)
        let scale = displayScale
        Task {
            let result = await ManagedThumbnailLoader.fileThumbnail(
                url: target.url, size: size, scale: scale)
            target.accessing?.stopAccessingSecurityScopedResource()
            guard loadedKey == key, let result else { return }
            image = result
            ManagedThumbnailCache.shared.setObject(
                result, forKey: key as NSString)
        }
    }
}


/// Non-isolated thumbnail fetching. The PhotoKit/QuickLook
/// completion handlers must NOT be inferred @MainActor (load()
/// is @MainActor): QuickLook calls back on its own queue and
/// the runtime isolation check crashes
/// (_dispatch_assert_queue_fail, seen on device 2026-12-16).
/// These helpers run off the main actor and only resume a
/// continuation; the view hops back to @MainActor to set state.
private enum ManagedThumbnailLoader {
    nonisolated static func photoThumbnail(
        assetID: String, targetSize: CGSize
    ) async -> UIImage? {
        let fetched = PHAsset.fetchAssets(
            withLocalIdentifiers: [assetID], options: nil)
        guard let asset = fetched.firstObject else { return nil }
        let options = PHImageRequestOptions()
        // Single final callback (not opportunistic degraded+final)
        // so the continuation resumes exactly once.
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = false
        return await withCheckedContinuation { continuation in
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: options
            ) { @Sendable result, _ in
                continuation.resume(returning: result)
            }
        }
    }

    nonisolated static func fileThumbnail(
        url: URL, size: CGSize, scale: CGFloat
    ) async -> UIImage? {
        let request = QLThumbnailGenerator.Request(
            fileAt: url,
            size: size,
            scale: scale,
            representationTypes: .thumbnail)
        let representation = try? await QLThumbnailGenerator.shared
            .generateBestRepresentation(for: request)
        return representation?.uiImage
    }
}

/// REQ-MI-12: in-memory row-thumbnail cache (NSCache evicts under
/// memory pressure). Keyed by ManagedThumbnailView.cacheKey.
private enum ManagedThumbnailCache {
    // NSCache is documented thread-safe but not Sendable.
    nonisolated(unsafe) static let shared: NSCache<NSString, UIImage> = {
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
                options: PondManagedStatus.allCases.filter { $0 != .missing }.map { status in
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
            Section("Locations") {
                let tree = PondManagedIndex.locationTree(entries)
                if tree.isEmpty {
                    Text("Nothing to filter by yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(tree) { node in
                    LocationNodeRow(
                        node: node,
                        isSelected: { filter.locations.contains($0) },
                        toggle: { toggle($0, in: \.locations) })
                }
            }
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

    /// One hierarchical Location node: chevron expands child
    /// folders, circle selects the whole subtree prefix.
    private struct LocationNodeRow: View {
        let node: PondLocationNode
        let isSelected: (String) -> Bool
        let toggle: (String) -> Void
        @State private var expanded = false

        var body: some View {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    if node.children.isEmpty {
                        Image(systemName: "chevron.right")
                            .opacity(0)
                            .accessibilityHidden(true)
                    } else {
                        Button {
                            expanded.toggle()
                        } label: {
                            Image(systemName: expanded
                                ? "chevron.down" : "chevron.right")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(expanded
                            ? "Collapse \(node.name)"
                            : "Expand \(node.name)")
                    }
                    Button {
                        toggle(node.path)
                    } label: {
                        HStack {
                            Image(systemName: isSelected(node.path)
                                ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(isSelected(node.path)
                                    ? Color.accentColor : Color.secondary)
                            Text(node.name)
                                .foregroundStyle(Color.primary)
                                .lineLimit(1)
                            Spacer()
                            Text("\(node.count)")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
                if expanded {
                    ForEach(node.children) { child in
                        LocationNodeRow(
                            node: child,
                            isSelected: isSelected,
                            toggle: toggle)
                    }
                    .padding(.leading, 24)
                    .padding(.top, 8)
                }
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


