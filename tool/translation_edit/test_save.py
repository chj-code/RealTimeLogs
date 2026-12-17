import importlib.util
import json
import os
from pathlib import Path
import shutil
import tempfile
import unittest
import save

APP = Path(os.environ.get('FAC_TEST_APP', '../code/iot-app'))
SDK = str((APP / '.fvm/flutter_sdk').resolve())

class SaveTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        scripts = self.root / 'tool/l10n'
        scripts.mkdir(parents=True)
        for name in ['dart_source.py', 'extract_dart.dart']:
            shutil.copyfile(APP / 'tool/l10n' / name, scripts / name)
        self.path = self.root / 'lib/lang/texts/l10n.dart'
        self.path.parent.mkdir(parents=True)
        self.path.write_text('''class L10n {
  static const common = _Common();
}
class _Common {
  const _Common();
  // Preserve this comment and other methods.
  String get title => L10n.resolve("标题", "Title");
  String count(Object count) => L10n.resolve("共${count}项", "${count} Items");
  String spools(num count) => L10n.plural(count, zh: "${count}卷", one: "${count} Spool", other: "${count} Spools");
}
''', encoding='utf-8')
        self.entries = self.extract()['entries']

    def extract(self):
        spec = importlib.util.spec_from_file_location('fixture_source', self.root/'tool/l10n/dart_source.py')
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        return module.extract(self.root, SDK)

    def change(self, key, values):
        return {'key': key, 'base': self.entries[key], 'values': values}

    def test_plain_multiline_quotes_dollar_empty_english(self):
        text = '标题\n"quoted" \\ path $literal 😀'
        result = save.save(self.root, [self.change('common.title', {'zh': text, 'en': ''})], SDK)
        self.assertEqual(result['entries']['common.title']['zh'], text)
        self.assertEqual(result['entries']['common.title']['en'], '')
        self.assertIn('// Preserve this comment', self.path.read_text())
        self.assertEqual(save.semantic(result['entries']['common.count']), save.semantic(self.entries['common.count']))

    def test_parameters_and_plural(self):
        changes = [self.change('common.count', {'zh':'数量 {{count}}', 'en':'Total {{count}}'}),
            self.change('common.spools', {'zh':'{{count}} 卷', 'one':'One {{count}} spool', 'other':'Many {{count}} spools'})]
        result = save.save(self.root, changes, SDK)
        self.assertEqual(result['entries']['common.count']['templates']['en'], [{'text':'Total '},{'parameter':'count'}])
        self.assertEqual(result['entries']['common.spools']['plural']['one'], 'One ${count} spool')

    def test_autosync_fast_path_skips_extracts_and_writes(self):
        marker = self.root / '.dart_tool' / 'extract_calls.txt'
        marker.parent.mkdir(parents=True, exist_ok=True)
        marker.write_text('0', encoding='utf-8')
        script = self.root / 'tool/l10n/dart_source.py'
        with script.open('a', encoding='utf-8') as stream:
            stream.write(
                "\n_extract = extract\n"
                f"def extract(root, sdk=None, **kwargs):\n"
                f"    path = r'{marker}'\n"
                "    n = int(open(path, encoding='utf-8').read() or '0') + 1\n"
                "    open(path, 'w', encoding='utf-8').write(str(n))\n"
                "    return _extract(root, sdk, **kwargs)\n"
            )
        result = save.save(
            self.root,
            [self.change('common.title', {'zh': '快写', 'en': 'Fast'})],
            SDK,
            baseline=self.entries,
            verify=False,
        )
        self.assertEqual(result['entries']['common.title']['zh'], '快写')
        self.assertEqual(result['entries']['common.title']['en'], 'Fast')
        self.assertIn('快写', self.path.read_text(encoding='utf-8'))
        self.assertEqual(marker.read_text(encoding='utf-8').strip(), '0')

    def test_autosync_preserves_external_edit(self):
        self.path.write_text(self.path.read_text().replace('Items', 'Objects'))
        original = self.path.read_bytes()
        change = self.change('common.count', {'zh': '数量 {{count}}', 'en': 'Total {{count}}'})
        with self.assertRaisesRegex(ValueError, '外部修改'):
            save.save(self.root, [change], SDK, baseline=self.entries, verify=False)
        self.assertEqual(self.path.read_bytes(), original)

    def test_external_same_entry_conflict(self):
        self.path.write_text(self.path.read_text().replace('Title', 'External'))
        original = self.path.read_bytes()
        with self.assertRaisesRegex(ValueError, '外部修改'):
            save.save(self.root, [self.change('common.title', {'zh':'新', 'en':'New'})], SDK)
        self.assertEqual(self.path.read_bytes(), original)

    def test_parameter_change_rejected_before_write(self):
        original = self.path.read_bytes()
        with self.assertRaisesRegex(ValueError, '未知参数'):
            save.save(self.root, [self.change('common.count', {'zh':'{{unknown}}', 'en':'{{unknown}}'})], SDK)
        self.assertEqual(self.path.read_bytes(), original)

    def test_crlf_and_external_unrelated_change_preserved(self):
        text = self.path.read_text().replace('// Preserve', '// Additional\n  // Preserve').replace('\n','\r\n')
        self.path.write_bytes(text.encode())
        save.save(self.root, [self.change('common.title', {'zh':'新', 'en':'New'})], SDK)
        actual = self.path.read_bytes()
        self.assertIn(b'// Additional\r\n', actual)
        self.assertEqual(actual.count(b'\n'), actual.count(b'\r\n'))

    def test_failed_final_validation_rolls_back(self):
        script = self.root/'tool/l10n/dart_source.py'
        with script.open('a') as stream:
            stream.write("\n_extract = extract\ndef extract(root, sdk=None, **kwargs):\n    data = _extract(root, sdk, **kwargs)\n    if data['entries']['common.title']['zh'] == 'FAIL_VALIDATE':\n        raise ValueError('forced validation failure')\n    return data\n")
        original = self.path.read_bytes()
        with self.assertRaisesRegex(ValueError, 'forced validation'):
            save.save(self.root, [self.change('common.title', {'zh':'FAIL_VALIDATE','en':'Fail'})], SDK)
        self.assertEqual(self.path.read_bytes(), original)
        self.assertFalse((self.root/'.dart_tool/fac_translation_edit/pending.json').exists())

class RecoveryTests(unittest.TestCase):
    def test_partial_multifile_save_restores_both_files(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            (root/'a.dart').write_text('new a')
            (root/'b.dart').write_text('old b')
            journal = root/'pending.json'
            journal.write_text(json.dumps({
                'a.dart': {'before':'old a','after':'new a'},
                'b.dart': {'before':'old b','after':'new b'},
            }))
            save.recover(root, journal)
            self.assertEqual((root/'a.dart').read_text(), 'old a')
            self.assertEqual((root/'b.dart').read_text(), 'old b')
            self.assertFalse(journal.exists())

    def test_recovery_never_overwrites_external_edits(self):
        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp).resolve()
            (root/'a.dart').write_text('third party')
            journal = root/'pending.json'
            journal.write_text(json.dumps({'a.dart': {'before':'old','after':'new'}}))
            with self.assertRaisesRegex(ValueError, '外部修改'):
                save.recover(root, journal)
            self.assertEqual((root/'a.dart').read_text(), 'third party')
            self.assertTrue(journal.exists())

if __name__ == '__main__':
    unittest.main()
