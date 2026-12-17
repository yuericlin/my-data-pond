# MyDataPond Requirements

Minimal v1, authorized Dec 15, 2026. A USB-C thumb-drive file manager for
iPhone and iPad (iOS 17+).

## Platform limits (honest list)

- iOS mounts the drive; the app **cannot mount, format, or eject** it.
  Ejecting is just unplugging after operations finish.
- The user grants access once by selecting the drive's **root folder** in
  the system document picker. That grants recursive access to the whole
  mounted volume. The app cannot access the drive silently on plug-in,
  cannot see the raw disk or partition table, and a drive must have a
  **single data partition** to appear on iPhone.
- Supported formats: **FAT, FAT32, exFAT, APFS** (HFS+ also mounts on
  iPadOS). NTFS does not mount.
- Hidden files/folders (dotfiles, system folders such as `.Spotlight-V100`)
  are not shown, matching the Files app.

## REQ-DR — Drive connection

- **REQ-DR-1** Connect: user plugs in the drive, taps Connect Drive, and
  selects the drive's root folder via `UIDocumentPickerViewController`
  (`.folder`). The app then manages the entire drive recursively.
  A picked folder on this iPhone's internal storage
  (`volumeIsInternal`) is rejected with an explanation and nothing
  is saved; external USB volumes and cloud folders are accepted.
  A saved root later found to be internal is dropped on reconnect.
- **REQ-DR-2** Remember: the app saves a minimal security-scoped bookmark
  (plus the drive name) in UserDefaults and reconnects on later launches
  and when the app becomes active, without asking again. A stale bookmark
  is refreshed when possible.
- **REQ-DR-3** Capacity: Settings' USB Drive section and the main view show the
  drive name and
  free-of-total space from `volumeTotalCapacityKey` and the first
  positive of `volumeAvailableCapacityKey`, important/opportunistic-usage
  readings, and filesystem free size (important-usage reads 0 on external
  FAT/exFAT volumes). Drive name from `volumeNameKey` when present.
  (Formatting/fraction
  logic is unit-tested in PondCore.)
- **REQ-DR-4** Removal: if the drive disappears, the app shows an
  "unavailable" state with Select Drive Again / Forget This Drive instead
  of crashing or showing stale contents. Forget clears the bookmark.
- **REQ-DR-5** Managed drive: a `.my-data-pond` folder at the drive
  root marks the drive as managed by My Data Pond. It holds
  `drive.json` (drive ID, display name, managed date); a folder
  without `drive.json` is still managed and the file is filled in
  best-effort. Settings shows "Managed by My Data Pond".
- **REQ-DR-6** Ask once: connecting an unmanaged drive asks once
  ("Manage this drive with My Data Pond?"); the answer is remembered
  per drive (volume UUID, else name + capacity). Declining shows
  "Not managed"; Manage Drive in Settings opts in later
  (a small banner notes it, without nagging); it never re-asks
  for that drive.
- **REQ-DR-7** The `.my-data-pond` folder never appears in listings,
  search, or folder pickers (explicit exclusion, case-insensitive —
  dotfile hiding is not guaranteed on FAT/exFAT).
- **REQ-DR-8** Segmented capacity bar: Settings' USB Drive section
  shows "used of total" plus a rounded bar like iOS storage, and
  the main view shows a compact capacity line (drive name, mini
  bar, "free of total") under the search field when connected —
  Managed (app blue) / Other (gray) / Free (light track) — with a
  dot-and-size legend that wraps at large Dynamic Type sizes and
  an accessibility summary. Managed is the sum of index entries
  with a present remote copy (each counted once), and only for a
  managed drive (an unmanaged drive's remote entries may belong
  to a previously connected drive, so all its used space is
  Other); Other = used − Managed, clamped so stale sizes never
  make it negative. The bar hides when total capacity is unknown.
  (Segment math unit-tested in PondCore.)

