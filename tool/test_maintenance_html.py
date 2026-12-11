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
check(document.querySelector('.listHead #showKeys'),'show key is above translation list');
check(!document.querySelector('#rows img'),'literal HTML must not execute');
document.querySelector('#rows tr[data-key]').click();
check(document.querySelector('#detail pre').textContent==='设置\n第二行','multiline detail');
document.querySelector('#detail .detailHead button').click();await Promise.resolve();await Promise.resolve();await Promise.resolve();
check(document.querySelector('.refs').textContent.includes('lib/page.dart'),'reference result');
document.querySelector('#query').value='parameters.count';document.querySelector('#query').dispatchEvent(new Event('input'));await new Promise(r=>setTimeout(r,180));
document.querySelector('#rows tr[data-key]').click();
const input=document.querySelector('#params input');input.value='5';input.dispatchEvent(new Event('input'));
check(document.querySelector('#preview').textContent.includes('5 Items'),'parameter preview');
input.value='$count %s @name';input.dispatchEvent(new Event('input'));
check(document.querySelector('#preview').textContent.includes('$count %s @name Items'),'values must not be recursively interpolated');
check(![...document.querySelectorAll('button')].some(b=>/保存|同步到代码|邀请/.test(b.textContent)),'read-only controls');
document.querySelector('#query').value='';document.querySelector('#query').dispatchEvent(new Event('input'));await new Promise(r=>setTimeout(r,180));
[...document.querySelectorAll('#moduleList button')].find(b=>b.firstChild.textContent==='account').click();
check(document.querySelectorAll('#rows tr[data-key]').length===2,'module filter');
document.querySelector('#moduleList button').click();
document.querySelector('#query').value='params.spools';document.querySelector('#query').dispatchEvent(new Event('input'));await new Promise(r=>setTimeout(r,180));
document.querySelector('#rows tr[data-key]').click();
check(document.querySelector('#detail').textContent.includes('单数：${count} Spool\n复数：${count} Spools'),'both variants visible');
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
check(document.querySelector('#detail').textContent.includes('lib/lang/texts/params.dart:1'),'detail retains full source path and line');
check(!document.querySelector('#detail button[title]'),'source must not activate a hidden filter');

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



document.body.dataset.testResult='PASS translation UI and risk dialog checks';
}catch(e){document.body.dataset.testResult='FAIL '+e.stack}})();
'''
source = source.replace('</body>', '<script>const FIXTURE='+json.dumps(state,ensure_ascii=False)+';'+checks+'</script></body>')
with tempfile.TemporaryDirectory() as tmp:
    target=Path(tmp)/'test.html';target.write_text(source)
    result=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+str(Path(tmp)/'profile'),'--window-size=1440,1000','--virtual-time-budget=5000','--dump-dom',target.as_uri()],capture_output=True,text=True,timeout=45)
    match=re.search(r'data-test-result="([^"]*)"',result.stdout)
    report=html.unescape(match.group(1)) if match else result.stderr[-1200:]
    print(report)
    if result.returncode or not report.startswith('PASS'):raise SystemExit(1)
