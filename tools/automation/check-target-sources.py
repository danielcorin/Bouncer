#!/usr/bin/env python3
"""A target that lists some of its Swift files one by one builds every file they need.

Some targets pick files out of a folder instead of taking it whole (a unit-test bundle that compiles a few of the
app's views, an extension, a helper tool). When a picked file starts using a type that lives in a file the target
doesn't build (moved into a new file, say), the target fails to compile, and the error ("cannot find 'X' in scope")
doesn't say that project.yml is what needs changing. This names the missing file before anything builds.

From the app's resolved project spec (`xcodegen dump`): a target can see the Swift files it builds, a whole folder or
one by one, and those of the targets it depends on. For each file a target lists by itself, every type the file
names that the target can't see, but that another file in the app declares at its top level, is reported with the
file that declares it. Types only (struct, class, enum, protocol, actor, typealias); comments and string literals
don't count, nor a name after a dot. A name some file the target sees also declares is left alone.

`--spec <file>` reads a saved `xcodegen dump --type json` instead, for the regression fixtures.
"""
import json
import re
import subprocess
import sys
from pathlib import Path

DECLARATION = re.compile(
    r'^(?:@\w+(?:\([^)\n]*\))?\s+)*'
    r'((?:(?:public|internal|private|fileprivate|open|final|nonisolated|indirect|package)\s+)*)'
    r'(?:struct|class|enum|protocol|actor|typealias)\s+([A-Z]\w*)', re.M)
NAME = re.compile(r'(?<![.\w])([A-Z]\w*)')


def spec(argv):
    if len(argv) == 2 and argv[0] == '--spec':
        return json.loads(Path(argv[1]).read_text())
    result = subprocess.run(['mise', 'exec', '--', 'xcodegen', 'dump', '--type', 'json'], capture_output=True, text=True)
    if result.returncode:
        raise SystemExit('target sources: xcodegen dump failed: ' + result.stderr.strip()[:400])
    return json.loads(result.stdout)


def code_only(text):
    """The text with comments and string literals blanked out (string interpolations go with them)."""
    out, i, n = [], 0, len(text)
    while i < n:
        if text.startswith('//', i):
            end = text.find('\n', i)
            i = n if end < 0 else end
        elif text.startswith('/*', i):
            depth, i = 1, i + 2
            while i < n and depth:
                if text.startswith('/*', i):
                    depth, i = depth + 1, i + 2
                elif text.startswith('*/', i):
                    depth, i = depth - 1, i + 2
                else:
                    i += 1
        elif text.startswith('"""', i):
            end = text.find('"""', i + 3)
            i = n if end < 0 else end + 3
            out.append('""')
        elif text[i] == '"':
            i += 1
            while i < n and text[i] not in '"\n':
                i += 2 if text[i] == '\\' else 1
            i += 1
            out.append('""')
        else:
            out.append(text[i])
            i += 1
    return ''.join(out)


def condition(text, platforms):
    """An `#if` condition's value for a Debug build of a target on these platforms, or None when this can't tell."""
    text = text.strip()
    negate = text.startswith('!')
    text = text[1:].strip() if negate else text
    value = None
    if text == 'DEBUG':
        value = True
    elif re.fullmatch(r'canImport\(\w+\)', text):
        value = True
    elif (match := re.fullmatch(r'os\((\w+)\)', text)) and platforms:
        value = match.group(1) in platforms
    return value if value is None or not negate else not value


def compiled(text, platforms):
    """The code a target compiles: each `#if` chain's branch that holds, and none of a chain whose conditions this can't
    tell (a custom flag, a compound condition), so a name used only there is never reported."""
    out, stack = [], []  # stack: [taking this branch, a branch taken already, the chain can be told]
    for line in text.split('\n'):
        directive = line.strip()
        if directive.startswith('#if '):
            value = condition(directive[4:], platforms)
            stack.append([bool(value), bool(value), value is not None])
        elif directive.startswith('#elseif ') and stack:
            value = condition(directive[8:], platforms)
            top = stack[-1]
            top[2] = top[2] and value is not None
            top[0] = not top[1] and bool(value)
            top[1] = top[1] or top[0]
        elif directive.startswith('#else') and stack:
            top = stack[-1]
            top[0] = not top[1]
            top[1] = True
        elif directive.startswith('#endif') and stack:
            stack.pop()
        elif all(taking and known for taking, _, known in stack):
            out.append(line)
    return '\n'.join(out)


def swift_files(root, source):
    """The Swift files a source entry builds: one file, or every one under a folder."""
    path = root / source
    if path.suffix == '.swift':
        return [source] if path.is_file() else []
    if path.is_dir():
        return [str(p.relative_to(root)) for p in sorted(path.rglob('*.swift'))]
    return []


def check(root, project):
    """Each problem, a line saying which file a target is missing, and how many targets list files one by one."""
    targets = project['targets']
    builds, picked = {}, {}
    for name, target in targets.items():
        files, singles = set(), set()
        for source in target.get('sources', []):
            entry = source if isinstance(source, str) else source.get('path')
            if not entry:
                continue
            entry = str(Path(entry))
            found = swift_files(root, entry)
            files.update(found)
            if entry.endswith('.swift'):
                singles.update(found)
        builds[name], picked[name] = files, singles

    def sees(name, seen):
        if name in seen or name not in targets:
            return set()
        seen.add(name)
        files = set(builds[name])
        for dep in targets[name].get('dependencies', []):
            if 'target' in dep:
                files |= sees(dep['target'], seen)
        return files

    texts, declared = {}, {}
    for path in sorted(set().union(*builds.values())):
        texts[path] = code_only((root / path).read_text(errors='replace'))
        for modifiers, type_name in DECLARATION.findall(texts[path]):
            if not re.search(r'\b(private|fileprivate)\b', modifiers):
                declared.setdefault(type_name, set()).add(path)

    problems = []
    for name in sorted(targets):
        if not picked[name]:
            continue
        visible = sees(name, set())
        platform = targets[name].get('platform')
        platforms = {platform} if isinstance(platform, str) else set(platform or [])
        for path in sorted(picked[name]):
            for type_name in sorted(set(NAME.findall(compiled(texts[path], platforms)))):
                homes = declared.get(type_name, set())
                if homes and not homes & visible:
                    problems.append(f'{name} builds {path}, which uses {type_name} from {", ".join(sorted(homes))}; '
                                    f"add that file to {name}'s sources in project.yml.")
    return problems, sum(1 for name in targets if picked[name])


def main(argv):
    problems, picking = check(Path.cwd(), spec(argv))
    if problems:
        print('\n'.join(problems))
        raise SystemExit(f'target sources: {len(problems)} type(s) a target lists files for but does not build.')
    print(f'target sources: the {picking} targets that list Swift files one by one build every file those need.')


if __name__ == '__main__':
    main(sys.argv[1:])
