# Fails when a L()/LF() key is missing from any catalog (English included) or is not a semantic key like area.name.
import glob, json, re, subprocess, sys
catalogs = {p: json.loads(subprocess.check_output(['plutil', '-convert', 'json', '-o', '-', p])) for p in glob.glob('Localizations/*.lproj/Localizable.strings')}
if 'Localizations/en.lproj/Localizable.strings' not in catalogs:
    sys.exit('English catalog missing: English is the source and fallback language')
# Plurals live in Localizable.stringsdict: one key per phrase with the CLDR categories of the language.
categories = {'cs': {'one', 'few', 'other'}, 'en': {'one', 'other'}}
plurals = {}
for language, needed in categories.items():
    path = f'Localizations/{language}.lproj/Localizable.stringsdict'
    plurals[language] = json.loads(subprocess.check_output(['plutil', '-convert', 'json', '-o', '-', path]))
    for key, entry in plurals[language].items():
        rule = entry[re.search(r'%(?:\d\$)?#@(\w+)@', entry['NSStringLocalizedFormatKey'])[1]]
        if not needed <= set(rule):
            sys.exit(f'{path}: {key} lacks plural forms {sorted(needed - set(rule))}')
if plurals['cs'].keys() != plurals['en'].keys():
    sys.exit(f'Plural keys differ between catalogs: {sorted(plurals["cs"].keys() ^ plurals["en"].keys())}')
for path in catalogs:
    catalogs[path] = {**catalogs[path], **plurals[path.split('/')[1].split('.')[0]]}
missing = []
sources = sorted(glob.glob('Sources/**/*.swift', recursive=True))
# An empty list would silently turn the check off.
if not sources:
    sys.exit('No Swift sources found under Sources/')
literal = r'"((?:[^"\\]|\\.)*)"'
semantic = re.compile(r'[a-z][A-Za-z0-9]*(\.[a-z][A-Za-z0-9]*)+')
for source in sources:
    text = open(source, encoding='utf-8').read()
    # Every literal in the first argument is a key, so `L(flag ? "a.b" : "c.d")` checks both.
    keys = []
    for argument in re.findall(r'\bLF?\(((?:"(?:[^"\\]|\\.)*"|[^,()"]|\([^()]*\))*)', text):
        keys += re.findall(literal, argument)
    for key in keys:
        key = key.encode().decode('unicode_escape').encode('latin-1').decode('utf-8')
        if not semantic.fullmatch(key):
            missing.append(f'{source}: not a semantic key: {key}')
        missing += [f'{source}: {p}: {key}' for p, values in catalogs.items() if key not in values]
# App Intents texts are keys the system translates from the bundle; English text is the key (Apple convention).
for source in sorted(glob.glob('Sources/ScreenshotNote/*.swift')):
    text = open(source, encoding='utf-8').read()
    for key in re.findall(r'(?:title:|shortTitle:|TypeDisplayRepresentation\s*=|LocalizedStringResource\s*=|IntentDescription\(|\.s\d+:)\s*"([^"\\]+)"', text):
        missing += [f'{source}: {p}: {key}' for p, values in catalogs.items() if key not in values]
if missing:
    sys.exit('Missing translations:\n' + '\n'.join(missing))
