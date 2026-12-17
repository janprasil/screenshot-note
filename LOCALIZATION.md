# Languages

Screenshot Note follows the preferred system/application language using `Locale.preferredLanguages`. Czech (`cs`, including `cs-CZ`) and English (`en`, including regional variants) are supported. Unsupported language preferences fall back to English. No user content or configuration names are automatically translated.

Interface strings live in `Localizations/en.lproj/Localizable.strings` and `Localizations/cs.lproj/Localizable.strings`. Keys are semantic, `area.name` in lower camel case (for example `capture.recording.immediately`, `cloud.folderDialogs.downloadAgain`), grouped by feature area with a comment per group. English is the source language and the fallback: when the current language's catalog lacks a key, `L` returns the English text. `L` handles static strings and `LF` format strings. Both catalogs must have identical keys and compatible format placeholders. The build script copies both localization bundles into the app. `Info.plist` declares the supported localizations with `en` as the development region.

App Intents and Shortcuts texts in `Sources/ScreenshotNote/Intents.swift` follow the Apple convention: the English text is the key, and the system looks it up in the same catalogs. Shortcut phrases live in `AppShortcuts.strings`.

To add a string: pick a key under the area of the file that shows it (a key shared across areas goes under the common prefix or `common`), add it with the English text to `en.lproj` and with the Czech text to `cs.lproj`, then use `L("area.name")`.

Phrases with a count are plurals in `Localizable.stringsdict` next to each catalog, one key per phrase (for example `common.screenshots`, used as `LF("common.screenshots", count)`). Czech needs the CLDR categories `one`, `few` and `other`, English `one` and `other`; integer counts never reach Czech `many`. The plural rule follows the app language because `LF` formats with its locale. When the count is not the first argument, the format key names its position (`%2$#@count@`) and the forms use positional placeholders (`%1$@`, `%2$ld`). `tests/localization-keys.py` (run by `build.sh`) fails when a key used in code is missing from a catalog or is not a semantic key, and when the plural keys differ between the languages or lack a category.

Markdown headings come from the folder's template; the built-in template uses the same English headings in both languages. Previous-session discovery still accepts the legacy `## Komentář` and `## Comment` headings, so changing the UI language does not hide old sessions. User titles, comments, folder paths, filenames already saved and configuration names remain as entered.

Regression tests validate system-language selection and every key in both catalogs, then export and rediscover Czech and English Markdown notes without changing user content. You can inspect the effective language without opening a window:

```sh
ScreenshotNote -AppleLanguages '(en)' --language-check
ScreenshotNote -AppleLanguages '(cs)' --language-check
```

`--design-export DIRECTORY` renders all principal screens, the compact state and the About window in both languages and both appearances. Previews use temporary synthetic data and do not change saved configurations.
