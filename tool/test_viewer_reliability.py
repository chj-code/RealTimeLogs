from pathlib import Path
import tempfile,subprocess,re,html
root=Path(__file__).resolve().parents[1]
checks=r'''<script>
(async()=>{
const ok=(x,msg)=>{if(!x)throw Error(msg)};
const entry={id:1,time:'2026-12-09T12:00:00',type:'analytics',message:'ui_click',data:'{"event":"ui_click"}'};
liveFrame({session:'probe',entries:[entry]});ok(LIVE.timer&&LIVE.pending.length===1,'建立待刷新日志');
S.all=[];S.runs=[];liveReset();await new Promise(r=>setTimeout(r,300));ok(S.all.length===0&&LIVE.pending.length===0&&LIVE.timer===0,'清空取消待执行刷新');
liveFrame({session:'probe2',entries:[entry]});liveFlush();
S.f.types=new Set(['analytics']);S.eventFilter=new Set(['ui_click']);refresh();
S.f.types=new Set(['app']);refresh();S.f.types=new Set(['analytics']);refresh();ok(S.eventFilter.has('ui_click'),'事件勾选切换保留');
S.all=[];S.runs=[];liveReset();refresh();ok(S.eventFacets.get('ui_click')===0,'清空计数归零');
S.qInput='unapplied';S.f.q='applied';renderSide();document.getElementById('rx').checked=true;document.getElementById('rx').dispatchEvent(new Event('change',{bubbles:true}));ok(S.f.q==='applied'&&S.qInput==='unapplied','正则不应用草稿');
let read=false;await importFiles([{name:'oversize.log',size:65*1024*1024,text:async()=>{read=true;return ''}}]);ok(!read,'大文件必须在读取前拒绝');
await importFiles([{name:'unreadable',size:1,text:async()=>{throw Error('read failed')}},{name:'valid.jsonl',size:100,text:async()=>JSON.stringify(entry)}]);ok(S.imports.some(b=>b.name==='valid.jsonl'),'读取失败不阻止后续文件');
ok(window.__ensureMirrorTab('probe','Mirror'),'创建待显示镜像标签');ok(window.__appendMirrorEntries('probe','s',[entry])===true,'写入成功返回true');window.__appendMirrorEntries('probe','s',[entry]);ok(S.imports.find(b=>b.id==='mir-probe').entries.length===1,'重试按id去重');closeImport('mir-probe');ok(!window.__ensureMirrorTab('probe','Mirror'),'关闭标签后不得自动复活');ok(window.__appendMirrorEntries('probe','s',[entry])===false,'未显示不得确认成功');
document.body.dataset.testResult='PASS 清空定时器、事件筛选保留、计数归零、正则草稿；导入大小限制、失败隔离、镜像写入确认和关闭不复活';
})().catch(e=>document.body.dataset.testResult='FAIL '+e.message);
</script>'''
source=(root/'assets/viewer/index.html').read_text().replace('/* ANALYTICS_DOCUMENT */',(root/'assets/viewer/analytics_document.js').read_text()).replace('</body>',checks+'</body>')
with tempfile.TemporaryDirectory() as temp:
 p=Path(temp)/'a.html';p.write_text(source)
 r=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+temp+'/profile','--virtual-time-budget=4000','--dump-dom',p.as_uri()],capture_output=True,text=True,timeout=40)
 m=re.search(r'data-test-result="([^"]*)"',r.stdout);report=html.unescape(m.group(1)) if m else 'FAIL missing result'; print(report)
 if r.returncode or not report.startswith('PASS '):raise SystemExit(1)
