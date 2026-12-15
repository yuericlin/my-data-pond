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
- **REQ-DR-2** Remember: the app saves a minimal security-scoped bookmark
  (plus the drive name) in UserDefaults and reconnects on later launches
  and when the app becomes active, without asking again. A stale bookmark
  is refreshed when possible.
- **REQ-DR-3** Capacity: home shows the drive name, a capacity bar, and
  free-of-total space from `volumeTotalCapacityKey` and the first
  positive of `volumeAvailableCapacityKey`, important/opportunistic-usage
  readings, and filesystem free size (important-usage reads 0 on external
  FAT/exFAT volumes). Drive name from `volumeNameKey` when present.
  (Formatting/fraction
  logic is unit-tested in PondCore.)
- **REQ-DR-4** Removal: if the drive disappears, the app shows an
  "unavailable" state with Select Drive Again / Forget This Drive instead
  of crashing or showing stale contents. Forget clears the bookmark.

## REQ-BR — Browse, search, sort, preview

- **REQ-BR-1** Browse: folder list shows icon by type, name, and
  size/date subtitle; folders navigate, files preview. Pull-to-refresh,
  refresh on appear and on becoming active.
- **REQ-BR-2** Search: recursive name search within the current folder
  and subfolders, case/diacritic-insensitive, capped at 200 results,
  showing the relative parent path. (Matching logic unit-tested.)
- **REQ-BR-3** Sort: by name/date/size, ascending/descending, folders
  always first. (Unit-tested.)
- **REQ-BR-4** Preview: files open in Quick Look.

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

- **REQ-CP-1** Copy to iPhone (drive → app folder) and Copy to Drive
  (app folder → drive root, disabled with no drive connected).
- **REQ-CP-2** Copies never overwrite: on collision the destination gets
  a unique name ("name 2.ext"). (Unit-tested.)
- **REQ-CP-3** Import from iPhone: document picker, multiple selection,
  files or folders, copied into the current folder with unique names;
  security-scoped access held per picked URL only for the copy.
- **REQ-CP-4** Share: files can be shared via the system share sheet.
- **REQ-CP-5** The on-iPhone folder (Documents/MyDataPond) is shared with
  the Files app (`UIFileSharingEnabled`,
  `LSSupportsOpeningDocumentsInPlace`).

## REQ-UI — Interface

- **REQ-UI-1** Home: drive card or connect empty state explaining the
  plug-in → Connect → select-root flow, plus the On My iPhone entry.
- **REQ-UI-2** No hard-coded font sizes: semantic text styles /
  `@ScaledMetric` only, so Dynamic Type works.
- **REQ-UI-3** Universal app: iPhone portrait, iPad all orientations.
