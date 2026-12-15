#!/usr/bin/env python3
"""Translation xlsx writer/reader. Uses only Python standard library."""
from __future__ import annotations
import json
import posixpath
import re
import sys
import zipfile
import xml.etree.ElementTree as ET
from xml.sax.saxutils import escape, quoteattr

NS = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main'
REL = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
PKG = 'http://schemas.openxmlformats.org/package/2006/relationships'
HEADERS = ['模块', 'key', '类型', '中文', '英文', '英文单数', '英文复数']
FIELDS = ['module', 'key', 'mode', 'zh', 'en', 'one', 'other']


def display_width(text: str) -> int:
    """Approximate Excel column width: CJK-ish glyphs count as 2."""
    width = 0
    for ch in text:
        code = ord(ch)
        if code > 0x2E80 or ch in '　【】（）“”‘’…—·':
            width += 2
        else:
            width += 1
    return width


def column_widths(rows: list[list[str]]) -> list[float]:
    """Fit column widths to content so 中文 / 译文不会挤在一起。"""
    if not rows:
        return []
    count = len(rows[0])
    maxes = [0.0] * count
    for row in rows:
        for index, text in enumerate(row):
            line_width = max((display_width(line) for line in str(text).splitlines()), default=0)
            if line_width > maxes[index]:
                maxes[index] = float(line_width)
    widths = []
    for index, value in enumerate(maxes):
        # module / key / mode stay compact; zh / en (+ plural) breathe more.
        if count == 3:
            low, high, pad = (12, 40, 2) if index == 0 else (18, 72, 4)
        elif index <= 2:
            low, high, pad = 10, 36, 2
        else:
            low, high, pad = 18, 72, 4
        widths.append(max(low, min(high, value + pad)))
    return widths


def write_book(data, dst):
    if data.get('format') == 'translation-excel-v1':
        sheets = [(s['name'], [HEADERS] + [[str(row.get(k, '')) for k in FIELDS] for row in s['rows']]) for s in data['sheets']]
    else:  # Existing callers of the original three-column export.
        sheets = [('translations', [['key', '中文', '英文']] + [[key, str(data[key].get('zh') or ''), str(data[key].get('en') or '')] for key in sorted(data)])]
    if not sheets:
        raise ValueError('请至少选择一个有翻译内容的模块')
    strings, lookup, xml_sheets, names = [], {}, [], set()
    cell_count = 0
    for requested, rows in sheets:
        base = re.sub(r'[\\/*?:\[\]]', '_', requested).strip("'")[:31] or 'translations'
        name, suffix = base, 1
        while name.casefold() in names:
            suffix += 1
            name = base[:26] + '_' + str(suffix)
        names.add(name.casefold())
        xml_rows = []
        for i, row in enumerate(rows, 1):
            cells = []
            for j, text in enumerate(row):
                if len(text) > 32767:
                    raise ValueError('译文超过 Excel 单元格长度限制')
                if re.search(r'[\x00-\x08\x0b\x0c\x0e-\x1f]', text):
                    raise ValueError('译文包含 Excel 不支持的控制字符')
                if text not in lookup:
                    lookup[text] = len(strings)
                    strings.append(text)
                cells.append(f'<c r="{chr(65+j)}{i}" t="s" s="{1 if i == 1 else 0}"><v>{lookup[text]}</v></c>')
                cell_count += 1
            xml_rows.append(f'<row r="{i}">{"".join(cells)}</row>')
        width = len(rows[0])
        cols = column_widths(rows)
        col_xml = ''.join(
            f'<col min="{j}" max="{j}" width="{cols[j-1]:.2f}" customWidth="1"/>'
            for j in range(1, width + 1)
        )
        sheet = (f'<worksheet xmlns="{NS}"><sheetViews><sheetView workbookViewId="0"><pane ySplit="1" topLeftCell="A2" activePane="bottomLeft" state="frozen"/></sheetView></sheetViews>'
                 f'<cols>{col_xml}</cols>'
                 f'<sheetData>{"".join(xml_rows)}</sheetData><autoFilter ref="A1:{chr(64+width)}{len(rows)}"/></worksheet>')
        xml_sheets.append((name, sheet))
    relationships = ''.join(f'<Relationship Id="rId{i}" Type="{REL}/worksheet" Target="worksheets/sheet{i}.xml"/>' for i in range(1, len(sheets)+1))
    workbook = f'<workbook xmlns="{NS}" xmlns:r="{REL}"><sheets>' + ''.join(f'<sheet name={quoteattr(name)} sheetId="{i}" r:id="rId{i}"/>' for i, (name, _) in enumerate(xml_sheets, 1)) + '</sheets></workbook>'
    styles = f'<styleSheet xmlns="{NS}"><fonts count="2"><font><sz val="11"/><name val="Calibri"/></font><font><b/><sz val="11"/><name val="Calibri"/></font></fonts><fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills><borders count="1"><border/></borders><cellStyleXfs count="1"><xf/></cellStyleXfs><cellXfs count="2"><xf numFmtId="49" fontId="0" fillId="0" borderId="0" xfId="0" applyNumberFormat="1" applyAlignment="1"><alignment vertical="top" wrapText="1"/></xf><xf numFmtId="49" fontId="1" fillId="0" borderId="0" xfId="0" applyFont="1"/></cellXfs></styleSheet>'
    overrides = [('workbook.xml', 'sheet.main'), ('sharedStrings.xml', 'sharedStrings'), ('styles.xml', 'styles')] + [(f'worksheets/sheet{i}.xml', 'worksheet') for i in range(1, len(sheets)+1)]
    with zipfile.ZipFile(dst, 'w', compression=zipfile.ZIP_DEFLATED) as z:
        z.writestr('[Content_Types].xml', '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types"><Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/><Default Extension="xml" ContentType="application/xml"/>' + ''.join(f'<Override PartName="/xl/{path}" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.{kind}+xml"/>' for path, kind in overrides) + '</Types>')
        z.writestr('_rels/.rels', f'<Relationships xmlns="{PKG}"><Relationship Id="rId1" Type="{REL}/officeDocument" Target="xl/workbook.xml"/></Relationships>')
        z.writestr('xl/workbook.xml', workbook)
        z.writestr('xl/_rels/workbook.xml.rels', f'<Relationships xmlns="{PKG}">{relationships}<Relationship Id="strings" Type="{REL}/sharedStrings" Target="sharedStrings.xml"/><Relationship Id="styles" Type="{REL}/styles" Target="styles.xml"/></Relationships>')
        z.writestr('xl/styles.xml', styles)
        z.writestr('xl/sharedStrings.xml', f'<sst xmlns="{NS}" count="{cell_count}" uniqueCount="{len(strings)}">' + ''.join('<si><t xml:space="preserve">'+escape(text)+'</t></si>' for text in strings) + '</sst>')
        for i, (_, sheet) in enumerate(xml_sheets, 1):
            z.writestr(f'xl/worksheets/sheet{i}.xml', sheet)


