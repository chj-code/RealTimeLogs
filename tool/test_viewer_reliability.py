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
S.qInput='unapplied';S.f.q='applied';renderSide();document.querySelector('[data-act="qMode"][data-v="exact"]').click();ok(S.f.q==='applied'&&S.qInput==='unapplied','匹配模式不应用草稿');
let read=false;await importFiles([{name:'oversize.log',size:65*1024*1024,text:async()=>{read=true;return ''}}]);ok(!read,'大文件必须在读取前拒绝');
await importFiles([{name:'unreadable',size:1,text:async()=>{throw Error('read failed')}},{name:'valid.jsonl',size:100,text:async()=>JSON.stringify(entry)}]);ok(S.imports.some(b=>b.name==='valid.jsonl'),'读取失败不阻止后续文件');
ok(window.__ensureMirrorTab('probe','Mirror'),'创建待显示镜像标签');ok(window.__appendMirrorEntries('probe','s',[entry])===true,'写入成功返回true');window.__appendMirrorEntries('probe','s',[entry]);ok(S.imports.find(b=>b.id==='mir-probe').entries.length===1,'重试按id去重');closeImport('mir-probe');ok(!window.__ensureMirrorTab('probe','Mirror'),'关闭标签后不得自动复活');ok(window.__appendMirrorEntries('probe','s',[entry])===false,'未显示不得确认成功');

S.all=[];S.runs=[];liveReset();S.source='live';clearFilters();
const make=(id,second)=>({...entry,id,time:`2026-12-09T12:00:${String(second).padStart(2,'0')}`});
liveFrame({session:'order',entries:[make(2,2),make(1,1)]});liveFlush();const orderedArray=S.all;
liveFrame({session:'order',entries:[make(3,3)]});liveFlush();ok(S.all===orderedArray,'顺序日志直接追加不复制旧缓存');
liveFrame({session:'order',entries:[make(0,0)]});liveFlush();ok(S.all.map(e=>e.id).join(',')==='0,1,2,3','乱序日志排序正确');ok(S.all.every((e,i)=>e.i===i),'日志索引正确');
liveFrame({session:'order',entries:[{...make(2,2),message:'response'}]});liveFlush();ok(S.all.length===4&&S.all[2].message==='response','HTTP同id更新不增行');
window.__ensureMirrorTab('batch','Batch');let draws=0;const originalRender=renderAll;renderAll=(...args)=>{draws++;return originalRender(...args)};
for(let i=0;i<20;i++)window.__appendMirrorEntries('batch','mirror',[make(i,i)]);
ok(draws===0,'镜像接收不逐帧重绘');await new Promise(r=>setTimeout(r,250));ok(draws===1,'镜像多帧合并一次重绘');
const beforeDraws=draws;liveFrame({session:'order',entries:[make(4,4)]});liveFlush();ok(draws===beforeDraws,'查看镜像时后台实时日志不重绘当前列表');
window.__appendMirrorEntries('batch','mirror',[make(21,21)]);closeImport('mir-batch');await new Promise(r=>setTimeout(r,250));ok(!S.imports.some(b=>b.id==='mir-batch'),'关闭镜像后延迟刷新不复活');renderAll=originalRender;

