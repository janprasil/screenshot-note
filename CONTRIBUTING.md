# Contributing

1. Fork the repo and create a branch from `main`.
2. Build and run self-tests: `./build.sh` (macOS 13+, Xcode command line tools; Swift Package Manager builds the app and a separate test host). Shortcuts actions need full Xcode selected (`xcode-select -s /Applications/Xcode.app`); with command line tools only they are left out of the build. They also run only in a build signed with a team identity (Apple Development or Developer ID), not ad-hoc.
   Code style is checked by `swift format lint` (config in `.swift-format`); fix it with `swift format -i -r --parallel Package.swift Sources scripts Assets`. `git config blame.ignoreRevsFile .git-blame-ignore-revs` hides the formatting commit from `git blame`.
   Comments are in English; `tests/english-comments.py` (run by `build.sh`) fails on Czech diacritics in a `//`, `/* */` or `#` comment (string literals and Python docstrings are not checked).
3. Open a pull request. All changes go through PRs; CI must pass. CodeQL for Swift does not run on pull requests: it runs once a day over `main` and must be clean on the exact commit that is released.

PR titles must follow [Conventional Commits](https://www.conventionalcommits.org/)
(`feat: …`, `fix: …`, `docs: …`, `ci: …`, `feat!: …` for breaking changes). PRs are
squash-merged and the title becomes the commit on `main`. Versions and release notes
are generated from these titles: a release candidate (`vX.Y.Z-rc.N`) is published nightly
when `main` has new `feat`/`fix`/`perf` changes, and every Monday the newest RC that is at
least 7 days old is promoted to the stable `vX.Y.Z` release with the same binaries.

Hotfix when `main` holds unreleased work: merge the fix to `main` first, then

```sh
git switch -c release/4.5 v4.5.0
git cherry-pick -x <fix commit>
git push origin release/4.5
gh workflow run release.yml --ref release/4.5 -f mode=hotfix
```

This publishes `v4.5.1` as the latest stable release right away. Hotfixes only patch the
newest stable line and cannot contain breaking changes. Every commit on the branch must be
cherry-picked with `-x` from `main`; the weekly promotion then skips RCs that lack the fix. The branch must also carry the
hotfix mode of `release.yml` and `scripts/release.py`, so for tags older than it, cherry-pick
that change too. Delete the branch after the next stable release from `main`.

## Errors: when `try?` is enough

- `try?` only for best-effort cleanup whose failure leaves no state behind: removing temporary files, reading an optional cache, listing a directory where "missing" means "empty".
- Writes of state (outbox queue files, the session index, Markdown migrations, reasons of parked items) either `throw`, or go through `bestEffort("what") { … }`. New code follows this; older `try?` state writes are being moved over (architecture audit M11). It logs the error (Console.app, category `state`) and returns `false`, so the caller can skip the work that depends on the write.
- A failure the user has to act on goes to the UI (`lastError`, `showError`, Parked items), not only to the log.

Keep PRs focused. For larger changes, open an issue first.
Security issues: see [SECURITY.md](SECURITY.md).

## Raycast extension

The extension in `raycast/` is not part of `build.sh` or CI. Check it by hand after a change:

```sh
cd raycast
npm install
npm test          # pure helpers in src/cli.ts (Node 23 or later)
npx tsc --noEmit  # ray build does not type-check
npm run lint
npm run build
npm run dev       # load into Raycast
```

`npm run publish` opens a pull request to raycast/extensions. Publish only after a stable app release with the CLI, with screenshots in `raycast/metadata/` (2000×1250, at least 3).
