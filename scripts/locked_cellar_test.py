"""Exercise the opt-in Cellar mode without building or changing Homebrew."""
import contextlib
import io
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import bundle
from build_mpv import meson_environment
from locked_cellar import LockedCellar


class LockedCellarTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(dir=Path(__file__).resolve().parent)
        self.addCleanup(tmp.cleanup)
        self.prefix = Path(tmp.name)
        self.old = self.prefix / 'Cellar/ffmpeg/1'
        self.new = self.prefix / 'Cellar/ffmpeg/2'
        self.opt = self.prefix / 'opt/ffmpeg'
        self.opt.parent.mkdir()
        self.opt.symlink_to(self.new)
        for keg in (self.old, self.new):
            (keg / 'lib').mkdir(parents=True)
            (keg / 'bin').mkdir()
            (keg / 'bin/ffmpeg').write_text('ffmpeg')
            (keg / 'lib/libtest.1.2.dylib').write_text(keg.name)
            (keg / 'lib/libtest.1.dylib').symlink_to('libtest.1.2.dylib')
        self.library = self.old / 'lib/libtest.1.2.dylib'
        self.dep = str(self.opt / 'lib/libtest.1.dylib')
        self.lock = {'ffmpegExecutable': self.entry(self.old / 'bin/ffmpeg'),
                     'libraries': [self.entry(self.library)]}
        self.cellar = LockedCellar(self.lock, self.prefix)

    @staticmethod
    def entry(path):
        return {'source': str(path), 'sha256': bundle.sha256(path)}

    def test_opt_maps_before_abi_symlink_and_closure_uses_same_source(self):
        ffmpeg = self.cellar.ffmpeg
        self.assertEqual(bundle.resolve(self.dep, ffmpeg, ffmpeg), self.new / self.library.relative_to(self.old))
        for dep in (self.dep, str(self.old / 'lib/libtest.1.dylib'), '@loader_path/../lib/libtest.1.dylib'):
            self.assertEqual(bundle.resolve(dep, ffmpeg, ffmpeg, self.cellar), self.library)
        with patch.object(bundle, 'links', return_value=[self.dep, '/usr/lib/libSystem.B.dylib']):
            closure = bundle.input_closure(ffmpeg, ffmpeg, self.cellar)
        self.assertEqual(set(closure), {ffmpeg, self.library})
        self.assertEqual(closure[self.library]['sha256'], self.lock['libraries'][0]['sha256'])

    def test_rpath_uses_mapped_search_paths_only(self):
        ffmpeg = self.cellar.ffmpeg
        rpath = f'cmd LC_RPATH\ncmdsize 64\npath {self.opt}/lib (offset 12)'
        with patch.object(bundle, 'run', return_value=rpath):
            self.assertEqual(bundle.resolve('@rpath/libtest.1.dylib', ffmpeg, ffmpeg, self.cellar), self.library)
        with patch.object(bundle, 'run', return_value=''), self.assertRaisesRegex(RuntimeError, 'Unresolved'):
            bundle.resolve('@rpath/libtest.1.dylib', ffmpeg, ffmpeg, self.cellar)

    def test_rejects_wrong_formula_version_traversal_and_escaping_symlink(self):
        escape = self.old / 'lib/escape.dylib'
        escape.symlink_to(self.new / 'lib/libtest.1.2.dylib')
        for dep in (self.prefix / 'opt/unknown/lib/libtest.1.dylib', self.new / 'lib/libtest.1.dylib',
                    self.opt / '../ffmpeg/lib/libtest.1.dylib', self.opt / 'lib/escape.dylib',
                    self.opt / 'lib/not-locked.dylib'):
            with self.subTest(dep=dep), self.assertRaises(RuntimeError):
                self.cellar.resolve(dep)

    def test_rejects_hash_drift_in_library_and_executable(self):
        for path in (self.library, self.cellar.ffmpeg):
            original = path.read_bytes()
            path.write_bytes(b'changed')
            with self.subTest(path=path), self.assertRaisesRegex(RuntimeError, 'SHA mismatch'):
                LockedCellar(self.lock, self.prefix)
            path.write_bytes(original)

    def test_rejects_conflicting_kegs_and_noncanonical_sources(self):
        for path in (self.new / 'lib/libtest.1.2.dylib', self.old / 'lib/libtest.1.dylib', self.library):
            lock = dict(self.lock, libraries=[*self.lock['libraries'], self.entry(path)])
            with self.subTest(path=path), self.assertRaises(RuntimeError):
                LockedCellar(lock, self.prefix)

    def test_cli_defaults_explicit_ffmpeg_and_update_lock(self):
        for argv in ([], ['--update-lock']):
            args = bundle.parse_args(argv)
            self.assertFalse(args.locked_cellar)
            self.assertEqual(bundle.ffmpeg_path(args.ffmpeg, None), Path('/opt/homebrew/bin/ffmpeg').resolve())
        args = bundle.parse_args(['--locked-cellar'])
        self.assertEqual(bundle.ffmpeg_path(args.ffmpeg, self.cellar), self.cellar.ffmpeg)
        self.assertEqual(bundle.ffmpeg_path(str(self.cellar.ffmpeg), self.cellar), self.cellar.ffmpeg)
        args = bundle.parse_args(['--locked-cellar', '--ffmpeg', str(self.opt / 'bin/ffmpeg')])
        with self.assertRaisesRegex(RuntimeError, 'FFmpeg executable'):
            bundle.ffmpeg_path(args.ffmpeg, self.cellar)
        with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as error:
            bundle.parse_args(['--update-lock', '--locked-cellar'])
        self.assertEqual(error.exception.code, 2)

    def test_pkg_config_precedence_relocation_and_cleanup(self):
        lib = self.old / 'lib/pkgconfig'
        share = self.old / 'share/pkgconfig'
        lib.mkdir()
        share.mkdir(parents=True)
        pc = lib / 'test.pc'
        original = f'prefix={self.opt}\nLibs: -L{self.opt}/lib -ltest\n'
        pc.write_text(original)
        with patch.dict(os.environ, PKG_CONFIG_PATH='inherited'):
            with meson_environment(None, self.prefix) as env:
                self.assertIsNone(env)
            with meson_environment(self.cellar, self.prefix) as env:
                overlay, *rest = env['PKG_CONFIG_PATH'].split(os.pathsep)
                self.assertEqual(rest, [str(lib), str(share), 'inherited'])
                self.assertEqual((Path(overlay) / pc.name).read_text(), original.replace(str(self.opt), str(self.old)))
                self.assertEqual(os.environ['PKG_CONFIG_PATH'], 'inherited')
            self.assertFalse(Path(overlay).exists())
            self.assertEqual(pc.read_text(), original)


if __name__ == '__main__':
    unittest.main()
