# Local and cloud folders

Local folders keep this Mac’s Markdown template, directory and export settings.
Cloud folders are owned by the web account and identified by UUID. The app loads
the catalog after connecting and approximately every minute. Each Mac can assign
its own optional download directory; filesystem paths are never sent upstream.

The catalog and mappings persist in `Cloud Folders.json` next to the draft root,
bound to owner and origin. Forgetting a connection hides that account’s catalog
without deleting files or mappings. Inactive mappings still reserve their local
directories. Existing configuration storage and old outbox jobs are preserved;
configuration choices are projected as local folders, while frozen legacy drafts
and jobs retain their previous transport semantics until explicitly handled.

Directory validation runs before configuration persistence, local export and
cloud publication. It compares canonical paths and existing filesystem identity,
resolves symlinks component by component including missing descendants, and
handles case according to the volume. Two local/cloud entries cannot share a
directory. Different nested directories are allowed. Invalid or unreadable
mapping state is preserved and cannot be silently replaced.

A cloud save queues the owner-bound immutable manifest, including folder UUID.
There is one local materialization path: the downloader. After upload confirmation
it downloads into `YYYY-MM-DD Title/YYYY-MM-DD Title.md` and `assets/1.png…`
(local date of `created_at`, sanitised, deduplicated with ` 2`). Combined mode
writes the combined file with images `assets/YYYY-MM-DD Title-N.png`. Renaming a
session on the web does not rename existing folders. Markdown has no hidden markers.

Identity lives in `Session Index.json` in Application Support (0600, bounded):
path → session ID, `updated_at`, file fingerprints and, for combined files, block
ranges and headings. The xattr `cz.janprasil.screenshotnote.session` on folders and
Markdown is a secondary hint; edited blocks are found by heading and image links.
Unknown files are never modified or deleted. The same index serves local folders.
Older `<uuid>/Note.md`, `<uuid>-<fingerprint>` and `assets/<uuid>/N.png` downloads
are renamed once when unmodified; edited ones stay where they are.

Trash: a session trashed on the web moves to `<dir>/.trash/` (in combined mode its
block leaves the combined file and becomes `.trash/YYYY-MM-DD Title.md` with images
in `.trash/assets/`), but only when unmodified; otherwise it stays with one notice.
Moving it back out of `.trash/` calls `POST /restore`; a web restore moves it back;
a purged session (detail 404) is removed from `.trash/` only when unmodified. Only
entries known to the index are touched, so Obsidian's own `.trash` coexists.
Without the server trash API the downloader falls back to the previous behaviour.

Local deletion propagates to the web Trash (`POST /trash`): moving a session into
`.trash/` is sent after one scan; deleting it (Finder, rm) after two scans at least
10 s apart in which it is missing from the whole mapped tree (xattr, volume+inode,
fingerprint). When `POST /trash` fails temporarily (network, 5xx, bare 404, rate limit), a
session moved into `.trash/` stays there (`trashPending` in the index), is not downloaded
back, and the trash is sent again after a backoff (15 s, doubling up to an hour, `Retry-After` wins); a trash confirmed by the trash list after a
lost response adopts the copy in `.trash/`. A rejected request (400, 413), 401 or a device
without write access (403 `device_forbidden`) downloads the session back as before; a team session of
another member (403 `role_forbidden`) stays only on this Mac. When the trash list cannot be loaded,
the pending trash waits for the next pass. Renames and moves inside the folder only update the index. In combined
mode a removed block is trashed; a deleted combined file is just regenerated.
Nothing propagates when the root is missing, unreadable or replaced, or while the
session has unsent uploads. More than 5 sessions or over half of the folder at once
are held until confirmed under Cloud Library → Missing sessions. Nothing local is
deleted by this.

Downloads use only our REST API and device credential. JSON is bounded, image
responses are limited to 50 MiB and a note to 100 MB / 30 images. The account and
current mapping are rechecked after awaited image reads and before publication.
A prepared hidden directory is moved into place only when complete.
Local Markdown edits are retained and do not propagate upstream. When a newer
server version arrives for an edited copy, it goes into a new readable folder.

## Team folders

Implemented in phase 6 (20 Nov 2026) against the approved contract; the server side
is in the web repo `docs/TEAMS.md`. There is no workspace switch: team folders appear
next to personal ones, personal first.

- **Name.** A team folder is always shown as `<Team> · <Folder>` (e.g. „Tým · Bugy“)
  with a team icon (`person.2`) in the picker, Settings and notices, and in folder
  collision messages. One localization key `%@ · %@` (team, folder) in cs and en; the
  team name comes from `owner_name`, else from the `/me` library, else „Tým“/“Team“.
  The local directory name is chosen by the user and is not prefixed.