## REQ-BR — Browse, search, sort, preview

- **REQ-BR-1** Browse: folder list shows icon by type, name, and
  size/date subtitle; folders navigate, files preview. Pull-to-refresh,
  refresh on appear and on becoming active.
- **REQ-BR-2** Search: recursive name search within the current folder
  and subfolders, case/diacritic-insensitive, capped at 200 results,
  showing the relative parent path. (Matching logic unit-tested.)
- **REQ-BR-3** Sort: by name/date/size, ascending/descending, folders
  always first. (Unit-tested.)
- **REQ-BR-4** Preview: files open in Quick Look with an explicit Done button (video playback traps the sheet swipe-down, so closing must not rely on the gesture).

## REQ-OP — Operations

- **REQ-OP-1** Rename: alert with text field; name validated (non-empty,
  no `/` or `:`, not `.`/`..`); collision is an error, never an
  overwrite. (Validation unit-tested.)
- **REQ-OP-2** Delete: confirmation dialog first, recursive for folders,
  with a plain warning that there is no trash on a USB drive.
- **REQ-OP-3** Move: folder picker browsing the same root, excluding the
  item itself and its descendants; collision is an error.
- **REQ-OP-4** New Folder: toolbar action with name validation and
  collision error.
- **REQ-OP-5** Safety: mutations go through `NSFileCoordinator` where
  practical; blocking work runs off the main thread with a busy
  indicator; failures surface as a plain-language alert.

## REQ-CP — Copy and import

- **REQ-CP-1** Copy to MyDataPond (drive → app folder) and Copy to
  Drive (app folder → drive root, disabled with no drive connected).
- **REQ-CP-2** Copies never overwrite: on collision the destination gets
  a unique name ("name 2.ext"). (Unit-tested.)
- **REQ-CP-3** Import from iPhone: document picker, multiple selection,
  files or folders, copied into the current folder with unique names;
  security-scoped access held per picked URL only for the copy.
- **REQ-CP-4** Share: files can be shared via the system share sheet.
- **REQ-CP-5** The MyDataPond folder (Documents/MyDataPond, shown in
  Files under On My iPhone) is shared with the Files app
  (`UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`).

## REQ-PH — Photos

Photos is not a folder, so there is no bookmark: iOS remembers the
authorization answer and the library is read through PhotoKit.

- **REQ-PH-1** Remembered access: Photos is a managed source
  (REQ-MI-10), not a separate browser. When its toggle is on and
  access is undecided, Managed Files shows a banner offering the
  one-time read/write request instead of prompting silently;
  limited access indexes only selected items (banner notes it);
  denied/restricted shows a banner with Open Settings guidance.
  Returning from Settings re-checks the status.
- **REQ-PH-2** (Removed: the Photos album browser. Photos items
  appear in Managed Files with thumbnails, REQ-MI-12.)
- **REQ-PH-3** Copy out: Copy/Move to Drive export a Photos
  item's original file (HEIC/MOV etc., Live Photos include the
  paired video; iCloud originals may download) into the drive's
  `MyDataPond/` folder under its original filename, unique-named
  on collision (REQ-CP-2, REQ-MI-4/REQ-MI-10).
- **REQ-PH-4** Save to Photos: image/video files in the drive or
  MyDataPond folder offer Save to Photos in the context menu, adding
  the file to the Photos library (add-only authorization requested if
  undecided; denial explains where to allow it).
- **REQ-PH-5** Save to Photos is offered only when the file's UTType
  conforms to image/movie; the extension table behind it is
  unit-tested in PondCore.

## REQ-UI — Interface

- **REQ-UI-1** Root view: the app launches into Managed Files
  (there is no Home page and no drive menu). Gear (top left)
  opens Settings, refresh is top right. Banners carry the
  connect action when no drive is connected and the ask-once
  manage prompt (REQ-DR-6); drive status/capacity, Connect/
  Select Again, Browse Drive, Manage Drive, and Forget This
  Drive live in Settings' USB Drive section. There are no
  separate Photos or MyDataPond folder browsers — those files
  are in Managed Files.
