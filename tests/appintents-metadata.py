# Fails when the App Intents metadata is missing an action or app shortcut declared in Sources/ScreenshotNote.
import glob, json, re, sys
bundle = sys.argv[1]
try:
    data = json.load(open(f'{bundle}/extract.actionsdata', encoding='utf-8'))
except OSError as error:
    sys.exit(f'App Intents metadata missing: {error}')
source = '\n'.join(open(path, encoding='utf-8').read() for path in glob.glob('Sources/ScreenshotNote/*.swift'))
declared = set(re.findall(r'struct (\w+)\s*:\s*AppIntent\b', source))
if not declared:
    sys.exit('No AppIntent declarations found in Sources/ScreenshotNote')
missing = declared - set(data.get('actions', {}))
shortcuts = {item.get('actionIdentifier') for item in data.get('autoShortcuts') or []}
expected = set(re.findall(r'AppShortcut\(\s*intent:\s*(\w+)\(', source))
if missing or expected - shortcuts:
    sys.exit(f'App Intents metadata incomplete: actions {sorted(missing)}, shortcuts {sorted(expected - shortcuts)}')
print(f'App Intents metadata: {len(declared)} actions, {len(shortcuts)} app shortcuts')
