# Browser context in the Mac app

How the app stores, syncs and shows the browser context from the Screenshot Note Context Chrome extension. The wire protocol and bundle format are in the extension repository: `docs/PROTOCOL.md` in `screenshot-note-chrome-extension`.

## Sessions for the extension

The extension can record only while a session is open ("Only during a session" in its popup). The app reports one session, ID `draft`, through `BrowserBridge.setSession` (`session.start` / `session.end`, see the extension's `docs/PROTOCOL.md`):

- Open while the note window exists, a screenshot is being taken, or a screen recording runs or is being delivered (`AppDelegate.syncBrowserSession`). A screenshot and a recording send `session.start` before the context request, so the first screenshot asks too and gets what the extension has. Any open note window counts, also one opened without a screenshot (a parked draft, a saved session, an iPhone handover that opens the window).
- `session.end` waits 2 s (`browserSessionGrace`) and is cancelled when the session reopens, so handovers (screenshot → note window, recording → delivery) do not end it and the extension keeps what it recorded.
- Saving, discarding or parking closes the note window and ends the session; quitting the app ends it too. A crash is covered by the bridge's offline `hello`, which ends every session in the extension.
- After every `hello` from an extension the app re-sends its open sessions, because the extension ends all sessions on `hello`.
- "Save now" captures open and end the session around the single screenshot. Shots from the iPhone that land in a session without opening the window do not request browser context and do not open a session.

## Storage

```text
assets/
  Bug_1.png
  Bug_1.context.json   ← bundle without HAR
  Bug_1.har
```

- In the draft's working folder the context sits next to the image as `<image>.png.context.json` and `<image>.png.har` (0600). `Draft.contexts` maps image → context file (optional field).
- The name in `assets/` must be free for `.png`, `.context.json` and `.har` (collisions as for PNG: `Name-1 2`). The session index carries hashes of all three files. Reopening finds the context by the image name.
- Context is exported only into a folder whose current settings have it switched on.
- "Remove context" in the composer deletes the files in the draft. For a reopened session the draft remembers the original name (`Draft.removedContexts`), and `assets/<name>.context.json` and `.har` are deleted only after the Markdown is written.
- Markdown gets the placeholder `{context}` (summary: one `- Screenshot N: …` line per screenshot with context). The default template does not use it. An image in `{screenshots}` gets a collapsible callout under its note (page texts only in inline code, without backticks or line breaks; labels are localized):

```markdown
> [!bug]- Context: `https://app.example.com/orders` (2 errors, 1 failed request)
> - `POST /api/orders` → 500
> - `TypeError: Cannot read properties of undefined (reading 'id')`
> - [HAR](<assets/Bug_1.har>) · [console](<assets/Bug_1.context.json>)
```

  A reduced bundle adds a line such as `Reduced for size: no bodies, N requests…`. Counts in the title come from `summary` (full data). When a saved session is read, the callout is removed from the image caption and generated again from the files in `assets/`.

## Context from the Mac (ADR 0010)

A capture into a folder with the context on gets the optional key `mac` in `context.json`, with or without a browser bundle: `app` (name, bundle ID, version, build, window title), `system` (macOS, architecture, display, appearance, language) and `text` (lines read from the image on this Mac, with their position in pixels of the final image). Without a browser the file has only `format`, `version`, `capturedAt` and `mac`. A `mac` key from the extension is dropped. Imported images and images from the iPhone get no context.

- App: the topmost foreign window under the center of a region (else the topmost one the region touches), the frontmost foreign app for a whole display (also when it has no window). Windows under 100×100 pt do not count, and neither do other window layers, except a floating or modal panel with the whole region inside it. A recording takes it once its target is chosen, before the countdown.
- Folder switches `includeApp` (app and system) and `includeImageText`. They are on by default; a stored policy of a cloud folder without them reads as off, so an update never starts uploading this data. Capture, export and upload apply them (`ContextPolicy.allowsMac`), and sending checks them again: parts switched off after queueing are left out of what is sent, the queued file, the browser part and the HAR stay as they are. A retry does not replace a context the web already has. A context without a browser that has nothing left is not written or sent.
- Text (`ImageText`) is never stored in the draft. It lives in memory under the sha256 of the image bytes, and `outgoingContext` drops any `text` already in the file and adds the text of exactly the image that goes out. A changed image has another hash, so text covered by an annotation or cut off by a crop cannot come back, whatever was interrupted. Recognition starts in the background when the images of the note window change; a save waits at most 2 s for the rest and goes out without the text that is not ready (logged, category `context`). "Save now" saves once the text is read, after 5 s at the latest, with the app free meanwhile. The text in a queued upload was read from exactly its images, so saving it locally keeps it.
- An unchanged image of a reopened session keeps its context file in `assets/`. A video has no `text`.
- Markdown shows the app name and version instead of the page address and errors. The window title and the recognized text are only in the JSON.

## Cloud

- A cloud folder's context policy applies only on this Mac (`CloudContextPolicies` in UserDefaults). It is off by default and switching it on shows a warning.
- A queued job carries `attachments: [{index, kind: "context"|"har", bytes, sha256}]` only for new screenshots. The files `<index>.context.json` and `<index>.har` sit next to the PNG in the job. The attachment cap is 16 MiB.
- Context captured for another folder is trimmed to the target folder's policy. If the bundle's `policy` lacks the folder's own `redactHeaders` and `redactQueryParams`, neither the context nor the HAR is uploaded. A context without a browser has nothing to redact and passes.
- Upload: after the session commit, `PUT /api/v1/sessions/{id}/attachments/{index}/{kind}` (`x-bytes`, `x-sha256`). A retried job sends the attachments again; the server only confirms an identical hash.
- Session detail lists `attachments: [{kind, bytes, sha256, path}]` per image. The Mac stores an empty list as nil, so fingerprints of older sessions do not change.
- Folder sync writes attachments to `assets/<name>.context.json` and `.har` (0600) and their hashes into the session index. A removed attachment is deleted only when it came from the cloud.
- "Remove context" on a reopened cloud session queues a `DELETE` of the attachments (`.attachment-removals` queue), sent after the session is complete. Only a 404 with the API `not_found` envelope ends a removal; a bare or HTML 404 and 409 (`session_trashed`, `job_conflict`) keep it queued with backoff; 400 and 403 park it under Set Aside…. Indices added while a removal is being sent stay queued. The queue stores the sha256 of the downloaded context and HAR of each image; before deleting it reads the session detail and finds the current index by that hash, so an image deleted on the web does not shift the removal to another image, and an attachment that is already gone is not deleted. The queue file is per session and account (`<session>-<account>.json`), so another account's pending removal of the same team session stays queued for that account. A 403 `device_forbidden` also asks the app to verify the device.
- Element lines in the cloud carry the selector and element text only for screenshots with context.
- Web: the callout under the screenshot and the HAR and console downloads are visible only to members of the session's library. Share links do not show attachments. MCP: `browser_context.summary` in `get_session` and the `get_browser_context` tool.
- Attachments are not encrypted yet.

## Element map on the screenshot

The mapping formula from extension geometry to screen points is in the extension's `docs/PROTOCOL.md`. App specifics:

- The app stores the capture rectangle in `<image>.context.json` under the key `capture` (any `capture` key from the extension is dropped): `{rect, backingScale, imageScale, browserScale?, window?, webAreas?}`. `rect`, `window` and `webAreas` are global points with the origin top left; `imageScale` is image pixels per point. This reveals the display layout and window position, and goes into exports with context.
- Only full-screen captures (`-m`, `-D n`) with the element map switched on have it. Area selection (`-i`) does not know the rectangle, so its context has no `capture` and the map is not used. With `-D`, `capture` is not saved when another display has the same size (the `-D` order is undocumented).
- `webAreas`: `AXWebArea` candidates with an `http(s)`, `file` or `about` address (not DevTools, side panels or internal pages), searched in the background for at most 0.3 s. The one whose size matches `innerWidth/innerHeight * zoom` wins. The query can switch on Accessibility support in Chrome until it quits.
- When the app knows the browser window from WindowServer (`capture.window`), it uses `contentLeft = window.x`, `contentTop = window.maxY - innerHeight * zoom` instead of `screenX` and `outerHeight`. When `innerWidth * zoom` differs from the window width (DevTools or a side panel), there is no map without an exact `webAreas` match.
- Debugging: `defaults write cz.janprasil.screenshotnote BrowserContextDebugElements -bool true` saves a copy of the screenshot with element rectangles to `$TMPDIR/ScreenshotNote-elements/` (0700, cleaned after a day) and logs the path (`Browser bridge element map`). Test page: `docs/test-pages/element-map.html` in the extension repository.
- Hit test in the editor: a click selects the smallest element containing the point (deeper on an equal rectangle). Clicking the selection again or holding `⌥` moves to the parent (contains it and has a smaller depth or larger area). Hover highlights the outline, Esc cancels. The tool is available only for an image whose size matches `capture` (`rect * imageScale`).
- An `element` annotation in `<image>.annotations.json`: a `Mark` with `tool: 7`, the rectangle in `points` and `element: {number, selector, tag, name, text}`; the description is in `text`. Older documents without `element` load unchanged.
- Export under the image (after the caption, before the callout), sorted by number: `` - **[1] Element** `button[data-testid="save"]` "Save": description ``. `text` is used when `name` is missing; both are cut to 80 characters and escaped. A selector that would look like an image link is replaced with the tag. The lines are stored in the session caption and become part of the image caption after reopening. Elements fully outside the crop are skipped. New numbers after reopening continue from the highest `[n] Element` in the caption. Without context (removed or switched off by policy) and in the cloud only the number and description are exported, without page data.
- Crop in the editor: the map is clipped to the kept area, and on export `capture.rect` in `assets/<image>.context.json` moves to the cropped part, so the map still fits after reopening.

## Element track of a recording

Contract: ADR 0007 in the project repo (`record.*` messages, track and sidecar format); the test host checks the mapping against a copy of its fixtures in `tests/fixtures/video-elements`.

- The app announces `record` in its `hello` and sends `record.start {id, target, policy, intervalMs: 150}` only to extensions whose `hello` lists `record`, once the recording target is chosen (before the countdown), when the target is a screen or region and the expected folder's policy includes elements. `record.stop` follows after the recording; the app waits at most 2 s for `record.result`, up to 3 s more only when a long message is already arriving at the deadline. The track may have 32 MiB of received data (ADR 0009); it is never serialized again before the check, because JSONSerialization writes decimals up to 2.5 times longer. `record.error`, a timeout or a lost connection mean no sidecar. The folder is checked again after the wait: if the recording now goes to another folder than the one whose policy started the track, the sidecar is dropped.
- During the recording the app follows the browser window by its WindowServer number (every 0.1 s, only changes are kept). `startOffsetMs` = first video frame − sending of `record.start` on the host clock.
- The sidecar `<poster>.elements.json` (0600) lies next to `<poster>.mp4` and moves, copies and is deleted with the item (`videoSidecars`); in assets/ it is `<name>.elements.json`. It is written only for a screen or region recording (a window recording has no fixed area, so no `record.start` is sent for it in v1), for the folder that started the track, and when at least one element was visible. Elements over 5,000 are left out; frames and size have no limit on this Mac.
- Export (`assets/<name>.elements.json`) and upload (attachment `elements`) follow one rule, `outgoingElements`: the sidecar goes out while the target folder's policy includes page elements, without `name` and `text` when element text is off. A folder without page elements (or without page context) gets only what annotations bound to an element need to follow it: their keys with an empty description (`"e2": {}`) and the frames of those keys; without such an annotation nothing. It does not depend on the page context of the item. Frames of other elements are left out except the one right before a change, so the element moves exactly as with the whole file. The policy is checked again before sending: the files are made again without what it no longer allows (selectors, or only the texts), a page context waiting in the outbox is trimmed in a copy, waiting captions lose the selectors and names, whole positions this job already sent are deleted (never those of another Mac), and the copy in the synced folder follows the same policy, also one placed before the change. Not changed are captions the web already accepted (also when its answer was lost: the same ones go again) and the captions of outbox items saved by an older app version. The upload sends `x-video-sha256` with the sha256 of the item's video, like key frames, with positions rescaled to the cloud version (`cloudElements`); over the limits of the web (16 MiB and 8,000 frames, an older web 8 MiB and 4,000) it is thinned, or the video goes without it (see "Video quality" in LOCAL-CLOUD-FOLDERS.md). A 409 `job_conflict` (the item has another video now) or a server without the kind drops the sidecar without a retry. Removing the context in the composer deletes the sidecar too (and, for a reopened session, its copy in assets/ after saving).
- Annotations of a video are a layer next to it (ADR 0009), the MP4 stays clean: `<poster>.overlay.png` (transparent, video size) has the static ones, `<poster>.video-annotations.json` (0600) all of them with number, kind, comment, outline color of an element (`color`, sRGB `#RRGGBB`; red without it), place in video pixels and the times they are visible; in assets/ `<name>.overlay.png` and `<name>.video-annotations.json`. The JSON is linked in the callout under the video. An annotation bound to an element (`key`) is drawn by the player from the sidecar; without the sidecar it becomes part of the picture. Selectors and names in the JSON follow the same rule as the sidecar; without page elements a bound annotation has only its `key`, and one without a key and a selector is a `rectangle`. A web that refuses the positions, or annotations bound by the `key` alone, gets those annotations in the picture. Key frames and the poster have the annotations burned in. "Export with Annotations…" in the player makes an MP4 with them. A layer file that cannot be read is an error and stays as it is; only a missing one means no annotations. While the editor saves, `<poster>.frames/.saving` marks the item; one left by a crash stops export and upload until the annotations are saved again.
