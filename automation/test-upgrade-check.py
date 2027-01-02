"""Upgrade report against canned API answers; no network."""
import contextlib
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('upgrade', Path(__file__).with_name('upgrade-check.py'))
upgrade = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upgrade)


def paper(version, status='SUPPORTED'):
    return {'version': {'id': version, 'support': {'status': status}}}


def release(number, games, kind='release', loaders=('paper',)):
    return {'version_number': number, 'game_versions': games, 'version_type': kind, 'loaders': list(loaders)}


GEYSER = 'https://download.geysermc.org/v2/projects/geyser'
ANSWERS = {
    upgrade.PAPER: {'versions': [paper('2.4.1'), paper('2.4', 'UNSUPPORTED'), paper('2.4.1-rc-1'),
                                 paper('2.3'), paper('1.21.9')]},
    upgrade.PAPER + '/2.3/builds': [{'id': 9, 'channel': 'STABLE'}, {'id': 8, 'channel': 'STABLE'}],
    upgrade.PAPER + '/2.4.1/builds': [{'id': 3, 'channel': 'BETA'}],
    'https://api.github.com/repos/ViaVersion/ViaVersion/releases/latest': {'tag_name': '5.2.0'},
    'https://api.github.com/repos/ViaVersion/ViaBackwards/releases/latest': {'tag_name': 'v5.1.0'},
    'https://api.modrinth.com/v2/project/bluemap/version': [
        release('7.0-beta', ['2.3'], kind='beta'), release('6.9-fabric', ['2.3'], loaders=['fabric']),
        release('6.8-paper', ['2.4.1']), release('6.7-paper', ['2.3'])],
    'https://api.modrinth.com/v2/project/freedomchat/version': [release('1.0', ['2.2'])],
    GEYSER: {'versions': ['3.0', '3.1']},
    GEYSER + '/versions/3.1/builds': {'builds': [{'build': 40}, {'build': 41}]},
}
MANIFEST = '''# comment
ViaVersion|x|5.1.0|u|h
ViaBackwards|x|5.1.0|u|h|ViaBackwards.jar
BlueMap|x|6.7-paper|u|h
FreedomChat|x|1.0|u|h
Geyser|x|TODO_VERSION|u|h
OwnPlugin|x|1.2|u|h
'''


class UpgradeTests(unittest.TestCase):
    def setUp(self):
        self.answers = dict(ANSWERS)
        self.addCleanup(setattr, upgrade, 'fetch', upgrade.fetch)
        upgrade.fetch = self.answers.__getitem__
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.manifest = Path(temporary.name) / 'plugins.list'
        self.manifest.write_text(MANIFEST)

    def run_main(self, *arguments):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            status = upgrade.main(list(arguments), {'PLUGIN_MANIFEST': str(self.manifest)})
        return status, out.getvalue(), err.getvalue()

    def line(self, output, name):
        return next(line for line in output.splitlines() if line.split()[0] == name)

    def test_paper_reports_current_and_newer_supported_versions_only(self):
        status, output, _ = self.run_main('2.3')
        self.assertEqual(status, 0)
        self.assertEqual([line for line in output.splitlines() if line.startswith('Paper ')], [
            'Paper 2.3: newest build 9 (STABLE)',
            'Paper 2.4.1: newest build 3 (BETA) - NEWER MINECRAFT VERSION'])

    def test_unsupported_current_version_is_named(self):
        self.assertIn('Paper 2.4: NOT SUPPORTED upstream', self.run_main('2.4')[1])

    def test_plugins(self):
        output = self.run_main('2.3')[1]
        self.assertIn('upstream has 5.2.0', self.line(output, 'ViaVersion'))
        self.assertIn('same version as upstream (v5.1.0)', self.line(output, 'ViaBackwards'))
        self.assertIn('same version as upstream (6.7-paper)', self.line(output, 'BlueMap'))
        self.assertIn('no release lists Minecraft 2.3', self.line(output, 'FreedomChat'))
        self.assertIn('upstream has 3.1 build 41', self.line(output, 'Geyser'))
        self.assertIn('no upstream check', self.line(output, 'OwnPlugin'))

    def test_failed_query_is_reported_and_the_rest_still_runs(self):
        del self.answers[upgrade.PAPER]
        del self.answers['https://api.modrinth.com/v2/project/bluemap/version']
        status, output, _ = self.run_main('2.3')
        self.assertEqual(status, 1)
        self.assertIn('Paper: CHECK FAILED', output)
        self.assertIn('CHECK FAILED', self.line(output, 'BlueMap'))
        self.assertIn('upstream has 3.1', self.line(output, 'Geyser'))

    def test_bad_input_is_refused(self):
        self.assertEqual(self.run_main()[0], 2)
        self.assertEqual(self.run_main('latest')[0], 2)
        self.manifest.write_text('broken line\n')
        self.assertIn('plugins.list:1: malformed', self.run_main('2.3')[2])
        self.manifest.unlink()
        self.assertEqual(self.run_main('2.3')[0], 2)


if __name__ == '__main__':
    unittest.main()
