"""Browser checks for the independent read-only Dart translation module."""
import html
import json
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
source = (ROOT/'assets/translation/maintenance.html').read_text()
entries = {
 'account.settings.title': {'zh': '设置\n第二行', 'en': 'Settings\nSecond line', 'mode': 'resolve', 'parameterNames': [], 'source': {'file': 'lib/lang/generated/account.dart', 'line': 2}},
 'parameters.count': {'zh': '共${arg1}项', 'en': '${arg1} Items', 'mode': 'resolve', 'parameterNames': ['arg1'], 'source': {'file': 'lib/lang/generated/parameters.dart', 'line': 3}},
 'account.html': {'zh': '<img src=x onerror=alert(1)>', 'en': 'Plain text', 'mode': 'resolve', 'parameterNames': [], 'source': {'file': 'lib/lang/generated/account.dart', 'line': 5}},
}
entries['params.spools'] = {'zh': '${count}卷', 'en': '${count} Spools', 'mode': 'plural', 'plural': {'one': '${count} Spool', 'other': '${count} Spools'}, 'parameterNames': ['count'], 'source': {'file': 'lib/lang/texts/params.dart', 'line': 1}}
entries['parameters.count']['templates'] = {'zh': [{'text':'共'}, {'parameter':'arg1'}, {'text':'项'}], 'en':[{'parameter':'arg1'}, {'text':' Items'}]}
entries['params.spools']['countParameter'] = 'count'
entries['params.spools']['templates'] = {'zh':[{'parameter':'count'},{'text':'卷'}], 'one':[{'parameter':'count'},{'text':' Spool'}], 'other':[{'parameter':'count'},{'text':' Spools'}]}
for entry in entries.values():
    if 'templates' not in entry:
        entry['templates'] = {lang:[{'text':entry[lang]}] for lang in ['zh','en']}
