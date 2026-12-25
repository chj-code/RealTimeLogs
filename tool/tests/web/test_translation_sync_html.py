"""Browser regression for local save / explicit sync / save-then-auto-sync / undo."""
import html
import re
import subprocess
import tempfile
from pathlib import Path

source=(Path(__file__).resolve().parents[3] / 'assets/translation/maintenance.html').read_text()
checks=r'''
(async()=>{try{
const check=(ok,msg)=>{if(!ok)throw Error(msg)};
const clone=x=>JSON.parse(JSON.stringify(x));
const entry={mode:'resolve',zh:'旧',en:'Old',parameterNames:[],templates:{zh:[{text:'旧'}],en:[{text:'Old'}]},source:{file:'lib/lang/texts/common.dart'}};
const host={root:'/project',revision:1,entries:{'common.one':clone(entry),'common.two':clone(entry)},drafts:{},changes:{},removed:[],busy:false,directSync:false};
const requests=[];let failSync=false;
window.confirm=()=>true;
window.flutter_inappwebview={callHandler:async(_,r)=>{
  requests.push(clone(r));
  if(r.action==='cancelSearch')return {};
  if(r.action==='draft'){host.drafts[r.key]={base:host.drafts[r.key]?.base||clone(host.entries[r.key]),values:r.values,saved:false};return {persisted:true}}
  if(r.action==='save')for(const key of r.keys)host.drafts[key].saved=true;
  if(r.action==='directSync')host.directSync=r.enabled;
  if(r.action==='discardAll')host.drafts={};
  if(['autoSync','syncCode'].includes(r.action)){
    if(failSync)return {error:'源码冲突，保留草稿'};
    for(const key of r.keys){const values=host.drafts[key].values;host.entries[key]={...host.entries[key],...values,templates:{zh:[{text:values.zh}],en:[{text:values.en}]}};delete host.drafts[key]}
  }
  host.revision++;return {state:clone(host)};
}};
window.translationHost(clone(host));
const row=()=>document.querySelector('tr[data-key="common.one"]');
const edit=async(key,text)=>{selectKey(key);const input=document.querySelector('.editForm textarea[data-field="en"]');input.value=text;input.dispatchEvent(new Event('input'));await draftWrites};
const saveAndConfirm=async(keys)=>{await confirmSave(keys);await $('confirmSave').onclick()};
await edit('common.one','Draft');
check(row().classList.contains('drafted')&&row().textContent.includes('Draft'),'yellow draft shows edited text');
check($('syncCode').disabled,'unsaved cannot sync');
await saveAndConfirm(['common.one']);
check(row().classList.contains('savedDraft')&&!row().classList.contains('drafted'),'saved green');
check(!$('syncCode').disabled&&$('syncCode').classList.contains('primary'),'saved sync highlighted');
check(!$('dialogSync').disabled,'saved modal can sync');
check(!requests.some(r=>r.action==='syncCode'),'save does not write source');
const area=$('saveCompare').querySelector('[data-save-field="en"]');area.value='Reviewed';area.dispatchEvent(new Event('input'));await draftWrites;
check(row().classList.contains('drafted')&&$('dialogSync').disabled,'editing saved review returns yellow');
await $('confirmSave').onclick();await $('dialogSync').onclick();
check(!row().classList.contains('savedDraft')&&!row().classList.contains('drafted'),'synced returns original color');
check(host.entries['common.one'].en==='Reviewed'&&$('syncCode').disabled,'sync wrote current reviewed text');
$('saveDialog').close();
await edit('common.two','Older draft');
$('directSync').checked=true;await $('directSync').onchange();
check(!requests.some(r=>r.action==='autoSync'),'toggle does not sync preexisting drafts');
check($('syncCode').disabled&&!$('saveAll').disabled,'direct mode hides manual sync but keeps save');
check($('dialogSync').classList.contains('hidden'),'direct mode hides dialog sync');
await edit('common.one','Auto first');await edit('common.one','Auto latest');
check(!requests.some(r=>r.action==='autoSync'),'typing alone does not sync in direct mode');
check(host.drafts['common.one']?.values.en==='Auto latest','latest typed value stays as draft');
check(host.drafts['common.two']?.values.en==='Older draft','older draft not silently synced');
await saveAndConfirm(['common.one']);
check(requests.filter(r=>r.action==='autoSync').length===1,'save confirms into one auto sync');
check(host.entries['common.one'].en==='Auto latest','latest saved value synced');
check(host.drafts['common.two']?.values.en==='Older draft','unsaved older draft stays local');
failSync=true;await edit('common.one','Conflicting');await saveAndConfirm(['common.one']);
check(row().classList.contains('drafted')||row().classList.contains('savedDraft'),'failure keeps draft row');
check(host.drafts['common.one'],'failure keeps draft payload');
failSync=false;
await edit('common.one','Pending before off');
$('directSync').checked=false;await $('directSync').onchange();
const countAfterOff=requests.filter(r=>r.action==='autoSync').length;
await saveAndConfirm(['common.one']);
check(requests.filter(r=>r.action==='autoSync').length===countAfterOff,'turning off stops auto sync after save');
check(row().classList.contains('savedDraft'),'after turning off, save stays green awaiting manual sync');
const before=clone(host.entries),syncCount=requests.filter(r=>r.action==='autoSync'||r.action==='syncCode').length;
await $('undoAll').onclick();
check(!Object.keys(host.drafts).length,'undo clears pending drafts');
check(JSON.stringify(host.entries)===JSON.stringify(before),'undo never rolls back synced source');
check(requests.filter(r=>r.action==='autoSync'||r.action==='syncCode').length===syncCount,'undo does not invoke source write');
check($('undoAll').disabled&&$('syncCode').disabled,'controls disabled when clean');
await edit('common.one','UniqueNewTranslation');
$('query').value='UniqueNewTranslation';
check(filteredKeys().includes('common.one'),'search includes edited draft text');
$('query').value='';
host.branch='branch-A';host.directSync=true;window.translationHost(clone(host));
await edit('common.one','BranchAEdit');
const beforeBranchSync=requests.filter(r=>r.action==='autoSync').length;
host.branch='branch-B';host.drafts={};host.revision++;window.translationHost(clone(host));
check(requests.filter(r=>r.action==='autoSync').length===beforeBranchSync,'branch switch does not auto sync abandoned draft');
check(!S.drafts['common.one'],'branch switch clears local draft overlay');
host.directSync=false;host.branch='Review-A';window.translationHost(clone(host));
await edit('common.one','Review A draft');await confirmSave(['common.one']);
const staleReview=$('saveCompare').querySelector('[data-save-field="en"]');
host.branch='Review-B';host.drafts={};host.revision++;window.translationHost(clone(host));
check(!$('saveDialog').open,'branch switch closes save review');
const beforeStale=requests.length;
staleReview.value='Stale edit';staleReview.dispatchEvent(new Event('input'));await draftWrites;
await $('confirmSave').onclick();await $('dialogSync').onclick();
check(requests.length===beforeStale,'stale review handlers cannot edit save or sync');
document.body.dataset.testResult='PASS translation staged save and direct sync';
}catch(e){document.body.dataset.testResult='FAIL '+e.stack}})();
'''
source=source.replace('</body>','<script>'+checks+'</script></body>')
with tempfile.TemporaryDirectory() as tmp:
    target=Path(tmp)/'test.html'
    target.write_text(source)
    result=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+str(Path(tmp)/'profile'),'--window-size=1440,1000','--virtual-time-budget=14000','--dump-dom',target.as_uri()],capture_output=True,text=True,timeout=45)
    match=re.search(r'data-test-result="([^"]*)"',result.stdout)
    report=html.unescape(match.group(1)) if match else result.stderr[-1200:]
    print(report)
    if result.returncode or not report.startswith('PASS'):raise SystemExit(1)
