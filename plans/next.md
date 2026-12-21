# Photoshopper3000 iOS: film, Lumen-parity, and ARW import (plan, 2026-12-16)

Follows `~/.claude/plans/photoshopper-ios.md` (v0.1–v0.7 built: sync, library, review,
editor with Metal preview, galleries, iPad editor). Since v0.7 the server and the desktop
client moved a lot:

- **Lumen Photos** (`lumen-apps`, GPUI/Rust) became the main client: sections/items/SSE
  library, favourites/hidden/trash, captions/keywords, Adjust Date, stacks, compare, loupe,
  print frames, activity popover, film workflow.
- **Physical film simulation** (spektrafilm port in `lumen-apps/render`, run on the server as
  `p3k-film`): recipe `film` block, 18 colour + 2 B&W stocks, papers, diffusion filters.
  **The whole live library (≈5,930 photos) was converted to Portra 160 / HP5 on 2026-12-16**,
  with the old LUT kept in the recipe but *paused*.
- **Import rework** (`/api/import*`): chunked resumable uploads, fingerprint dedupe,
  per-batch folders, verified card clear. **Remote access** through the p3k-gate tunnel
  (`Authorization: Bearer <device token>`).

The iOS app knows none of this. Rule carried over from Lumen: **port capabilities, not the
PWA's (or the desktop's) UI** — each feature gets a native iPhone/iPad shape.

---

## 0. Audit