- **Records.** `CloudFolderRecord.owner` is the library UUID (user for personal, team
  for team) and `account` (JSON key `account`) is the signed-in user. Old records
  decode with `account = owner`. Records are matched by `(origin, account, owner, id)`;
  `topics` returns personal and team records of the active account. Topic IDs stay
  `cloud:<origin>:<owner>:<folder>`. Each record also stores `ownerKind`, `ownerName`
  and `role` from the catalog (fallback to `/me`).
- **Catalog.** Every refresh reads `/me` first. `accept()` admits owner ∈ {user, team
  ids from `/me` libraries}; folders of other owners are skipped. Without `libraries`
  (older server) only personal folders are accepted. Team folder listing adds
  `library_id=<team>` next to `folder_id`.
- **Moving a local folder.** Moving a local folder to the cloud asks for the target
  library when the user is owner/admin of a team: personal cloud or that team. A new
  team folder is created with `owner_id`; merging matches names only within the chosen
  library. Members without the manager role move into their personal cloud only.
- **Unfinished move.** A move that waits (outage, restart) continues with the periodic sync and
  opens no message; the local folder shows it in Settings. Until it finishes, its cloud folder is
  never offered or given another directory; while any move runs, no directory is asked for.
  Settings edited meanwhile are taken over by the next attempt (`takeOver`): a template the app rendered again is not
  an edit of the notes, a moved directory keeps their identity.
  Context settings are only narrowed, widening them needs consent. A directory left behind is reported.
  A finished plan is marked and dropped on sign-out: a folder local again goes back to its cloud folder only after asking.
- **Dialogs of the periodic refresh.** They open through `showModal`, outside the refresh task, so uploads
  and downloads go on under them, as under any other modal dialog. One is open at a time, none over a capture or another modal dialog (it waits).
  Folders and the connection can change meanwhile: an answer applies only to what the question was about, the rest
  is asked about next time. A folder edited between the dialogs of its move gives its new name to the cloud folder
  created for it, and its browser context setting only narrows the one agreed for the cloud.
- **Settings after a move** (ADR 0012). A cloud folder the move created (`created` in the plan) takes over the name,
  description, templates, file mode and default title of the local folder, except what was changed on the web meanwhile.
  An existing one, also when an older plan does not say who created it, keeps its own, even empty ones; one message names
  what differs and says that the cloud applies. It is shown by itself, also after a move finished in the background, and
  stays in the Cloud Library list. Context settings stay on this Mac.
- **Settings window.** A form without unsaved changes follows the cloud. Saving one loaded before the cloud settings
  changed is a conflict like a 409: the new values are shown and nothing is sent.
- **First appearance.** A new team folder goes through the same flow as a new
  personal cloud folder (one parent directory, one by one, or later = cloud only).
- **Per-device mapping.** Each member's Mac (and each account on one Mac) maps the
  folder to its own directory; paths are never sent upstream and collision rules
  apply across personal, team and other accounts' entries. All authors' notes are
  downloaded. Moving a local folder into a team folder is described above.
- **Permissions.** Rename, description, mode, template and delete of a team folder
  are available only for `owner`/`admin`; a member can change only the local directory
  (Settings disables the fields; `update`/`trashFolder` refuse before any request).
  Local deletion propagates `POST /trash` only for notes whose `author.id` is the user,
  or for any note when the role is owner/admin. Otherwise the deletion (Finder or a
  move into `.trash/`) stays local: the index marks the note `keptLocal`, it is not
  downloaded again and one notice per scan names the folder. A server `403
  role_forbidden` on trash/restore is handled the same way and never retried.
- **Unavailable.** When a team disappears from `/me` (left, removed, team deleted)
  its records get `unavailable = true` and are hidden from topics, the picker,
  `deletedRemotely`, held/deletion prompts and sync. Distinct from `remoteDeleted`.
  Download, trash propagation and missing-session detection stop; pending missing
  states of that folder are cleared. Local directories and files are **never**
  deleted or moved; mappings are kept and still reserve their directories, also
  after disconnecting the Mac. A draft whose topic is a hidden folder falls back to
  the default topic with a notice. Races are guarded: if a team folder disappears
  from `/folders` while the team is still in `/me`, `/me` is read again before the
  folder is treated as deleted on the web; a session detail 404 in a team folder
  re-checks `/me` before anything is purged.
