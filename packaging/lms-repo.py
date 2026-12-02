#!/usr/bin/env python3
"""Registers a plugin and its repository in LMS prefs/plugin/extensions.prefs.

    python3 lms-repo.py add <extensions.prefs> <Name> <repo.xml url>
    python3 lms-repo.py remove <extensions.prefs> <Name> <repo.xml url>

"plugin:" is the list of plugins that LMS keeps as installed from a repository, and "repos:" the extra
repositories. After "add" LMS updates the plugin itself (Settings > Plugins), like any other.
LMS must be stopped while the file changes (it writes its prefs on shutdown). Other lines are not touched.
The same file is in the AudioCD, AudioIn and Unified Music packages.
"""
import os
import re
import sys


def block(lines, key, cont):
    """(start, end) of the "key:" block with the lines that continue it, or (None, None)."""
    for i, l in enumerate(lines):
        if re.match(r'^%s:' % key, l):
            end = i + 1
            while end < len(lines) and cont(lines[end]):
                end += 1
            return i, end
    return None, None


def main():
    if len(sys.argv) != 5 or sys.argv[1] not in ('add', 'remove'):
        raise SystemExit(__doc__)
    action, path, name, repo = sys.argv[1:5]
    lines = open(path, encoding='utf-8').read().splitlines() if os.path.exists(path) else []
    if not lines:
        lines = ['---', '_version: 4', 'auto: 0', 'plugin: {}', 'repos: []', 'useUnsupported: 0']

    # plugin: { Name: 1, ... } (as a map under the key; "{}" when empty)
    start, end = block(lines, 'plugin', lambda l: l.startswith((' ', '\t')))
    have = {}
    if start is not None:
        for l in lines[start + 1:end]:
            m = re.match(r'^\s+([^:\s]+):\s*(.*)$', l)
            if m:
                have[m.group(1)] = m.group(2).strip() or '1'
    if action == 'add':
        have[name] = '1'
    else:
        have.pop(name, None)
    new = ['plugin:'] + ['  %s: %s' % (n, have[n]) for n in sorted(have)] if have else ['plugin: {}']
    if start is None:
        lines += new
    else:
        lines[start:end] = new

    # repos: [ url, ... ] (in one line "[...]" or as "- url" below)
    start, end = block(lines, 'repos', lambda l: l.startswith((' ', '\t', '-')))
    repos = []
    if start is not None:
        inline = lines[start].split(':', 1)[1].strip()
        if inline not in ('', '[]'):
            repos += [r.strip().strip('\'"') for r in inline.strip('[]').split(',') if r.strip()]
        repos += [re.sub(r'^\s*-\s*', '', l).strip().strip('\'"') for l in lines[start + 1:end] if l.strip()]
    if action == 'add' and repo not in repos:
        repos.append(repo)
    if action == 'remove':
        repos = [r for r in repos if r != repo]
    new = ['repos:'] + ['- %s' % r for r in repos] if repos else ['repos: []']
    if start is None:
        lines += new
    else:
        lines[start:end] = new

    tmp = path + '.new'
    with open(tmp, 'w', encoding='utf-8') as f:
        f.write('\n'.join(lines) + '\n')
    if os.path.exists(path):
        st = os.stat(path)
        os.chmod(tmp, st.st_mode & 0o7777)
        if hasattr(os, 'chown'):
            try:
                os.chown(tmp, st.st_uid, st.st_gid)
            except PermissionError:
                pass
    os.replace(tmp, path)


if __name__ == '__main__':
    main()
