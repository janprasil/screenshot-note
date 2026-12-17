# Fails when a L()/LF()/LP() key is missing from any catalog (English included) or is not a semantic key like area.name.
import glob, json, re, subprocess, sys
catalogs = {p: json.loads(subprocess.check_output(['plutil', '-convert', 'json', '-o', '-', p])) for p in glob.glob('Localizations/*.lproj/Localizable.strings')}
if 'Localizations/en.lproj/Localizable.strings' not in catalogs:
    sys.exit('English catalog missing: English is the source and fallback language')
missing = []
sources = sorted(glob.glob('Sources/**/*.swift', recursive=True))
# Prázdný seznam by kontrolu tiše vypnul.
if not sources:
    sys.exit('No Swift sources found under Sources/')
literal = r'"((?:[^"\\]|\\.)*)"'
semantic = re.compile(r'[a-z][A-Za-z0-9]*(\.[a-z][A-Za-z0-9]*)+')
for source in sources:
    text = open(source, encoding='utf-8').read()
    keys = re.findall(r'\bLF?\(\s*' + literal, text)
    for forms in re.findall(r'\bLP\(\s*(?:[^,()]|\([^()]*\))+,\s*' + r'\s*,\s*'.join([literal] * 3), text):
        keys += forms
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