- **Sign-out.** Disconnecting converts personal cloud folders to local ones as before,
  but team folders stay as hidden records of that account with their mappings (they
  still reserve directories). Signing in again resumes them without a reconnect
  offer or duplicate downloads. A team folder deleted on the web and kept as local
  gets the ID `former-cloud:<account>:<folder>` so two accounts never overwrite
  each other; personal ones keep `former-cloud:<folder>`.
- **Return.** When the same team reappears, `unavailable` is cleared and the old
  mapping and session index are reused; downloading resumes without duplicates.
- **Author.** See `{author}` in CLOUD-REST.md; combined mode works unchanged.

## Stop syncing on this Mac

Folder settings → arrow next to „Synchronizováno s cloudem“ → „Přestat synchronizovat
na tomto Macu…“. It never deletes the cloud copy; the web, other devices and other team
members are unaffected.

- **Result.** The folder becomes a local folder `former-cloud:…` with the same directory
  (like disconnecting the Mac). The cloud record stays with `stopped = true` and an empty
  directory: it is hidden from topics, not downloaded, not offered for mapping and not a
  repair candidate. Catalog refreshes keep the flag. Session index and xattrs stay.
- **Personal folder.** Optional „Smazat i z cloudu“ (off by default, online only) trashes
  the cloud folder (30 days); local files stay.
- **Team folder.** The local folder is a **detached copy** (`detachedCopy`, team name in
  `formerCloudOwnerName`, shown as „Odpojená kopie · Tým X“): a snapshot without updates;
  nothing is sent to the team. Members get no cloud deletion.
