#!/usr/bin/env python3
"""Validate repository conventions without running builds or accessing the network."""
import json
import re
from pathlib import Path
from urllib.parse import unquote

ROOT = Path(__file__).resolve().parents[1]
errors = []
apps = json.loads((ROOT / 'apps/manifest.json').read_text())['apps']
seen = set()
required = ('README.md', 'AGENTS.md', 'docs/BUILD.md', 'docs/RELEASE.md')
sections = ('## Статус', '## Сборка', '## Выпуск', '## Структура', '## Документация')
docs = [ROOT / f for f in ('README.md', 'CONTRIBUTING.md', 'SECURITY.md', 'AGENTS.md')]
docs += list((ROOT / 'docs').glob('*.md'))
for app in apps:
    slug = app['id']
    if not re.fullmatch(r'[a-z][a-z0-9-]*', slug) or slug in seen:
        errors.append(f'Invalid or duplicate app id: {slug}')
    seen.add(slug)
    if app['path'] != f'apps/{slug}':
        errors.append(f'Unexpected path: {app["path"]}')
    base = ROOT / app['path']
    for rel in (*required, app['build_manifest']):
        if not (base / rel).is_file():
            errors.append(f'Missing file: {app["path"]}/{rel}')
    readme = base / 'README.md'
    if readme.is_file():
        content = readme.read_text()
        if content.splitlines()[0] != '# ' + app['name']:
            errors.append(f'Incorrect product name: {readme.relative_to(ROOT)}')
        positions = [content.find(s) for s in sections]
        if -1 in positions or positions != sorted(positions):
            errors.append(f'Inconsistent README sections: {app["path"]}')
    docs += [base / f for f in required]
actual = {p.name for p in (ROOT / 'apps').iterdir() if p.is_dir() and not p.name.startswith('.')}
if seen != actual:
    errors.append(f'App catalog differs from directories: {seen ^ actual}')
for doc in docs:
    if not doc.is_file():
        continue
    for target in re.findall(r'\[[^\]]*\]\(([^)]+)\)', doc.read_text()):
        if re.match(r'[a-zA-Z][\w+.-]*:', target) or target.startswith('#'):
            continue
        target = unquote(target.split('#', 1)[0])
        if not (doc.parent / target).exists():
            errors.append(f'Broken link in {doc.relative_to(ROOT)}: {target}')
if errors:
    raise SystemExit('\n'.join(errors))
print(f'OK: {len(apps)} apps, shared structure, README sections and {len(docs)} documentation files checked')