### 0.1 Bugs today (must fix first)
| # | Problem | Cause |
|---|---|---|
| B1 | **Editor shows the wrong look on ~5,900 photos.** Metal preview applies the paused LUT and no film; the server preview then fades in a completely different image. | `Recipe.swift` keeps `film` losslessly but `Preview.metal` doesn't know it, and applies `lut` unconditionally. |
| B2 | Removing a LUT / picking a LUT on a film photo silently does the wrong thing (server: LUT click must replace film; Remove film restores the LUT). | No film semantics in `EditorModel`. |
| B3 | `straighten` (new recipe field, b26efba) is ignored by the Metal preview and crop overlay. | Preview param table predates it. |
| B4 | Phone sync of film photos may fail/slow: render worker skips film photos unless requested (`film_prerender=False`), galleries had 13 `NotRendered` failures. | `/api/photos/{id}/export` path must render on demand; client must tolerate 202/slow + retry. Verify on the server first. |
| B5 | Library is RAW-only and paged by `/api/photos` (legacy view). Non-RAW, videos, favourites, hidden, trash are invisible. | Never moved to `/photos/sections` + `/photos/items`. |
| B7 | Metal preview starts from `/preview` = the **capture-sharpened display JPEG**, not the unsharpened render input `/base`. Sharpening is applied twice in the live preview, so it never matches the server render. | `EditorAPI.basePreview` points at the wrong endpoint. |
| B8 | All non-film editing previews (server `preview_edit`, Lumen's local editor, iOS Metal) start from an **8-bit JPEG** (q92, 2048 px). Strong exposure / shadow / curve pushes band and show JPEG blocks in the preview; the export (16-bit full decode) looks different. Only film uses the 16-bit `base_linear`. | `raw.ensure_preview` decodes with `output_bps=8` and saves JPEG. |
| B6 | Remote use is untested: one URL + token, no LAN/remote switching, a gate 401 (`X-P3K-Gate`) is shown as a generic error. | `ConnectView` / `API.swift` assume LAN. |

### 0.2 Capability gaps vs server + Lumen Photos
| Area | Server API | iOS today |
|---|---|---|
| Film | recipe `film`, `preview_edit` (renders film), `/api/activity`, `/edits/batch` merge, items carry `film` | nothing |
| Film catalogue | *(none — Lumen reads it from the Rust crate)* | — **server work S1** |
| Film tiles / compare | *(none — Lumen renders locally)* | — **server work S2** |
| Print frames | *(client-side in Lumen `photos/src/frames.rs`)* | — **server work S3** |
| Library | `/photos/sections`, `/photos/items`, `/thumbs` bulk, `/events` SSE, flags, trash/restore, `/photos/meta` caption+keywords, `/keywords`, `/photos/dates`, `/library/duplicates`, Recently Imported | paged RAW list, rating, albums |
| Import | `/import/check`, `/import/sessions` (+chunk PUT, retry, close), `/import` overview | nothing |
| Denoise | `/denoise`, `/photos/{id}/denoise` (+preview through film), jobs, delete | nothing |
| Galleries | `/activity/galleries` ("N changed"), `publish_failed` + retry, sync now | list/create/sync/QR (no changed counts, auto-sync is now OFF so this matters) |
| Activity | `/api/activity` (thumbs, renders, conversion, publish) | nothing |

---

## 1. Architecture changes

### 1.1 Connection: Home + Remote endpoints
- `Endpoint` = {`lanURL?`, `remoteURL?`, `deviceToken?`}. Pairing QR (`/pair`) fills the LAN
  side; Settings › Remote takes the gate URL + device token (paste or QR from a new
  `p3k-gate device add --qr` on the box, which prints a terminal QR of
  `p3k://remote?url=…&token=…`).
- `Connection` actor picks the route: Bonjour/LAN `GET /api/health` with 1.5 s timeout →
  else remote. Re-evaluated on `NWPathMonitor` changes and on any network error. Toolbar
  badge "Home" / "Remote" / "Offline".
- Token goes in Keychain (not UserDefaults). Bearer header on remote only.
- Gate 401 with `X-P3K-Gate` → "Device token revoked or wrong" sheet, not a retry loop.
- All requests idempotent or outbox-backed, so a route switch mid-operation just retries.
- `URLSession` configs: `interactive` (default), `images` (URLCache 1 GB, already there),
  `transfer` (background, uploads + big downloads). `allowsConstrainedNetworkAccess` off for
  `transfer` unless the user allows Low Data Mode uploads.

### 1.2 Library model: sections + mirror + SSE
Same architecture Lumen uses: server is the library, the app holds a **disposable SQLite
mirror** (`GRDB`-free, plain SQLite3 like `SyncStore`) fed by:
- `/photos/sections?by=day|month|year` for layout (counts + offsets + key photos) so the grid
  scrolls the whole timeline without paging;
- `/photos/items?ids=` for rows on demand (window around the viewport, 500 per call);
- `/thumbs?ids=&size=` bulk (binary records; decode `u8 len·id·u32be len·WebP`) → disk cache;
  zero-length = not built yet, wait for SSE `thumb`;
- `/events` SSE (`URLSession.bytes(for:)`, `Last-Event-ID` resume, 15 s ping) for `change`,
  `thumb`, `scan`, `job`, `resync`. Over the tunnel too (Caddy streams it; verify no
  buffering). Fallback: poll `/sync` change log when SSE drops repeatedly.
The existing `changes` Combine subject stays the in-app bus; SSE feeds it.

### 1.3 Film rendering on iOS
Decision 2026-12-15: *"PWA/iOS only display server renders"* for film. Plan follows it:
- **Film photo in the editor** → Metal preview runs **only geometry** (crop, rotation,
  straighten) over the latest server render; tone sliders that act on the print (contrast,
  saturation, …) still update the Metal preview as an *approximate delta* applied on top of
  the server image (sRGB ops after film = same op order as server: film → print-side ops).
  Exposure/WB (pre-film) and film sliders show a "rendering…" shimmer until the server image
  arrives.
- Server preview requests: debounce 180 ms, `long_edge` 900 while a finger is down → 1400
  on release (2048 when zoomed). Cancel in-flight requests on new input (keep only latest).
  Measure: `preview_edit` with film at 900/1400 px on the live box, LAN and tunnel. Target
  < 400 ms LAN; if tunnel > 1 s, see option X1.
- **Option X1 (needs your OK, reverses the decision):** build `lumen-apps/render` (p3k-render)
  for `aarch64-apple-ios` as a static lib with a C ABI (`p3k_film_render(recipe_json, rgb16,
  w, h, out)`), shipped in the app (film data 9 MB). CI already runs on macOS; add rustup
  target + cbindgen step. Needs `/base_linear` (16-bit PNG, ~8–12 MB at 2048 px, cached per
  photo) — heavy over the tunnel, cheap at home. Would give live film sliders offline.
  Recommend: **ship server-render first (F1), measure, then decide X1.**

---

## 2. Phases

Versions: each phase = one tagged release through the existing CI → SideStore source.

### F0 — Correctness on the film library (v0.8, small, first)
1. `Recipe`: typed `film: FilmSpec?` accessors over the lossless JSON (stock, paper,
   auto_exposure, negative_ev, print_ev, y_filter, m_filter, contrast, couplers, halation,
   grain, grain_size, format_mm, diffusion, diffusion_amount, diffusion_size; server ranges).
2. `PreviewParams`: `film != nil` → LUT amount 0 in the shader, geometry-only path (1.3).
3. LUT semantics: film on → LUT row shows "Paused by film"; picking a LUT removes film (with
   undo); "Remove film" restores the paused LUT. Same as Lumen/PWA.
4. `straighten` in Metal preview + crop overlay (port server's zoom-to-fill formula; parity
   check vs server at ±3°/±20°).
5. Field-parity audit: script `tools/recipe_audit.py` diffs `server/app/models.py`
   EditRecipe fields against `PreviewParams` indices + `Recipe.copiable`; runs in CI (Python
   on the macOS runner, reads a vendored copy of models.py JSON schema → commit
   `fixtures/recipe_schema.json`, refreshed by a script).
6. Sync/export: handle film renders (`202`/`409`/slow) with retry + progress in Activity.
   Server check first (B4).
7. **High-precision base for all editing** (B7, B8; server S9): Metal preview loads `/base16`
   into an `rgba16Float` texture (shader math unchanged, already float). LAN: 16-bit PNG;
   remote: 10-bit HEIC (iOS decodes natively, ~1.5 MB instead of ~10 MB), with the 8-bit
   JPEG shown first while it loads. Cached per photo on the phone (LRU, 2 GB).
8. Thumbs/grid: edited thumbs already carry the film (server). Add a small film-stock badge
   (e.g. "P160") in viewer info, not on every tile.

### F1 — Film editing (v0.9)
Server first: **S1, S2** (below).
1. **Looks › Film** section (iPhone: Looks tab; iPad: inspector column):
   - Stock carousel: tiles rendered *of this photo* (`film_preview`, S2), grouped Colour /
     B&W / Cine (Vision3); tap = apply, long-press = hold-to-preview full screen (as Lumen
     hover). Current stock ringed.
   - Paper chips (default = stock's own, "Auto"), diffusion chips (None/Pro-Mist/Black
     Pro-Mist/Glimmer) with amount + size.
   - Sliders, grouped: **Exposure** (auto meter toggle, negative EV, print EV), **Colour**
     (Y / M filtration as a 2-D pad: drag = CC shift, double-tap = neutral — native touch
     shape instead of two sliders), **Character** (contrast, couplers, halation, grain,
     grain size), **Format** (35 mm / 6×4.5 / 6×7 / custom mm segmented).
   - Defaults per stock from S1 (per-stock grain).
2. **Stock compare** (iPad split 2×2, iPhone swipe pager): 4 stocks of the same photo, server
   renders at 1024; tap one = apply.
3. **Batch film** from Library selection: Look ▾ › Film stock / Paper / Print exposure /
   Remove film → `/edits/batch` mode `merge`. Server must merge *inside* `film` (stock only,
   keep the photo's sliders) — verify how Lumen's d094fec does it; add `film_fields` to merge
   if needed (S4).
4. Library filter: Film stock (any / none / one stock), from items' `film`.
5. Presets with film: preset thumbnails rendered with the preset (server `preset_preview`,
   S2) instead of shape/colour icons.
6. Activity pill: `/api/activity` (thumbs, renders, conversion, publish) in Library toolbar;
   tap → sheet with per-job rows + gallery syncs.

### F2 — Library on the new model (v0.10)
1. Sections + mirror + SSE (1.2). Years / Months / Days levels with pinch to change level
   (Photos.app gesture), month cards with scrim + key photo.
2. Scope: All · Camera · Pictures; kinds: photo, RAW, video (playback via `/original`
   streaming with Range), RAW+JPEG pairs collapsed.
3. Favourite (heart), Hide, Trash / Recently Deleted / Restore / Delete now — with undo toast;
   Hidden album behind Face ID (`LAContext`).
4. Info sheet: EXIF, film row (stock + paper), caption + keywords editing (`/photos/meta`,
   `/keywords` autocomplete), histogram.
5. Search: tokens (keyword, camera, lens, date range, rating, film stock, edited) → server
   filter params.
6. Adjust Date & Time (multi-select, shift or set, preview of first/last, revert) via
   `/photos/dates`.
7. Recently Imported, Duplicates (exact; merge = keep best, trash others).
8. Burst stacks + Show Similar: port Lumen's grouping rule (same minute + sequence) client-side.
9. Rubber-band equivalent for touch: two-finger-drag / drag-select across tiles (Photos.app
   style) + section "Select" buttons.

### F3 — Import ARWs from the phone/iPad, at home and remote (v0.11)
The big new capability. One pipeline, three sources:

**Sources**
1. **Camera / card reader (ImageCaptureCore)** — `ICDeviceBrowser` detects an SD reader or the
   camera over USB-C/Lightning on iPad *and* iPhone (iOS 13+). Lists `ICCameraFile`s with
   thumbnails (`requestThumbnail`) and metadata (`requestMetadata` → capture date) without
   copying. Shows as a banner "SD card: 412 photos · 168 new" the moment it's plugged in
   (like the PWA's card banner). Authorisation: `requestContentsAuthorization` /
   `requestControlAuthorization` — verify which plist key iOS 17 wants.
2. **Files** (`UIDocumentPickerViewController` folder or multi-file, `.arw` UTType
   `com.sony.arw-raw-image`) — covers the SD card mounted in Files, USB drives, iCloud Drive,
   SMB shares. Folder → recursive enumerate under a security-scoped URL; remembered as a
   bookmark ("Import from last folder").
3. **Photos library** (`PHPicker` filtered to RAW; `PHAssetResource` `.alternatePhoto` /
   `.photo` with UTI ARW) — for when the iPad's Photos app already imported the card.

**Pipeline (client)**
1. **Fingerprint** each candidate exactly like `importer.fingerprint_parts`: sha256 of
   `b"p3kfp1"` + `size` (u64 LE) + first 256 KiB + last 256 KiB (whole file if
   ≤ 512 KiB), hex[:32]. From ImageCaptureCore this needs the head/tail bytes → use
   `requestReadDataFromFile(atOffset:length:)` (reads ranges without downloading). Golden
   vectors from Python in `Tests/FingerprintTests.swift` (CI runs simulator tests).
2. `POST /import/check` (batches of 500) → mark "in library" tiles; show free space
   (`free_bytes`, `reserve_bytes`) and the batch size; refuse when it wouldn't fit.
3. **Review sheet** (native): grid of the card's photos grouped by day, new ones pre-selected,
   already-imported dimmed; batch name (default = earliest capture date, server makes
   `Pictures/<date> <name>/`), "Add to existing folder…" (`/folders`), album (existing / new).
4. `POST /import/sessions` with `files:[{name,size,fp,capture_dt,mtime}]` → session id + file ids.
5. **Stage**: copy each selected file into `Caches/ImportStaging/<session>/<fid>.ARW`
   (ImageCaptureCore `requestDownloadFile`, Files `FileManager.copyItem`, Photos
   `PHAssetResourceManager.writeData`) while computing the **full sha256** on the fly
   (CryptoKit streaming) — needed later for verified card clear. Staging runs ahead of the
   upload, budget 4 GB (setting), so the phone's disk never fills; "Card can be removed"
   appears once every selected file is staged.
6. **Upload**: chunk PUT `/import/sessions/{sid}/files/{fid}?offset=` with 8 MB bodies
   (server max 16 MB), on the **background** `URLSession` (`uploadTask(fromFile:)` needs a
   file → write each chunk to `…/<fid>.<offset>.part` just before enqueueing, delete after).
   2 files in flight. 409 → read `received`, continue from there. On app relaunch / route
   switch / network drop: `GET /import/sessions/{sid}` → resume each file at its `received`.
   App wakes via `handleEventsForBackgroundURLSession` and enqueues the next chunk, so a
   batch keeps going with the screen off (plus a `BGProcessingTask` fallback when iOS
   suspends the session's follow-up).
7. Per-file server states (stored / duplicate / failed + reason) shown live; failed → Retry
   (`/retry`). `POST /close` when done → server finalises; the app shows "Imported 168 ·
   view batch" → opens the new folder.
8. Global upload indicator in the tab bar (↑ 42 %) + a Live Activity on the Lock Screen /
   Dynamic Island (ActivityKit; SE3 shows it on the Lock Screen) with bytes, ETA, route.

**Remote specifics**
- Same pipeline over the gate (Bearer). Bandwidth measured 7 MB/s through the tunnel from a
  browser; phone uplink is usually the cap. Show ETA from a moving average.
- Cellular: off by default for imports (`allowsCellularAccess=false` on the transfer
  session) with a per-batch "Use cellular for this import (2.4 GB)" switch.
- Tunnel down / home box asleep: the session persists server-side 48 h (`STALE_HOURS`),
  staging persists on the phone; the app retries with backoff and shows "Waiting for
  Photoshopper (home offline)".

**Verified card clear** (optional, after import)
- New server endpoint **S5** `POST /import/verify` {items:[{fp,size,sha256}]} → per item
  `verified` (library file exists with that full sha256) + `photo_id`. Reuses
  `importer.sha256_file`; cache the library file's sha256 in `photos` to avoid re-hashing.
- "Clear imported from card" deletes only verified files: ImageCaptureCore
  `requestDeleteFiles` (one system prompt), or `FileManager.removeItem` in the security-scoped
  Files folder. Never anything unverified, never non-ARW files. Summary: deleted / kept / failed.
  (Fits the "USB sticks: backup first" rule: only data proven to be on the server goes.)

### F4 — Review, compare, denoise, galleries (v0.12)
1. Compare 2–4 (iPad grid / iPhone pager), synced zoom/pan, "Pick" rejects the others.
2. Before/after split slider in the editor (drag divider; replaces hold-to-compare).
3. Quick album in Review (exists as hold-to-file; add "last album" one-tap button).
4. Denoise: per photo or selection → `/denoise` job, progress in Activity; loupe preview
   (`/photos/{id}/denoise/preview`, already renders through the film); NR clones shown as a
   stack with the original.
5. Galleries: "N changed" badges (`/activity/galleries`), Sync now per gallery, failed
   syncs listed with Retry (`publish_failed`), auto-sync toggle.

### F5 — Print frames (v0.13)
Server first: **S3**.
1. Viewer mode toggle Off / Gallery / Darkroom (swipe-up options in viewer, a View menu on iPad).
   Gallery mat drawn natively (SwiftUI; white mat + thin black rule, same proportions as
   `frames.rs`). Darkroom = server image (`/photos/{id}/framed?style=darkroom&long_edge=`),
   because its seeded filed-edge / edge-print / dust generation shouldn't be ported twice.
2. Share / phone sync with frame (export option `frame`), Instagram-friendly 4:5 mat option.

### F6 — Polish & platform (ongoing)
- Home Screen widget (random favourite / today a year ago — careful, a7 III dates).
- Share extension: "Import to Photoshopper" from Files/Photos share sheet (feeds F3 staging).
- Shortcuts / App Intents: "Import SD card", "Sync gallery".
- iPad: keyboard shortcuts mirroring Lumen (`1–5` rate, `x` reject, `f` favourite, `l`
  Looks, `b` frames, `c` compare), pointer hover states, Stage Manager multi-window.
- Accessibility labels on every icon button (icon-only toolbars are a known weak point).

---

## 3. Server work (photo-edit, branch `lumen-photos`)

| # | What | Why |
|---|---|---|
| S1 | `GET /api/film/catalog` → stocks (id, label, kind colour/bw/cine, iso, default paper, per-stock default grain/size), papers (id, label, bw), diffusion filters, FilmSpec ranges/defaults. Produced by `p3k-film --catalog` (new CLI flag in `render/src/bin/p3k-film`) so the Rust crate stays the only source. Cached at startup. | iOS can't read the Rust tables. |
| S2 | `GET /api/photos/{id}/film_preview?stock=&paper=&size=192\|1024` (like `lut_preview`: base_linear → p3k-film at small size, disk cache keyed by recipe hash + FILM_VERSION) and `GET /api/presets/{id}/preview?photo=` | Stock tiles, compare, preset thumbnails. |
| S3 | Move frame geometry/drawing from `photos/src/frames.rs` into the `render` crate; `p3k-film --frame style seed stock` mode; `GET /api/photos/{id}/framed?style=&long_edge=`; `frame` in ExportSpec / sync export. Lumen then calls the crate too (one implementation). | Darkroom frames on iOS + galleries. |
| S4 | `/edits/batch` merge into nested `film` fields (`fields:["film.stock"]`) if Lumen's batch film isn't already server-side. | Batch film from phone. |
| S5 | `POST /api/import/verify` (full sha256 check) + `photos.sha256` column, filled at import and lazily. | Verified card clear from iPad. |
| S6 | Check film export path for phone sync (`/photos/{id}/export`) renders on demand, returns 202 + Retry-After while rendering instead of failing. | B4. |
| S7 | `p3k-gate device add NAME --qr` prints a QR with `p3k://remote?url=&token=`. | One-scan remote pairing. |
| S8 | Caddy: confirm `/api/events` isn't buffered (`flush_interval -1`) and chunk PUTs pass 16 MB. Block lives only on the box's Caddyfile (hazard in memory) — put it in the photo-edit repo `deploy/remote/box/Caddyfile.p3k` too. | SSE + uploads remote. |

| S9 | **`/base16`: the edit base at 16 bits** — same decode as `/base` (half-size demosaic, camera WB, lens correction, 2048 px) with `output_bps=16`, stored as 16-bit PNG; `?fmt=heic10` for remote clients (pillow-heif). Server `preview_edit`, histogram, edited thumbs and Lumen's local editor switch to it too, so preview == export precision everywhere. Bump PIPELINE_VERSION only if renders change visibly (most of the library is film and unaffected; measure first). Later option: derive both bases from one 16-bit decode (one RAW decode, one cache). | B8: banding/artefacts in previews of pushed edits. |

All server work tested on a scratch server (lumen-photos test rig `photos/tests/scratch-p3k.sh`),
real library untouched; live restart only after your OK.

---

## 4. Testing

- **No Swift compiler on this box**: CI (macOS runner) builds; add an `xcodebuild test`
  job on an iOS simulator for pure logic: fingerprint golden vectors (generated by
  `importer.fingerprint_file` from 3 real ARWs → only hashes committed, no images: repo is
  public), chunk/resume state machine against a fake transport, Recipe/film JSON round-trip,
  `/thumbs` binary decoder, SSE parser.
- **Server-side**: pytest for S1–S6 on the scratch server; curl through the tunnel with a
  temporary device token (revoked after), as for the import rework.
- **Device checklist** (you, since the app has never run on a device): pairing at home,
  switching to remote on cellular, film photo opens with the right look, film slider latency
  home vs remote, iPad SD reader banner, 50-ARW import at home, the same over remote with the
  screen locked, unplug card mid-staging, kill app mid-upload → resume, verified clear on a
  card that has a backup.
- Live tests only with scratch albums/galleries/imports (own objects), per the
  scratch-account rule; imports land in a dated test folder that gets deleted afterwards.

## 5. Order
F0 (+S6) → F3 (+S5, S7, S8) → F1 (+S1, S2, S4) → F2 → F4 → F5 (+S3) → F6.
F3 before F1 because importing is a new capability you asked for and doesn't depend on the
film UI; F0 first because the editor is currently wrong for almost every photo.

## 6. Open decisions
1. Film preview on device (X1: compile p3k-render for iOS) or server-only as decided 12-15?
2. Cellular imports: off by default with a per-batch switch — OK?
3. Verified card clear on iPad: include, or keep card deletion desktop-only?
4. Order: import (F3) before film editing (F1)?
5. Version/branding stays Photoshopper3000, SideStore distribution unchanged?

---

## Status (2026-12-16)

Decisions taken (user: "start"; defaults from §6): server renders film (X1 not done);
16-bit base for all editing (user: LUT photos will move to film anyway, so re-render cost
doesn't matter); cellular imports off by default; verified card clear included; F3 before F1.

**Built (branch `f0-film`, CI green 2026-12-16 run 49846692112: build + fingerprint tests on
Xcode 26, ipa artifact, not published; never run on a device):**
- F0: recipe `film` + LUT paused semantics, film-print texture (server `/film_print`) with
  print-side sliders live in Metal, `/base16` 16-bit input, straighten.
- F1: Film panel (stock tiles via `/film_tile`, paper, sliders, filtration pad, format,
  diffusion), stock compare, batch film from Library, `/film/catalog`.
- F3: import from card reader/camera (ImageCaptureCore) and Files; fingerprint + check;
  staging with sha256 and copy-ahead budget; background chunk uploads with resume; verified
  card clear (`/import/verify`); Show in Library; Settings.
- 1.1: home/remote auto route (`Server/Route.swift`), Keychain tokens, `p3k://remote` link/QR
  (`p3k-gate device add NAME --qr`), Home/Remote/Offline badge.
- F2 (part): live SSE updates, favourite/hide/Recently Deleted (+ Face ID for Hidden), Info
  sheet (caption/keywords), Adjust Date & Time, on-device search (text + facets + dates).
- F4 (part): Denoise sheet (model, 1:1 loupe, amount, job progress), gallery changed/failed.

Server (photo-edit `lumen-photos`, not pushed): b5801f8 base16 + film_print, 4e46270
import/verify, 4b4f8e2 film catalogue + tiles, p3k-gate `--qr`. Renderer (lumen-apps
`photos`, not pushed): `--print`, `--catalog`; installed to ~/.local/bin/p3k-film.
The box's p3k-gate needs redeploying for `--qr`.

**Not built yet:** sections timeline (Years/Months/Days), duplicates, bursts, video playback,
compare 2–4 + editor split slider, F5 frames (S3), F6, Photos-library import source, HEIC
10-bit for remote.

---

## Boards (2026-12-21, not compiled for iOS yet)

The same boards as Lumen Photos (`/api/boards` on P3K, server branch `lumen-photos`), native
for touch. `Sources/Boards/`:
- `BoardModel` (Foundation only, port of Lumen's `board/mod.rs`, `Tests/BoardModelTests`),
  `BoardStore` (API, list, `BoardOutbox`: writes per item kept on disk, last writer wins),
  `BoardSession` (open board: undo, sorting, arranging, album order, live updates),
  `BoardCanvasView`/`BoardNode`/`BoardImages` (UIKit canvas, one layer per item),
  `BoardScreen`, `BoardsView`.
- One finger moves an item or pans; two fingers always pan/zoom; hold adds to the selection or
  starts a box; double tap opens a photo / edits text. The tray holds the album's photos that
  aren't placed; drag them up or Place All.
- Boards tab, "Sort by hand on the board" bar in an album, Add to Board in the library and
  viewer. An album ordered by hand shows as one "Album order" section in the library.
- Each device keeps its own camera (the desktop's view doesn't fit a phone).
- Not in it: rotating or cropping on the board, drawing with Pencil pressure.

Checked on Linux with the Swift 6.1 toolchain: model tests, type check against UIKit/SwiftUI
stand-ins, and the session/outbox code run against a scratch server. **Still to do:** the CI
build, then touch, keyboard and performance on a device.
