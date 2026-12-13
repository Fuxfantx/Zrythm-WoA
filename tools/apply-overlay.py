#!/usr/bin/env python3
# SPDX-FileCopyrightText: © 2026 Alexandros Theodotou <alex@zrythm.org>
# SPDX-License-Identifier: LicenseRef-ZrythmLicense
"""
Apply the Windows-on-ARM build overlay to third-party source trees.

The overlay keeps our ARM64/NEON and MSVC-specific changes out of the vendored
dependencies themselves: `overlay/windows-arm64/overlay.json` holds ordered
exact-text replacements per file, and this script applies them. That means a
dependency tree can be re-synced from upstream, or a fresh clone used, and the
ARM64 build still reproduces.

Modes
  apply  patch in place; already-applied rules are skipped (idempotent)
  check  report state without writing: applied / applicable / conflict

Every rule must match its anchor exactly once in the file being patched; anything
else is reported as a conflict and exits non-zero rather than guessing, because a
silently skipped NEON enablement or stack-walk fix produces a build that looks
fine and is wrong.

Usage: python3 tools/apply-overlay.py [--root DIR] [--mode apply|check] [--quiet]
"""

from __future__ import annotations

import argparse
import hashlib
import json
import pathlib
import sys

DEFAULT_OVERLAY = pathlib.Path('overlay/windows-arm64/overlay.json')


def load(manifest: pathlib.Path) -> dict:
    return json.loads(manifest.read_text(encoding='utf-8'))


def read_text(path: pathlib.Path) -> str:
    raw = path.read_bytes()
    if raw[:3] == b'\xef\xbb\xbf':
        return raw[3:].decode('utf-8')
    return raw.decode('utf-8', errors='surrogateescape')


def write_text(path: pathlib.Path, text: str) -> None:
    path.write_bytes(text.encode('utf-8', errors='surrogateescape'))


def process_file(root: pathlib.Path, target: dict, apply: bool) -> tuple[str, int, list[str]]:
    """Return (state, changed_rules, problems).

    Idempotence is decided by hashing the file against expected_sha256 rather than by testing
    whether an anchor is still present: several rules keep unchanged context in both their old
    and new text, so an anchor can survive its own application, and a purely textual check would
    then re-apply or skip depending on accident.
    """
    rel = target['file']
    path = root / rel
    if not path.is_file():
        return 'missing', 0, [f'{rel}: file not found']

    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    if target.get('expected_sha256') and digest == target['expected_sha256']:
        return 'clean', 0, []

    text = read_text(path)
    applied = 0
    problems: list[str] = []

    for idx, rule in enumerate(target['rules']):
        old, new = rule['old'], rule['new']
        n_old = text.count(old)
        if n_old == 0:
            problems.append(
                f'{rel}: rule {idx} anchor matches nothing; the file is neither the pristine nor '
                f'the overlaid revision -- upstream drift?')
            continue
        if n_old > 1:
            problems.append(f'{rel}: rule {idx} anchor matches {n_old} times, need exactly 1')
            continue
        text = text.replace(old, new, 1)
        applied += 1

    if problems:
        return 'conflict', applied, problems
    if not apply:
        return 'applicable', applied, []

    write_text(path, text)
    after = hashlib.sha256(path.read_bytes()).hexdigest()
    if target.get('expected_sha256') and after != target['expected_sha256']:
        return 'mismatch', applied, [f'{rel}: result does not match the expected checksum']
    return 'applied', applied, []


def write_added_files(root: pathlib.Path, overlay_dir: pathlib.Path, manifest: dict) -> int:
    n = 0
    for entry in manifest.get('added_files', []):
        rel = entry['file'] if isinstance(entry, dict) else entry
        src = overlay_dir / 'files' / rel
        dst = root / rel
        if not src.is_file():
            print(f'  !! overlay is missing the staged file {rel}')
            continue
        data = src.read_bytes()
        if dst.exists() and hashlib.sha256(dst.read_bytes()).hexdigest() == hashlib.sha256(data).hexdigest():
            continue
        dst.parent.mkdir(parents=True, exist_ok=True)
        dst.write_bytes(data)
        n += 1
    return n


def main(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(description=__doc__[__doc__.index('Apply'):][:600])
    ap.add_argument('--root', default=None, help='repository root (default: parent of the overlay dir)')
    ap.add_argument('--overlay', default=None, help='path to overlay.json')
    ap.add_argument('--mode', choices=('apply', 'check'), default='apply')
    ap.add_argument('--quiet', action='store_true')
    args = ap.parse_args(argv[1:])

    manifest_path = pathlib.Path(args.overlay) if args.overlay else None
    if manifest_path is None:
        here = pathlib.Path(__file__).resolve().parent
        manifest_path = here.parent / DEFAULT_OVERLAY
    if not manifest_path.is_file():
        print(f'overlay manifest not found: {manifest_path}')
        return 2

    manifest = json.loads(manifest_path.read_text(encoding='utf-8'))
    root = pathlib.Path(args.root) if args.root else manifest_path.parents[2]
    overlay_dir = manifest_path.parent

    apply = args.mode == 'apply'
    failures = 0
    touched = 0

    if not args.quiet:
        print(f"overlay '{manifest.get('name', '?')}' mode={args.mode} root={root}")

    for target in manifest['targets']:
        state, count, problems = process_file(root, target, apply)
        failures += len(problems)
        if problems or not args.quiet:
            print(f"  {target['file']:<44} {state:<9} ({count} rule(s))")
        for p in problems:
            print(f'      {p}')
        if state in ('applied', 'clean', 'noop'):
            touched += 1

    if apply:
        added = write_added_files(root, overlay_dir, manifest)
        if added and not args.quiet:
            print(f'  wrote {added} new overlay file(s)')

    if failures:
        print(f'overlay: {failures} problem(s) - build may be silently unpatched')
        return 1
    if args.mode == 'check':
        print('overlay check: all rules applied or applicable')
    return 0


if __name__ == '__main__':
    sys.exit(main(sys.argv))
