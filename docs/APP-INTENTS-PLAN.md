# App Intents

Stav 30. 11. 2026: první část implementovaná ve větvi `feat/app-intents` (akce pro snímek, záznam,
rozpracovanou relaci a složku). Výstupní akce a otevření konkrétní relace jsou další krok.

## Cíl

- Akce appky ve Zkratkách (Shortcuts), Spotlightu (akce na macOS 26) a Siri.
- Raycast a Alfred spouští akce přes Zkratky (`shortcuts run`), vlastní integraci nepotřebují.
- Akce volají stejné metody jako menu a klávesové zkratky, včetně jejich ochran (snímání, záznam,
  výběr relace).

## Build bez Xcode

Systém akce nevidí bez `Contents/Resources/Metadata.appintents`. Xcode ho generuje sám, SwiftPM ne.
Ověřeno spikem 30. 11. 2026 (Xcode 26.2, macOS 26):

- Target `ScreenshotNote` se kompiluje s `-emit-const-values` a
  `-const-gather-protocols-file scripts/appintents-protocols.json`. Názvy protokolů v souboru jsou
  **bez** prefixu modulu (`AppIntent`, ne `AppIntents.AppIntent`), jinak vznikne prázdný výstup.
- `build.sh` zavolá `xcrun appintentsmetadataprocessor` nad zdroji a `.swiftconstvalues` tohoto
  targetu a výsledek zkopíruje do bundlu před podpisem.
- `tests/appintents-metadata.py` ověří, že metadata obsahují každý `AppIntent` a `AppShortcut`
  ze zdrojů. Postup je nedokumentovaný, nová verze Xcode ho může rozbít; build pak selže, ne tiše.
- Akce jsou jen v tenkém executable targetu, logika v `ScreenshotNoteKit` (`App/AppActions.swift`).
  Metadata se tak generují z jednoho modulu bez závislostí.

Podmínky běhu (zjištěno ve spiku):

- **Podpis s Team ID** (Developer ID nebo Apple Development). Ad-hoc build (`codesign -`) systém
  odmítne (`linkd: Rejecting invalid client due to requiresValidatedBundle`), akce selže s chybou
  „nemohla navázat komunikaci s aplikací“. `build.sh` identitu bere automaticky, když existuje.
- Appka v indexovaném umístění (`/Applications`, `~/Applications`), ne v dočasném adresáři.
- Po změně akcí Zkratky ukončit a otevřít znovu, seznam akcí cachují.

## Akce

| Akce | Parametry | Chování |
| --- | --- | --- |
| `CaptureAreaIntent` | složka (volitelně) | výběr oblasti, snímek do rozpracované relace |
| `CaptureFullScreenIntent` | složka (volitelně) | snímek obrazovky s kurzorem |
| `RecordScreenIntent` | — | nastavení záznamu obrazovky |
| `ResumeDraftIntent` | — | rozpracovaná relace nebo výběr uložených |
| `OpenFolderIntent` | složka | místní adresář ve Finderu |

- Složka u snímku platí jen pro novou prázdnou relaci; rozpracovaná relace si svou složku ponechá.
- `FolderEntity` nabízí složky s místním adresářem (`Topics.all` bez cloudových složek bez adresáře).
- `AppShortcutsProvider`: snímek oblasti, celé obrazovky, video a rozpracovaná poznámka; anglické
  fráze ve zdroji, české v `Localizations/cs.lproj/AppShortcuts.strings`.
- Názvy a popisy akcí jsou klíče z `Localizable.strings` (český originál = klíč), systém je
  překládá z bundlu podle jazyka.
- Akce před dokončením startu appky vrátí chybu „ještě se spouští“.

## Další kroky

1. `OpenSessionIntent` s entitou relace (`previousSessions(for:)`, `SessionIndex`).
2. Výstupní akce: seznam posledních relací, poslední snímek jako soubor. Jen lokální data, cloud API
   se nevolá.
3. Návod pro Raycast a Alfred (`shortcuts run`) v README.

## URL scheme (backlog)

Odloženo, issue #90. Jediný smysluplný scénář je „pokračovat v relaci“ z webu nebo z e-mailu,
a ten vyžaduje vyřešit synchronizaci (relace, kterou člen týmu nemá lokálně, konflikty, jiný účet).

## Otevřené otázky

- Core Spotlight index relací: samostatný krok, nebo spolu s entitou relace?
- Má snímek z akce umět předvyplnit název nebo komentář?
