"""Browser tests for workbook annotations. Optional: --workbook /path/to/project/docs/埋点文档.xlsx"""
import argparse
import html
import json
from pathlib import Path
import re
import subprocess
import tempfile
import zipfile

root = Path(__file__).resolve().parents[3]
parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--workbook')
args = parser.parse_args()
files = {
 'xl/workbook.xml':'<workbook xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships"><sheets><sheet name="业务埋点参数定义" r:id="s1"/><sheet name="清单外-补充埋点" r:id="s2"/><sheet name="事件汇总" r:id="s3"/></sheets></workbook>',
 'xl/_rels/workbook.xml.rels':'<Relationships><Relationship Id="s1" Target="worksheets/sheet1.xml"/><Relationship Id="s2" Target="worksheets/sheet2.xml"/><Relationship Id="s3" Target="worksheets/sheet3.xml"/></Relationships>',
 'xl/worksheets/sheet1.xml':'<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>事件名称</t></is></c><c r="B1" t="inlineStr"><is><t>埋点内容</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>ui_click / login</t></is></c><c r="B2" t="inlineStr"><is><t>场景 A</t></is></c></row><row r="3"><c r="A3" t="inlineStr"><is><t>ui_click</t></is></c><c r="B3" t="inlineStr"><is><t>场景 B</t></is></c></row></sheetData></worksheet>',
 'xl/worksheets/sheet2.xml':'<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>事件名称</t></is></c><c r="B1" t="inlineStr"><is><t>埋点内容</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>ui_click</t></is></c><c r="B2" t="inlineStr"><is><t>补充场景</t></is></c></row></sheetData></worksheet>',
 'xl/worksheets/sheet3.xml':'<worksheet><sheetData><row r="1"><c r="A1" t="inlineStr"><is><t>事件名</t></is></c><c r="B1" t="inlineStr"><is><t>说明</t></is></c></row><row r="2"><c r="A2" t="inlineStr"><is><t>ui_click</t></is></c><c r="B2" t="inlineStr"><is><t>补充说明</t></is></c></row></sheetData></worksheet>'
}
actual = None
if args.workbook:
 with zipfile.ZipFile(args.workbook) as z:
  actual = {n:z.read(n).decode('utf-8') for n in z.namelist() if n.startswith('xl/') and n.endswith(('.xml','.rels'))}
