"""Socket 对话模式：其它类型日志沿用列表行样式，两个排除勾选项各管一类。"""
import html
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
checks = r'''<script>
try {
 const mk=(id,time,message,type,extra={})=>toEntry({id,time,message,type,...extra},{name:'s',label:'A'});
 const a=mk(1,'2026-12-08T12:00:00','⬆ {"type":"ping"}','socket');
 const b=mk(2,'2026-12-08T12:00:01','⬇ {"type":"pong"}','socket');
 const c=mk(3,'2026-12-08T12:00:02','Socket 已连接','socket');
 const d=mk(4,'2026-12-08T12:00:03','页面跳转 /home','route');
 S.all=[a,b,c,d];S.view=[a,b,c,d];S.sort='asc';U.logMode='chat';
 U.chatOther=false;U.chatNotes=true;
 buildChat();
 if(S.chat.entries.length!==3)throw Error('默认应排除非Socket消息');
 U.chatOther=true;buildChat();
 if(S.chat.entries.length!==4||S.chat.stat.other!==1)throw Error('取消排除后应穿插其它日志');
 U.chatNotes=false;buildChat();
 if(S.chat.entries.length!==3||S.chat.stat.note!==0)throw Error('排除非收发 Socket 消息不应影响其它类型');
 U.chatNotes=true;renderLogs({});
 const rows=document.querySelectorAll('#spacer > .lr');
 if(rows.length!==1||!rows[0].classList.contains('t-route'))throw Error('其它日志应渲染为列表行样式');
 if(!rows[0].querySelector('.tm')||!rows[0].querySelector('.md')||!rows[0].querySelector('.ms'))throw Error('列表行缺少时间/类型/正文列');
 if(document.querySelectorAll('#spacer .bub').length!==2)throw Error('收发消息仍为气泡');
 if(!document.querySelector('#exNotesChk')||!document.querySelector('#exOtherChk'))throw Error('缺少两个排除勾选项');
 if(!document.querySelector('#logFilterBar').textContent.includes('排除非Socket收发消息'))throw Error('勾选项名称错误');
 S.chatFilter.type.add('ping');buildChat();
 if(S.chat.entries.some((e)=>e.type!=='socket'))throw Error('选中 type 筛选后不应展示非 Socket');
 document.body.dataset.testResult='PASS Socket对话模式其它日志沿用列表样式、排除勾选项互不影响';
}catch(e){document.body.dataset.testResult='FAIL '+e.stack}
</script>'''
source = (root/'assets/viewer/index.html').read_text().replace('/* ANALYTICS_DOCUMENT */', (root/'assets/viewer/analytics_document.js').read_text()).replace('</body>', checks+'</body>')
with tempfile.TemporaryDirectory(prefix='console-viewer-chat-') as temp:
    file=Path(temp)/'viewer.html';file.write_text(source)
    result=subprocess.run(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome','--headless','--disable-gpu','--no-first-run','--user-data-dir='+str(Path(temp)/'profile'),'--window-size=1400,900','--virtual-time-budget=1500','--dump-dom',file.as_uri()],capture_output=True,text=True,timeout=40)
    match=re.search(r'data-test-result="([^"]*)"',result.stdout)
    report=html.unescape(match.group(1)) if match else 'FAIL 未返回测试结果'
    print(report)
    if result.returncode or not report.startswith('PASS '):raise SystemExit(1)
