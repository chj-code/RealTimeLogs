"""App端日志：顶栏菜单、选中与多选复制、时间范围筛选（临时浏览器配置 + 合成日志）。"""
import html
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
checks = r'''<script>
(async()=>{try {
 if(U.wrap!==1||U.wrapSet||$('#wrapSel').value!=='1'||!$('#listBox').className.includes('lm1'))throw Error('日志列表默认应为单行');
 const wsel=$('#wrapSel');wsel.value='3';wsel.dispatchEvent(new Event('change',{bubbles:true}));
 const savedUi=JSON.parse(localStorage.getItem(UI_KEY));
 if(U.wrap!==3||savedUi.wrap!==3||savedUi.wrapSet!==true||!$('#listBox').className.includes('lm3'))throw Error('选择行数后未记住');
 wsel.value='1';wsel.dispatchEvent(new Event('change',{bubbles:true}));
 for(const mode of ['light','dark']){
   window.__facSetTheme(mode);
   for(const accent of ['#14b8a6','#ec4899']){
     window.__facSetAccent(accent);
     if(getComputedStyle(document.body).getPropertyValue('--accent').trim()!==accent)throw Error('日志页主题色未同步');
     const probe=document.createElement('span');probe.style.color=accent;document.body.append(probe);
     const input=document.createElement('input');input.type='checkbox';document.body.append(input);
     if(getComputedStyle(input).accentColor!==getComputedStyle(probe).color)throw Error('日志页复选框主题色未同步');
     probe.remove();input.remove();
   }
 }
 if(document.getElementById('btnIssue'))throw Error('导出问题报告应已移除');
 for(const id of ['btnFilterJsonl','btnJsonl','btnShareView'])if(!document.querySelector('#menuExport #'+id))throw Error(id+' 未收进导出菜单');
 if(!document.querySelector('#menuDoc #btnAnalyticsDoc'))throw Error('埋点表未收进菜单');
 const run={name:'session-a',label:'A'};
 const rows=[
   toEntry({id:1,time:'2026-12-08T23:58:00',type:'http',message:'GET /a',http:{responseBody:'{"ok":true}'}},run),
   toEntry({id:2,time:'2026-12-08T23:59:00',message:'second'},run),
   toEntry({id:3,time:'2026-12-09T00:01:00',message:'third'},run),
   toEntry({id:4,time:'2026-12-09T00:30:00',message:'fourth'},run),
 ];rows.forEach((e,i)=>{e.i=i});
 S.imports=[{id:'imp',name:'imp',label:'imp',entries:rows}];S.source='imp';U.logMode='list';
 syncTimeDefaults();refresh();
 const click=(i,opt={})=>{const el=document.querySelector(`#listBox .lr[data-i="${S.view[i].i}"]`);if(!el)throw Error('行未渲染 '+i);el.dispatchEvent(new MouseEvent('click',{bubbles:true,...opt}))};
 click(0);
 const row0=document.querySelector(`#listBox .lr[data-i="${S.view[0].i}"]`);
 if(!row0.classList.contains('sel')||!getComputedStyle(row0).boxShadow.includes('inset'))throw Error('选中行缺少主题色边框');
 click(2,{shiftKey:true});
 if(pickedEntries().length!==3||document.querySelectorAll('#listBox .lr.sel').length!==3)throw Error('Shift 连选数量错误');
 if($('#pickHint').hidden||!$('#pickHint').textContent.includes('3'))throw Error('多选提示未显示');
 const text=rowsText(pickedEntries());
 if(!text.includes('GET /a')||!text.includes('responseBody')||!text.includes('third')||text.includes('fourth'))throw Error('多选复制内容错误');
 click(3,{metaKey:true});
 if(pickedEntries().length!==4)throw Error('Cmd 追加选择失败');
 click(1);
 if(pickedEntries().length!==1||!$('#pickHint').hidden)throw Error('普通点击应退回单选');
 let copied='';const ce=new Event('copy',{bubbles:true,cancelable:true});ce.clipboardData={setData:(_,v)=>{copied=v}};
 document.dispatchEvent(ce);
 if(!copied.includes('second')||copied.includes('third'))throw Error('复制事件未写入当前选中日志');
 if(!$('#tfd')||!$('#ttd')||$('#tfd').options.length!==2)throw Error('跨天数据缺少日期选项');
 $('#tf').value='';$('#tt').value='';$('#tfd').value='2026-12-09';$('#tf').value='00:00:00';
 fillTimeInputs('tf');
 if($('#tt').value!=='00:30:00'||$('#ttd').value!=='2026-12-09')throw Error('结束时间未自动补为最后一条');
 $('#tt').value='00:20:00';$('#tf').value='';fillTimeInputs('tt');
 if($('#tf').value!=='23:58:00'||$('#tfd').value!=='2026-12-08'||$('#tt').value!=='00:20:00')throw Error('开始时间未自动补为最早一条，或覆盖了正在改的结束时间');
 $('#tf').value='';$('#tfd').value='2026-12-09';fillTimeInputs('tfd');
 if($('#tf').value!=='00:00:00'||$('#tt').value!=='00:20:00')throw Error('选日期未补当天起点，或覆盖了已填的结束时间');
 $('#tt').value='00:30:00';
 applyTimeInputs();
 if(S.view.length!==2||S.view.some((e)=>e.id<3))throw Error('跨天时间筛选结果错误');
 applyTimeQuick('5');
 if(S.view.length!==1||S.view[0].id!==4)throw Error('最后 5 分钟筛选错误');
 applyTimeQuick('all');
 if(S.view.length!==4)throw Error('全部未恢复');
 const copied3=rowsText(S.view.slice(0,3));
 const round=pastedToJsonl(copied3);
 const roundRows=round.jsonl.trim().split('\n').map(JSON.parse);
 if(round.format!=='文本'||roundRows.length!==3||!roundRows[0].data.includes('responseBody')||roundRows[0].type!=='http')throw Error('复制选中日志的文本无法还原 '+JSON.stringify(roundRows[0]));
 const jl=pastedToJsonl(rowsToJsonl(S.view).text);
 if(jl.format!=='JSONL'||jl.jsonl.trim().split('\n').length!==4)throw Error('复制当前筛选的 JSONL 识别失败');
 const one=pastedToJsonl(JSON.stringify({time:'2026-12-08T10:00:00',type:'app',message:'single'},null,2));
 if(one.format!=='JSON'||JSON.parse(one.jsonl).id!==1)throw Error('单条 JSON 识别失败');
 const plain=pastedToJsonl('2026-12-18 10:00:00.120 E/Net: 连接失败\n  at foo()\n2026-12-18 10:00:01 WARN slow\n随便一行');
 const plainRows=plain.jsonl.trim().split('\n').map(JSON.parse);
 if(plainRows.length!==2||plainRows[0].level!=='error'||!plainRows[0].data.includes('at foo()')||plainRows[1].level!=='warning'||!plainRows[1].data.includes('随便一行'))throw Error('普通文本日志识别失败 '+plain.jsonl);
 const mixed=pastedToJsonl('2026-12-18 10:00:00 [error] [http] GET /a\nresponseBody: {"code":500}\n2026-12-18 10:00:01 [info] [app/home] 首页\n{"id":3,"time":"2026-12-18T10:00:02","type":"socket","message":"recv"}').jsonl.trim().split('\n').map(JSON.parse);
 if(mixed.length!==3||mixed[2].type!=='socket'||mixed[1].data||mixed[0].data!=='responseBody: {"code":500}'||mixed[1].module!=='home')throw Error('文本与 JSON 混合粘贴识别失败 '+JSON.stringify(mixed));
 if(pastedToJsonl('没有时间的一句话').jsonl.split('\n').filter(Boolean).length!==1)throw Error('无时间的文本应作为一条导入');
 $('#btnPasteLogs').click();
 if(!$('#pasteDialog').open)throw Error('导入日志文本弹窗未打开');
 $('#pasteText').value=copied3;syncPasteHint();
 if($('#pasteImport').disabled||!$('#pasteHint').textContent.includes('3 条'))throw Error('粘贴后未提示识别条数');
 await importPastedText();
 if($('#pasteDialog').open||!S.source.startsWith('imp-')||currentLogs().length!==3||!S.imports.at(-1).label.startsWith('粘贴日志'))throw Error('粘贴导入未生成独立来源');
 document.body.dataset.testResult='PASS 导入日志文本（文本 / JSONL / JSON / 普通日志）、顶栏菜单分组、选中边框、Shift/Cmd 多选、复制选中、跨天日期选项、结束时间自动补全、快捷时间';
}catch(e){document.body.dataset.testResult='FAIL '+e.message}})();
</script>'''
source = (root/'assets/viewer/index.html').read_text().replace('/* ANALYTICS_DOCUMENT */', (root/'assets/viewer/analytics_document.js').read_text()).replace('</body>', checks+'</body>')
with tempfile.TemporaryDirectory(prefix='console-viewer-test-') as temp:
    file=Path(temp)/'viewer.html';file.write_text(source)
    result=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+str(Path(temp)/'profile'),'--virtual-time-budget=1000','--dump-dom',file.as_uri()],capture_output=True,text=True,timeout=40)
    match=re.search(r'data-test-result="([^"]*)"',result.stdout)
    report=html.unescape(match.group(1)) if match else 'FAIL 未返回测试结果'
    print(report)
    if result.returncode or not report.startswith('PASS '):raise SystemExit(1)
