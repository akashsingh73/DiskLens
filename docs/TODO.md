# DiskLens TODO

Follow-up work to verify on machines with Go, Windows/Qt6, and Linux/Qt6 toolchains (and optional CI later).

## 1. Go connectors (`Cloud/` & `Peer/`)
- [x] Install Go on macOS (`go 1.27.5`), verify `cd Cloud && go test -v ./... && go vet ./...` (8/8 passed), and rebuild `build/cloud/darwin-arm64/disklens-cloud`.
- [x] Build & test standalone `Peer/` (`disklens-peer`): `go test -v -race ./... && go vet ./...` passed, cross-compiled cleanly for macOS arm64, Linux amd64, and Windows amd64.
- [ ] Run `go test ./...` and rebuild `disklens-cloud` + `disklens-peer` on target Windows and Linux machines (and test live Tailscale pairing between two real devices).
- [x] Complete Google `changes.list` parent-ID path resolution and wire `disklens-cloud delta <id> [--include-shared]` into macOS (`DiskLens/LibraryCloud.swift` + `LibraryIndex.swift` + **Edit source** Shared Drives toggle).
- [ ] Mirror `disklens-cloud delta` wiring into Qt (`Portable/Desktop/Catalog.cpp`).
- [ ] Add Qt GUI controls for Watch Folder Auto-Sync and `disklens-peer` (CMake build hook is already in `Portable/Desktop/CMakeLists.txt`).

## 2. Windows machine build & test (`Portable/Desktop/`)
- [ ] Build with `Portable/build-windows.ps1` (Qt 6.4+ with `Widgets` and `Sql`).
- [ ] Run `ctest --output-on-failure` and verify `DiskLensSmoke`, `DiskLensCatalogTests`, and `Portable/test-windows-cloud.ps1`.
- [ ] Manually confirm:
  - Fresh install opens **Scanner**, saved sources open **Library → Overview**, and **Settings → Scanning → On launch** overrides it.
  - Unified labels (`Footprint`, `Edit source`, `Remove from Library…`, `Sign out and remove index…`).
  - 3-mode **Verify** dialog (`Possible duplicates with matching sizes`, `All unchecked files`, `Recheck every file`).
  - `Library/migrate_v2.sql` and `Library/reports.sql` load cleanly via Qt resources and SQLite 3.39+ accepts `UPDATE ... FROM` + `row_number() OVER (...)`.

## 3. Linux machine build & test (`Portable/Desktop/`)
- [ ] Build with `Portable/build-linux.sh` (Qt 6.4+ with `Widgets` and `Sql`).
- [ ] Run `ctest --output-on-failure` including `cleanup_tests` and `catalog_tests`.
- [ ] Confirm Secret Service keyring integration works with `disklens-cloud` save/rollback/forget paths.

## 4. Cross-platform parity & scale
- [ ] **FTS5 search parity on Windows & Linux (`Portable/Desktop/Catalog.cpp`)**: macOS uses a trigram FTS5 `paths` index (`DiskLens/LibraryStore.swift`), while Qt currently scans with `instr(lower(...), lower(?)) > 0`. Add the same FTS5 index (with a fallback if a platform SQLite build omits FTS5).
- [ ] Mirror macOS's **Compare** view (Drive A vs. Drive B), rich Inventory filters (`minSize`, `minAgeDays`, `ext`, sort by `Verified`), partial-hash `Verify` pre-filter, optional AES-256-GCM `.disklens` encryption, and **Catalogue maintenance** (`integrity_check` / `VACUUM`) into Qt (`Portable/Desktop/LibraryPane.cpp` / `Catalog.cpp`).

## 5. Optional CI & release automation
- [x] Add a GitHub Actions matrix (`.github/workflows/ci.yml`) running `sh test.sh` (macOS Swift 6), `go test -race` (`Cloud/` & `Peer/`), and Qt6 `ctest` (Windows/Linux).
- [ ] Publish SHA-256 checksummed `disklens-cloud` binaries on release tags for `DISKLENS_CLOUD_HELPER` builds without Go.
