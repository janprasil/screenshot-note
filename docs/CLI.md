# Command line

The app binary accepts three actions, used by the Raycast extension and by scripts. They behave like the Shortcuts actions: the same folders, limits and results.

```sh
app="/Applications/Screenshot Note.app/Contents/MacOS/ScreenshotNote"
"$app" --capture [--fullscreen] [--folder <id>] [--title <text>] [--note <text>] [--save-now]
"$app" --record [--folder <id>] [--seconds <n>] [--immediate] [--title <text>] [--note <text>] [--save-now]
"$app" --list-folders
```

- `--folder` takes an ID from `--list-folders`. It applies only to a new session, `--title` only to a session without a title.
- `--save-now` saves the screenshot or recording right away as a new session; the draft in progress stays unchanged.
- `--seconds` is one of `RecordingLimits.lengths` (today 5, 10, 15, 30, 45, 60). Without it you stop the recording yourself, at most after 10 minutes (`RecordingLimits.maxDuration`).
- `--immediate` skips the recording setup and uses the last choice (screen or area, countdown).
- `--title` has at most 200 characters, `--note` at most 4000, counted after trimming. Longer texts are refused, not cut.
- Each option may appear once. An unknown, repeated or misplaced option is an error; nothing is forwarded.

`--list-folders` prints only JSON to stdout, sorted keys, one line:

```json
[{"id":"…","name":"Bugs"},{"id":"…","name":"Team · Design"}]
```

It asks the running app; when the app is not running it prints the list the app saved last (`cli-folders.json` in the support directory), or `[]` if it never ran. It never starts the app, shows no window and reads no Keychain item or user folder.

## Exit codes

| Code | Result |
|---|---|
| 0 | done: the screenshot reached the session, or the recording started |
| 1 | the screenshot or recording failed |
| 2 | cancelled (Esc, closed setup) |
| 3 | busy: another capture, recording or session picker is open |
| 4 | the folder no longer exists |
| 5 | the app is still starting |
| 64 | invalid arguments |
| 69 | the app is not available: it did not start, another build of a different environment runs, or a running copy predates the CLI (quit and reopen it) |

A recording is reported when it starts, so what happens after that is shown by the app, not by the exit code. Quitting the app finishes the recording first. When it cannot be added to a note, the app shows a message and the file, which stays in `Recordings/` in the support directory; a recording left there after a crash becomes an unsaved note at the next launch.

Errors are one English line on stderr, `screenshot-note: …`. Callers should map the exit code, not the text.

## How it reaches the app

The process you start never captures. A capture in it would make macOS ask for screen recording permission for its parent (Terminal, Raycast). Instead it:

1. connects to `cli.sock` in the environment's support directory (`~/Library/Application Support/Screenshot Note/`, `… (Staging)/`, `… (Local)/`); the directory is `0700`, the socket `0600` and the app accepts only processes of the same user;
2. if the app is not running, starts it through LaunchServices without arguments, waits up to 20 s for the socket and then sends the request;
3. sends the arguments as `{"type":"cli","v":1,"args":[…]}`; the app parses them again with the same parser and runs them through `AppActions`, like Shortcuts;
4. waits for `{"result":"ok|failed|cancelled|busy|unknownFolder|notReady|invalid"}`: a screenshot until it reaches the session, a recording until it starts. Ending the client process (Ctrl-C, Raycast closing) cancels a pending area selection or recording setup.

Each environment has its own socket, so a local, staging and production build installed side by side never answer each other. Title and note travel only over this socket; there is no distributed notification any more.

`open -a "Screenshot Note" --args --capture …` still works when the app is not running: LaunchServices starts it with the arguments and it runs the action itself. A running app ignores `--args` from `open`; call the binary instead.

Changes against older versions: a second launch with no CLI action still captures an area, but the launching process now waits until the selection ends; `--fullscreen` without `--capture` and any unknown argument now exit with 64 instead of capturing.

To tell whether an installed app has the CLI, read `CFBundleShortVersionString` from its `Info.plist`; never run it to find out (older versions treat any second launch as an area capture). The first release with the CLI is 4.10.0. Local and staging builds carry a fixed version in `Info.plist`, so callers do not check it for them.

## Security

Any process of the same user can use the CLI, as it can run the app or a user's shortcut. Compared with Shortcuts it needs no shortcut set up by the user. `--save-now` and `--record --immediate` work without a dialog, as in Shortcuts; the menu bar and the system show a running recording. Processes of other users and sandboxed apps cannot reach the socket. Title and note are command-line arguments, so `ps` shows them while the client runs (and for the app's whole run when you start it with `open -a … --args`); do not pass secrets in them.

`RecordingLength` in `Sources/ScreenshotNote/Intents.swift` (Shortcuts) must list the same values as `RecordingLimits.lengths`; App Intents need literal enum cases, and `AppActions.record` refuses any other length.
