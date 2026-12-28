"""Regression tests for resumable renderer captures. No GPU or media network required."""
import copy
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import numpy as np

from verify_full_pipeline import digest
from verify_renderer_regressions import run_capture, run_ffmpeg


class RendererCacheTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.out = Path(temp.name)
        self.args = SimpleNamespace(out=self.out, static=self.out / 'source.mp4',
                                    library=self.out / 'libmpv.dylib', fixture=self.out / 'fixture',
                                    evidence=self.out / 'summary.json')
        self.shader = self.out / 'first shader.glsl'
        self.sub = self.out / 'sub.srt'
        self.ffmpeg = self.out / 'ffmpeg'
        for file in (self.args.static, self.args.library, self.args.fixture, self.shader, self.sub, self.ffmpeg):
            file.write_bytes(file.name.encode())
        self.options = ['glsl-shaders=' + str(self.shader), 'sub-files=' + str(self.sub)]

    def render(self, command, *, stdout, **kwargs):
        Path(command[3]).write_bytes(b'PF\n2 1\n-1.0\n' + np.full(6, 0.5, dtype='<f4').tobytes())
        stdout.write('isolation_mask=7\nPROPERTY time-pos=1.5\n'
                     'RENDER frames=2 linkFailures=0 componentType=0x1406 redBits=16 shaderLinks=1\n')

    def capture(self, prior=None):
        return run_capture(self.args, [], {'probe': prior} if prior else {}, 'probe',
                           width=2, height=1, options=self.options)[1]

    def fresh(self):
        with patch('verify_renderer_regressions.subprocess.run', side_effect=self.render):
            return self.capture()

    def test_matching_artifacts_restore_only_recomputed_fields(self):
        result = self.fresh()
        result['rawIdenticalToBaseline'] = True
        with patch('verify_renderer_regressions.subprocess.run') as run:
            again = self.capture(result)
            run.assert_not_called()
        self.assertNotIn('rawIdenticalToBaseline', again)
        self.assertIn('rawIdenticalToBaseline', result)
        self.assertEqual(again['rendererSHA256'], digest(self.args.fixture))

    def test_replaced_inputs_or_outputs_reject_resume(self):
        result = self.fresh()
        for path in (self.args.fixture, self.shader, self.sub, self.args.library, self.args.static,
                     self.out / 'probe.log', self.out / 'probe.pfm'):
            with self.subTest(path=path.name):
                original = path.read_bytes()
                path.write_bytes(original + b'x')
                with self.assertRaises(AssertionError):
                    self.capture(result)
                path.write_bytes(original)

    def test_unbound_cache_and_invented_measurements_are_rejected(self):
        result = self.fresh()
        for key in ('rendererSHA256', 'optionFileSHA256', 'generator'):
            item = dict(result)
            del item[key]
            with self.subTest(missing=key), self.assertRaises(AssertionError):
                self.capture(item)
        changed = copy.deepcopy(result)
        changed['properties']['time-pos'] = '2'
        with self.assertRaises(AssertionError):
            self.capture(changed)

    def test_fresh_run_cannot_pass_using_an_old_frame(self):
        self.fresh()
        with patch('verify_renderer_regressions.subprocess.run'), self.assertRaises(AssertionError):
            self.capture()

    def test_unrelated_cached_case_does_not_skip_generation(self):
        output = self.out / 'odd.mkv'
        output.write_bytes(b'left by interrupted run')
        prefix = {'probe': self.fresh()}
        with patch('verify_renderer_regressions.subprocess.run') as run:
            run_ffmpeg(self.ffmpeg, prefix, {}, '-f', 'lavfi', str(output))
            run.assert_called_once()

    def test_generation_binds_bytes_command_and_executable(self):
        output = self.out / 'alpha.mkv'
        output.write_bytes(b'generated')
        arguments = ['-f', 'lavfi', str(output)]
        records = {}
        with patch('verify_renderer_regressions.subprocess.run') as run:
            run_ffmpeg(self.ffmpeg, {}, records, *arguments)
            run.assert_called_once()
            run.reset_mock()
            old = {'command': ['fixture', 'lib', str(output)], 'generator': records[str(output)],
                   'inputSHA256': digest(output)}
            users = {'alpha-baseline': old}
            run_ffmpeg(self.ffmpeg, users, {}, *arguments)
            with self.assertRaises(AssertionError):
                run_ffmpeg(self.ffmpeg, users, {}, '-t', '7', *arguments)
            for path in (self.ffmpeg, output):
                with self.subTest(path=path.name):
                    before = path.read_bytes()
                    path.write_bytes(before + b'x')
                    with self.assertRaises(AssertionError):
                        run_ffmpeg(self.ffmpeg, users, {}, *arguments)
                    path.write_bytes(before)
            run.assert_not_called()


if __name__ == '__main__':
    unittest.main()