- **REQ-UI-2** No hard-coded font sizes: semantic text styles /
  `@ScaledMetric` only, so Dynamic Type works.
- **REQ-UI-3** Universal app: iPhone portrait, iPad all orientations.
- **REQ-UI-4** About: Settings ends with an About section — Version
  row (marketing version + build in parentheses, from the bundle),
  a secondary callout disclaimer (independent app, not affiliated
  with Apple or any drive manufacturer; files stay on the iPhone
  and drive, no cloud, nothing sent anywhere; keep another copy
  of important files, use at own responsibility), and a
  "Licenses and notices" page with the copyright line matching
  the repo LICENSE (MIT, Copyright (c) 2026 Lin & Ying Service, LLC), the full
  MIT text, and a note that there are no third-party libraries
  (Apple frameworks and PondCore only).

## REQ-MI — Managed files index

- **REQ-MI-1** Index files: a versioned index (`"version": 1`) is
  stored locally in Application Support and, on a managed drive, at
  `.my-data-pond/index.json`. **Each index stores only its own
  side:** the local index holds only entries with a local copy
  (local location only), the drive index only entries with a copy
  on that drive (remote location only). **Synced is derived** by
  merging the two at runtime — the same entry identity present in
  both. With no drive attached, only the local index loads, so
  only local files/counts show. The local index also loads at
  launch so counts/list show immediately. An unreadable or
  unknown-version index is rebuilt from a scan instead of
  crashing. (Split/merge round-trip unit-tested.)
- **REQ-MI-2** Managed set and metadata: managed files are the
  contents of the managed folders (iPhone `MyDataPond/` and the
  drive's `MyDataPond/`), the Photos library (REQ-MI-10, toggle
  default on), plus user-picked remembered local/remote
  files and folders. Each entry stores identity (stable ID), name,
  size, created/modified times, type, SHA-256 when computed (only
  when a Move verifies its drive copy, REQ-MI-13 — scanning and
  Copy/Bring Back do not hash), local
  and/or remote location, and indexed/updated timestamps. Existing
  files are indexed in place: an original is never copied into its
  own side's managed folder.
- **REQ-MI-3** Main view: Managed Files (the root view, REQ-UI-1)
  lists every
  managed file with name, time, type, size, sync-status pill
  (**Local / Remote / Synced / Missing** — both sides present reads
  "Synced"), and location. A keyword textbox filters by name and
  location; the top 100 filtered files show by default with a
  **Load More** button adding 100 at a time ("Showing X of Y"),
  resetting to 100 when search or sort changes. Sorting is a
  horizontal slide/tap bar (Name · Time · Type · Size · Status ·
  Location); tapping the active field flips direction.
  (Filter/sort/paging unit-tested.)
- **REQ-MI-4** Copy / Move / Bring Back, two copies max: one file
  has at most one local and one remote copy. **Copy to Drive**
  (Local only) copies into a date subfolder of the drive's `MyDataPond/`
  folder (`MyDataPond/YYYY-MM-DD/`, by transfer date), the
  iPhone original stays, status becomes Synced. **Move to Drive**
  (Local or Synced) ends Remote: a Local file is copied to the
  drive's `MyDataPond/YYYY-MM-DD/` date subfolder and its
  iPhone original is deleted
  only after the drive copy is verified (size + SHA-256);
  a Synced file's iPhone copy is deleted after its drive
  copy is verified. Move always asks for confirmation first,
  stating how many files will be removed from the iPhone; if the
  iPhone copy cannot be removed after copying, the file is Synced
  and the summary says so — nothing is lost. After a Move the
  entry's local location is cleared, so rescans keep it Remote
  (not Missing). **Bring Back from Drive** (Remote only) copies
  into a date subfolder of the iPhone `MyDataPond/` folder
  (`MyDataPond/YYYY-MM-DD/`, by transfer date), the drive
  copy stays,
  status becomes Synced. Remote/Missing files cannot copy or
  move; Local/Synced/Missing cannot be brought back. New copies
  land only in the other side's managed date subfolder
  (`MyDataPond/YYYY-MM-DD/<name>`, unique-named on collision).
  Files other people place in a `MyDataPond/` root are left
  exactly there: refresh never moves or deletes root files
  (only empty date subfolders are cleaned up). Originals are
  never copied into their own side's managed folder. Both indexes
  are updated after every action. (Eligibility and
  move-then-reconcile unit-tested.)
