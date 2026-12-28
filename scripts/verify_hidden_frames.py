#!/usr/bin/env python3
"""Check hidden-frame return, paused seek recovery and VO retirement in a trusted local app."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile

from network_stability_check import ROOT, build_path


def clip(path, fps):
    with path.open('wb') as stream:
        stream.write(f'YUV4MPEG2 W160 H90 F{fps}:1 Ip A1:1 C420jpeg\n'.encode())
        for index in range(3 * fps):
            y, u, v = (75, 200, 90) if index * 100 < 65 * fps else (120, 115, 62)
            stream.write(b'FRAME\n' + bytes([y]) * 14400 + bytes([u]) * 3600 + bytes([v]) * 3600)


def run_case(directory, library, test, mode, fps):
    command = [directory / 'fixture', library, directory / f'{fps}.y4m', mode, test]
    # Use the bundle's @loader_path dependencies without inherited dyld overrides.
    env = {'HOME': str(directory), 'TMPDIR': str(directory), 'DYLD_FALLBACK_LIBRARY_PATH': ''}
    try:
        result = subprocess.run(command, cwd=directory, env=env, timeout=12, capture_output=True)
        code, data = result.returncode, result.stdout
    except subprocess.TimeoutExpired as error:
        code, data = 'timeout', error.stdout or b''
    evidence = {}
    for line in data.decode(errors='replace').splitlines():
        if re.fullmatch(r'[a-z][a-z0-9_]*(?: [0-9]+){1,3}', line):
            key, *values = line.split()
            evidence[key] = int(values[0]) if len(values) == 1 else list(map(int, values))
    return dict(exit_code=code, passed=code == 0 and evidence.get('complete') == 1, evidence=evidence)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--app', type=Path, required=True)
    parser.add_argument('--output', type=Path, required=True)
    args = parser.parse_args()
    app = args.app.resolve()
    frameworks = app / 'Contents/Frameworks'
    library = frameworks / 'libmpv.2.dylib'
    if (app.suffix != '.app' or not library.is_file() or frameworks.resolve() != frameworks
            or any(item.resolve().parent != frameworks for item in frameworks.glob('*.dylib'))):
        parser.error('expected a local app with bundled libmpv and adjacent dependencies')
    try:
        output = build_path(args.output)
        if args.output.is_symlink() or any(p.suffix.lower() == '.app' for p in (output, *output.parents)):
            parser.error('output cannot be a symlink or inside an app bundle')
        output.mkdir(parents=True, exist_ok=False)
    except (OSError, ValueError):
        parser.error('output must be a new directory inside .build')

    digest = hashlib.sha256(library.read_bytes()).hexdigest()
    cases = {}
    with tempfile.TemporaryDirectory(dir=output) as temp:
        directory = Path(temp)
        command = ['xcrun', 'clang', '-O2', '-Wall', '-Wextra', '-Werror',
                   '-Wno-deprecated-declarations', '-UNDEBUG', '-I', 'Sources/CMpv',
                   '-I', 'Sources/CMpv/include', 'scripts/fixtures/hidden_frames.c',
                   '-framework', 'OpenGL', '-o', directory / 'fixture']
        subprocess.run(command, cwd=ROOT, timeout=60, check=True)
        for fps in (24, 60):
            clip(directory / f'{fps}.y4m', fps)
        for test, mode, fps in [('hidden', 'smooth', 24), ('hidden', 'smooth', 60),
                                ('hidden', 'normal', 60), ('seek', 'normal', 60),
                                ('seek', 'smooth', 60), ('retire', 'smooth', 24),
                                ('retire', 'smooth', 60), ('retire', 'normal', 60)]:
            name = f'{test}_{mode}_{fps}'
            cases[name] = run_case(directory, library, test, mode, fps)
            case = cases[name]
            status = 'PASS' if case['passed'] else 'FAIL'
            line = case['evidence'].get('failed_line', '-')
            message = f"{name} {status} exit={case['exit_code']} failed_line={line}"
            with (output / 'summary.log').open('a') as log:
                print(message, file=log)
            print(message, flush=True)
    passed = all(case['passed'] for case in cases.values())
    report = dict(passed=passed, libmpv_sha256=digest, cases=cases)
    (output / 'results.json').write_text(json.dumps(report, indent=2) + '\n')
    return 0 if passed else 1


if __name__ == '__main__':
    raise SystemExit(main())