state = {'root': '/project', 'branch': 'dev', 'entries': entries, 'changes': {}, 'removed': [], 'busy': False}
checks = r'''
(async()=>{try{
const check=(value,message)=>{if(!value)throw Error(message)};
window.flutter_inappwebview={callHandler:async(_,request)=>({items:[{file:'lib/page.dart',line:8,code:'L10n.account.settings.title'}]})};
window.translationHost(FIXTURE);
check(document.querySelectorAll('#rows tr[data-key]').length===4,'entry count');
const clipField=document.createElement('textarea');
document.body.appendChild(clipField);
clipField.value='文本abc';clipField.focus();clipField.setSelectionRange(2,5);
check(window.__facEdit('copy')==='abc','Windows copy selection');
window.__facEdit('paste','新值');
check(clipField.value==='文本新值','Windows paste selection');
window.__facEdit('selectAll');
check(window.__facEdit('cut')==='文本新值' && !clipField.value,'Windows select all and cut');
clipField.value='保留';clipField.readOnly=true;clipField.select();
window.__facEdit('cut');window.__facEdit('paste','更改');
check(clipField.value==='保留','Windows readonly');
clipField.remove();
const themeTestStyle=document.createElement('style');themeTestStyle.textContent='*{transition:none!important}';document.head.append(themeTestStyle);
for(const mode of ['light','dark']){
  window.__facSetTheme(mode);
  for(const accent of ['#14b8a6','#ec4899']){
    window.__facSetAccent(accent);
    check(getComputedStyle(document.body).getPropertyValue('--blue').trim()===accent,'global accent reaches body in '+mode);
    const probe=document.createElement('span');probe.style.color=accent;document.body.append(probe);
    check(getComputedStyle(document.querySelector('.filter.active')).color===getComputedStyle(probe).color,'selected module follows global accent in '+mode);
    probe.remove();
  }
}
window.__facSetTheme('light');window.__facSetAccent('#2f7cf6');themeTestStyle.remove();

check(document.querySelector('#rows .translationParam')?.textContent==='${arg1}','parameter highlighted in translation list');
const parameterCheck=translationText('值 ${count} <img src=x>');
check(parameterCheck.textContent==='值 ${count} <img src=x>'&&!parameterCheck.querySelector('img'),'parameter highlighting preserves text and escapes HTML');
const overlap=document.createElement('div');overlap.innerHTML=highlightText('${count}',['count']);
check(overlap.querySelector('.translationParam.mark')?.textContent==='count','search and parameter highlights coexist');

check(document.querySelector('.listHead #showKeys'),'show key is above translation list');
check(!document.querySelector('#rows img'),'literal HTML must not execute');
document.querySelector('#rows tr[data-key]').click();
check(document.querySelector('#detail textarea[data-field="zh"]')?.value==='设置\n第二行','multiline detail');
document.querySelector('#detail .detailHead button').click();await Promise.resolve();await Promise.resolve();await Promise.resolve();
check(document.querySelector('.refs').textContent.includes('lib/page.dart'),'reference result');
check(document.querySelector('.refsHead .refCount')?.textContent==='搜索到 1 处','reference count follows title');
check(document.querySelector('.refs .codeHit')?.textContent==='L10n.account.settings.title','reference call highlighted');
check(getComputedStyle(document.querySelector('.refs .codeHit')).fontWeight==='400','reference highlight not bold');
let openRequest=null;
const originalHandler=window.flutter_inappwebview.callHandler;
window.flutter_inappwebview.callHandler=async(_,request)=>{openRequest=request;return {}};
document.querySelector('.refs button.source').click();await Promise.resolve();await Promise.resolve();
check(openRequest?.action==='openSource'&&openRequest.file==='lib/page.dart'&&openRequest.line===8&&openRequest.root==='/project','source link sends project file and exact line');
document.querySelector('.sourceOpen').click();await Promise.resolve();await Promise.resolve();
check(openRequest?.action==='openSource'&&openRequest.file==='lib/lang/generated/account.dart'&&openRequest.line===2,'file source open button uses selected editor');
check(document.querySelector('.sourceOpen').textContent.includes('Cursor'),'open button names selected IDE');
check(document.querySelector('.sourceHead select')&&getComputedStyle(document.querySelector('.sourceHead')).justifyContent!=='space-between','IDE picker sits after source title');
window.flutter_inappwebview.callHandler=originalHandler;

$('listLayout').value='stacked';$('listLayout').dispatchEvent(new Event('change'));
check(document.body.dataset.listLayout==='stacked'&&document.body.dataset.textAlign==='center','stacked defaults centered');
const stackedZh=document.querySelector('#rows td.zh').getBoundingClientRect(),stackedEn=document.querySelector('#rows td.en').getBoundingClientRect();
check(stackedEn.top>=stackedZh.bottom&&Math.abs(stackedZh.width-stackedEn.width)<1,'stacked translation occupies full width in two rows');
check($('textAlign').querySelector('[value="split"]').disabled,'split alignment unavailable when stacked');
$('listLayout').value='columns';$('listLayout').dispatchEvent(new Event('change'));
$('textAlign').value='right';$('textAlign').dispatchEvent(new Event('change'));
check(getComputedStyle(document.querySelector('#rows td.zh')).textAlign==='right','right alignment applies');
const code=codePreview('final value = L10n . account . settings . title; // <img>','account.settings.title');
check(code.querySelector('.codeKeyword')&&code.querySelector('.codeHit'),'syntax and spaced call highlight');
check(!code.querySelector('img'),'code rendering cannot inject HTML');

document.querySelector('#query').value='parameters.count';document.querySelector('#query').dispatchEvent(new Event('input'));await new Promise(r=>setTimeout(r,180));
document.querySelector('#rows tr[data-key]').click();
const input=document.querySelector('#params input');input.value='5';input.dispatchEvent(new Event('input'));
check(document.querySelector('#preview').textContent.includes('5 Items'),'parameter preview');
input.value='$count %s @name';input.dispatchEvent(new Event('input'));
check(document.querySelector('#preview').textContent.includes('$count %s @name Items'),'values must not be recursively interpolated');
check(document.querySelector('#saveAll').disabled,'save requires modifications');
check(document.querySelector('#syncCode')&&document.querySelector('#dialogSync'),'explicit source synchronization controls exist');
document.querySelector('#query').value='';document.querySelector('#query').dispatchEvent(new Event('input'));await new Promise(r=>setTimeout(r,180));
[...document.querySelectorAll('#moduleList button')].find(b=>b.dataset.path==='lib/lang/generated/account.dart').click();
check(document.querySelectorAll('#rows tr[data-key]').length===2,'module filter');
check($('selectedModule').textContent==='generated / account.dart','list heading follows selected source');
[...document.querySelectorAll('#moduleList button')].find(b=>b.dataset.path==='lib/lang/generated').click();
check(document.querySelectorAll('#rows tr[data-key]').length===3,'directory includes descendant files');
check(![...document.querySelectorAll('#moduleList [data-path]')].some(b=>['lib','lib/lang','lib/lang/texts'].includes(b.dataset.path)),'structural lib lang texts layers hidden');
check(visibleSourceParts('lib/lang/text/material/logs.dart').join('/')==='material/logs.dart','singular text layer hidden too');
const beforeCollapse=moduleFilter;
document.querySelector('[data-toggle-path="lib/lang/generated"]').click();
check(!document.querySelector('[data-path="lib/lang/generated/account.dart"]'),'collapsed descendants hidden');
check(moduleFilter===beforeCollapse&&document.querySelectorAll('#rows tr[data-key]').length===3,'collapse does not change selected filter');
renderFilters();
check(document.querySelector('[data-toggle-path="lib/lang/generated"]').getAttribute('aria-expanded')==='false','collapse retained across refresh');
document.querySelector('[data-toggle-path="lib/lang/generated"]').click();
check(document.querySelector('[data-path="lib/lang/generated/account.dart"]'),'expand restores descendants');

document.querySelector('#moduleList button').click();
document.querySelector('#query').value='params.spools';document.querySelector('#query').dispatchEvent(new Event('input'));await new Promise(r=>setTimeout(r,180));
document.querySelector('#rows tr[data-key]').click();
check([document.querySelector('textarea[data-field="one"]')?.value,document.querySelector('textarea[data-field="other"]')?.value].join('|')==='{{count}} Spool|{{count}} Spools','both variants visible');
const countInput=document.querySelector('#params input');
for(const n of [0,1,2,1.5]){countInput.value=String(n);countInput.dispatchEvent(new Event('input'));check(document.querySelector('#preview').textContent.includes(n+' '+(n===1?'Spool':'Spools')),'plural preview '+n)}
countInput.value='';countInput.dispatchEvent(new Event('input'));check(document.querySelector('#preview').textContent.includes('请输入有效数量'),'invalid count');
const one=[...document.querySelectorAll('#params button')].find(b=>b.textContent==='1');one.click();check(document.querySelector('#preview').textContent.includes('1 Spool'),'quick count');
document.querySelector('#showKeys').click();
check(document.querySelector('.entryKey').colSpan===2,'key on separate row');
check(document.querySelector('#rows tr[data-key]').children.length===2,'aligned text columns');
document.querySelector('#pageSize').value='25';document.querySelector('#pageSize').dispatchEvent(new Event('change'));
check(localStorage.getItem('translationPageSize')==='25','page size remembered');
check(!document.querySelector('#fileList'),'source filter removed');
check(document.querySelector('#detail .sourcePath')?.textContent==='lib/lang/texts/params.dart:1','detail retains full source path and line');
check(document.querySelector('#detail .sourceOpen')?.title.includes('打开'),'source opens editor rather than activating hidden filter');

let riskCalls=0;
const settle=()=>new Promise(r=>setTimeout(r,30));
window.flutter_inappwebview.callHandler=async(_,req)=>{if(req.action==='risks'){riskCalls++;return {scannedFiles:2,scope:'potential',risks:[{kind:'indirect',file:'lib/main.dart',line:2,path:['lib/main.dart','lib/debug/a.dart'],message:'review'}]}}return {}};
document.querySelector('#risk').click();await settle();
check(document.querySelector('#riskSetup').open,'type picker before scan');
check(riskCalls===0,'opening menu must not run scan');
document.querySelector('#startRisk').click();await settle();
check(document.querySelector('#riskDialog').open,'risk results dialog');
check(document.querySelector('#riskResults').textContent.includes('lib/debug/a.dart'),'dependency path visible');
document.querySelector('#closeRisk').click();await settle();
window.flutter_inappwebview.callHandler=async(_,req)=>{
 if(req.action==='references')return {items:[{file:'lib/page.dart',line:8,code:'L10n.account.html'}]};
 if(req.action!=='risks')return {};
 riskCalls++;check(req.kinds.length===13,'selected types passed');
 return {scannedFiles:2,resourceCount:3,risks:[{kind:'duplicate_pair',scope:'business',message:'重复不等于错误：请结合业务场景核对，工具不会自动合并。',members:[{key:'account.html',zh:'重复',en:'Repeated',file:'a.dart',line:1},{key:'other',zh:'重复',en:'Repeated',file:'b.dart',line:2}]},{kind:'same_languages',scope:'debug',message:'review',members:[{key:'debug.a',zh:'调试',en:'调试',file:'d.dart',line:1}]}]};
};
document.querySelector('#risk').click();document.querySelector('#startRisk').click();await settle();
check(document.querySelectorAll('#riskResults details').length===1,'default business scope');
check(document.querySelectorAll('.riskPair').length===2,'duplicate bilingual comparison');
check(document.querySelectorAll('.riskPair pre.repeated').length===4,'orange duplicate original text');
check(document.querySelector('#riskResults').textContent.includes('a.dart:1'),'translation source position');
check(!document.querySelector('#riskResults').textContent.includes('重复不等于错误'),'duplicate explanation only at top');
check(document.querySelector('#riskDialog .riskNotice').textContent.includes('重复不等于错误'),'single shared notice');
check(document.querySelector('#riskType').textContent.includes('中英文整组重复 (1)'),'category counts');
document.querySelector('.riskCardHead button').click();await settle();
check(document.querySelector('.riskRefs').textContent.includes('lib/page.dart:8'),'search references inside results');
check(document.querySelector('#riskDialog').open,'search must retain result dialog');
let refreshCalls=0;
window.flutter_inappwebview.callHandler=async(_,req)=>{
 if(req.action!=='risks')return {};
 refreshCalls++;check(req.kinds.length===13,'refresh retains selected detection types');
 return {scannedFiles:3,resourceCount:4,risks:[{kind:'duplicate_en',scope:'business',members:[{key:'account.html',zh:'应用',en:'App',file:'a.dart',line:3},{key:'other',zh:'应用程序',en:'App',file:'b.dart',line:4}]},{kind:'same_languages',scope:'debug',members:[{key:'debug.a',zh:'调试',en:'调试',file:'d.dart',line:1}]}]};
};
document.querySelector('#rerunRisks').click();await settle();
check(refreshCalls===1,'rerun starts a new disk scan');
const collapsed=document.querySelector('#riskResults summary');
check(collapsed.textContent.includes('英文一样：中文不同 2条'),'clear duplicate type title');
check(collapsed.textContent.includes('App → 1：应用2：应用程序'),'collapsed original text comparison');
check(document.querySelector('#riskResults').textContent.includes('a.dart:3'),'rerun replaces stale source positions');
check(document.querySelector('#riskRefreshStatus').textContent.includes('检测完成'),'refresh completion status');
window.flutter_inappwebview.callHandler=async(_,req)=>req.action==='risks'?{error:'probe refresh failure'}:{};
document.querySelector('#rerunRisks').click();await settle();
check(document.querySelector('#riskResults summary').textContent.includes('App'),'failed rerun preserves previous results');
check(document.querySelector('#riskRefreshStatus').textContent.includes('保留上次结果'),'failed rerun is not mistaken for fresh results');

document.querySelector('#riskScope').value='debug';document.querySelector('#riskScope').dispatchEvent(new Event('change'));await settle();
check(document.querySelector('#riskResults summary').textContent.includes('中英文相同'),'scope filtering');
document.querySelector('#closeRisk').click();await settle();
document.querySelector('#risk').click();
document.querySelectorAll('#riskOptions input').forEach(i=>i.checked=false);
const previousCalls=riskCalls;document.querySelector('#startRisk').click();await settle();
check(riskCalls===previousCalls,'empty selection must not run');
document.querySelector('#riskOptions input[value="duplicate_pair"]').checked=true;
window.flutter_inappwebview.callHandler=async(_,req)=>{if(req.action!=='risks')return {};check(req.kinds.join()==='duplicate_pair','single selected type');return {risks:[{kind:'same_languages',scope:'debug',members:[]},{kind:'duplicate_pair',scope:'business',members:[]}]}};
document.querySelector('#startRisk').click();await settle();
document.querySelector('#riskScope').value='all';document.querySelector('#riskScope').dispatchEvent(new Event('change'));await settle();
check(document.querySelectorAll('#riskResults details').length===1,'unselected risk types excluded');
document.querySelector('#closeRisk').click();await settle();
let releaseRisk;
window.flutter_inappwebview.callHandler=async(_,req)=>req.action==='risks'?new Promise(resolve=>releaseRisk=resolve):{};
document.querySelector('#risk').click();document.querySelector('#startRisk').click();await settle();
document.querySelector('#closeRiskSetup').click();await settle();
releaseRisk({risks:[]});await settle();
check(!document.querySelector('#riskDialog').open,'closed pending scan must not reopen results');
document.querySelector('#risk').click();
document.querySelectorAll('#riskOptions input').forEach(i=>i.checked=i.value==='missing_english');
window.flutter_inappwebview.callHandler=async(_,req)=>req.action==='risks'?{risks:[{kind:'missing_english',scope:'business',fields:['one'],members:[{key:'params.spools',zh:'${count}卷',en:'${count} Spools',mode:'plural',plural:{one:'',other:'${count} Spools'},file:'lib/lang/texts/params.dart',line:1}]}]}:{};
document.querySelector('#startRisk').click();await settle();
check(document.querySelector('#riskResults summary').textContent.includes('中文未翻译英文'),'missing English risk selection and title');
check(document.querySelector('#riskResults').textContent.includes('缺译项：英文单数'),'missing plural variant identified');
check(document.querySelector('.riskPair').textContent.includes('${count}卷'),'missing English preserves original text');
document.querySelector('#closeRisk').click();await settle();
document.querySelector('#risk').click();
document.querySelectorAll('#riskOptions input').forEach(i=>i.checked=i.value==='unused_translation');
window.flutter_inappwebview.callHandler=async(_,req)=>req.action==='risks'?{entries:{'new.key':{zh:'未使用',en:'Unused'}},risks:[{kind:'unused_translation',scope:'business',message:'需核对动态调用',members:[{key:'new.key',zh:'未使用',en:'Unused',file:'lib/lang/texts/common.dart',line:8}]}]}:{items:[]};
document.querySelector('#startRisk').click();await settle();
check(document.querySelector('#riskResults summary').textContent.includes('未引用翻译（疑似）'),'unused risk option');
check(document.querySelector('.riskCardHead button'),'new disk entry supports reference search');
check(document.querySelector('.riskPair').textContent.includes('Unused'),'unused bilingual content');
document.querySelector('#closeRisk').click();await settle();
document.querySelector('#risk').click();
document.querySelectorAll('#riskOptions input').forEach(i=>i.checked=['terminology','hardcoded_ui','suspicious_spacing','missing_chinese'].includes(i.value));
window.flutter_inappwebview.callHandler=async(_,req)=>req.action==='risks'?{terminologyConfigured:false,risks:[{kind:'hardcoded_ui',scope:'business',file:'lib/page.dart',line:2,code:"Text('页面中文')",original:'页面中文'},{kind:'suspicious_spacing',scope:'business',details:['en 第 2 个字符：U+200B'],members:[{key:'account.html',zh:'保存',en:'Save ',file:'a.dart',line:1}]},{kind:'missing_chinese',scope:'business',members:[{key:'other',zh:'',en:'Text',file:'a.dart',line:4}]}]}:{};
document.querySelector('#startRisk').click();await settle();
check(document.querySelector('#riskResults').textContent.includes('术语检测尚未执行'),'missing glossary is not a false pass');
check(document.querySelector('#riskResults summary').textContent.includes('页面中文'),'hardcoded Chinese preview');
check(document.querySelector('#riskResults').textContent.includes('暂无对应英文'),'hardcoded UI has explicit missing translation');
const spacingGroup=[...document.querySelectorAll('#riskResults details')].find(d=>d.querySelector('summary').textContent.includes('不可见字符'));spacingGroup.open=true;await settle();
check(spacingGroup.textContent.includes('U+200B'),'invisible code point details');



window.translationHost({...FIXTURE,revision:999,drafts:{}});
selectKey('parameters.count');
check(document.querySelector('.editForm')?.dataset.editing==='true'&&document.querySelector('#detail textarea[data-field="en"]'),'translation opens in edit mode');
check(![...document.querySelectorAll('#detailActions button')].some(b=>b.textContent==='取消编辑'||b.textContent==='编辑'),'edit toggle removed');
const sourcePicker=document.querySelector('#detail .sourceHead select[aria-label="打开源码使用的编辑器"]');
check(sourcePicker&&sourcePicker.parentElement.textContent.includes('文件来源'),'editor picker follows source heading');
check(document.querySelector('.sourcePath')&&document.querySelector('.sourceOpen'),'file path has dedicated open button');
check(![...document.querySelectorAll('#detail .detailHead')].find(n=>n.textContent.includes('代码引用')).querySelector('select'),'references header has no editor picker');
const edits=[];
window.flutter_inappwebview={callHandler:async(_,request)=>{edits.push(request);return request.action==='draft'?{persisted:true}:{}}};
const area=document.querySelector('#detail textarea[data-field="en"]');
area.value='Total {{arg1}}';area.dispatchEvent(new Event('input'));await draftWrites;
check(edits.some(r=>r.action==='draft'&&r.values.en==='Total {{arg1}}'),'draft persists to host');
check(!document.querySelector('#saveAll').disabled,'save enabled after edit');
check($('detailActions').contains($('detailSave'))&&!$('detailSave').disabled,'save is enabled at upper right');
check(document.querySelectorAll('#detail .editRow').length===2,'single bilingual UI, no duplicate editing section');

await confirmSave(['parameters.count']);
check(document.querySelector('#saveDialog').open,'confirmation required');
check(document.querySelector('#saveCompare textarea[data-save-field="en"]').value==='Total {{arg1}}','comparison editor displays edit');
const reviewInput=document.querySelector('#saveCompare textarea[data-save-field="en"]');reviewInput.value='Reviewed {{arg1}}';reviewInput.dispatchEvent(new Event('input'));await draftWrites;
check(edits.at(-1).values.en==='Reviewed {{arg1}}','confirmation editor persists changes to draft');
check(!edits.some(r=>r.action==='save'),'preview never saves source');
document.querySelector('#closeSave').click();
const detailEn=document.querySelector('#detail textarea[data-field="en"]');
check(detailEn?.value==='Reviewed {{arg1}}','closing save dialog refreshes detail with dialog edits');
detailEn.value='Reviewed {{arg1}} keep';detailEn.dispatchEvent(new Event('input'));await draftWrites;
check(edits.at(-1).values.en==='Reviewed {{arg1}} keep','detail edit after dialog cancel keeps dialog text');
window.translationHost({...FIXTURE,revision:1100,drafts:{...(S.drafts||{}),'gone.key':{base:{zh:'x',en:'y',templates:{zh:[{text:'x'}],en:[{text:'y'}]}},values:{zh:'x',en:'y'},saved:false}}});
check(!$('orphanDrafts').classList.contains('hidden')&&$('orphanDrafts').textContent.includes('1'),'orphan draft filter appears');
check(!draftKeys().includes('gone.key')&&orphanDraftKeys().includes('gone.key'),'orphans excluded from save keys');
// Excel selection defaults and two-step import never directly save source.
localDrafts={};
const excelEntries={...FIXTURE.entries,'debug.log':{...FIXTURE.entries['account.settings.title'],source:{file:'lib/lang/texts/debug.dart'}},'unused.old':{...FIXTURE.entries['account.settings.title'],source:{file:'lib/lang/texts/unused.dart'}}};
window.translationHost({...FIXTURE,revision:1101,entries:excelEntries,drafts:{}});
check(getComputedStyle(document.querySelector('#json')).display==='none','JSON export stays hidden');
check(document.querySelector('[data-path="lib/lang/texts/debug.dart"]').classList.contains('specialModule'),'debug filename marked yellow');
check(document.querySelector('[data-path="lib/lang/texts/unused.dart"]').classList.contains('specialModule'),'unused filename marked yellow');
check(!document.querySelector('[data-path="lib/lang/generated/account.dart"]').classList.contains('specialModule'),'business filename stays normal');
const excelRequests=[];
window.flutter_inappwebview.callHandler=async(_,request)=>{excelRequests.push(request);return {}};
await document.querySelector('#excel').onclick();
check(document.querySelector('#excelDialog').open,'export needs confirmation');
check(document.querySelector('#excelSpecialModules [data-excel-module="debug"]'),'debug listed in special group');
check(document.querySelector('#excelSpecialModules [data-excel-module="unused"]'),'unused listed in special group');
check(!document.querySelector('#excelModules [data-excel-module="debug"]'),'debug not mixed into business group');
check(!document.querySelector('[data-excel-module="debug"]').checked&&!document.querySelector('[data-excel-module="unused"]').checked,'debug and unused default excluded');
check(document.querySelector('[name="excelLayout"][value="merged"]').checked,'merged default');
check(excelRequests.length===0,'opening export does not write file');
document.querySelector('[name="excelLayout"][value="split"]').checked=true;
await document.querySelector('#confirmExcel').onclick();
check(excelRequests.at(-1).action==='excel'&&excelRequests.at(-1).split,'split option reaches exporter');
check(!excelRequests.at(-1).modules.includes('debug')&&!excelRequests.at(-1).modules.includes('unused'),'excluded modules not sent');
window.flutter_inappwebview.callHandler=async(_,request)=>{excelRequests.push(request);if(request.action==='excelImport')return {total:3,rows:[
  {key:'account.settings.title',base:{zh:'旧',en:'Old'},current:{zh:'旧',en:'Old'},incoming:{zh:'新',en:'New'},conflict:false},
  {key:'parameters.count',base:{zh:'旧',en:'Old'},current:{zh:'本地',en:'Local'},incoming:{zh:'新',en:'New'},conflict:true},
  {key:'missing',incoming:{},error:'不存在',conflict:false}
]};return {}};
await document.querySelector('#importExcel').onclick();
check(document.querySelector('#excelImportDialog').open,'import preview shown');
check(document.querySelector('[data-excel-key="account.settings.title"]').checked,'valid modification selected');
check(!document.querySelector('[data-excel-key="parameters.count"]').checked,'conflict not selected');
check(document.querySelector('[data-excel-key="missing"]').disabled,'invalid row cannot sync');
await document.querySelector('#applyExcelImport').onclick();
check(excelRequests.at(-1).action==='excelApply'&&excelRequests.at(-1).keys.length===1,'one click only syncs selected rows');
check(!excelRequests.some(r=>r.action==='save'),'Excel import never directly saves source');

window.flutter_inappwebview={callHandler:async(_,request)=>{edits.push(request);return request.action==='draft'?{persisted:true}:{}}};
// Collaboration uses the same text layout but cannot invoke project tools.
window.translationHost({...FIXTURE,revision:1102,mode:'collaboration',root:'remote-project',projectName:'Demo',editable:false,connected:true,drafts:{},changes:{}});
selectKey('parameters.count');
check(document.querySelector('#choose').classList.contains('hidden'),'remote cannot choose project');
check(!document.querySelector('.editForm'),'readonly invitation has no editor');
check(document.querySelector('#saveAll').disabled,'readonly cannot submit');
window.translationHost({...FIXTURE,revision:1103,mode:'collaboration',root:'remote-project',canPrepareReceiver:true,receiverAddresses:['192.168.1.52:8787'],editable:true,connected:true,drafts:{},changes:{}});
selectKey('parameters.count');
check(document.querySelector('.editForm').dataset.editing==='true','collaborator edits immediately without extra click');
check(!document.querySelector('#receiverBar').classList.contains('hidden'),'receiver preparation is available in collaboration panel');
check(document.querySelector('#receiverAddresses').textContent.includes('192.168.1.52:8787'),'receiver address visible for invitation');

const remoteArea=document.querySelector('textarea[data-field="en"]');
remoteArea.value='Remote {{arg1}}';remoteArea.dispatchEvent(new Event('input'));await draftWrites;
await confirmSave(['parameters.count']);
check(document.querySelector('#saveDialog h2').textContent.includes('提交主端'),'remote confirms submission, not code save');
document.querySelector('#saveDialog').close();
// Conflicts are opt-in and all language variants are compared.
window.translationHost({...FIXTURE,revision:1104,mode:'maintenance',drafts:{},canInvite:true,inbox:{one:{id:'one',sender:'Tester',status:'pending',changes:{'parameters.count':{}}}}});
window.flutter_inappwebview={callHandler:async(_,r)=>r.action==='mergePreview'?{rows:[{key:'parameters.count',base:{zh:'旧',en:'Old'},current:{zh:'主',en:'Host'},incoming:{zh:'新',en:'New'},conflict:true}]}:{}};
await previewMerge('one');
check(!document.querySelector('[data-merge-key]').checked,'conflict defaults to keep host');
check(document.querySelector('#inboxContent').textContent.includes('New')&&document.querySelector('#inboxContent').textContent.includes('旧'),'merge shows both languages and baseline');
document.body.dataset.testResult='PASS translation UI and risk dialog checks';
}catch(e){document.body.dataset.testResult='FAIL '+e.stack}})();
'''
source = source.replace('</body>', '<script>const FIXTURE='+json.dumps(state,ensure_ascii=False)+';'+checks+'</script></body>')
with tempfile.TemporaryDirectory() as tmp:
    target=Path(tmp)/'test.html';target.write_text(source)
    result=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+str(Path(tmp)/'profile'),'--window-size=1440,1000','--virtual-time-budget=12000','--dump-dom',target.as_uri()],capture_output=True,text=True,timeout=60)
    match=re.search(r'data-test-result="([^"]*)"',result.stdout)
    report=html.unescape(match.group(1)) if match else result.stderr[-1200:]
    print(report)
    if result.returncode or not report.startswith('PASS'):raise SystemExit(1)
