"""Select verified Homebrew kegs without changing the active Homebrew links."""
import hashlib
from pathlib import Path


class LockedCellar:
    def __init__(self, lock, prefix=Path('/opt/homebrew')):
        self.opt = prefix / 'opt'
        self.cellar = prefix / 'Cellar'
        self.kegs = {}
        self.libraries = set()
        for item in lock['libraries']:
            if item['source'] == '.build/mpv-build/libmpv.2.dylib':
                continue
            path = self._verify(item)
            if path in self.libraries:
                raise RuntimeError(f'Duplicate locked library: {path}')
            self.libraries.add(path)
        self.ffmpeg = self._verify(lock['ffmpegExecutable'])

    def _verify(self, item):
        path = Path(item['source'])
        if not path.is_relative_to(self.cellar) or path.resolve() != path or not path.is_file():
            raise RuntimeError(f'Expected canonical Cellar input: {path}')
        parts = path.relative_to(self.cellar).parts
        if len(parts) < 3:
            raise RuntimeError(f'Expected a file inside a versioned keg: {path}')
        formula, version = parts[:2]
        keg = self.cellar / formula / version
        if self.kegs.setdefault(formula, keg) != keg:
            raise RuntimeError(f'Conflicting locked kegs for {formula}')
        if item.get('formula', formula) != formula or item.get('version', version) != version:
            raise RuntimeError(f'Inconsistent locked keg metadata: {path}')
        if hashlib.sha256(path.read_bytes()).hexdigest() != item['sha256']:
            raise RuntimeError(f'Cellar input SHA mismatch: {path}')
        return path

    def resolve(self, path, *, search=False):
        # Map the formula before following any symlink, including a dylib's ABI alias.
        if path.is_relative_to(self.opt):
            parts = path.relative_to(self.opt).parts
            if not parts or parts[0] not in self.kegs or '..' in parts:
                raise RuntimeError(f'Unexpected Homebrew opt dependency: {path}')
            path = self.kegs[parts[0]].joinpath(*parts[1:])
        if search and not path.exists():
            return None
        resolved = path.resolve()
        if path.is_relative_to(self.cellar):
            parts = path.relative_to(self.cellar).parts
            if len(parts) < 3 or not resolved.is_relative_to(self.cellar.joinpath(*parts[:2])):
                raise RuntimeError(f'Dependency escapes locked keg: {path}')
        if resolved.is_relative_to(self.cellar) and resolved not in self.libraries:
            raise RuntimeError(f'Unlisted Cellar dependency: {path}')
        return resolved