- **Unsent changes.** The dialog counts queued uploads, additions, edits and attachment
  removals of the folder and offers „Nejdřív odeslat změny“ when online. On stop, a queued
  text edit is written into the local file when unchanged, otherwise it is saved as a local
  note; a new session is saved as a local note and an addition as a note with only the added
  screenshots. What cannot be saved goes to Set Aside…. Attachment removals (queued and set
  aside) and Folder Transfers plans into the folder are dropped. The outbox never sends a job, edit or removal
  of a stopped folder (matched by folder ID or by the session's index record); a stale draft
  saved into it is refused with `folder_stopped`.
- **Only with a local directory.** A cloud folder without a directory cannot be stopped (the
  menu is hidden); „Odpojit na tomto Macu“ in the missing-directory dialog covers that.
- **Cloud copy gone.** After „Smazat i z cloudu“ or when the web deletes a stopped folder, the
  local copy loses its former-cloud link, so a later move to the cloud uploads every session.
  Sign-out keeps stopped records (like team records), so signing in again does not offer repair.
  A failed re-enable restores the stopped state.
- **Offline.** Only local changes; no request is sent.
- **Subfolders** stay as plain directories; **AI titles** turn off (local folders have none).
- **Re-enabling** („Synchronizovat s cloudem“ / „Znovu synchronizovat s týmem“) clears the
  flag and runs the existing repair: sessions known to the index by ID are not uploaded
  again, differing versions are written as `_cloud.md`.
- **Disconnecting the whole Mac** is unchanged: personal folders become local, team folders
  stay hidden records and resume after signing in.

## Validation

`./build.sh` checks filesystem aliases, missing descendants, local/cloud and
cross-account collisions, catalog rename persistence and account switching,
team folders (prefix, two accounts with separate paths, membership loss/return,
member deletion rules, legacy record migration),
alongside the existing capture/annotation/export regressions.
`--folder-sync-self-test` checks asynchronous disconnect/mapping cancellation
using an injected transport. With loopback test URL/token/owner variables it
also exercises the real Next catalog and PNG/Markdown download. The web’s
`npm run test:folders` owns that isolated integration environment and native
process; it creates no cloud Auth user or email.

Panels use AppKit `canJoinAllSpaces`, `fullScreenAuxiliary` and
`canJoinAllApplications`, with floating level and hidesOnDeactivate=false.
SDK headers and offscreen property regressions cover the configuration; actual
Mission Control and third-party full-screen switching still need an installed
app smoke test. No user desktop capture is performed by default regressions.

Server `CLOUD_FOLDERS_ENABLED` defaults false. The migration and cloud upload
acceptance must be completed before enabling it on the original cloud project.
This source change does not deploy or activate the backend.

## Video quality

ADR 0009 in the project repo. A recording is stored in full size in HEVC (`<poster>.mp4`); when its folder syncs to the
cloud, the recorder makes an H.264 cloud version (up to 1920 px, 30 fps) from the same frames in
`<poster>.frames/cloud/video.mp4`. It is not copied to `assets/`. Annotations are a layer next to the video
(docs/BROWSER-CONTEXT.md), so an edit encodes neither version again. A video annotated by an older version has them burned
in and its clean recording in `<poster>.frames/original/`; the next edit moves that one back if it is the same recording
(readable, same size and length), otherwise the edit is refused.

- The web publishes its limits as `video` in `/api/v1/me`; the app follows them (`CloudVideoLimits`). A missing field, or
  one with a missing or absurd value, means a web before ADR 0009. The limits are read before each pass of the outbox.
- A web with the limits takes every video in parts (`VideoPartsUpload`): create or resume, up to 3 parts at a time read
  from the disk, complete. The web keeps the state, so after an error, a quit or sleep only the missing parts go. Key
  frames, element positions thinned to the web's number of frames (`cloudElements`) and the annotation layer in pixels of
  the cloud version follow, bound to the video by its hash. Without positions (removed, refused by the web, or too many even after
  thinning) annotations of elements become a part of the picture. A layer picture over 4 MiB is sent coarser.
- An older web takes one PUT up to 60.5 s and 16 MiB with at most 12 key frames and no layer: an annotated video is sent
  as a cloud version with the annotations burned in, computed in the background like a missing one. A longer or larger
  video stays on this Mac with a message and the session goes with its poster. In a folder without a directory on this
  Mac saving is refused instead.
- In a folder without a directory on this Mac a video the web took is kept only in its cloud version (up to 1920 px),
  without a message, because no folder holds the original. One the web refuses, or whose layer it refuses, is parked.
- Changed annotations of a video in the cloud go through a job of their own (`CloudLibrary+VideoLayers.swift`): the layer,
  the key frames and the caption are sent, the video is not, unless the web still has one with burned annotations. The
  poster on the web stays as it was. A web known to be older refuses the change and the draft stays.
- Before sending, the item is looked up in the session by the sha256 of its image: deleting another image on the web
  moves it down. A video whose item is gone is not sent.
- A job with originals of videos has `schemaVersion` 2: an older version of the app leaves it alone and counts it among
  the unreadable queued items instead of uploading the note and deleting the originals.
- After the commit such a job moves to `Cloud Outbox/.videos/`, so it holds neither the session nor its edits. A missing
  cloud version is encoded there with background priority; it does not hold up videos that are ready. Encoding waits
  while a recording runs, in Low Power Mode and on a hot Mac, and the Cloud Library window says so; the battery level
  does not matter. Each video has its own back-off;
  after three failed encodings or a rejection by the web (also `invalid_video`) it is given up. Network and server
  errors never give it up.
- A web with `pending` in its limits is told after the commit which videos will still come (`announceVideos`, by the
  sha256 of the image) and shows them as videos being uploaded. The mark ends with the video, when the app gives it up or
  its sync stops (`withdrawVideo`), and on the web after 72 hours at the latest. Without the field nothing is sent.
- A video rejected by the web stays next to its note with a message, on an older web also with a marker. In a folder
  without a directory on this Mac the job holds the only copy and goes to Parked.
- Attachments already sent stay in the job (`sent`) until it ends, so Save Locally returns every video, the page context
  and the element positions. When a file of the job is missing, the rest is saved and the job stays.
- The original stays in the job until the download copies it to `assets/` next to its image (`placeOriginals`). It has no
  hash in the session index, so sync never overwrites or deletes it. Stopping sync saves it to the folder; an original
  that a full pass could not place (session in the trash, folder disconnected, another file of that name) goes to Parked.
  One that waits for its directory (missing volume, failed copy) is counted in the cloud settings. The copy is prepared
  in `assets/.<job>-<item>/`; what a crash left there is removed by the next attempt.
- A video an older web did not take leaves `job.json` in `.videos/` as a marker: `heldVideos` are the item indexes, the
  original is in the session's folder next to the image with the same sha256. Once the web publishes its limits, the
  video is sent from there and the marker goes (`releaseHeldVideos`). It is also removed once the session leaves the
  index; a session that has not arrived there yet (an unfinished folder move) keeps it until the web says it does not
  exist.
- A download takes a video, its positions and its layer up to the published limits (at least 320 MB), through a temporary
  file and with a checked hash. The original on this Mac always wins: next to it neither the cloud version nor its
  positions and layer are written, so annotations changed on another Mac do not show here.
- When the writer fails while recording (full disk), the recording stops with a message and the cloud version, or the
  original up to its last ten-second fragment, becomes the item.
- A recording lies in `Recordings/` in the app's support folder until a note has it. When it cannot be added, it stays
  there and the user gets the file; it also stays when the note has no backup yet. Quitting first finishes a running
  recording. On launch, a recording left there becomes an unsaved note; one that cannot be
  played goes to the Trash with a message. Files of the user in that folder stay.
