# MyDataPond

A minimal iPhone/iPad app to manage the files on a USB-C thumb drive:
browse, search, preview, rename, move, delete, and copy files between the
drive and your iPhone. No account, no cloud, no tracking — your files stay
on your drive and your device.

## How connecting works

iOS mounts the drive itself; no app can mount, format, or eject it.
MyDataPond works like this:

1. Plug a USB-C thumb drive into your iPhone (iPhone 15 or later; older
   models need Apple's Lightning-to-USB adapter).
2. Open MyDataPond and tap **Connect Drive** in the banner (or in
   Settings, gear top left).
3. In the system picker, select **the drive itself** (its root folder).
   That one grant gives MyDataPond access to the whole drive.
4. MyDataPond remembers the drive, so next time you plug it in, it
   reconnects on its own.

Drive requirements: a single data partition formatted **FAT, FAT32, exFAT,
or APFS** (exFAT is the best choice for sharing with Windows and Mac).
NTFS drives do not mount on iPhone.

## Features

- Browse the whole drive; Settings shows a segmented capacity
  bar (Managed / Other / Free, like iOS storage) with used-of-total
- Settings ends with an About section: version, a short
  disclaimer (no cloud, files stay on your iPhone and drive),
  and licenses and notices
- Recursive search within a folder, sort by name/date/size (folders first)
- Quick Look preview for documents, photos, video, and more
- Rename, move, delete (with confirmation), create folders
- Copy files between the drive and the app's MyDataPond folder, which
  also appears in the Files app; copies never overwrite — a colliding
  name becomes "name 2.ext"
- Photos is a managed source (below): copy/move original
  photos/videos to the drive from Managed Files, and save
  image/video files from the drive back to Photos
- Import files/folders from the iPhone into the current drive folder
- Share files through the system share sheet
- Managed drives: a hidden `.my-data-pond` folder marks a drive as
  managed by My Data Pond (asked once per drive, never re-asked)
- Managed Files is the root view (Connect Drive is in its banner;
  drive status, Browse/Manage/Forget Drive are in Settings, gear
  top left):
  a versioned index (on the iPhone and in the drive's
  `.my-data-pond/index.json`) of Photos (built-in source, can be
  turned off in settings), the MyDataPond folders, plus folders
  and files you pick (each can be turned off/on in settings
  without deleting anything), showing Local / Remote / Synced / Missing
  status and a thumbnail per row (Photos and image/video/PDF
  files; type icon otherwise), with keyword search, sorting
  (long-press a sort button to filter that column: name substring,
  type, created date/range, size range, status, location),
  Load More paging, and
  multi-select actions — Copy to Drive, Move to Drive (removes the
  iPhone copy after the drive copy is verified), and Bring Back
  from Drive — one local and one remote copy at most, originals
  stay in place unless you move them. Batch actions show a
  progress card (files/bytes, current file, speed, time
  remaining) with Pause/Cancel, processing files in the list's
  current sort order, and an unfinished job can be
  resumed next time — even after quitting the app or unplugging
  the drive. Copy/Bring Back never hash (only Move verifies
  before deleting), the destination folder is listed once per
  job, upcoming Photos originals prefetch from iCloud 3 at a
  time into a temp cache while earlier files write to the
  drive (so download and USB overlap), and each run's
  per-phase timing profile (copy, prefetch download, hash,
  listing, job save, index, Photos, other) is shown in the
  finish summary and Settings > About
- Graceful handling when the drive is unplugged

## Build from source

Requires Xcode 16+ and iOS 17+.

```sh
git clone https://github.com/yuericlin/my-data-pond.git
cd my-data-pond
open MyDataPond.xcodeproj
```

Select the MyDataPond scheme and your device, then Run. With a free Apple
ID, enable Developer Mode on the iPhone (Settings → Privacy & Security →
Developer Mode) and trust the developer profile after the first install.

Project notes:

- `MyDataPond.xcodeproj/project.pbxproj` is **generated** by
  `tools/gen_pbxproj.py` — edit the generator, not the pbxproj, then run
  `python3 tools/gen_pbxproj.py`.
- Pure logic (sorting, search matching, unique naming, formatting) lives
  in the zero-dependency local Swift package `PondCore`, with tests:
  `swift test --package-path PondCore`.
- Requirements with REQ-IDs: [docs/requirements.md](docs/requirements.md).

## CI

GitHub Actions runs the PondCore tests on Linux and builds an unsigned
`.ipa` on macOS (tags `v*` also publish a Release). The workflow file is
kept at [docs/build-workflow.yml](docs/build-workflow.yml) because it must
be added through the GitHub web UI; copy its contents to
`.github/workflows/build.yml` to enable it.

## Privacy

MyDataPond collects no data. It has no network code, no analytics, and no
accounts. The only thing it stores is a bookmark to the drive you
selected, kept on your device so it can reconnect.

## License

MIT — see [LICENSE](LICENSE).
