"""Exercise Mach-O target checks without requiring Xcode or a running player."""
import unittest
from unittest.mock import patch

from macos_target import (EXECUTABLE_RPATH, LIBRARY_RPATH, MACOS_TARGET, deployment_target,
                          require_compatible, rpaths, version_tuple)


def build(version, platform='1'):
    return f'''Load command 4
      cmd LC_BUILD_VERSION
  cmdsize 32
 platform {platform}
    minos {version}
      sdk 27.3
   ntools 1
     tool LD
  version 27200.0
'''


def lookup(path):
    return f'Load command 7\n      cmd LC_RPATH\n  cmdsize 72\n     path {path} (offset 12)\n'


class MacOSTargetTests(unittest.TestCase):
    def test_compare_deployment_with_sdk_and_tool_versions_present(self):
        self.assertEqual(deployment_target(build('27.0', 'macos')), (27, 0, 0))
        self.assertEqual(deployment_target(build('27.0.1')), (27, 0, 1))
        self.assertLess(version_tuple('26.12.2'), version_tuple(MACOS_TARGET))
        self.assertLess(version_tuple('27.2'), version_tuple('27.10'))
        self.assertEqual(version_tuple('27'), version_tuple('27.0.0'))

    def test_legacy_macos_and_rejection_of_missing_or_unrelated_platform(self):
        self.assertEqual(deployment_target('cmd LC_VERSION_MIN_MACOSX\nversion 11.0\nsdk 13.1'), (11, 0, 0))
        for text in ('', build('27.0', '2'), 'cmd LC_VERSION_MIN_IPHONEOS\nversion 16.0',
                     build('27.0') + build('27.0'), build('unknown'), build('27.x'),
                     build('27.0').replace('minos', 'sdk')):
            with self.subTest(text=text), self.assertRaises(ValueError):
                deployment_target(text)

    @patch('macos_target.subprocess.check_output')
    def test_reject_newer_dependency_before_shipping(self, run):
        run.return_value = build('27.2')
        with self.assertRaisesRegex(RuntimeError, '27.2'):
            require_compatible('libmpv')
        run.return_value = build('26.0')
        require_compatible('other')
        with self.assertRaises(RuntimeError):
            require_compatible('libmpv', exact=True)
        run.return_value = build(MACOS_TARGET)
        require_compatible('libmpv', exact=True)
        run.assert_called_with(['otool', '-arch', 'arm64', '-l', 'libmpv'], text=True)

    @patch('macos_target.subprocess.check_output')
    def test_only_runtime_search_paths_survive(self, run):
        for required in (LIBRARY_RPATH, EXECUTABLE_RPATH):
            valid = build('26.0') + lookup('/usr/lib/swift') + lookup(required)
            run.return_value = valid
            require_compatible('test', required_rpath=required)
            for other in ('/Applications/Xcode.app/Contents/Toolchains/Swift Libraries',
                          '/opt/homebrew/lib', '@loader_path/../../../../lib', required):
                run.return_value = valid + lookup(other)
                with self.subTest(required=required, path=other), self.assertRaises(RuntimeError):
                    require_compatible('test', required_rpath=required)
            run.return_value = build('27.0')
            with self.assertRaises(RuntimeError):
                require_compatible('test', required_rpath=required)
        with self.assertRaises(ValueError):
            rpaths('cmd LC_RPATH\n  cmdsize 72')


if __name__ == '__main__':
    unittest.main()
