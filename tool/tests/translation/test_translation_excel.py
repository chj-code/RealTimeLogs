import sys
import tempfile
import unittest
import zipfile
import xml.etree.ElementTree as ET
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[2]))
from export_translation_xlsx import write_book, read_book, NS

class WorkbookTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.path = Path(self.temp.name) / 'translation.xlsx'
        self.rows = [dict(module='account', key='account.name', mode='resolve', zh=' 名称\n<&>🙂 ', en='=literal'), dict(module='material', key='material.count', mode='plural', zh='{{count}} 卷', one='{{count}} spool', other='{{count}} spools')]

    def write(self, split=False):
        sheets = [dict(name='all', rows=self.rows)] if not split else [dict(name=r['module'], rows=[r]) for r in self.rows]
        write_book(dict(format='translation-excel-v1', sheets=sheets), self.path)

    def mutate(self, name, change):
        with zipfile.ZipFile(self.path) as z: data={n:z.read(n) for n in z.namelist()}
        data[name]=change(data[name])
        with zipfile.ZipFile(self.path, 'w') as z:
            for n, value in data.items(): z.writestr(n, value)

    def test_merged_and_split_roundtrip(self):
        for split in [False, True]:
            self.write(split)
            rows=read_book(self.path)['rows']
            self.assertEqual(rows[0]['zh'], self.rows[0]['zh'])
            self.assertEqual(rows[0]['en'], '=literal')
            self.assertEqual(rows[1]['one'], '{{count}} spool')
            self.assertEqual(rows[1]['other'], '{{count}} spools')
            with zipfile.ZipFile(self.path) as z:
                book=ET.fromstring(z.read('xl/workbook.xml'))
                self.assertEqual(len(book.find(f'{{{NS}}}sheets')), 2 if split else 1)

    def test_inline_cells_from_excel_editors(self):
        self.write()
        def change(raw):
            root=ET.fromstring(raw)
            cell=root.find(f'.//{{{NS}}}c[@r="E2"]')
            cell.clear(); cell.attrib.update(r='E2',t='inlineStr')
            ET.SubElement(ET.SubElement(cell,f'{{{NS}}}is'),f'{{{NS}}}t').text='Edited & reviewed'
            return ET.tostring(root)
        self.mutate('xl/worksheets/sheet1.xml',change)
        self.assertEqual(read_book(self.path)['rows'][0]['en'],'Edited & reviewed')

    def test_wrong_header_and_old_template_rejected(self):
        write_book({'a': {'zh':'中','en':'En'}},self.path)
        with self.assertRaisesRegex(ValueError,'表头'): read_book(self.path)

    def test_duplicate_keys_across_sheets_rejected(self):
        self.rows[1]['key']=self.rows[0]['key'];self.write(True)
        with self.assertRaisesRegex(ValueError,'重复 key'): read_book(self.path)

    def test_formula_rejected(self):
        self.write()
        def change(raw):
            root=ET.fromstring(raw)
            cell=root.find(f'.//{{{NS}}}c[@r="E2"]')
            ET.SubElement(cell,f'{{{NS}}}f').text='1+1'
            return ET.tostring(root)
        self.mutate('xl/worksheets/sheet1.xml',change)
        with self.assertRaisesRegex(ValueError,'公式'): read_book(self.path)

    def test_sheet_names_unique_and_valid(self):
        write_book({'format':'translation-excel-v1','sheets':[{'name':n,'rows':[self.rows[0]]} for n in ['a/b','a:b','A_B']]},self.path)
        with zipfile.ZipFile(self.path) as z:
            names=[s.attrib['name'] for s in ET.fromstring(z.read('xl/workbook.xml')).find(f'{{{NS}}}sheets')]
        self.assertEqual(len(set(n.lower() for n in names)),3)
        self.assertTrue(all('/' not in n and ':' not in n for n in names))

    def test_zh_en_column_widths_adapt_to_content(self):
        long_zh = '这是一段比较长的中文文案用来验证列宽自适应效果'
        long_en = 'This is a longer English translation used to verify adaptive column widths'
        write_book({'format':'translation-excel-v1','sheets':[{'name':'account','rows':[
            dict(module='account', key='account.long', mode='resolve', zh=long_zh, en=long_en, one='', other=''),
            dict(module='account', key='account.short', mode='resolve', zh='短', en='Ok', one='', other=''),
        ]}]}, self.path)
        with zipfile.ZipFile(self.path) as z:
            sheet = ET.fromstring(z.read('xl/worksheets/sheet1.xml'))
        cols = sheet.find(f'{{{NS}}}cols')
        widths = [float(col.attrib['width']) for col in list(cols)]
        self.assertGreaterEqual(widths[3], 30)  # 中文
        self.assertGreaterEqual(widths[4], 40)  # 英文
        self.assertLessEqual(widths[3], 72)
        self.assertLessEqual(widths[4], 72)
        self.assertGreater(widths[3], widths[2])  # wider than 类型

if __name__=='__main__': unittest.main()
