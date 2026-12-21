# Screenshot Note for Raycast

Capture an area, the full screen or a video into [Screenshot Note](https://screenshotnote.com) from Raycast. Each command shows a short form: folder, optional title and note, and Save right away (a new note without opening the editor). Record Video adds the length and an option to skip the recording setup.

The extension needs Screenshot Note 4.10.0 or later; it shows a download link when the app is missing or older. It runs the app's [command line](https://github.com/janprasil/screenshot-note/blob/main/docs/CLI.md) with an argument array, never a shell, and closes the Raycast window before the capture. The capture itself runs in Screenshot Note, so Raycast never needs the screen recording permission.

The App preference picks the build: Screenshot Note (default), or the Staging and Local development builds, which are not version-checked.
