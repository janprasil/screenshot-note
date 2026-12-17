#!/usr/bin/env python3
"""Fails when a source comment contains Czech diacritics (comments are English, #195); string literals may stay Czech."""
import glob, re, sys

CZECH = re.compile('[áčďéěíňóřšťúůýžÁČĎÉĚÍŇÓŘŠŤÚŮÝŽ]')


def swift_comments(src):
    """Yields (line, text) of // and /* */ comments outside string literals, raw strings and \\( ) interpolation."""
    i, n, line = 0, len(src), 1
    mode, stack = ('code', 0), []
    while i < n:
        c = src[i]
        if mode[0] == 'code':
            if src.startswith('//', i):
                j = src.find('\n', i)
                j = n if j < 0 else j
                yield line, src[i:j]
                i = j
                continue
            if src.startswith('/*', i):
                depth, j = 0, i
                while j < n:
                    if src.startswith('/*', j):
                        depth, j = depth + 1, j + 2
                    elif src.startswith('*/', j):
                        depth, j = depth - 1, j + 2
                        if depth == 0:
                            break
                    else:
                        j += 1
                yield line, src[i:j]
                line += src.count('\n', i, j)
                i = j
                continue
            m = re.match(r'(#*)("""|")', src[i:i + 20])
            if m:
                i += len(m.group(0))
                stack.append(mode)
                mode = ('str', m.group(2), m.group(1))
                continue
            if c == '(':
                mode = ('code', mode[1] + 1)
            elif c == ')':
                if mode[1] == 0 and stack:
                    i += 1
                    mode = stack.pop()
                    continue
                mode = ('code', mode[1] - 1)
        else:
            _, quote, hashes = mode
            escape = '\\' + hashes
            if src.startswith(escape + '(', i):
                i += len(escape) + 1
                stack.append(mode)
                mode = ('code', 0)
                continue
            if not hashes and c == '\\':
                line += src.startswith('\n', i + 1)
                i += 2
                continue
            if src.startswith(quote + hashes, i):
                i += len(quote) + len(hashes)
                mode = stack.pop()
                continue
        line += c == '\n'
        i += 1


def hash_comments(src):
    """Yields (line, text) of # comments in shell and Python: a # that starts a line or follows whitespace, outside quotes."""
    for number, text in enumerate(src.splitlines(), 1):
        quote = None
        for k, c in enumerate(text):
            if quote:
                quote = None if c == quote else quote
            elif c in '"\'':
                quote = c
            elif c == '#' and (k == 0 or text[k - 1].isspace()):
                yield number, text[k:]
                break


def check(path, src):
    comments = swift_comments(src) if path.endswith('.swift') else hash_comments(src)
    return [f'{path}:{line}: {text.strip()}' for line, text in comments if CZECH.search(text)]


if __name__ == '__main__':
    assert check('a.swift', 'let s = "// čeština"\nlet t = #"\\("x")"# // ok\n/* a\n é */') == ['a.swift:3: /* a\n é */']
    assert check('a.py', "x = '# čeština'  # ok\n# ž\n") == ['a.py:2: # ž']
    files = sys.argv[1:] or [p for pattern in ('Sources/**/*.swift', 'Assets/*.swift', 'tests/*.py', 'scripts/*.py', 'scripts/*.sh',
                                               'scripts/*.swift', 'build.sh', 'Package.swift', '.github/**/*.yml')
                             for p in sorted(glob.glob(pattern, recursive=True))]
    errors = [e for path in files for e in check(path, open(path, encoding='utf-8').read())]
    if errors:
        sys.exit('Comments must be in English (#195):\n' + '\n'.join(errors))
