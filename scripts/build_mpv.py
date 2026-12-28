#!/usr/bin/env python3
"""Build an isolated, pinned libmpv; never install into or overwrite Homebrew."""
import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request

from locked_cellar import LockedCellar
from macos_target import MACOS_TARGET, require_compatible

ROOT = Path(__file__).resolve().parents[1]
ARCHIVE_SHA = 'ee21092a5ee427353392360929dc64645c54479aefdb5babc5cfbb5fad626209'
PATCHES = {
    'mpv-coreaudio-device-change.patch': '769b218df220738cc1cf9f81cf696c16518c5dfe56a5ef028e33b22536e0e924',
    'mpv-0.41.0-deduplicate-quad-coordinates.patch': '106dd6766887aead29b8cb5e10cec44702d29cf841d5d371c1b82618be9e16c6',
    'mpv-0.41.0-renderer-compatibility.patch': '15f1c7022e15099c22b228e99b95588d21201a32343f3d0cf641baa538ee7d19',
    'mpv-0.41.0-coreaudio-channel-layout.patch': '1c2716062b210322a5af4ac8e0824d58b1250c2331ce8da07d53515fe1bd2bb5',
    'mpv-0.41.0-libmpv-swap-fences.patch': '05ad72178b3abda92584676ded4164c71b18bfcaf4c832157da72aaa151bd011',
    'mpv-0.41.0-hidden-frames.patch': '61b3e6497004afb4872847fbd5f47f595dc5f88b3712c2f0f86b147ca5b65481',
}

def run(*args, **kwargs):
    subprocess.run(args, check=True, **kwargs)

def fresh_source(archive, work):
    if hashlib.sha256(archive.read_bytes()).hexdigest() != ARCHIVE_SHA:
        raise RuntimeError('Unexpected mpv source archive')
    if {name: hashlib.sha256((ROOT / 'patches' / name).read_bytes()).hexdigest() for name in PATCHES} != PATCHES:
        raise RuntimeError('Unexpected pinned mpv patch')
    work.mkdir(parents=True, exist_ok=True)
    source = work / 'mpv-0.41.0'
    if source.exists(): shutil.rmtree(source)
    with tarfile.open(archive) as bundle:
        bundle.extractall(work, filter='data')
    for name in PATCHES:
        with (ROOT / 'patches' / name).open('rb') as data:
            run('patch', '--batch', '-p1', cwd=source, stdin=data)
    return source

@contextmanager
def meson_environment(cellar, work):
    if not cellar:
        yield None
        return
    with tempfile.TemporaryDirectory(dir=work, prefix='pkgconfig-') as overlay:
        paths = [overlay]
        # Some bottles hard-code opt paths even inside the old keg's .pc files.
        opt = re.compile(re.escape(str(cellar.opt)) + r'/([\w@.+-]+)')
        def replace(match):
            return str(cellar.kegs.get(match[1], match[0]))
        for keg in cellar.kegs.values():
            for directory in (keg / 'lib/pkgconfig', keg / 'share/pkgconfig'):
                if not directory.is_dir(): continue
                paths.append(str(directory))
                for pc in directory.glob('*.pc'):
                    original = pc.read_text()
                    pinned = opt.sub(replace, original)
                    if pinned != original:
                        with (Path(overlay) / pc.name).open('x') as output:
                            output.write(pinned)
        if os.environ.get('PKG_CONFIG_PATH'):
            paths.append(os.environ['PKG_CONFIG_PATH'])
        yield dict(os.environ, PKG_CONFIG_PATH=os.pathsep.join(paths))

def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--locked-cellar', action='store_true', help='Prefer verified Cellar kegs from Dependencies.lock.json')
    args = parser.parse_args()
    cellar = LockedCellar(json.loads((ROOT / 'Dependencies.lock.json').read_text())) if args.locked_cellar else None
    os.environ['DEVELOPER_DIR'] = '/Applications/Xcode.app/Contents/Developer'
    # Clang and the final Objective-C link respect this. mpv invokes swiftc itself,
    # so its target triple must also be explicit in Meson's swift-flags below.
    os.environ['MACOSX_DEPLOYMENT_TARGET'] = MACOS_TARGET
    work = ROOT / '.build/mpv-source'
    work.mkdir(parents=True, exist_ok=True)
    archive = work / 'mpv-v0.41.0.tar.gz'
    if not archive.exists():
        urllib.request.urlretrieve('https://github.com/mpv-player/mpv/archive/refs/tags/v0.41.0.tar.gz', archive)
    if hashlib.sha256(archive.read_bytes()).hexdigest() != ARCHIVE_SHA:
        raise RuntimeError('Unexpected mpv source archive')
    patch_hashes = {name: hashlib.sha256((ROOT / 'patches' / name).read_bytes()).hexdigest() for name in PATCHES}
    if patch_hashes != PATCHES:
        raise RuntimeError('Unexpected pinned mpv patch')
    # Re-extract the verified archive every time. Reverse-applicability alone does not
    # establish that unrelated files in a reused source tree are clean.
    source = fresh_source(archive, work)
    environment = ROOT / '.build/mpv-tools'
    meson = environment / 'bin/meson'
    if not meson.exists():
        run('python3', '-m', 'venv', str(environment))
        run(str(environment / 'bin/pip'), 'install', 'meson==1.10.1')
    build = ROOT / '.build/mpv-build'
    if build.exists(): shutil.rmtree(build)
    options = ['-Dbuildtype=release', '-Dlibmpv=true', '-Dcplayer=false', '-Dbuild-date=false',
               '-Dmanpage-build=disabled', '-Dhtml-build=disabled', '-Dvapoursynth=disabled',
               '-Dmacos-cocoa-cb=disabled', '-Dvulkan=disabled',
               f'-Dswift-flags=-target arm64-apple-macosx{MACOS_TARGET}']
    # mpv links the macOS library with the Objective-C driver. Omit the debugger's
    # Swift AST path and mtime at link time, before ld computes the Mach-O UUID.
    options.append("-Dobjc_link_args=['-Wl,-S']")
    setup = ['setup', str(build), str(source), *options]
    with meson_environment(cellar, work) as env:
        run(str(meson), *setup, env=env)
        run(str(meson), 'compile', '-C', str(build), '-j', '8', env=env)
    library = build / 'libmpv.2.dylib'
    run('lipo', '-verify_arch', 'arm64', str(library))
    require_compatible(library, exact=True)
    metadata = {'version': '0.41.0', 'sourceSHA256': ARCHIVE_SHA, 'deduplicatedTextureCoordinates': True,
                'patches': patch_hashes, 'meson': '1.10.1', 'options': options,
                'macOSDeploymentTarget': MACOS_TARGET,
                'librarySHA256': hashlib.sha256(library.read_bytes()).hexdigest()}
    (build / 'MpvBuild.json').write_text(json.dumps(metadata, indent=2) + '\n')
    print(library)

if __name__ == '__main__': main()
