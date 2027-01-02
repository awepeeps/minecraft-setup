#!/usr/bin/env python3
"""Read-only report: pinned plugin versions against the newest upstream releases.

    python3 automation/upgrade-check.py <minecraft-version>

Reads the same manifest as install-plugins.sh (PLUGIN_MANIFEST, colon-separated)
and asks the public release APIs. It never downloads a jar, changes a pin or
touches the server: a listed release is a candidate to read about, not a
recommendation. Exits 0 when every query worked, 1 when one failed and 2 on bad
input.
"""
import json
import os
from pathlib import Path
import re
import sys
import urllib.request

ROOT = Path(__file__).resolve().parents[1]
TIMEOUT = 20
AGENT = 'minecraft-upgrade-check'
PAPER = 'https://fill.papermc.io/v3/projects/paper/versions'
VERSION = re.compile(r'\d+(\.\d+){1,2}')

# Manifest name -> (kind, identifier). Any other plugin is listed without a check.
UPSTREAM = {
    'ViaVersion': ('github', 'ViaVersion/ViaVersion'),
    'ViaBackwards': ('github', 'ViaVersion/ViaBackwards'),
    'EssentialsX': ('github', 'EssentialsX/Essentials'),
    'BlueMapOfflinePlayerMarkers': ('github', 'TechnicJelle/BlueMapOfflinePlayerMarkers'),
    'BlueMap': ('modrinth', 'bluemap'),
    'FreedomChat': ('modrinth', 'freedomchat'),
    'Geyser': ('geyser', 'geyser'),
    'Floodgate': ('geyser', 'floodgate'),
}


def fetch(url):
    request = urllib.request.Request(url, headers={'User-Agent': AGENT, 'Accept': 'application/json'})
    with urllib.request.urlopen(request, timeout=TIMEOUT) as response:
        return json.load(response)


def numeric(version):
    return tuple(int(part) for part in version.split('.'))


def paper_lines(minecraft):
    """Newest build of the current version and of every newer supported one."""
    supported = [item['version']['id'] for item in fetch(PAPER)['versions']
                 if VERSION.fullmatch(item['version']['id'])
                 and (item['version'].get('support') or {}).get('status') == 'SUPPORTED']
    lines = []
    if minecraft not in supported:
        lines.append(f'Paper {minecraft}: NOT SUPPORTED upstream')
    newer = [version for version in supported if numeric(version) > numeric(minecraft)]
    for version in [minecraft] * (minecraft in supported) + sorted(newer, key=numeric):
        builds = fetch(f'{PAPER}/{version}/builds')
        newest = f"newest build {builds[0]['id']} ({builds[0]['channel']})" if builds else 'no builds yet'
        lines.append(f"Paper {version}: {newest}{' - NEWER MINECRAFT VERSION' if version in newer else ''}")
    return lines


def newest_release(kind, identifier, minecraft):
    """Return (version, text to show), or None when no release fits."""
    if kind == 'github':
        tag = fetch(f'https://api.github.com/repos/{identifier}/releases/latest')['tag_name']
        return tag, tag
    if kind == 'modrinth':
        for release in fetch(f'https://api.modrinth.com/v2/project/{identifier}/version'):
            if (release['version_type'] == 'release' and minecraft in release['game_versions']
                    and 'paper' in release['loaders']):
                return release['version_number'], release['version_number']
        return None
    base = f'https://download.geysermc.org/v2/projects/{identifier}'
    version = fetch(base)['versions'][-1]
    builds = fetch(f'{base}/versions/{version}/builds')['builds']
    return version, f"{version} build {builds[-1]['build']}" if builds else version


def same_version(pinned, newest):
    def core(version):
        return version.split()[0].split('-')[0].split('+')[0].lstrip('v')
    return core(pinned) == core(newest)


def read_pins(manifests):
    for manifest in manifests:
        for number, raw in enumerate(manifest.read_text(encoding='utf-8').splitlines(), 1):
            if not raw.strip() or raw.lstrip().startswith('#'):
                continue
            fields = [field.strip() for field in raw.split('|')]
            if len(fields) not in (5, 6) or not fields[0] or not fields[2]:
                raise ValueError(f'{manifest.name}:{number}: malformed entry')
            yield fields[0], fields[2]


def main(arguments, environ=os.environ):
    if len(arguments) != 1 or not VERSION.fullmatch(arguments[0]):
        print('usage: upgrade-check.py <minecraft-version>', file=sys.stderr)
        return 2
    minecraft = arguments[0]
    value = environ.get('PLUGIN_MANIFEST') or str(ROOT / 'plugins/plugins.list')
    try:
        pins = list(read_pins([Path(part) for part in value.split(':') if part]))
    except (OSError, ValueError) as error:
        print(f'upgrade-check: {error}', file=sys.stderr)
        return 2

    failed = False
    try:
        print('\n'.join(paper_lines(minecraft)))
    except Exception as error:  # reported and reflected in the exit status
        failed = True
        print(f'Paper: CHECK FAILED: {error}')
    for name, pinned in pins:
        label = f'{name:<28} pinned {pinned:<24}'
        if name not in UPSTREAM:
            print(f'{label} (no upstream check)')
            continue
        kind, identifier = UPSTREAM[name]
        try:
            newest = newest_release(kind, identifier, minecraft)
        except Exception as error:  # reported and reflected in the exit status
            failed = True
            print(f'{label} CHECK FAILED: {error}')
            continue
        if newest is None:
            print(f'{label} no release lists Minecraft {minecraft}')
        elif same_version(pinned, newest[0]):
            print(f'{label} same version as upstream ({newest[1]})')
        else:
            print(f'{label} upstream has {newest[1]}')
    return int(failed)


if __name__ == '__main__':
    sys.exit(main(sys.argv[1:]))