S.source='live'; S.runs=[]; S.all=[]; liveReset(); clearFilters();
let models, selected;
window.flutter_inappwebview={callHandler:async(name,...args)=>{if(name==='facLogModels') [models,selected]=args;}};
const pixel={session:'first',model:'Pixel 8',name:'手机',ip:'10.0.0.1'};
const other={session:'third',model:'iPhone',name:'手机',ip:'10.0.0.2'};
window.liveDevices([pixel,other]);
for(const session of ['first','third'])liveFrame({session,entries:[make(1,1)]});
liveFlush();
window.toggleLogModel('Pixel 8');
ok(S.view.length===1&&S.view[0].run==='first','按型号过滤');
window.liveDevices([other]);
liveFrame({session:'second',entries:[make(1,2)]});liveFlush();
window.liveDevices([{...pixel,session:'second'},other]);
ok(models.length===2&&selected.join()==='Pixel 8','重启后保留型号选择，同型号仅一个选项');
ok(S.view.map(e=>e.run).join()==='first,second','同型号跨重启包含新旧日志链，先收日志后收型号可补齐');
const chains=[...document.querySelectorAll('.flist[data-f="devices"] .fitem')];
ok(chains.length===2&&chains[0].innerText!==chains[1].innerText,'同设备的日志链可区分，隐藏其他型号的链');
chains[0].click();ok(S.view.length===1,'按日志链进一步筛选');
window.toggleLogModel('iPhone');ok(S.view.length===3,'多选型号时清除原来的单链限制');
window.toggleLogModel('Pixel 8');ok(S.view.length===1&&S.view[0].run==='third','仅保留另一型号');
resetAll();ok(!selected.length&&S.view.length===3,'清除全部同步取消型号');
window.toggleLogModel('Pixel 8');
document.querySelector('[data-act="source"][data-v="'+S.imports[0].id+'"]').click();
ok(S.view.length===1&&!models.length,'导入日志不受型号限制');
document.querySelector('[data-act="source"][data-v="live"]').click();
ok(S.view.length===2&&selected.join()==='Pixel 8','切回实时日志恢复型号');
logBytes=LOG_MAX_BYTES+1;
trimLogs();refresh();
ok(!S.logDevices.has('first')&&S.view.length===1&&S.view[0].run==='second','淘汰旧日志链，保留同型号新链');
window.confirm=()=>true;document.getElementById('btnClear').click();
ok(!selected.length&&S.facetCounts.devices.size===2&&!S.facetCounts.devices.has('first'),'清空时仅保留当前连接');
S.source='live';S.tab='logs';S.sort='asc';U.logMode='list';clearFilters();liveReset();
S.all=[];S.runs=[];S.follow=true;
const incoming=(...entries)=>{liveFrame({session:'feed',entries});liveFlush();};
const latest=()=>document.querySelector('#spacer .is-latest');
const box=document.querySelector('#listBox'),chk=document.querySelector('#followChk');
chk.checked=true;
incoming(make(1,1),make(2,2));
ok(latest()?.dataset.i==='1'&&latest().classList.contains('fresh')&&document.querySelectorAll('#spacer .is-latest').length===1,'只高亮本批最新日志');
const tick=arrivalAt;
incoming({...make(2,2),message:'updated'},make(0,0));
ok(arrivalAt===tick&&latest()?.dataset.i==='2','同 ID 更新和乱序补发不重播');
await new Promise(r=>setTimeout(r,300));vlRender();
ok(latest()&&!latest().classList.contains('fresh'),'动画结束后保持静态高亮');
selectEntry(S.view[0],false);extendSelection(S.view[1],true);
ok(window.__facEdit('copy')===rowsText(S.view.slice(0,2)),'Windows 多选复制使用列表顺序');
const field=document.createElement('textarea');document.body.appendChild(field);field.value='abcdef';field.focus();field.setSelectionRange(1,4);
ok(window.__facEdit('copy')==='bcd','选中文字优先');
window.__facEdit('paste','日志');ok(field.value==='a日志ef','粘贴替换选区');
window.__facEdit('selectAll');ok(window.__facEdit('cut')==='a日志ef'&&field.value==='','全选与剪切');
field.remove();
window.__facEdit('selectAll');ok(window.__facEdit('copy')===rowsText(S.view),'全选所有可见日志');
clearSel();chk.click();incoming(make(3,3));ok(!latest()&&!S.follow,'关闭跟随不高亮');
S.sort='desc';chk.click();ok(latest()?.dataset.i==='3'&&S.follow,'重新跟随定位倒序首条');
incoming(...Array.from({length:48},(_,i)=>make(i+4,i+4)));box.dispatchEvent(new Event('scroll'));
ok(chk.checked&&box.scrollTop===0&&latest()?.dataset.i==='51','倒序自动跟随保持开启');
box.scrollTop=120;box.dispatchEvent(new Event('scroll'));const keep=VL.anchor;
ok(!S.follow&&!chk.checked&&!latest(),'上翻历史取消跟随');
incoming(make(52,52));ok(keep&&VL.anchor===keep,'倒序插入保留阅读位置');
U.logMode='chat';U.chatOther=false;chk.click();incoming({...make(53,53),type:'socket',message:'⬇ hello'});
ok(latest()?.classList.contains('bub'),'对话高亮最新气泡');
incoming(make(54,54));ok(latest()?.dataset.i==='53','不匹配筛选的日志不抢高亮');
U.logMode='list';S.sort='asc';refresh();
selectEntry(S.view[0],false);extendSelection(S.view[1],true);
const originalPicks=pickedEntries();
incoming({...make(100,0),message:'delayed'});
ok(pickedEntries().every((e,i)=>e===originalPicks[i])&&pickedEntries().length===2,'补发不改变多选对象');
clearSel();S.sort='desc';refresh();
incoming(...Array.from({length:1000},(_,i)=>make(101+i,55)));
ok(document.querySelectorAll('#spacer .fresh').length===1&&S.all[Number(latest().dataset.i)].id===1100,'千条批次只动画最新行');
document.body.dataset.testResult='PASS 跟随、正倒序、对话高亮、快捷复制、型号与日志链联动、清空定时器、事件筛选保留、计数归零、匹配模式草稿；导入大小限制、失败隔离、镜像写入确认和关闭不复活';
})().catch(e=>document.body.dataset.testResult='FAIL '+e.message);
</script>'''
source=(root/'assets/viewer/index.html').read_text().replace('/* ANALYTICS_DOCUMENT */',(root/'assets/viewer/analytics_document.js').read_text()).replace('</body>',checks+'</body>')
source=source.replace('<head>','<head><script>window.__facHost=true;</script>')
with tempfile.TemporaryDirectory() as temp:
 p=Path(temp)/'a.html';p.write_text(source)
 r=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+temp+'/profile','--virtual-time-budget=4000','--dump-dom',p.as_uri()],capture_output=True,text=True,timeout=40)
 m=re.search(r'data-test-result="([^"]*)"',r.stdout);report=html.unescape(m.group(1)) if m else 'FAIL missing result'; print(report)
 if r.returncode or not report.startswith('PASS '):raise SystemExit(1)