def read_book(path):
    with zipfile.ZipFile(path) as z:
        if len(z.infolist()) > 2000 or sum(i.file_size for i in z.infolist()) > 64 * 1024 * 1024:
            raise ValueError('Excel 文件过大')
        def xml(name):
            raw = z.read(name)
            if b'<!DOCTYPE' in raw or b'<!ENTITY' in raw:
                raise ValueError('不支持含外部实体的 XML')
            return ET.fromstring(raw)
        strings = [''.join(node.text or '' for node in si.iter(f'{{{NS}}}t')) for si in xml('xl/sharedStrings.xml')] if 'xl/sharedStrings.xml' in z.namelist() else []
        rels = {r.attrib['Id']: r.attrib for r in xml('xl/_rels/workbook.xml.rels')}
        sheets = xml('xl/workbook.xml').find(f'{{{NS}}}sheets')
        result, seen = [], set()
        if sheets is None or len(sheets) == 0:
            raise ValueError('Excel 没有工作表')
        for sheet in sheets:
            rel = rels[sheet.attrib[f'{{{REL}}}id']]
            if rel.get('TargetMode') == 'External' or not rel.get('Type', '').endswith('/worksheet'):
                raise ValueError('不支持外部或非普通工作表')
            target = rel['Target']
            target = target.lstrip('/') if target.startswith('/') else posixpath.normpath('xl/'+target)
            if not target.startswith('xl/') or '..' in target.split('/'):
                raise ValueError('非法工作表路径')
            rows = xml(target).find(f'{{{NS}}}sheetData')
            if rows is None:
                raise ValueError('工作表缺少数据')
            header = False
            for row in rows:
                values = [''] * len(HEADERS)
                for cell in row:
                    if cell.find(f'{{{NS}}}f') is not None:
                        raise ValueError('不支持公式单元格，请使用纯文本译文')
                    ref = re.fullmatch(r'([A-Z]+)[0-9]+', cell.attrib.get('r', ''))
                    if not ref: raise ValueError('单元格坐标格式错误')
                    col = 0
                    for char in ref[1]: col = col * 26 + ord(char) - 64
                    t, value = cell.attrib.get('t'), cell.findtext(f'{{{NS}}}v', '')
                    if t == 's':
                        index = int(value)
                        if index < 0 or index >= len(strings): raise ValueError('字符串索引错误')
                        value = strings[index]
                    elif t == 'inlineStr':
                        inline = cell.find(f'{{{NS}}}is')
                        value = ''.join(node.text or '' for node in inline.iter(f'{{{NS}}}t')) if inline is not None else ''
                    elif t == 'e': raise ValueError('Excel 包含错误单元格')
                    if col > len(HEADERS):
                        if value: raise ValueError('Excel 含模板之外的数据列')
                    else: values[col-1] = value
                if not any(values): continue
                if not header:
                    if values != HEADERS: raise ValueError('表头不符合导出模板，请使用新版导出的 Excel：'+sheet.attrib['name'])
                    header = True
                    continue
                item = dict(zip(FIELDS, values))
                if not item['key'] or not item['module'] or not item['mode']:
                    raise ValueError('模块、key、类型不能为空')
                if item['key'] in seen: raise ValueError('重复 key：'+item['key'])
                seen.add(item['key'])
                result.append(item)
            if not header: raise ValueError('空工作表或缺少表头：'+sheet.attrib['name'])
        if not result: raise ValueError('Excel 没有翻译条目')
        return {'rows': result}


def main():
    if sys.argv[1] == '--import':
        result = read_book(sys.argv[2])
        with open(sys.argv[3], 'w', encoding='utf-8') as out: json.dump(result, out, ensure_ascii=False)
    else:
        with open(sys.argv[1], encoding='utf-8') as src: data = json.load(src)
        write_book(data, sys.argv[2])

if __name__ == '__main__':
    try: main()
    except Exception as error:
        print(str(error), file=sys.stderr)
        sys.exit(1)
