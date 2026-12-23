# Screenshot Note

A native macOS menu bar app for collecting screenshots and context into Markdown notes.

Capture an area or your screen, annotate images, add a title and a comment, and save the result to a folder or an Obsidian vault. Sessions have no fixed screenshot limit. No account or server is required. The interface follows your system language: Czech or English, with English as the fallback.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/screenshots/capture-en-dark.png">
  <img src="docs/screenshots/capture-en-light.png" alt="Screenshot Note capture window" width="800">
</picture>

## Features

- Area and full-screen capture with configurable global keyboard shortcuts.
- A horizontal screenshot strip without a fixed image limit, draft persistence, and a compact window mode.
- Per-image Markdown notes, displayed underneath each exported image.
- Annotations: selection, moving and deleting objects, arrows, shapes, freehand drawing, text styling, colors and crop.
- A single-line comment field with a larger editor that styles Markdown as you type.
- Separate local and cloud folders; local folders have their own export mode and Markdown template.
- Team cloud folders appear next to personal ones as `<Team> · <Folder>`; see [docs/LOCAL-CLOUD-FOLDERS.md](docs/LOCAL-CLOUD-FOLDERS.md#team-folders).
- Configuration selection and a separate menu action for reopening saved sessions.
- Separate notes per session or a shared Markdown file.
- Add screenshots to previously exported sessions, including sections of a shared note.
- Light and dark appearance, fullscreen-aware panels, and optional launch at login.
- Shortcuts actions and a command line (`--capture`, `--record`, `--list-folders`) for scripts, see [docs/CLI.md](docs/CLI.md), and a Raycast extension in [raycast/](raycast/README.md).

## Output

```text
Your folder/
  Note title.md
  assets/
    Note title_1.png
    Note title_2.png
```

Notes use Obsidian image links. Each configuration can customize the output layout using `{title}`, `{screenshots}` and `{text}` (optionally `{tags}`, `{comments}`, `{context}` and, for cloud sessions, `{author}` and `{issues}`). `{screenshots}` renders each image with the folder's image template (`{image}` required, `{description}`, `{comments}`, `{number}`, `{context}`, `{elements}`; paragraphs with only empty placeholders are left out), and comments use the comment template (`{text}`, `{name}`, `{date}` in the app language). Comments on one screenshot appear under that image. With the browser connection on, a capture of a frontmost Chromium browser stores the extension's context next to the image (`assets/<name>.context.json` and `assets/<name>.har`), adds a collapsible callout under the image and fills `{context}` with a per-session summary; a cloud folder gets the context only after you turn it on for that folder. Each local folder chooses what the extension attaches (console, network, request bodies, element map and element text) and adds headers and query parameters to hide; cookies and authorization headers are always hidden. A folder with the context switched off sends no request. Captures of any app add the app name, version and window title, basic information about this Mac and the text recognized in the final image on this Mac (Vision); two folder switches turn these parts off, and in a cloud folder set up before they existed they stay off until you turn them on. In the composer a badge on the thumbnail shows the number of errors and failed requests, and its menu removes the context (with the element positions of a video); for a reopened session the exported context files are deleted after the Markdown is saved. A screen recording with an extension that supports it also stores the element positions over time (`assets/<name>.elements.json`, see docs/BROWSER-CONTEXT.md). Annotations of a recording are saved next to it (`assets/<name>.overlay.png` and `assets/<name>.video-annotations.json`), the video itself does not change. The MP4 file does not contain the annotations; "Export with Annotations…" in the player makes a copy that does. Filenames remove diacritics and add a numeric suffix on collision. Existing files are not silently overwritten. New installations default to `~/Documents/ScreenshotNote/Default`; existing installs that already use `~/Pictures/Screenshot Note` keep it.

### Markdown template

Settings → Folders → Manage… → Markdown template… opens the template editor. Save the folder after editing. The default is:

```markdown
# {title}

Tags: {tags}

# Screenshots

{screenshots}

# Description

{text}

{comments}
```

Without tags the `Tags:` line is left out.

Exported Markdown contains no hidden markers. The app remembers its sessions in an index in Application Support (plus an extended attribute on the file) and finds edited sessions by heading and image links. Changes to text inside the original layout can be reloaded; changing the template structure may prevent recognition. Older notes with `<!-- screenshot-note -->` comments stay readable; unmodified ones lose the comment once. Legacy notes using the earlier fixed headings remain discoverable. Switching sessions asks before transferring the current screenshots; the file is updated only when saving.

## Build

Requires macOS 13 or later, Python 3 and Xcode or the Xcode Command Line Tools. The only third-party dependency is [Sparkle](https://sparkle-project.org) (MIT) for in-app updates; SwiftPM downloads it and `build.sh` embeds and signs `Sparkle.framework`.

```sh
./build.sh
```

The script compiles with Swift Package Manager (`Package.swift`) for the host architecture with a macOS 13 deployment target, assembles and signs the app bundle, verifies the signature and runs the regression checks. It prints the path to the completed app on a `Vytvořeno:` line (Czech for "Created:") and to the test host on a `Testy:` line ("Tests:"); CI reads both lines, so the markers stay as they are. Copy that app to `~/Applications` or `/Applications` and launch it.

Allow Screenshot Note in System Settings → Privacy & Security → Screen Recording when prompted.

The web origin is baked into the signed bundle; users cannot edit it in the app.
The default build is production, fixed to `https://screenshotnote.com`.
Use build-time variables for development:

```sh
SCREENSHOT_NOTE_ENV=local ./build.sh
# Defaults to http://localhost:5173; another loopback port can be set explicitly.
SCREENSHOT_NOTE_ENV=local SCREENSHOT_NOTE_WEB_ORIGIN=http://localhost:6000 ./build.sh
# A test build needs an explicit origin; build.sh --env staging below supplies the project's staging origin.
SCREENSHOT_NOTE_ENV=test SCREENSHOT_NOTE_WEB_ORIGIN=https://YOUR_TEST_HOST ./build.sh
# The iPhone link is on in every environment; SCREENSHOT_NOTE_LINK=0 builds without it
# (no NSLocalNetworkUsageDescription and NSBonjourServices, no iPhone settings).
SCREENSHOT_NOTE_LINK=0 SCREENSHOT_NOTE_ENV=local ./build.sh
```

Shortcuts for the two development environments; `--install` replaces the copy of the same environment in `~/Applications` and leaves the others running:

```sh
./build.sh --env local --install     # Screenshot Note (Local).app, http://localhost:5173
./build.sh --env staging --install   # Screenshot Note (Staging).app, the project's staging origin unless SCREENSHOT_NOTE_WEB_ORIGIN is set
```

Each environment is a separate app that can run next to the others:

| Environment | Bundle ID | Name | Icon | Data in `~/Library/Application Support/` | Browser extension host |
| --- | --- | --- | --- | --- | --- |
| production | `cz.janprasil.screenshotnote` | Screenshot Note | original | `Screenshot Note` | `cz.janprasil.screenshotnote.bridge` |
| test (staging) | `cz.janprasil.screenshotnote.staging` | Screenshot Note (Staging) | orange **S** badge | `Screenshot Note (Staging)` | `cz.janprasil.screenshotnote.staging.bridge` |
| local | `cz.janprasil.screenshotnote.local` | Screenshot Note (Local) | green **L** badge | `Screenshot Note (Local)` | `cz.janprasil.screenshotnote.local.bridge` |

Default screenshot folders carry the environment too (`~/Documents/ScreenshotNote (Staging)/Default`). Settings (`UserDefaults`), Shortcuts actions, the running-instance check, the CLI socket, paired iPhones and the bridge socket follow the bundle ID. The menu bar menu of staging and local builds starts with a STAGING / LOCAL row. The extension from the Chrome Web Store talks only to the production host; each host allows only the extension build of its environment: `npm run build` → `dist/` (Store ID), `npm run build:staging` → `dist-staging/`, `npm run build:local` → `dist-local/` in the extension repository, each with its own ID (`scripts/environments.mjs` there, `NativeHostRegistration.allowedOrigins(for:)` here), so all three can be loaded in Chrome side by side.

Switching from a build made before environments were split: staging and local copies then used the production bundle ID and data. The new builds start without settings, drafts or paired iPhones; pair the iPhone again and delete the old copy (for example `Screenshot Note (test).app`). Production installs are unchanged.

Test builds require an explicit HTTPS origin separate from production. Production
rejects a custom origin. Runtime environment variables and old `cloudWebURL`
preferences do not change the destination. Keychain credentials are separated by
origin; production keeps its existing Keychain service for upgrade compatibility.
Outbox items retain their original owner and origin and cannot cross environments.
No backend feature is activated by selecting a build environment.

To use your own signing identity:

```sh
SIGNING_IDENTITY='your personal signing identity' ./build.sh
```

Without `SIGNING_IDENTITY` the build uses an Apple Development or Developer ID
certificate from the Keychain, or falls back to an ad-hoc signature. Updating an
ad-hoc build can require renewing its screen-recording permission.

Releases are signed with Developer ID and notarized by `release.yml`, using the
`MACOS_CERT_P12`, `MACOS_CERT_PASSWORD`, `NOTARY_APPLE_ID` and `NOTARY_PASSWORD`
secrets. To package a Developer ID build by hand:

```sh
SIGNING_IDENTITY='Developer ID Application: …' NOTARY_PROFILE=profile-name \
  scripts/package-dmg.sh '/path/to/Screenshot Note.app' Screenshot-Note.dmg 'Screenshot Note'
```

### Updates

Release builds can check for updates with Sparkle. The updater starts only in a
production build that has both an update feed and the EdDSA public key baked in:

```sh
SCREENSHOT_NOTE_FEED_URL=https://example.com/appcast.xml SCREENSHOT_NOTE_ED_PUBLIC_KEY=BASE64_KEY ./build.sh
```

The feed must be plain HTTPS. These builds also require a signed appcast and verify
each update before extracting it. Local, test and preview builds, and the test host,
never contact a feed. Without a feed the "Check for Updates…" menu item and the
Updates row in Settings are hidden. Release candidates are offered only to users
who turn on "Include release candidates" in Settings. Release builds have the feed
baked in; the staging DMG does not.

## Design and screenshots

[DESIGN.md](DESIGN.md) describes the palette, typography, spacing and shared components. Native window renders for both appearances are in [docs/screenshots](docs/screenshots).

Recreate the previews without capturing your screen:

```sh
/path/to/Screenshot\ Note.app/Contents/MacOS/ScreenshotNote --design-export ./docs/screenshots
```

## Verification

Tests are not part of the app binary. `./build.sh` builds the `ScreenshotNoteTestHost` target into a separate
`Screenshot Note Tests.app` (same Info.plist, resources, bridge helper and signature) and runs it:

```sh
"/path/to/Screenshot Note Tests.app/Contents/MacOS/ScreenshotNote" --self-test
"/path/to/Screenshot Note Tests.app/Contents/MacOS/ScreenshotNote" --folder-transfer-self-test
"/path/to/Screenshot Note Tests.app/Contents/MacOS/ScreenshotNote" --bridge-self-test
"/path/to/Screenshot Note Tests.app/Contents/MacOS/ScreenshotNote" --link-self-test
"/path/to/Screenshot Note Tests.app/Contents/MacOS/ScreenshotNote" --context-self-test
"/path/to/Screenshot Note Tests.app/Contents/MacOS/ScreenshotNote" --video-self-test
python3 tests/cloud-rest.py "/path/to/Screenshot Note Tests.app/Contents/MacOS/ScreenshotNote"
```

`tests/test-inventory.py` fails when test cases disappear or test code reaches the app sources. With the build log it also checks `tests/expected-passes.txt` both ways: every listed PASS line must be reported, and every reported PASS line must be listed, so a new test adds its line in the same change.
The web flow tests take the same test host via `SCREENSHOT_NOTE_NATIVE_TEST_BINARY` (`--folder-sync-self-test`, `--cloud-live-self-test`).

`python3 tests/cli.py "/path/to/Screenshot Note (Local).app" <folder ID> "<directory>" --restart` checks the command line of a real app. It needs screen recording allowed for that app, saves one screenshot to the given local folder, deletes it and quits and reopens the app, so it runs only by hand.

The checks cover filenames and collisions, export modes, persistent drafts, previous-session updates and stale-write protection, annotation rendering and crop, keyboard labels, dark appearance, compact mode and multi-image sessions.

## Source map

| File | Responsibility |
|---|---|
| `Package.swift` | Swift package: `BridgeWire`, `ScreenshotNoteKit`, app, bridge helper and test host |
| `Sources/ScreenshotNote/main.swift` | Thin executable calling `ScreenshotNoteApp.main()` |
| `Sources/ScreenshotNoteKit/App/AppDelegate.swift` | App lifecycle, shared state and the cloud folder refresh timer |
| `Sources/ScreenshotNoteKit/App/StatusMenu.swift` | Status bar menu: items, icons, folder submenu and menu actions |
| `Sources/ScreenshotNoteKit/Capture/CaptureFlow.swift` | Capture and recording flow, draft persistence and the note window |
| `Sources/ScreenshotNoteKit/Capture/RecordingController.swift`, `ScreenRecorder.swift`, `CloudVideoEncoder.swift` | Screen recording: setup and state, the original in full quality, its cloud version made at the same time or later |
| `Sources/ScreenshotNoteKit/Link/RemoteSessions.swift` | iPhone link wiring (`startLink`), library for the iPhone and remote handover |
| `Sources/ScreenshotNoteKit/App/Launch.swift` | Launch flags, design export and single instance |
| `Sources/ScreenshotNoteTestHost/` | Regression checks: `main.swift` (suite runner and `--self-test` order), `--self-test` steps in `DraftOutputTests.swift`, `EditorTests.swift`, `ComposerTests.swift`, `SystemUITests.swift`, plus cloud, link and bridge tests; never shipped |
| `Sources/ScreenshotNoteKit/Notes/CaptureNote.swift` | Drafts, filenames and Markdown export |
| `Sources/ScreenshotNoteKit/Cloud/Outbox/CloudLibrary.swift` | Persistent outbox: state, failure backoff and the sync pass |
| `Sources/ScreenshotNoteKit/Cloud/Outbox/CloudLibrary+*.swift` | Outbox jobs: `Uploads` (enqueue, upload, rebase of additions), `Removals` (attachment removals), `TagEdits`, `Edits` (text edits and merge), `Parked` (parked items: list, retry, save locally, discard), `Videos` (jobs with originals waiting for the download), `VideoSending` (cloud versions, upload and what is bound to them; the parts in `VideoPartsUpload.swift`), `VideoLayers` (changed annotations of cloud videos), `Share` (share links) |
| `Sources/ScreenshotNoteKit/Cloud/Account/CloudPairing.swift` | Device pairing and connection state |
| `Sources/ScreenshotNoteKit/Cloud/API/CloudEndpoint.swift`, `CloudTransport.swift`, `CloudModels.swift`, `Cloud/Account/CloudKeychain.swift` | Build origin, Keychain credentials, HTTP transport and wire models |
| `Sources/ScreenshotNoteKit/Cloud/FolderSync/CloudFolders.swift`, `CloudFolderModels.swift` | Cloud folder sync and its models |
| `Sources/ScreenshotNoteKit/Cloud/FolderSync/CloudFolders+*.swift` | Folder sync jobs: `StopSync` (detach, stop/resume, delete folder), `Edits` (local edits, tags, transfers), `Settings` (create/update, AI and default title), `Refresh`, `DeletePropagation`, `LocalTrash`, `Download` (incl. receipts and web links), `Combined`, `Attachments`, `Subfolders` |
| `Sources/ScreenshotNoteKit/Cloud/UI/CloudSettings.swift` | Native cloud connection and retry controls |
| `Sources/ScreenshotNoteKit/Cloud/FolderSync/FolderTransfers.swift` | Resumable move of a local folder with its subfolders into a cloud folder |
| `Sources/ScreenshotNoteKit/Cloud/FolderSync/FolderTransferScope.swift` | What the move takes along (notes, subfolders) and what it would leave out |
| `Sources/ScreenshotNoteKit/Cloud/UI/FolderDialogs.swift`, `TrashNotifier.swift` | Folder sync dialogs (move, mapping, missing, deleted, stop sync, parked items) and Trash notifications |
| `Sources/ScreenshotNoteTestHost/Cloud*Tests.swift`, `TeamFolderTests.swift`, `ReviewFindingTests.swift`, `CloudTestSupport.swift` | Offline and loopback native cloud checks |
| `Sources/ScreenshotNoteKit/Session/Composer.swift` | Capture window: state, layout, folder choice, recording controls, Copy link and saving |
| `Sources/ScreenshotNoteKit/Session/Composer+*.swift` | Capture window jobs: `PreviousSession` (saved session and folder pickers), `Title` (title suggestions and unique titles), `OpenIn` (open the saved session in an app), `Dock` (compact mode and Dock animation), `Thumbnails` (screenshot strip, image context and editing) |
| `Sources/ScreenshotNoteKit/Session/ThumbnailButtons.swift` | Screenshot strip buttons and thumbnail rendering |
| `Sources/ScreenshotNoteKit/Folders/SubfolderDialog.swift` | Subfolder link, menu and New subfolder dialog in the capture window |
| `Sources/ScreenshotNoteKit/Capture/MacContext.swift`, `ImageText.swift` | App, system and image text in the context (`mac` in `context.json`) |
| `Sources/ScreenshotNoteKit/Capture/ClickRecorder.swift`, `Annotations/VideoClicks.swift` | Mouse clicks of a recording: positions, `mac.steps`, and the rings over the video with their switch |
| `Sources/ScreenshotNoteKit/UI/ScreenshotPanel.swift`, `Capture/Hotkeys.swift` | Capture panels, shared modal dialog base and global shortcuts |
| `Sources/ScreenshotNoteKit/Settings/SettingsController.swift`, `ShortcutSettings.swift` | Settings and shortcut editor |
| `Sources/ScreenshotNoteKit/UI/InterfaceSupport.swift` | Error alerts, labels and the editing menu |
| `Sources/ScreenshotNoteKit/UI/Dialogs.swift` | Directory picker and plain alert helpers |
| `Sources/ScreenshotNoteKit/Session/SessionPicker.swift` | Configuration/session selection dialogs |
| `Sources/ScreenshotNoteKit/Session/ImageNoteEditor.swift` | Per-image note dialog and Markdown expansion |
| `Sources/ScreenshotNoteKit/UI/CenteredFields.swift` | Centered text fields and window close actions |
| `Sources/ScreenshotNoteKit/Folders/Topic.swift` | Folder model (`Topic`) and the folder list logic (`Topics`) |
| `Sources/ScreenshotNoteKit/Folders/FolderSettingsWindow.swift` | Folder settings window (type `TopicSettings`): state, layout, folder list, form and saving |
| `Sources/ScreenshotNoteKit/Folders/FolderSettingsWindow+*.swift` | Folder settings jobs: `Sync` (sync, stop, delete, cloud root), `Templates` (template editors and defaults menu), `Context` (browser context policy), `Titles` (default and AI titles) |
| `Sources/ScreenshotNoteKit/Notes/PreviousSessions.swift` | Discovery and updates of exported sessions |
| `Sources/ScreenshotNoteKit/Annotations/AnnotationModel.swift` | Annotation model (`Tool`, `Mark`, `AnnotationDocument`) and sidecar files |
| `Sources/ScreenshotNoteKit/Annotations/DrawingView.swift` | Annotation canvas: drawing, selection, text editing and crop |
| `Sources/ScreenshotNoteKit/Annotations/AnnotationEditor.swift` | Annotation editor window and its toolbar controls |
| `Sources/ScreenshotNoteKit/Annotations/AnnotationDialogs.swift` | Value picker and dirty-close confirmation |
| `Sources/ScreenshotNoteKit/Annotations/AnnotationGeometry.swift` | Selection handles, object scaling and rotation |
| `Sources/ScreenshotNoteKit/Notes/MarkdownEditor.swift` | Comment editor and live text styling |
| `Sources/ScreenshotNoteKit/UI/Design.swift` | Shared visual components, semantic colors and confetti |
| `Sources/ScreenshotNoteKit/UI/DesignPreview.swift` | Reproducible native previews with synthetic data |
| `Sources/ScreenshotNoteKit/Localization/Localization.swift` | System-language resolution and string lookup |
| `Localizations/` | Native English and Czech translation catalogs |
| `Sources/ScreenshotNoteKit/App/About.swift` | Branded About window |

Preferences are stored using macOS UserDefaults. Unfinished drafts and editable annotation data are stored in `~/Library/Application Support/Screenshot Note`. Exported notes and images go only to the configured folders.

## Languages and About

Czech and English are selected automatically from system language preferences. Unsupported languages fall back to English. Existing user content and configuration names remain unchanged. Saved Czech and English Markdown notes are both discoverable as previous sessions. See [LOCALIZATION.md](LOCALIZATION.md) for translation details.

The About window is available from the menu bar, the application menu and Settings. It displays the app version and an overview of how notes are stored. Design previews include the About window and the compact state, in both languages and both appearances.

### 4.1.1

Single-line fields now vertically center text, including the active field editor. App windows use frameless rounded surfaces with background dragging and close or cancel controls inside the content.

### 4.1.2

Centered single-line labels alongside icons, and aligned the Settings header background with its divider.

### 4.1.3

Disabled the native blue focus ring in single-line text fields.

### 4.1.4

Removed horizontal rules at header-to-content transitions.

### 4.2

Title-first composer, configuration picker, unlimited screenshot strip, per-image notes and configurable Markdown templates. Add region/full-screen controls and capture shortcuts append to the open note after hiding its window. The composer has no session picker or Continue session button; the menu still reopens saved sessions. Verified with 12-image sessions, persisted caption remapping, mixed legacy/custom-template notes and external text edits.

### 4.2.1

Drawing and cropping consume mouse drags instead of moving the window. Tool cursors use an I-beam for text and a crosshair for drawing/crop. Inline annotation text has a transparent background and shares its font metrics with the exported image, including at scaled preview sizes. Text size and bold/italic/underline actions update the selected object and live editor; selection bounds follow the rendered text. Regression checks compare actual text pixels before and after editing at full and half scale.

### 4.2.2

Annotation toolbar: Undo on the far left, vertical separators around the drawing tools, and Close on the far right. Color appears only for text/drawing context; line width only for strokes/shapes. Text context shows font size and styling.

### 4.2.3

Configuration and session links size to their titles, capped at one third of the context row, with no chevrons or filled hover backgrounds. Both links stay left and the capture action stays right. Session thumbnails have more bottom padding.

### 4.2.5

Font-size and line-width menus now use a dedicated nested modal value picker, with explicit selection return instead of NSMenu action dispatch. Regression tests activate its real value buttons while the outer annotation panel is modal, verifying both font-size and stroke-width updates.

### 4.2.6

The menu groups capture, resume and folder actions above a separator, followed by Settings, About and Quit. Without an unfinished draft, Resume opens a session picker across configurations; saved images, captions and comments are loaded into an editable working copy without capturing the screen.

### 4.2.7

Drawing tools return to selection after creating an annotation; text returns after inline editing ends. The composer is 48 points shorter, reducing the gap between its context row and screenshot thumbnails to 24 points.

### 4.2.8

Added 24 points of clear space above the composer title, providing a 42-point area for dragging the frameless window.

### 4.2.9

Screenshot thumbnails reveal separate Annotation and Note icon actions on hover. Notes open a small dedicated dialog with a single-line field and an expand button for the Markdown editor. The annotation editor contains only image-editing controls. Existing image notes remain intact; note changes do not rewrite PNGs.

Saved sessions keep their original configuration. Its link is visible but disabled and dimmed; returning to New session enables configuration selection again.

### 4.3

Selected annotations have four corner handles for proportional resizing and a rotation handle above the object. Hold Shift while rotating to snap to 15-degree increments. Shapes, strokes, arrows and text retain editable transformations in working annotation data. Undo covers transformations as well as drawing and crop.

Closing an editor with changed annotations or crop offers Save, Discard changes or Cancel. Saving completes before the editor closes; a write failure leaves edits open for retry. Undo now uses a circular counterclockwise icon.

The default build runs only noninteractive regression checks and asserts that no test window became visible. Modal interaction checks are separate and opt-in:

```sh
"/path/to/Screenshot Note Tests.app/Contents/MacOS/ScreenshotNote" --self-test --interactive-ui-tests
```

The opt-in checks can open windows and take focus; run them outside normal desktop work. Native design exports remain offscreen.

### 4.3.1

Fixed Markdown link/code toolbar crashes caused by restoring text selection during an unfinished NSTextStorage attribute-edit transaction. Styling now preserves selection without setting it and no longer rerenders on every selection notification. Regression checks activate both toolbar actions on empty, selected and Unicode content, then force glyph layout and native drawing without showing windows.

### 4.3.2

Thumbnail actions expand to show their labels on hover. An annotated or captioned image shows its note button in the thumbnail header. The composer follows the pointer between displays. The Add region dropdown captures the full display under the pointer.

## License

Screenshot Note is available under the [MIT License](LICENSE).

## Cloud storage

Cloud Library connects this Mac through the Screenshot Note web pairing page.
Check the comparison code and account in your browser before approving. The
native credential is saved in Keychain. The app never asks for a Supabase key,
project URL or account password. The production build connects only to screenshotnote.com.
Local notes work without an account.

Under Settings → Folders → Manage…, local folders export on this Mac. Cloud folders
load from your connected account; optionally assign a different local download
directory on each Mac. Directories cannot be shared by two local/cloud entries.
Existing notes and notes added by other Macs download automatically into
`YYYY-MM-DD Title/YYYY-MM-DD Title.md` and `assets/`. Sessions trashed on the web move to `.trash/`. Local edits are preserved and are not
uploaded back. See [folder synchronization](docs/LOCAL-CLOUD-FOLDERS.md).

Cloud notes first enter the durable outbox and materialize in the local download
directory after their upload is confirmed.
Cloud copies are converted to sRGB RGB/RGBA8 PNG, with at most 30 images and
100 MB per transfer; local-only sessions have no fixed image count limit.
Interrupted transfers remain in the owner-bound local outbox. Retry preserves
the same session ID and skips confirmed images. Older queued transfers remain
on disk and are not silently sent under a new account.
Transfers the server keeps rejecting, conflicting edits, rejected removals of
page context and queue entries of another account are listed under Set Aside…
(Cloud Library and the menu bar) with Try Again, Save Locally and Discard
(a context removal has only Try Again and Discard). Cancelling or closing a note with
unsaved work asks first; the draft is backed up after every capture and
restored after a crash. Deleting a folder whose directory also holds other
files moves only Screenshot Note notes and images to the Trash.

Copy link appears in the note window for a saved session in a cloud folder of the
connected account once the server has it (not trashed). It creates or reuses the
session's public link and copies its URL to the clipboard; creating one needs an active paid plan.
Revoking links happens on the web.

Forget connection removes only local access. Revoke an active Mac in web
Settings. [Transport, tests and release acceptance](docs/CLOUD-REST.md) explain
the boundaries; [current implementation status](docs/PLAN.md) tracks the work.