- **REQ-MI-5** Settings: a gear page configures local and remote
  folders and individual files (add via document picker, toggle
  off/on per REQ-MI-11, remove = stop managing and forget the
  pick, files are not deleted). The built-in MyDataPond
  folders are always managed and shown as such. Only the currently
  connected drive and local locations are shown — never
  disconnected drives.
- **REQ-MI-6** Reconcile: on connect/refresh the managed set is
  scanned (skipping `.my-data-pond` and hidden files), local and
  remote indexes are merged (match by ID, then SHA-256, then
  name + size + modified time), scanned copies attach to existing
  entries, and indexed copies that vanished are marked Missing
  rather than silently dropped. **One entry per slot:** entries
  sharing the same local or remote slot collapse into one in
  merge and reconcile, so a copy recorded twice (e.g. drive
  index merged back under a different modified time) never
  survives as an orphan duplicate. With no managed drive connected,
  remote state keeps its last known value. Both indexes are
  written back. (Merge/reconcile unit-tested.)
- **REQ-MI-7** Preview: a present copy can be previewed with Quick
  Look from the row's context menu.
- **REQ-MI-8** Multi-selection: rows toggle a checkmark, with a
  selection count and Clear. **Select All selects every currently
  filtered file, not just the visible 100.** Batch Copy to Drive /
  Move to Drive / Bring Back act on the whole selection, show the
  eligible count ("Copy to Drive 12"), skip ineligible selections
  (Synced/Remote/Missing for Copy; Remote/Missing for Move;
  Local/Synced/Missing for Bring Back), and report a summary
  including skipped, partial (copied but iPhone copy not removed),
  and failed files. (Eligibility filtering unit-tested.)
- **REQ-MI-9** Long-press column filters: on the sort bar, tap
  sorts (tap again flips) and **long-press opens that column's
  filter sheet**. Name: case/diacritic-insensitive substring.
  Type: multi-choice checklist of types present, with counts.
  Time: created date as a single day or a from–to range (inclusive;
  files with no created date are excluded while active). Size:
  min–max MB range, empty field unbounded. Status: multi-choice
  Local/Remote/Synced/Missing. Location: multi-choice of location
  labels present (side + root, e.g. "Drive Photos"), with counts;
  a file matches when either copy's label is selected. Filters
  AND-combine with each other and the keyword search; a button with
  an active filter shows a funnel + count; Clear Filters (and
  per-sheet clear) removes them; any filter change resets paging
  to the top 100, and Select All still means all filtered files.
  (Filter model/apply/distinct-counts unit-tested.)
