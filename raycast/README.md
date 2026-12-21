# Screenshot Note for Raycast

Capture an area, the full screen or a video into [Screenshot Note](https://screenshotnote.com) from Raycast. Each command shows a short form: folder, optional title and note, and Save right away (a new note without opening the editor). Record Video adds the length and an option to skip the recording setup.

The extension needs Screenshot Note 4.10.0 or later; it shows a download link when the app is missing or older. It runs the app's command line ([docs/CLI.md](../docs/CLI.md)) with an argument array, never a shell, and closes the Raycast window before the capture. The capture itself runs in Screenshot Note, so Raycast never needs the screen recording permission.

The App preference picks the build: Screenshot Note (default), or the Staging and Local development builds, which are not version-checked.

## Development

```sh
cd raycast
npm install
npm run dev     # load into Raycast
npm test        # pure helpers (src/cli.ts), Node 23 or later
npx tsc --noEmit
npm run lint
npm run build
```

`ray build` does not type-check, so run `tsc` too. The extension is not part of `build.sh` or CI. Publishing (`npm run publish`) opens a pull request to raycast/extensions; do it only for a stable app release with the CLI.
