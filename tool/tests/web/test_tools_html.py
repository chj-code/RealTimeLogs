"""Headless checks for assets/tools/index.html. Host calls are mocked."""
import html
import re
import os
import shutil
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
source = (ROOT / 'assets/tools/index.html').read_text(encoding='utf-8')

mock = r'''<script>
window.__calls=[];window.__toasts=[];
window.flutter_inappwebview={callHandler:async(name,r)=>{
  if(name==='facToast'){__toasts.push(r);return true}
  __calls.push(r);
  if(r.action==='load')return {data:{fields:{jsonIn:'{"restored":true}',diffFold:true,colorIn:'#FF000080'},ui:{jsonIndent:'4',splits:{}}}};
  if(r.action==='hash')return {results:{md5:'900150983cd24fb0d6963f7d28e17f72',sha1:'a9993e364706816aba3e25717850c26c9cd0d89d',sha224:'x',sha256:'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',sha384:'y',sha512:'z'}};
  if(r.action==='paste')return {text:'pasted'};
  return {};
}};
</script>'''

checks = r'''<script>
(async()=>{try{
 const check=(v,m)=>{if(!v)throw Error(m)};
 const wait=(ms=30)=>new Promise(r=>setTimeout(r,ms));
 const until=async(f,m,ms=3000)=>{const t=Date.now();while(!f()){if(Date.now()-t>ms)throw Error('timeout: '+m);await wait(20)}};
 await until(()=>restored,'restore');
 check(__calls[0].action==='load','loads saved state first');
 check(jsonIn.value==='{"restored":true}'&&UI.jsonIndent==='4','restores fields and ui');
 window.translationHost({revision:1,tool:'json',dark:true,accent:'#14b8a6'});
 check(document.documentElement.dataset.theme==='dark','theme from host');
 check($('t-json').classList.contains('on'),'json tool shown');

 check($('jsonIn').closest('.editor').querySelector('.numbers').textContent.includes('1'),'source gutter');
 const originalColor=getComputedStyle(jv).getPropertyValue('--jk');
 $('jsonPalette').value='forest';$('jsonPalette').onchange();
 check(originalColor!==getComputedStyle(jv).getPropertyValue('--jk')&&snapshot().fields.jsonPalette==='forest','palette');
 jsonIn.value=JSON.stringify(Array.from({length:200},(_,i)=>i),null,2);jsonRun();
 jsonIn.scrollTop=500;jsonIn.dispatchEvent(new Event('scroll'));check(jv.scrollTop>0,'source follows');
 jv.scrollTop=1000;jv.dispatchEvent(new Event('scroll'));check(jsonIn.scrollTop>700,'tree follows');
 $('jsonSync').checked=false;jsonIn.scrollTop=0;jsonIn.dispatchEvent(new Event('scroll'));check(jv.scrollTop===1000,'follow off');
 jv.scrollTop=0;$('jsonSync').checked=true;
 jsonIn.value=JSON.stringify(Array.from({length:600},(_,i)=>i));jsonRun();
 jv.scrollTop=500;jv.dispatchEvent(new Event('scroll'));
 check(jsonIn.scrollLeft>0,'compact JSON follows horizontally');
 jsonIn.scrollLeft=0;jsonIn.dispatchEvent(new Event('scroll'));check(jv.scrollTop===0,'compact reverse');
 jsonIn.value='{"a":{"b":{"c":{"d":{"e":1}}}}}';jsonRun();
 $('t-json').querySelector('[data-fold="4"]').click();
 check(J.rows[4].f&&!J.rows[3].f&&J.rows.length===9,'fold only from fourth nested level');
 $('t-json').querySelector('[data-fold="all"]').click();
 check(J.rows.length===11&&jsonIn.value.includes('"e":1'),'expand four levels without changing source');
 // ---------- JSON 解析器 ----------
 const big='{"id":9007199254740993123,"f":1.50,"e":-2E+3,"s":"a\\"b\\u4e2d","n":null,"t":true,"arr":[1,[2,{}],[]]}';
 const p=parseJSON(big);
 check(p.root.c[0].v==='9007199254740993123','big integer kept as text');
 check(p.root.c[1].v==='1.50'&&p.root.c[2].v==='-2E+3','number text preserved');
 check(p.root.c[3].v==='a"b中','string escapes decoded');
 check(stringify(p.root,'')===big.replace('"a\\"b\\u4e2d"','"a\\"b中"'),'minified roundtrip keeps numbers: '+stringify(p.root,''));
 const errs=[['{"a":1,}','对象末尾多了逗号'],['[1,2,]','数组末尾多了逗号'],['{"a" 1}','键后面缺少冒号'],["{'a':1}",'对象的键必须是双引号字符串'],['{"a":1} x','JSON 结束后还有多余内容'],['{"a":"x\ny"}','字符串里有未转义的换行'],['{"a":tru}','无法识别的值'],['{"a":[1,2}','缺少逗号或 ]'],['{"a":1','对象缺少结束的 }'],['"\\x"','无效的转义序列']];
 for(const [t,msg] of errs){let e=null;try{parseJSON(t)}catch(x){e=x}check(e&&e.message===msg,`error for ${t}: ${e&&e.message}`)}
 { let e=null; try{parseJSON('{\n  "a": 1\n  "b": 2\n}')}catch(x){e=x} const lc=posToLineCol('{\n  "a": 1\n  "b": 2\n}',e.pos); check(lc.line===3&&lc.col===3,'error position line 3 col 3: '+JSON.stringify(lc)); }
 const repaired=repairJSON("{a:1, 'b':'it\\'s', c:[True,None,], // note\n d:\"x\"}");
 check(JSON.stringify(JSON.parse(repaired))==='{"a":1,"b":"it\'s","c":[true,null],"d":"x"}','repair: '+repaired);

 // ---------- JSON 界面 ----------
 setValue(jsonIn,'{"b":{"x":[1,2,3],"y":"{\\"inner\\":1}"},"a":1767000000,"name":"Kitchen"}');
 jsonRunSoon.now();jsonPaint();
 check(!J.error&&J.count===9,'parsed count '+J.count);
 check(jrows.querySelectorAll('.r').length===J.rows.length&&J.rows.length===12,'rows rendered: '+J.rows.length);
 check($('jsonStatus').textContent.includes('有效 JSON'),'status valid');
 check(jrows.textContent.includes('"inner"')===false&&jrows.querySelector('[data-expand]'),'JSON-like string shows expand badge');
 check(jrows.querySelector('.jn[title]')?.title.startsWith('2025-12-29'),'timestamp number has date tooltip');
 // 折叠
 const bNode=J.root.c[0];
 jrows.querySelector('.r[data-i="1"] .fg').click();
 check(bNode.f&&J.rows.length===5,'fold hides children: '+J.rows.length);
 check(J.lines[2]===10,'line numbers skip folded block: '+J.lines[2]);
 jrows.querySelector('.r[data-i="1"] .jsum').click();
 check(!bNode.f&&J.rows.length===12,'summary click expands');
 $('t-json').querySelector('[data-fold="1"]').click();
 check(J.rows.length===5&&bNode.f,'fold to level 1');
 $('t-json').querySelector('[data-fold="all"]').click();
 check(J.rows.length===12,'expand all');
 // 搜索
 $('jsonFind').value='kitchen';jsonFind(true);
 check(J.matches.length===1&&J.sel===J.root.c[2]&&$('jsonFindInfo').textContent==='1/1','search finds value');
 check(jrows.querySelector('mark')?.textContent==='Kitchen','search highlight');
 $('jsonFind').value='';jsonFind(false);
 // 选择与路径
 selectNode(J.root.c[0].c[0].c[1]);
 check($('jsonPathText').textContent==='$.b.x[1]','path: '+$('jsonPathText').textContent);
 // 键盘
 jv.focus();
 jv.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowDown',bubbles:true}));
 check(J.sel===J.root.c[0].c[0].c[2],'arrow down selects next');
 jv.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowLeft',bubbles:true}));
 check(J.sel===J.root.c[0].c[0],'arrow left goes to parent');
 jv.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowLeft',bubbles:true}));
 check(J.root.c[0].c[0].f,'arrow left folds');
 jv.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}));
 check(!J.root.c[0].c[0].f,'arrow right expands');
 // 编辑值
 const nameNode=J.root.c[2];
 editNode(nameNode,'value');
 let inp=jrows.querySelector('.jedit');
 check(inp&&inp.value==='"Kitchen"','edit prefill json literal');
 inp.value='42';inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));
 check(J.root.c[2].t==='n'&&jsonIn.value.includes('"name": 42'),'edit value to number, left synced (indent 4): '+jsonIn.value.slice(-40));
 editNode(J.root.c[2],'value');inp=jrows.querySelector('.jedit');inp.value='hello world';inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));
 check(J.root.c[2].t==='s'&&J.root.c[2].v==='hello world','invalid literal saved as string');
 // 改键名
 editNode(J.root.c[1],'key');inp=jrows.querySelector('.jedit');inp.value='name';inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));
 check(__toasts.at(-1)==='已存在同名的键'&&J.editing,'duplicate key rejected');
 inp.value='ts';inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));
 check(J.root.c[1].k==='ts'&&jsonIn.value.includes('"ts": 1767000000'),'rename key');
 // 展开字符串内的 JSON
 const yNode=J.root.c[0].c[1];
 jsonPaint();
 expandString(yNode);
 check(J.root.c[0].c[1].t==='o'&&J.root.c[0].c[1].c[0].k==='inner','string expanded to object');
 // 删除 / 添加 / 撤销
 const before=jsonIn.value;
 deleteNode(J.root.c[0]);
 check(!jsonIn.value.includes('"b"')&&J.sel===J.root.c[0],'delete node selects next sibling');
 jsonUndo();
 check(jsonIn.value===before&&J.root.c[0].k==='b','undo restores');
 selectNode(J.root.c[0].c[0]);
 addNode(J.root.c[0].c[0]);
 inp=jrows.querySelector('.jedit');check(inp,'add starts editing');
 inp.value='"new"';inp.dispatchEvent(new KeyboardEvent('keydown',{key:'Enter',bubbles:true}));
 check(J.root.c[0].c[0].c.length===4&&J.root.c[0].c[0].c[3].v==='new','array child appended');
 // 错误保留上次结果
 setValue(jsonIn,'{"a":1,}');jsonRunSoon.now();jsonPaint();
 check(J.error&&J.root&&!$('jsonStale').classList.contains('hidden'),'error keeps last good tree');
 check($('jsonStatus').textContent.includes('第 1 行第 8 列'),'error line/col shown: '+$('jsonStatus').textContent);
 $('jsonRepair').click();await wait();
 check(!J.error&&jsonIn.value.includes('"a": 1'),'repair button fixes');
 // 转义 JSON
 setValue(jsonIn,'{\\"a\\":{\\"b\\":2}}');jsonRunSoon.now();
 check(J.error&&J.hint==='unescape'&&$('jsonDoUnescape'),'detect escaped json without quotes');
 $('jsonDoUnescape').click();await wait();
 check(!J.error&&J.root.c[0].c[0].v==='2','unescape works');
 $('jsonEscape').click();
 check(J.root.t==='s'&&J.hint==='escaped','escape creates string literal');
 $('jsonUnescape').click();
 check(J.root.t==='o','unescape back');
 // 排序与缩进
 setValue(jsonIn,'{"b":1,"a":{"d":1,"c":2}}');jsonRunSoon.now();
 $('jsonSort').checked=true;$('jsonSort').dispatchEvent(new Event('change'));
 check(jsonFormatted(true)==='{"a":{"c":2,"d":1},"b":1}','sorted keys');
 $('jsonSort').checked=false;$('jsonSort').dispatchEvent(new Event('change'));
 $('jsonIndentSeg').querySelector('[data-indent="2"]').click();
 check(jsonFormatted().split('\n')[1].startsWith('  "b"'),'indent 2');
 $('jsonMinify').click();check(jsonIn.value==='{"b":1,"a":{"d":1,"c":2}}','minify left');
 // 大文件性能：约 6 MB / 15 万节点
 const items=[];for(let i=0;i<30000;i++)items.push({id:i,name:'device-'+i,on:i%2===0,v:[i,i*1.5,'x'.repeat(i%50)],meta:{ts:1767000000123+i}});
 const bigText=JSON.stringify(items);
 let t0=performance.now();
 setValue(jsonIn,bigText);jsonRunSoon.now();jsonPaint();
 const parseMs=performance.now()-t0;
 check(!J.error&&J.count>300000,'big parsed '+J.count);
 check(jrows.children.length<200,'virtualized rows: '+jrows.children.length);
 jv.scrollTop=J.rows.length*LH/2;jsonPaint();
 check(+jrows.querySelector('.r .ln').textContent>100000,'scroll renders middle rows');
 t0=performance.now();foldLevel(2);jsonFlatten();jsonPaint();const foldMs=performance.now()-t0;
 t0=performance.now();$('jsonFind').value='device-29999';jsonFind(true);const findMs=performance.now()-t0;
 check(J.matches.length===1,'find in big doc');
 document.body.dataset.perf=`json ${(bigText.length/1048576).toFixed(1)}MB parse+render ${Math.round(parseMs)}ms fold ${Math.round(foldMs)}ms find ${Math.round(findMs)}ms`;
 check(parseMs<3000,'big parse under 3s: '+parseMs);
 $('jsonFind').value='';jsonFind(false);

 // ---------- LCS 最优性（与 DP 对拍） ----------
 const dp=(a,b)=>{const m=a.length,n=b.length,t=Array.from({length:m+1},()=>new Int32Array(n+1));for(let i=1;i<=m;i++)for(let j=1;j<=n;j++)t[i][j]=a[i-1]===b[j-1]?t[i-1][j-1]+1:Math.max(t[i-1][j],t[i][j-1]);return t[m][n]};
 let seed=7;const rnd=()=>(seed=(seed*1103515245+12345)%2147483648)/2147483648;
 for(let k=0;k<400;k++){
   const a=Int32Array.from({length:Math.floor(rnd()*40)},()=>Math.floor(rnd()*5)),b=Int32Array.from({length:Math.floor(rnd()*40)},()=>Math.floor(rnd()*5));
   const pr=lcsPairs(a,b);
   for(let q=0;q<pr.length;q+=2){check(a[pr[q]]===b[pr[q+1]],'pair matches');if(q)check(pr[q]>pr[q-2]&&pr[q+1]>pr[q-1],'pairs increasing')}
   check(pr.length/2===dp(a,b),`lcs optimal case ${k}: ${pr.length/2} vs ${dp(a,b)}`);
 }
 {
   const n=20000,A=Int32Array.from({length:n},(_,i)=>i*7919%100003),B=A.map((v,i)=>i%3===0?-i-1:v);
   const pr=lcsPairs(A,B);
   for(let q=2;q<pr.length;q+=2)if(!(pr[q]>pr[q-2]&&pr[q+1]>pr[q-1]&&A[pr[q]]===B[pr[q+1]])){check(false,'dense pairs valid');break}
   check(pr.length/2===13333,'dense diff falls back to patience anchors: '+pr.length/2);
 }

 // ---------- 文本对比 ----------
 showTool('diff');
 check($('t-diff').classList.contains('on')&&!$('t-json').classList.contains('on'),'switch tool');
 $('diffA').value='line one\nkeep\nold value here\nsame\nremoved';
 $('diffB').value='line one\nkeep\nnew value here\nsame\nadded 1\nadded 2';
 diffRun();
 check($('diffStats').textContent.startsWith('+3 −2')&&D.hunks===2,'diff stats: '+$('diffStats').textContent);
 check($('diffOut').clientHeight===0&&$('diffA').clientHeight>80,'only original editors visible');
 check($('diffInputs').querySelector('.dt.del .hx').textContent==='old'&&$('diffInputs').querySelector('.dt.ins .hx').textContent==='new','inline marks in editors');
 $('diffNext').click();check(D.cur===0&&$('diffInputs').querySelector('.cur'),'editable diff navigation');
 $('diffModeSeg').querySelector('[data-dmode="split"]').click();D.cur=-1;
 check($('diffInputs').clientHeight===0,'review replaces editors');
 const delCell=[...$('diffOut').querySelectorAll('.dt.del')][0];
 check(delCell.querySelector('.hx')?.textContent==='old'&&$('diffOut').querySelector('.dt.ins .hx').textContent==='new','word-level highlight');
 check($('diffOut').querySelectorAll('.dt.emp').length===1,'empty filler for extra insert');
 $('diffNext').click();check($('diffOut').querySelector('.cur')&&D.cur===0,'next hunk');
 $('diffNext').click();$('diffNext').click();check(D.cur===0,'wraps around');
 const patch=diffPatch();
 check(patch.includes('@@ -1,5 +1,6 @@')&&patch.includes('-old value here')&&patch.includes('+added 2'),'patch: '+patch);
 $('diffModeSeg').querySelector('[data-dmode="unified"]').click();
 check($('diffOut').querySelectorAll('.du.del').length===2&&$('diffOut').querySelectorAll('.du.ins').length===3,'unified rows');
 $('diffModeSeg').querySelector('[data-dmode="split"]').click();
 $('diffA').value='a  b\nX';$('diffB').value='a b\nx';
 $('diffWs').checked=true;$('diffCase').checked=true;diffRun();
 check(D.hunks===0&&$('diffOut').textContent.includes('完全相同'),'ignore ws and case');
 $('diffWs').checked=false;$('diffCase').checked=false;
 $('diffA').value='{"b":1,"a":[1,2]}';$('diffB').value='{\n "a": [1, 2],\n "b": 1\n}';
 $('diffJson').checked=true;diffRun();
 check(D.hunks===0,'json normalize equal');
 $('diffJson').checked=false;
 const many=[];for(let i=0;i<100;i++)many.push('row '+i);
 $('diffA').value=many.join('\n');many[50]='changed';$('diffB').value=many.join('\n');
 diffRun();
 const folds=$('diffOut').querySelectorAll('.dfold');
 check(folds.length===2&&folds[0].textContent.includes('47'),'fold unchanged: '+[...folds].map(f=>f.textContent));
 folds[0].click();
 check($('diffOut').querySelectorAll('.dfold').length===1,'expand fold');
 // 大文本性能：2 万行，散布 200 处修改
 const A=[],B=[];for(let i=0;i<20000;i++){A.push('value '+i+' '+(i*7919%1000));B.push(i%100===0?'modified '+i:A[i])}
 $('diffA').value=A.join('\n');$('diffB').value=B.join('\n');
 t0=performance.now();diffRun();const diffMs=performance.now()-t0;
 check(D.hunks===200,'big diff hunks '+D.hunks);
 document.body.dataset.perf+=` · diff 20k lines ${Math.round(diffMs)}ms`;
 check(diffMs<3000,'diff under 3s');
 $('diffSwap').click();check($('diffA').value.startsWith('modified 0'),'swap');
 $('diffModeSeg').querySelector('[data-dmode="edit"]').click();
 const original=Array.from({length:180},(_,i)=>'line '+i);
 $('diffA').value=original.join('\n');
 $('diffB').value=['new','new2',...original].join('\n');diffRun();
 $('diffA').scrollTop=800;$('diffA').dispatchEvent(new Event('scroll'));
 check($('diffB').scrollTop===840,'scroll follows matching lines after insert');
 $('diffB').scrollTop=1300;$('diffB').dispatchEvent(new Event('scroll'));
 check($('diffA').scrollTop===1260,'diff reverse');
 check($('diffInputs').querySelectorAll('.numbers>div>div').length<160,'line numbers virtualized');
 $('diffA').value='';$('diffB').value='';diffRun();
 check($('diffPatch').disabled&&$('diffSave').disabled&&!diffPatch(),'clear invalidates patch');

 // ---------- 编解码 ----------
 const rt=(kind,s)=>{const e=codecApply(kind,'enc',s).text;return [e,codecApply(kind,'dec',e).text]};
 for(const k of ['base64','base64url','url','html','unicode','hex','jsonstr']){const [e,d]=rt(k,'中文 a+b/c?=&<"\'>\n😀');check(d==='中文 a+b/c?=&<"\'>\n😀','roundtrip '+k+' → '+e)}
 check(codecApply('base64','enc','hello').text==='aGVsbG8=','base64 value');
 check(codecApply('base64url','enc','\u00ff\u00fe').text==='w7_Dvg','base64url value');
 check(codecApply('base64','dec','//79').note,'invalid utf8 shows hex note');
 check(codecApply('hex','dec','0x48 0x69').text==='Hi','hex decode with prefixes');
 let ce=null;try{codecApply('url','dec','%E4%B8')}catch(e){ce=e}check(ce,'bad percent encoding errors');
 showTool('codec');
 $('codecSeg').querySelector('[data-codec="url"]').click();
 setValue($('codecIn'),'a b');codecRun();check($('codecOut').value==='a%20b','codec ui');
 $('codecOpts').querySelector('#codecPlus').click();check($('codecOut').value==='a+b','url plus option');
 $('codecSwap').click();check(UI.codecDir==='dec'&&$('codecOut').value==='a b','swap direction');

 // ---------- 时间戳 ----------
 showTool('time');
 check(parseTimestamp('1767000000','auto').u==='s'&&parseTimestamp('1767000000123','auto').ms===1767000000123,'ts units');
 check(parseTimestamp('1767000000123456789','auto').ms===1767000000123,'ns via BigInt');
 check(fmtZone(1767000000123,'Asia/Shanghai')==='2025-12-29 17:20:00.123','format in Shanghai: '+fmtZone(1767000000123,'Asia/Shanghai'));
 check(zonedToEpoch(2025,12,29,17,20,0,123,'Asia/Shanghai')===1767000000123,'zoned to epoch');
 check(parseDateText('2025-12-29 09:20:00','UTC')===1767000000000,'date text in UTC');
 check(parseDateText('2025-12-29T17:20:00+08:00','UTC')===1767000000000,'iso with offset');
 $('timeZone').value='Asia/Shanghai';
 setValue($('tsIn'),'1767000000');timeConvert();
 check($('tsOut').textContent.includes('2025-12-29 17:20:00.000 UTC+08:00'),'ts card: '+$('tsOut').textContent);
 setValue($('tsBatch'),'a=1767000000 b=1767000000123 c=12345');timeConvert();
 check($('tsBatchOut').textContent==='a=1767000000 [2025-12-29 17:20:00] b=1767000000123 [2025-12-29 17:20:00.123] c=12345','batch: '+$('tsBatchOut').textContent);
 check(/^\d{10}$/.test($('nowS').textContent),'now ticking');

 // ---------- 哈希 ----------
 showTool('hash');
 check(!__calls.some(c=>c.action==='hash')&&!$('hashOut').textContent,'no empty text digest');
 setValue($('hashIn'),'abc');await hashRun();
 check(__calls.some(c=>c.action==='hash'&&c.text==='abc'),'hash via host');
 check($('hashOut').textContent.includes('900150983cd24fb0d6963f7d28e17f72'),'hash shown');
 $('hashExpect').value='BA7816BF8F01CFEA414140DE5DAE2223B00361A396177A9CB410FF61F20015AD';$('hashExpect').dispatchEvent(new Event('input'));
 check($('hashOut').querySelector('.match')&&$('hashNote').textContent.includes('一致'),'compare expected');
 $('hashClear').click();check(!$('hashOut').textContent&&!$('hashNote').textContent,'clear digest instantly');

 // ---------- 进制 / 字节 / CRC ----------
 showTool('radix');
 const v=s=>[...$('radixOut').querySelectorAll('.v')].map(x=>x.textContent);
 $('radixIn').value='0xFF';$('radixBits').value='8';radixRun();
 check(v()[1]==='255'&&v()[6]==='-1'&&v()[8]==='FF','radix 0xFF 8-bit: '+v());
 $('radixIn').value='-2';$('radixBits').value='16';radixRun();
 check(v()[7]==='0xFFFE'&&v()[9]==='FE FF','negative two\'s complement');
 $('radixIn').value='18446744073709551615';$('radixBits').value='64';radixRun();
 check(v()[2]==='0xFFFFFFFFFFFFFFFF','bigint hex');
 $('bytesIn').value='40 49 0f db';bytesRun();
 check($('bytesOut').textContent.includes('3.14159274'),'float32 parse');
 const crcOf=(name,bytes)=>crc(bytes,CRCS.find(c=>c[0]===name)[1]).toString(16).toUpperCase();
 const nine=enc.encode('123456789');
 const expect={'CRC-8':'F4','CRC-8/MAXIM':'A1','CRC-16/MODBUS':'4B37','CRC-16/CCITT-FALSE':'29B1','CRC-16/XMODEM':'31C3','CRC-16/KERMIT':'2189','CRC-16/ARC (IBM)':'BB3D','CRC-32':'CBF43926','CRC-32/MPEG-2':'376E6E7'};
 for(const [k,val] of Object.entries(expect))check(crcOf(k,nine)===val,`${k} check value ${crcOf(k,nine)}`);
 $('crcIn').value='01 03 00 00 00 0A';crcRun();
 check($('crcOut').textContent.includes('0xCDC5')&&$('crcOut').textContent.includes('C5 CD'),'modbus frame crc: '+$('crcOut').textContent);

 // --virtual-time-budget 会将主页面时钟直接推进到超时点，而 Worker 启动使用真实时间。
 // 匹配期间让浏览器继续处理消息，避免后台任务启动前触发虚拟超时。
 const channel=new MessageChannel();
 let spins=0;
 channel.port1.onmessage=()=>{if(++spins<50000)channel.port2.postMessage(1)};
 channel.port2.postMessage(1);
 // ---------- 正则 ----------
 showTool('regex');
 $('reInput').value='(\\d+)-(?<w>[a-z]+)';$('reText').value='12-ab x 345-cd';$('reRepl').value='$<w>:$1';
 await reRun();
 await until(()=>$('reStatus').textContent.includes('2 处匹配'),'regex matches');
 check($('reView').querySelectorAll('mark').length===2,'regex highlight');
 check($('reList').textContent.includes('w="ab"'),'named groups listed');
 check(reLast.replaced==='ab:12 x cd:345','replace preview');
 $('reInput').value='(';await reRun();
 await until(()=>$('reStatus').textContent.includes('✗'),'regex error');

 channel.port1.close();channel.port2.close();
 // ---------- JWT ----------
 showTool('jwt');
 const b64u=o=>btoa(JSON.stringify(o)).replace(/=+$/,'').replace(/\+/g,'-').replace(/\//g,'_');
 setValue($('jwtIn'),'Bearer '+b64u({alg:'HS256',typ:'JWT'})+'.'+b64u({sub:'42',exp:1000,iat:900})+'.sig');jwtRun();
 check($('jwtStatus').textContent.includes('已过期')&&$('jwtOut').textContent.includes('"sub"'),'jwt decode + expired');

 // ---------- UUID ----------
 showTool('uuid');
 const ids=$('uuidOut').value.split('\n');
 check(ids.length===5&&ids.every(x=>/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/.test(x)),'uuid v4 format');
 $('uuidVer').value='7';$('uuidCount').value='50';uuidGen();
 const v7=$('uuidOut').value.split('\n');
 check(v7.every(x=>x[14]==='7')&&v7.join()===v7.slice().sort().join(),'uuid v7 sortable');
 $('uuidParse').value=v7[0];uuidInfo();check($('uuidInfo').textContent.includes('v7')&&$('uuidInfo').textContent.includes('刚刚'),'uuid parse v7 time');
 check($('randOut').value.split('\n').length===5&&$('randOut').value.split('\n')[0].length===16,'random strings');

 // ---------- 文本处理 ----------
 showTool('text');
 $('textIn').value='a😀bc';$('textIn').setSelectionRange(3,4);$('textSelection').checked=true;
 document.querySelector('[data-tx="upper"]').click();
 check($('textIn').value==='a😀Bc'&&$('textStats').textContent.includes('4 字符'),'partial editing and emoji count');
 $('textClear').click();$('textUndo').click();check($('textIn').value==='a😀Bc','undo clear');
 $('textSelection').checked=false;
 $('textIn').value='user_name\nHTTPServer error\n\nuserName';
 document.querySelector('[data-tx="camel"]').click();
 check($('textIn').value==='userName\nhttpServerError\n\nuserName','camelCase: '+JSON.stringify($('textIn').value));
 document.querySelector('[data-tx="dedupe"]').click();document.querySelector('[data-tx="noblank"]').click();
 check($('textIn').value==='userName\nhttpServerError','dedupe + noblank');
 document.querySelector('[data-tx="wrap"]').click();check($('textIn').value==="'userName',\n'httpServerError',",'wrap lines');
 $('textUndo').click();$('textUndo').click();$('textUndo').click();$('textUndo').click();
 check($('textIn').value==='user_name\nHTTPServer error\n\nuserName','undo chain');
 document.querySelector('[data-tx="const"]').click();check($('textIn').value.startsWith('USER_NAME\nHTTP_SERVER_ERROR'),'constant case');

 // ---------- 颜色 ----------
 showTool('color');
 check($('colorIn').value==='#FF000080'&&$('colorOut').textContent.includes('Color(0x80FF0000)'),'restored color with alpha');
 const cv=s=>{$('colorIn').value=s;colorRun();return [...$('colorOut').querySelectorAll('.v')].map(x=>x.textContent)};
 check(cv('Color(0xFF2F7CF6)')[0]==='#2F7CF6','flutter color parse');
 check(cv('rgb(47 124 246 / 50%)')[2]==='rgba(47, 124, 246, 0.5)','css4 rgb');
 check(cv('hsl(0, 100%, 50%)')[0]==='#FF0000','hsl parse');
 check(cv('rebeccapurple')[0]==='#663399','named color');
 $('colorHex8').value='argb';check(cv('#80FF0000')[4]==='Color(0x80FF0000)','android argb hex8');
 $('colorHex8').value='css';

 // ---------- URL ----------
 showTool('url');
 setValue($('urlIn'),'https://example.com:8080/p/%E4%B8%AD?id=1&name=%E5%BC%A0%E4%B8%89&id=2#top');urlRun();
 check($('urlParts').textContent.includes('/p/中')&&urlParams.length===3&&urlParams[1][1]==='张三','url parse');
 const inputs=$('urlParams').querySelectorAll('input');inputs[1].value='9';inputs[1].dispatchEvent(new Event('input',{bubbles:true}));
 check($('urlRebuilt').textContent==='https://example.com:8080/p/%E4%B8%AD?id=9&name=%E5%BC%A0%E4%B8%89&id=2#top','rebuild: '+$('urlRebuilt').textContent);
 setValue($('urlIn'),'a=1&b=x%20y');urlRun();check(urlParams[1][1]==='x y'&&$('urlStatus').textContent.includes('查询字符串'),'bare query string');

 // ---------- 持久化 ----------
 saveSoon.now();
 const save=__calls.filter(c=>c.action==='save').at(-1);
 check(save&&save.data.fields.urlIn==='a=1&b=x%20y'&&save.data.ui.codecDir==='dec','saves fields and ui');

 // 快速编辑和工具切换时，读取的是最后一次输入。
 showTool('json');
 setValue(jsonIn,'{ "new": 17 }');$('jsonMinify').click();
 check(jsonIn.value==='{"new":17}','minify after paste');
 check(JSON.parse(__facPendingTools()).fields.jsonIn===jsonIn.value,'pending snapshot on close');
 const lines='{"id":9007199254740993123}\n\n{"精度":1.50}';
 setValue(jsonIn,lines);$('jsonLines').click();
 check(jsonFormatted(true)==='[{"id":9007199254740993123},{"精度":1.50}]','jsonl preserves numeric literals');
 $('jsonCopyLines').click();
 check(__calls.at(-1).text===lines.replace('\n\n','\n'),'copy jsonl');
 jsonUndo();check(jsonIn.value===lines,'jsonl undo');
 setValue(jsonIn,'{"id":1}\n{bad}');$('jsonLines').click();
 check(jsonIn.value.endsWith('{bad}')&&__toasts.at(-1).includes('第2行'),'bad jsonl atomic');
 $('jsonClear').click();
 check($('jsonCopyValue').disabled,'clear selection');
 showTool('time');
 check(parseDateText('2025-02-29','UTC')===null&&parseDateText('2024-02-29','UTC')!==null,'leap day');
 check(parseDateText('2024-11-31T12:00:00Z','UTC')===null,'invalid ISO');
 check(parseDateText('2025-03-09 02:30:00','America/New_York')===null,'nonexistent local time');
 $('tsUnit').value='ns';$('tsNow').click();
 check($('tsIn').value.length===19,'now respects unit');
 setValue($('tsBatch'),'1767000000123456,1767000000123456789');timeConvert();
 check($('tsBatchOut').textContent.split('2025-12-29 17:20:00.123').length===3,'batch micro/nano');
 translationHost({active:false,tool:'notes'});check(timeTimer===null,'hidden timer stops');
 translationHost({active:true,tool:'time'});check(timeTimer!==null,'timer resumes');
 showTool('codec');setValue($('codecIn'),'a+b');$('codecSave').click();
 check(__calls.at(-1).action==='saveFile'&&__calls.at(-1).text==='a b','export most recent value');
 const moreJobs=new MessageChannel();
 spins=0;
 moreJobs.port1.onmessage=()=>{if(++spins<50000)moreJobs.port2.postMessage(1)};
 moreJobs.port2.postMessage(1);
 showTool('regex');$('reU').checked=true;$('reText').value='😀a';$('reInput').value='(?=.)';
 await reRun();
 check(reLast?.out?.map(m=>m.i).join()==='0,2','unicode empty match advances '+JSON.stringify(reLast));
 const first=reRun();$('reInput').value='a';await Promise.all([first,reRun()]);
 check(reLast?.out?.length===1&&reLast.out[0].s==='a','latest result wins '+JSON.stringify(reLast));
 $('reCopyMatches').click();check(__calls.at(-1).text==='a','copy matched text');
 const pending=reRun();setValue($('reInput'),'');await Promise.all([pending,reRun()]);
 check(!reLast&&!$('reStatus').textContent,'clearing cancels worker');
 moreJobs.port1.close();moreJobs.port2.close();
 showTool('jwt');
 for(const token of ['e30.e30','e30.e30.x.y','bnVsbA.e30.','e30.bnVsbA.', 'e30.'+b64u({exp:1e20})+'.']){
   $('jwtIn').value=token;jwtRun();check($('jwtStatus').querySelector('.bad')&&!$('jwtOut').textContent,'invalid JWT '+token);
 }
 $('jwtIn').value='e30.'+btoa('{"id":9007199254740993123}').replace(/=+$/,'')+'.sig';jwtRun();
 check($('jwtOut').textContent.includes('9007199254740993123'),'JWT claim precision');
 showTool('url');
 setValue($('urlIn'),'localhost:8080/x?k=1&k=2&__proto__=v&constructor=c#part');
 check($('urlRebuilt').textContent.startsWith('http://localhost:8080/'),'host with port');
 $('urlCopyJson').click();const params=JSON.parse(__calls.at(-1).text);
 check(params.k.join()==='1,2'&&params.__proto__==='v'&&params.constructor==='c','reserved query names');
 setValue($('urlParams').querySelector('[data-pv="0"]'),'edited');
 check(JSON.parse(__facPendingTools()).fields.urlDraft.includes('edited'),'save parameter edits');
 urlRun();check(urlParams[0][1]==='edited','reload parameter draft');
 $('urlReset').click();check(urlParams[0][1]==='1','discard changes');
 setValue($('urlIn'),'?path=/test&device=a#top');
 setValue($('urlParams').querySelector('[data-pv="1"]'),'中');
 $('urlApply').click();
 check($('urlIn').value==='?path=/test&device=%E4%B8%AD#top','query prefix and fragment retained');
 setValue($('urlIn'),'https://placeholder/real?x=1');
 check($('urlRebuilt').textContent===$('urlIn').value,'real placeholder hostname');
 showTool('uuid');$('uuidCount').focus();window.__facEdit('paste','19');
 check($('uuidCount').value==='19','numeric input Windows paste');

 // 真实按键、工具栏和切换共用同一份编辑记录。
 const keypress=(t,key,opts={})=>t.dispatchEvent(new KeyboardEvent('keydown',{key,bubbles:true,cancelable:true,...opts}));
 showTool('json');setValue(jsonIn,'{"value":"abc"}');jsonIn.focus();jsonIn.setSelectionRange(10,13);
 $('jsonPaste').click();await wait();
 check(jsonIn.value==='{"value":"pasted"}','paste replaces selected bytes');
 $('jsonUndo').click();check(jsonIn.value==='{"value":"abc"}','undo paste');
 keypress(jsonIn,'Enter',{ctrlKey:true});check(jsonIn.value.includes('\n'),'shortcut formats input');
 keypress(jsonIn,'f',{metaKey:true});check(document.activeElement.id==='jsonFind','Cmd+F from source');
 showTool('diff');
 const lhs=$('diffA'),rhs=$('diffB');
 setValue(lhs,'A\nB\n');setValue(rhs,'A\nC\n');lhs.focus();lhs.select();
 keypress(lhs,'Tab');check(lhs.value==='  A\n  B\n','indent selection');
 keypress(lhs,'Tab',{shiftKey:true});check(lhs.value==='A\nB\n','outdent');
 keypress(lhs,'z',{ctrlKey:true});check(lhs.value==='  A\n  B\n','undo outdent');
 keypress(lhs,'z',{metaKey:true,shiftKey:true});check(lhs.value==='A\nB\n','redo outdent');
 diffRun();check(diffPatch().includes('@@ -1,2 +1,2 @@\n A\n-B\n+C\n'),'two physical lines');
 $('mergeRight').click();check(rhs.value===lhs.value,'merge one hunk');
 $('editUndo').click();check(rhs.value==='A\nC\n','undo merge');
 setValue(rhs,'A\nB');diffRun();check(diffPatch().includes('\\ No newline at end of file'),'EOF marker');
 setValue(lhs,'42\n42');lhs.focus();openSearch();$('editQuery').value='42';$('editReplacement').value='$&';$('replaceAll').click();
 check(lhs.value==='$&\n$&','literal replace');$('endSearch').click();
 showTool('text');const textField=$('textIn');
 setValue(textField,'hello');$('textSelection').checked=false;document.querySelector('[data-tx=upper]').click();
 textField.focus();textField.setSelectionRange(5,5);document.execCommand('insertText',false,' new');
 check(textField.value==='HELLO new','manual input after transform');
 $('textUndo').click();check(textField.value==='HELLO','undo typing before conversion');
 $('textUndo').click();check(textField.value==='hello','undo conversion second');
 $('textPreview').checked=true;document.querySelector('[data-tx=upper]').click();
 check($('transformPreview').open&&textField.value==='hello','preview is non-destructive');
 $('transformPreview').close('cancel');await wait();$('textPreview').checked=false;
 setValue(textField,'x'.repeat(2000001));await saveSoon.now();
 check(JSON.parse(__facPendingTools()).skipped.includes('textIn')&&$('saveState').dataset.state==='error','size warning remains on close');
 setValue(textField,'1700000000');await saveSoon.now();check(!__facPendingTools(),'normal save recovers');
 $('tsIn').value='';$('sendTo').value='tsIn';await $('sendTo').onchange({target:$('sendTo')});
 check(current==='time'&&$('tsIn').value==='1700000000','send to time');
 $('timeZone').value='UTC';setValue($('tsBatch'),'-1700000000');timeConvert();check($('tsBatchOut').textContent.includes('1916-02-18'),'negative seconds');
 showTool('codec');UI.codec='url';codecSync();$('codecUri').checked=true;$('codecPlus').checked=true;
 check(rt('url','https://a.test/?k=C++&b=a b')[1]==='https://a.test/?k=C++&b=a b','preserve plus');
 UI.codec='base64';UI.codecDir='enc';codecSync();$('codecBatch').checked=true;
 setValue($('codecIn'),'a\nb');codecRun();check($('codecOut').value==='YQ==\nYg==','batch');
 showTool('color');check(!cv('rgb(foo,10,20)').length&&$('colorStatus').querySelector('.bad'),'invalid color');
 cv('oklch(50% 0.2 30)');check(!$('colorOut').textContent.includes('NaN'),'no color recursion');
 cv('#00000000');check($('colorStatus').textContent.includes('白字 1.00'),'alpha composited');
 showTool('url');setValue($('urlIn'),'/api/v1/device?k=%20&token=abc~123&flag&k=~#hi');
 setValue($('urlParams').querySelector('[data-pv="1"]'),'456');$('urlApply').click();
 check($('urlIn').value==='/api/v1/device?k=%20&token=456&flag&k=~#hi','unchanged raw parts');
 showTool('uuid');$('uuidCount').value='1.2';uuidGen();check(!$('uuidOut').value,'reject fractional count');
 showTool('radix');$('bytesIn').value='00 0a 01 ff';$('bytesOffset').value='1';$('bytesCount').value='2';bytesRun();
 check(byteSelection==='0A 01','byte slice');
 showTool('hash');setValue($('hashIn'),'previous');await hashRun();
 const oldHost=flutter_inappwebview.callHandler;
 flutter_inappwebview.callHandler=async(name,r)=>r.action==='hashFile'?{name:'sample.bin',size:10,results:{}}:oldHost(name,r);
 await $('hashFileBtn').onclick();$('hashHmac').click();
 check($('hashTitle').textContent.includes('sample.bin')&&$('hashNote').textContent.includes('重新选择'),'file retained on mode change');
 $('hashTextBtn').click();await wait();check($('hashTitle').textContent==='文本摘要','explicit return to text');

 setValue($('jsonIn'),'');
 window.translationHost({revision:101,tool:'json',active:true,incoming:{id:101,tool:'json',text:'{"fromNote":42}'}});
 await until(()=>$('jsonIn').value==='{"fromNote":42}','receive note');
 $('jsonIn').focus();$('jsonIn').select();$('sendTo').value='notes';
 await $('sendTo').onchange({target:$('sendTo')});
 check(__calls.some(r=>r.action==='saveNote'&&r.text==='{"fromNote":42}'),'send note');
 window.translationHost({revision:102,tool:'json',active:true,incoming:{id:102,tool:'json',text:'overwritten'}});
 await until(()=>$('replaceConfirm').open,'confirm overwrite from notes');
 $('replaceConfirm').close('cancel');await wait();
 check($('jsonIn').value==='{"fromNote":42}','cancel leaves tool input intact');
 document.body.dataset.testResult='PASS tools UI checks';
}catch(e){document.body.dataset.testResult='FAIL '+e.stack}})();
</script>'''

page = source.replace('<head>', '<head>' + mock, 1).replace('</body>', checks + '</body>')
with tempfile.TemporaryDirectory() as tmp:
    path = Path(tmp) / 'test.html'
    path.write_text(page, encoding='utf-8')
    browser = (os.getenv('CHROME_BIN') or shutil.which('google-chrome')
               or shutil.which('chromium') or shutil.which('chrome')
               or (r'C:\Program Files\Google\Chrome\Application\chrome.exe' if os.name == 'nt'
                   else '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'))
    result = subprocess.run([
        browser, '--headless', '--disable-gpu', '--no-first-run',
        '--user-data-dir=' + str(Path(tmp) / 'profile'), '--window-size=' + os.getenv('TOOLS_WINDOW_SIZE', '1440,1000'), '--virtual-time-budget=30000',
        '--dump-dom', path.as_uri()], capture_output=True, text=True, encoding='utf-8', errors='replace', timeout=120)
    match = re.search(r'data-test-result="([^"]*)"', result.stdout)
    report = html.unescape(match.group(1)) if match else result.stderr[-1500:]
    print(report)
    if result.returncode or not report.startswith('PASS'):
        raise SystemExit(1)