- **REQ-MI-10** Photos built-in source: Photos is a built-in local
  managed source with a **Manage Photos toggle in Settings,
  default ON** (persisted). On + authorized: every photo/video
  asset is indexed in place (original filename, created/modified
  dates, type, primary-resource size, location "iPhone Photos";
  SHA-256 only when a Move verifies, REQ-MI-13) — scanning reads
  metadata only.
  Limited access indexes only the selected assets and says so.
  Access never decided: Managed Files shows an "Allow Photos
  Access" banner button instead of prompting silently; denied
  shows Settings guidance. **Turning the toggle off** removes
  Photos entries from the managed set (Photos-only entries
  disappear, Synced entries become Remote) and never deletes a
  photo; turning it back on rescans and re-attaches (asset ID,
  then hash/name+size+time). An asset deleted in Photos is marked
  Missing like any vanished copy. Copy to Drive exports the
  original (Live Photo paired video alongside, iCloud originals
  may download) into the drive's `MyDataPond/` → Synced. Move to
  Drive verifies the drive copy, then deletes the moved assets
  in one PhotoKit request (one system confirmation); cancelling
  leaves them Synced — nothing lost. Bring Back is unchanged
  (iPhone `MyDataPond/`). Preview exports the original to a temp
  file for Quick Look. The `photos` location kind is additive in
  index version 1; older indexes decode unchanged.
  (Toggle/reconcile unit-tested.)
- **REQ-MI-11** Per-source toggle: every user-picked source (local
  and remote folders and individual files) has an **enabled toggle
  in Settings, default ON**, persisted with the pick (sources saved
  before this requirement decode as enabled). The Settings row
  shows name, Folder/File, the drive-relative path for remote
  picks, the file count from the current index, the toggle, and
  Remove. **Turning a source off** stops scanning it and drops its
  locations from the managed set on refresh — only-that-side
  entries disappear, Synced entries become one-sided (Remote for a
  local pick, Local for a remote pick), nothing is marked Missing
  and no file is deleted; the pick is remembered, so turning it
  back on rescans and re-attaches (hash/name+size+time). Remove
  still forgets the pick entirely. Built-in MyDataPond folders
  stay always-managed; Photos keeps its own toggle (REQ-MI-10).
  (Toggle/reconcile/count unit-tested.)
- **REQ-MI-12** Row thumbnails: each Managed Files row shows a
  square thumbnail at its left (size scales with Dynamic Type,
  rounded corners, aspect-fill), because names alone (UUID-named
  Photos assets) do not identify a file. Photos entries load the
  asset's PhotoKit thumbnail (opportunistic delivery, **no iCloud
  download** — local thumbnails only, so a long list cannot start
  a download storm); image/video/PDF files load a QuickLook
  thumbnail of the present copy (local preferred, security-scoped
  access released after generation); non-media, Missing, and
  unresolvable entries show a type icon in the same square, and
  video rows carry a play badge. Thumbnails load lazily for
  visible rows only, are cached in memory, and scanning does no
  thumbnail work. (Eligibility unit-tested.)
- **REQ-MI-13** Transfer progress, pause, and resume: batch
  Copy/Move/Bring Back runs as a **persistent job**, one file at
  a time **in the Managed Files list order shown when the action
  started** (current sort key/direction over the full filtered
  list, not just the visible page; selected files since filtered
  out follow in index order; Resume keeps the job's saved
  order), saved (versioned JSON in Application Support) after
  every file. A **progress card** replaces the bare spinner:
  action name, byte progress bar and percent, "312 of 1,684
  files · 412 MB of 2.1 GB", the current file's name and
  thumbnail, smoothed speed and time remaining, and
  failed/skipped counts so far. **Pause** and **Cancel** take
  effect after the current file finishes — never mid-file, so
  no partial copies; Cancel keeps completed files and drops
  the rest. Pausing, quitting the app, or unplugging the drive (auto-pause)
  leaves the job saved: on return, a banner offers **Resume
  \<action\> — N files remaining** (Resume/Discard) once the
  same drive is connected, or says to connect that drive
  first. Files that vanished or became ineligible while paused
  are skipped and counted. The index is checkpointed during
  the job (compact JSON, every 50 files or 10 seconds, and at
  every stopping point; encode/write off the main thread), so
  completed files already show Synced/Remote even if the job
  is never resumed. Performance rules: **Copy and Bring Back
  never hash** (nothing is deleted; identity matches by
  name+size+modified) — only Move verifies, hashing the local
  source once (file sources) and reading the drive copy once,
  off the main thread. The destination folder is created and
  listed **once per job** and written names are cached in
  memory, so unique-name picking never re-lists a growing
  folder over USB. Job saves stay after every file (exact
  resume; format unchanged, so a job paused by an older build
  resumes) but encode/write off the main thread. Entry lookup
  is by ID dictionary, picked-source bookmarks resolve once
  per job, and the published list/progress update at
  checkpoints and a few times a second, not per file. Only one job at a time: starting
  another action while one is paused is refused with guidance
  to resume or discard it. Move semantics are unchanged
  (REQ-MI-4): each iPhone copy is deleted only after its drive
  copy verifies; Photos assets are deleted in one PhotoKit
  request per stopping point (pause/cancel/finish — one system
  confirmation per chunk), verified-but-not-yet-deleted assets
  are recorded in the job so a kill mid-Move still deletes
  them on resume, and cancelling the system confirmation
  leaves those files Synced (partial, nothing lost).
  (Job model/progress/rate/summary unit-tested.)
