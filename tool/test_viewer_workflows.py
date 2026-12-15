"""Verify issue-report export using a temporary browser profile and synthetic logs."""
import html
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
checks = r'''<script>
try {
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
 const a=toEntry({id:1,time:'2026-12-08T12:00:00',message:'selected',type:'http',http:{responseBody:'{"ok":true}'}},{name:'session-a',label:'A'});
 const b=toEntry({id:2,time:'2026-12-08T12:01:00',message:'excluded'},{name:'session-a',label:'A'});
 S.all=[a,b];S.view=[a];U.logMode='list';S.f.q='selected';
 const report=issueReportText();
 if(!report.includes('selected')||report.includes('excluded')||!report.includes('responseBody')||!report.includes('session-a'))throw Error('筛选或完整日志信息错误');
 if(!report.includes('复现步骤')||!report.includes('筛选条件'))throw Error('报告缺少交接信息');
 S.view=[];let empty=false;try{issueReportText()}catch(e){empty=true}if(!empty)throw Error('空报告不应导出');
 S.view=Array(10001).fill(a);let bounded=false;try{issueReportText()}catch(e){bounded=true}if(!bounded)throw Error('大报告必须提示收窄筛选');
 document.body.dataset.testResult='PASS 报告仅含筛选结果、保留响应体与会话、包含交接说明、空数据与超量保护';
}catch(e){document.body.dataset.testResult='FAIL '+e.message}
</script>'''
source = (root/'assets/viewer/index.html').read_text().replace('/* ANALYTICS_DOCUMENT */', (root/'assets/viewer/analytics_document.js').read_text()).replace('</body>', checks+'</body>')
with tempfile.TemporaryDirectory(prefix='console-viewer-test-') as temp:
    file=Path(temp)/'viewer.html';file.write_text(source)
    result=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+str(Path(temp)/'profile'),'--virtual-time-budget=1000','--dump-dom',file.as_uri()],capture_output=True,text=True,timeout=40)
    match=re.search(r'data-test-result="([^"]*)"',result.stdout)
    report=html.unescape(match.group(1)) if match else 'FAIL 未返回测试结果'
    print(report)
    if result.returncode or not report.startswith('PASS '):raise SystemExit(1)