checks = r'''
(async()=>{
 const ok=(value,message)=>{if(!value)throw Error(message)};
 const fixture=validateAnalyticsDocument(parseAnalyticsWorkbook(FIXTURE,'测试.xlsx'));
 ok(fixture.rows.filter(r=>r.kind==='scenario').length===3,'第2/3表场景读取');
 ok(fixture.rows.some(r=>r.kind==='scenario'&&r.keys.includes('login')),'多事件拆分');
 ok(fixture.rows.some(r=>r.kind==='event'),'事件汇总仅作补充仍可解析');
 const scenario0=fixture.rows.find(r=>r.kind==='scenario');
 Object.assign(scenario0.fields, {'模块':'设备','事件类型':'click','说明':'<img src=x onerror=alert(1)>\n第二行','参数示例(JSON)':'DO_NOT_SHOW_JSON','当前RGB完整报文示例（含公共默认）':'DO_NOT_SHOW_PAYLOAD','首次创建时间':'2026-10-22','最后变更时间':'2026-12-09'});
 const clickScenes=fixture.rows.filter(r=>r.kind==='scenario'&&r.keys.includes('ui_click'));
 clickScenes[0].fields['场景参数 / 条件（JSON）']=JSON.stringify({action:'device_bind'});
 clickScenes[1].fields['场景参数 / 条件（JSON）']=JSON.stringify({action:'device_bind'});
 fixture.rows.push({...clickScenes[1],fields:{'埋点内容':'UNRELATED_ACTION','场景参数 / 条件（JSON）':JSON.stringify({action:'account_logout'})}});
 analyticsDocument=fixture;
 const e=toEntry({id:1,time:'2026-12-09T12:00:00',type:'analytics',message:'ui_click',data:JSON.stringify({event:'ui_click',action:'device_bind'})},{name:'test',label:'Test'});
 let queries=0;const originalQuery=queryAnalyticsDocumentation;
 queryAnalyticsDocumentation=(entry)=>{queries++;return originalQuery(entry)};
 S.sel=e;renderDetail();
 ok(queries===0,'普通详情渲染不查询文档');
 selectEntry(e,false);
 ok(queries===1,'选中埋点才查询');
 for(let i=0;i<100;i++){analyticsRowHtml(e,0);renderDetail()}
 ok(queries===1,'列表及详情重复刷新不查询');
 selectEntry(e,false);ok(queries===1,'重复选择复用当前结果');
 const doc=document.querySelector('.analytics-document');
 ok(doc&&doc.textContent.includes('相关场景（2）'),'同名场景不覆盖');
 ok(!doc.querySelector('img')&&doc.textContent.includes('<img'),'文档按纯文本展示');
 const headers=[...document.querySelectorAll('#detailBody .bt')].map(n=>n.textContent);
 ok(headers.indexOf('埋点文档说明')===headers.indexOf('原始参数')+1,'说明紧跟原始参数');
 ok(doc.textContent.includes('第 2 行'),'保留来源行');
 ok(!doc.textContent.includes('UNRELATED_ACTION'),'ui_click 排除其他 action');
 ok([...doc.querySelectorAll('.analytics-doc-row')].some(n=>n.open),'匹配场景默认展开');
 const clickHtml=data=>originalQuery(toEntry({id:9,time:'2026-12-09T12:00:00',type:'analytics',message:'ui_click',data:JSON.stringify(data)},{name:'test',label:'Test'}));
 // Direct calls here only exercise query rules, not the selection-query counter.
 const missing=clickHtml({event:'ui_click'});ok(missing.includes('未携带 action')&&!missing.includes('相关场景（'),'缺少 action 不回退全部场景');
 const unknown=clickHtml({event:'ui_click',action:'unknown'});ok(unknown.includes('未找到此 action')&&!unknown.includes('相关场景（'),'未知 action 不回退全部场景');

 ok(!doc.textContent.includes('DO_NOT_SHOW_'),'隐藏 JSON 与报文示例');
 const metadata=doc.querySelector('.analytics-doc-row .analytics-doc-meta');
 ok(metadata.textContent.includes('ui_click')&&metadata.textContent.includes('设备')&&metadata.textContent.includes('click'),'事件名模块类型集中展示');
 const dates=doc.querySelector('.analytics-doc-dates');
 ok(dates.textContent.includes('2026-10-22')&&dates.textContent.includes('2026-12-09'),'创建与更新时间集中展示');
 ok(analyticsEventKeys(fixture).has('login')&&analyticsEventKeys(fixture).has('ui_click'),'事件名目录取自第2/3表');

 const raw=e.data;analyticsDocumentationHtml(e);ok(e.data===raw,'不改变原始日志');
 let saved=fixture;
 window.flutter_inappwebview={callHandler:async(_,r)=>r.action==='load'?{document:saved}:r.action==='save'?(saved=r.document,{ok:true}):r.action==='import'?{name:'bad.xlsx',files:{}}:{ok:true}};
 analyticsDocument=null;await restoreAnalyticsDocument();ok(analyticsDocument.name==='测试.xlsx','恢复文档');
 await importAnalyticsDocument();ok(analyticsDocument.name==='测试.xlsx'&&saved.name==='测试.xlsx','错误导入保留旧快照');
 if(ACTUAL){const real=validateAnalyticsDocument(parseAnalyticsWorkbook(ACTUAL,'埋点文档.xlsx'));ok(analyticsEventKeys(real).has('login'),'真实表事件名来自第2/3表');ok(real.rows.some(r=>r.kind==='scenario'&&r.keys.includes('login')),'真实表场景关联');ok(real.rows.some(r=>r.kind==='parameter'&&r.keys.includes('page_name')),'真实表公共参数');analyticsDocument=real;renderDetail();ok(queries===1,'更新文档后等待选中才查询');selectEntry(e,false);const out=analyticsDocumentationHtml(e);ok(out.includes('业务埋点参数定义')&&out.includes('清单外-补充埋点'),'真实表关联场景');}
 document.body.dataset.testResult='PASS 按选择查询、刷新不查询、单项缓存、XLSX解析、多事件与同名场景、来源、安全文本、显示顺序、重启恢复、失败保留'+(ACTUAL?'、项目实际埋点表':'');
})().catch(e=>document.body.dataset.testResult='FAIL '+e.message);
'''
source=(root/'assets/viewer/index.html').read_text().replace('/* ANALYTICS_DOCUMENT */',(root/'assets/viewer/analytics_document.js').read_text())
data='const FIXTURE='+json.dumps(files,ensure_ascii=False)+';const ACTUAL='+json.dumps(actual,ensure_ascii=False)+';'
source=source.replace('</body>','<script>'+data.replace('</','<\\/')+checks+'</script></body>')
with tempfile.TemporaryDirectory(prefix='analytics-doc-browser-') as temp:
 target=Path(temp)/'test.html';target.write_text(source)
 result=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+str(Path(temp)/'profile'),'--virtual-time-budget=4000','--dump-dom',target.as_uri()],capture_output=True,text=True,timeout=40)
 match=re.search(r'data-test-result="([^"]*)"',result.stdout)
 report=html.unescape(match.group(1)) if match else 'FAIL 浏览器未返回验证结果'
 print(report)
 if result.returncode or not report.startswith('PASS '):raise SystemExit(1)