- **REQ-MI-14** Transfer profiling: every transfer run aggregates
  **per-phase timings** over the job (clock reads around each
  phase of each file; no per-file logs, negligible overhead):
  copy/export write, iCloud prefetch download (REQ-MI-15;
  overlaps the wall clock, so phase shares can sum past
  100%), hash/verify, destination listing/name pick, job
  save, index checkpoint, Photos lookup/delete, and Other
  (whatever the phases do not account for), plus total
  elapsed, files, bytes, and MB/s. The last run's profile
  persists (its own versioned file; the job format is
  untouched) and is shown in the finish summary ("Last
  transfer: N files, Y, Z, W MB/s" + phase percentages) and in
  Settings > About with the full phase breakdown, so slowness
  is diagnosable from numbers. A pause/resume segment profiles
  as its own run. (Profile aggregation/formatting/coding
  unit-tested.)
- **REQ-MI-15** Parallel iCloud prefetch: for Copy/Move to
  Drive, upcoming Photos originals (plus Live Photo paired
  videos) download into a temp cache **3 at a time** while
  the writer copies earlier files to the drive, so iCloud
  download (Photos Optimize Storage keeps originals off the
  iPhone) overlaps the USB write instead of taking turns
  with it. Job order is preserved: files are written in the
  job's order, the progress card shows the file being
  written, and destination names are assigned serially at
  write time against the cached listing (parallel downloads
  never touch it; each prefetch uses its own temp folder).
  At most 3 files are tracked (downloading or cached), so
  the temp cache is bounded by the window. A prefetch
  failure becomes that file's failure at its turn, counted
  once, and the pipeline continues. Non-Photos entries and
  Synced Moves (nothing to export) are not prefetched.
  Pause/Cancel/unplug: no new prefetches start once the stop
  is observed, in-flight downloads are cancelled and the
  cache deleted at the stopping point, so Resume
  re-downloads at most the window; a kill mid-job orphans
  the cache, cleaned on next launch/job start and on
  Discard. Download time profiles separately from drive
  write time (REQ-MI-14). The progress card shows iCloud
  fetching live: "Fetching from iCloud…" while the current
  file waits on its download (only the ongoing fetch is
  shown). (Window planner
  unit-tested.)
- **REQ-MI-16** Statistics: Settings has a **Statistics**
  section **before About** showing the **previous session**
  (REQ-MI-14 profile: files, bytes, duration, MB/s, phase
  breakdown) and **all-time** cumulative totals (sessions,
  files, bytes, total duration, phase breakdown, and
  **average MB/s** = total bytes / total elapsed), persisted
  in their own versioned file and added to at every transfer
  stopping point. **Reset Statistics** (with confirmation)
  clears the all-time totals so the average starts fresh;
  the last session is kept. (Accumulation/average/coding
  unit-tested.)
