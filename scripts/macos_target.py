"""Minimum system versions and lookup paths of the arm64 binaries we ship."""
import re
import subprocess

MACOS_TARGET = '27.0'
LIBRARY_RPATH = '@loader_path'
EXECUTABLE_RPATH = '@executable_path/../Frameworks'


def version_tuple(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]+(?:\.[0-9]+){0,2}', value):
        raise ValueError(f'Invalid macOS version: {value!r}')
    parts = tuple(map(int, value.split('.')))
    return parts + (0,) * (3 - len(parts))


def load_commands(text):
    return re.split(r'^Load command \d+[ \t]*$', text, flags=re.MULTILINE)


def deployment_target(commands):
    """Read the platform and minimum OS, not the SDK version, from one arm64 slice."""
    versions = []
    for block in load_commands(commands):
        if 'LC_BUILD_VERSION' not in block and 'LC_VERSION_MIN_' not in block:
            continue
        fields = dict(re.findall(r'^[ \t]*(cmd|platform|minos|version)[ \t]+(\S+)[ \t]*$', block, re.MULTILINE))
        if fields.get('cmd') == 'LC_BUILD_VERSION':
            if fields.get('platform', '').lower() not in ('1', 'macos'):
                raise ValueError('Expected a macOS build command')
            versions.append(version_tuple(fields.get('minos')))
        elif fields.get('cmd') == 'LC_VERSION_MIN_MACOSX':
            versions.append(version_tuple(fields.get('version')))
        elif fields.get('cmd', '').startswith('LC_VERSION_MIN_'):
            raise ValueError('Not a macOS deployment command')
    if len(versions) != 1:
        raise ValueError('Expected one macOS deployment target')
    return versions[0]


def rpaths(commands):
    paths = []
    for block in load_commands(commands):
        if not re.search(r'^[ \t]*cmd LC_RPATH[ \t]*$', block, re.MULTILINE):
            continue
        path = re.search(r'^[ \t]*path (.+?) \(offset \d+\)[ \t]*$', block, re.MULTILINE)
        if not path:
            raise ValueError('Malformed LC_RPATH')
        paths.append(path[1])
    return paths


def require_compatible(binary, *, required_rpath=None, exact=False):
    commands = subprocess.check_output(['otool', '-arch', 'arm64', '-l', str(binary)], text=True)
    try:
        actual = deployment_target(commands)
    except ValueError as error:
        raise RuntimeError(f'Cannot verify minimum macOS for {binary}: {error}') from error
    target = version_tuple(MACOS_TARGET)
    if actual > target or (exact and actual != target):
        found = '.'.join(map(str, actual))
        requirement = 'expected' if exact else 'maximum allowed'
        raise RuntimeError(f'{binary} targets macOS {found}, {requirement} {MACOS_TARGET}')
    if required_rpath:
        if '/opt/homebrew' in commands:
            raise RuntimeError(f'Homebrew reference remains in {binary}')
        paths = rpaths(commands)
        if paths.count(required_rpath) != 1 or set(paths) - {required_rpath, '/usr/lib/swift'}:
            raise RuntimeError(f'Unexpected RPATH for {binary}: {paths}')
