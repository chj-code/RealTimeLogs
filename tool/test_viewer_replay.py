"""App端日志：HTTP 详情的复制 cURL 与独立「接口调试」窗口（真实分析器服务 + 回显接口 + 无头 Chrome）。

日志页注入同一段脚本：在 `/` 上检查复制 cURL 并点「重写请求」打开 `/replay` 窗口，
在 `/replay` 上跑多标签、cURL 识别、签名、变量、批量、停止、生产确认等检查。
"""
from pathlib import Path
import subprocess
import tempfile
import threading

root = Path(__file__).resolve().parents[1]
checks = r'''<script>
(async()=>{
 const sleep=(ms)=>new Promise((r)=>setTimeout(r,ms));
 const until=async(fn,what,ms=6000)=>{const t0=Date.now();while(!fn()){if(Date.now()-t0>ms)throw Error('等待超时：'+what);await sleep(20)}};
 const main=location.pathname!=='/replay';
 const echo=new URLSearchParams((main?location:window.opener.location).search).get('echo');
 const report=(text)=>fetch('http://127.0.0.1:'+echo+'/__result',{method:'POST',mode:'no-cors',body:text});
 const base='http://127.0.0.1:'+echo;
 try {
 if(main){
 const headers={'User-Agent':'BIQUHub/1.0','X-App-Version':'1.0.0','X-App-Build':'7','X-Platform':'iOS','X-OS-Version':'17','X-Device-Model':'iPhone','X-Device-ID':'d1','X-Language':'zh-CN','X-Request-ID':'old-id','X-Timestamp':'1','X-Sign':'old-sign','Authorization':'Bearer old','content-type':'application/json'};
 const run={name:'s1',label:'s1'},run2={name:'s2',label:'s2'};
 const mk=(id,time,url,auth,extra={},r=run)=>toEntry({id,time,type:'http',message:'POST '+url,http:{request:'POST '+url,requestHeaders:JSON.stringify({...headers,Authorization:auth}),requestBody:JSON.stringify({name:"it's",n:1},null,2),status:'Completed · 200 · 30 ms',responseBody:JSON.stringify({code:200,data:{old:true}}),...extra}},r);
 const cdn=toEntry({id:3,time:'2026-12-22T10:06:00',type:'http',message:'GET /cdn/file.bin',http:{request:'GET https://cdn.example.test/cdn/file.bin',query:JSON.stringify({v:2}),requestHeaders:JSON.stringify({Accept:'*/*'}),requestBody:'null',status:'Failed · - · 500 ms',responseBody:'null'}},run);
 const rows=[mk(1,'2026-12-22T10:00:00',base+'/api/x?a=1&b=%E4%B8%AD','Bearer old'),mk(2,'2026-12-22T10:05:00',base+'/api/y','Bearer mid'),cdn,mk(4,'2026-12-22T10:08:00',base+'/api/z','Bearer newest',{},run2)];
 rows.forEach((e,i)=>{e.i=i});
 window.__testRows=rows;
 S.imports=[{id:'imp',name:'imp',label:'imp',entries:rows}];S.source='imp';U.logMode='list';
 syncTimeDefaults();refresh();
 S.sel=rows[0];renderDetail();
 if(!document.querySelector('#detailBody [data-act="copyCurl"][data-v="resign"]')||!document.querySelector('.dnav .rp-group [data-act="replayOpen"] svg'))throw Error('HTTP 详情缺少复制 cURL / 重写请求按钮组');
 const req=httpRequestOf(rows[0]);
 let traced;
 window.__facNetTools=true;
 window.flutter_inappwebview={callHandler:async(name,draft)=>{if(name==='facTraceHttp')traced=draft;return true;}};
 renderDetail();
 document.querySelector('#detailBody [data-act="traceHttp"]').click();
 await until(()=>traced,'导入 HTTP/TLS');
 if(traced.url!==req.url||traced.method!=='POST'||traced.body!==req.body||traced.headers.length!==req.headers.length)throw Error('HTTP 跟踪导入参数不一致');
 const viaCurl=parseCurl(buildCurl(req));
 if(viaCurl.url!==traced.url||viaCurl.body!==traced.body)throw Error('cURL 跟踪导入不一致');
 delete window.__facNetTools;
 delete window.flutter_inappwebview;
 renderDetail();
 if(req.json.name!=="it's"||req.headers.length!==13)throw Error('请求还原错误');
 const curl=buildCurl({...req,body:JSON.stringify(req.json)});
 if(!curl.startsWith("curl -X POST '"+base+"/api/x?a=1&b=%E4%B8%AD'")||!curl.includes(`--data-raw '{"name":"it'\\''s","n":1}'`)||!curl.includes("-H 'X-Sign: old-sign'"))throw Error('cURL 转义错误\n'+curl);
 const tk=buildCurl(req,{token:true});
 if(!tk.includes('-H "Authorization: Bearer $TOKEN"')||tk.includes('Bearer old'))throw Error('隐藏 Token 失败');
 if(!buildCurl({method:'HEAD',url:'https://a.test/x?ids[]=1',headers:[],body:'x'}).startsWith("curl -g -I 'https://a.test/x?ids[]=1'")||buildCurl({method:'GET',url:'https://a.test/x',headers:[],body:'x'}).includes('--data-raw'))throw Error('HEAD/GET/glob cURL 处理错误');
 const cdnReq=httpRequestOf(cdn);
 if(cdnReq.url!=='https://cdn.example.test/cdn/file.bin?v=2'||cdnReq.hasAppSign)throw Error('CDN 请求还原错误 '+JSON.stringify(cdnReq));
 const cd=rpDraftFromLog(cdn);
 if(cd.signMode!=='raw'||cd.src.hasResp)throw Error('无 App 签名头的外部请求应默认原样模式且没有原响应');
 const signed=await replayApi('sign',{url:req.url,headers:req.headers.map(({k,v})=>({name:k,value:v}))});
 const sh=Object.fromEntries(signed.headers.map((h)=>[h.name,h.value]));
 if(signed.env!=='local'||sh['X-Sign'].length!==64||sh['X-Request-ID']==='old-id'||Math.abs(Number(sh['X-Timestamp'])-Date.now()/1000)>60)throw Error('刷新签名错误 '+JSON.stringify(sh));
 localStorage.removeItem('flutter-app-console-replay-wb');
 openReplay(rows[0]);
 await until(()=>!window.__facWbPending.length,'接口调试窗口接收请求（可能被拦截了弹窗）',15000);
 return;
 }

 // ---------------- /replay：接口调试窗口 ----------------
 if(!document.documentElement.classList.contains('wb')||getComputedStyle($('#app')).display!=='none')throw Error('未进入接口调试窗口模式');
 let analyticsCalls=0;
 window.flutter_inappwebview={callHandler:async(name)=>{if(name==='analyticsDocument')analyticsCalls++;}};
 window.dispatchEvent(new Event('flutterInAppWebViewPlatformReady'));
 await sleep(25);
 delete window.flutter_inappwebview;
 if(analyticsCalls)throw Error('接口调试窗口不应加载埋点文档');
 await until(()=>R&&R.origin==='log','收到日志页送来的请求');
 if(WBS.tabs.length!==1||R.tab!=='body'||R.query.length!==2||R.query[1].v!=='中'||!$('#wbTabs .wb-tab.on'))throw Error('接口调试窗口初始化错误');
 await until(()=>R.cfg,'读取签名设置');
 if(!$('#rpHead').textContent.includes('环境：local')||!$('#rpHead').textContent.includes('来源日志'))throw Error('未按域名匹配环境或缺少来源');
 window.opener.openReplay(window.opener.__testRows[0]);
 if(WBS.tabs.length!==1)throw Error('同一条日志重复打开应切到已有标签');
 R.vars=[{name:'sn',mode:'list',value:'A,B'},{name:'kw',mode:'fixed',value:'a&b 1'}];
 R.query.push({on:true,k:'t',v:'{{$timestamp}}'},{on:true,k:'r',v:'{{$randomInt 7 7}}'},{on:true,k:'kw',v:'{{kw}}'});
 R.body='{"name":"{{sn}}","i":{{$index}}}';
 rpRenderEdit();
 if(!$('#rpBodyHint').textContent.includes('JSON ✓（含变量）'))throw Error('未引号占位符 JSON 校验失败：'+$('#rpBodyHint').textContent);
 $('#replayDlg [data-rc="fmt"]').click();
 if(!R.body.includes('\n  "i": {{$index}}'))throw Error('格式化未保留未引号占位符：'+R.body);
 $('#replayDlg [data-rc="min"]').click();
 if(R.body!=='{"name":"{{sn}}","i":{{$index}}}')throw Error('压缩未保留未引号占位符：'+R.body);
 R.tab='vars';rpRenderEdit();
 const cards=document.querySelectorAll('#rpEdit .rp-var');
 if(cards.length!==2||!cards[0].querySelector('textarea')||!cards[0].textContent.includes('A → B → A'))throw Error('列表变量卡片或轮换预览错误：'+cards[0]?.textContent);
 $('#replayDlg [data-rc="addVar"]').click();
 const vn=[...document.querySelectorAll('#rpEdit [data-rl="vars"][data-rf="name"]')].at(-1);
 vn.focus();vn.value='sn';vn.dispatchEvent(new Event('input',{bubbles:true}));
 if(document.activeElement!==vn||!vn.closest('.rp-var').textContent.includes('重名'))throw Error('重名变量未就地提示或丢失焦点');
 vn.closest('.rp-var').querySelector('[data-rc="del"]').click();
 R.tab='body';rpRenderEdit();
 toast('测试提示');
 if($('#toast').parentElement!==document.body||$('#toast').style.display!=='block')throw Error('接口调试窗口里提示不可见');
 R.tab='headers';rpRenderEdit();
 $('#replayDlg [data-rc="add"][data-rl="headers"]').click();
 const hkInput=[...document.querySelectorAll('#rpEdit [data-rl="headers"][data-rf="k"]')].at(-1);
 hkInput.focus();hkInput.value='X-Sign';hkInput.dispatchEvent(new Event('input',{bubbles:true}));
 if(document.activeElement!==hkInput||!hkInput.closest('tr').querySelector('[data-rf="v"]').readOnly)throw Error('输入 X-Sign 时丢失焦点或未自动设为只读');
 hkInput.closest('tr').querySelector('[data-rc="del"]').click();
 $('#replayDlg [data-rc="token"]').click();
 await until(()=>R.headers.find((h)=>h.k==='Authorization').v==='Bearer newest','跨窗口取同设备最新 Token');
 await rpRun(false);
 if(R.results.length!==1||!R.results[0].ok)throw Error('单次发送失败 '+JSON.stringify(R.results[0]||R.error));
 if(!$('#wbTabs .wb-tab.on .st.ok'))throw Error('标签上没有显示成功状态');
 if(!$('#rpOut .jtree'))throw Error('响应未渲染可折叠 JSON 树');
 $('#replayDlg [data-rc="jfold"]').click();
 if($('#rpOut .jtree').textContent.includes('newest'))throw Error('折叠 JSON 未生效');
 $('#replayDlg [data-rc="jopen"]').click();
 const echoed=JSON.parse(R.results[0].responseBody).data;
 if(echoed.headers['x-sign'].length!==64||echoed.headers['x-sign']==='old-sign'||echoed.headers['authorization']!=='Bearer newest')throw Error('签名或 Token 未生效 '+JSON.stringify(echoed.headers));
 if(!/^a=1&b=%E4%B8%AD&t=\d{10}&r=7&kw=a%26b%201$/.test(echoed.query)||echoed.body!=='{"name":"A","i":1}')throw Error('变量渲染错误 '+echoed.query+' '+echoed.body);
 R.detTab='diff';rpRenderOut();
 if(!$('#rpOut .rp-diff .add')||!$('#rpOut .rp-diff .del'))throw Error('对比原响应未显示差异');

 // cURL 解析：bash、$'...'、Windows cmd、-u、-G、--json、未知参数
 const c1=parseCurl(`curl 'https://api.test/v1/a?x=1' \\\n  -H 'Authorization: Bearer t' -H "X-Q: \\"q\\"" --data-raw $'{"a":"it\\'s"}' --compressed -k`);
 if(c1.method!=='POST'||c1.url!=='https://api.test/v1/a?x=1'||c1.headers[1].v!=='"q"'||c1.body!=='{"a":"it\'s"}')throw Error('bash cURL 解析错误 '+JSON.stringify(c1));
 const c2=parseCurl('curl ^"https://api.test/b^" -X PUT -H ^"content-type: application/json^" --data-raw ^"^{^\\^"k^\\^":1^}^"');
 if(c2.method!=='PUT'||c2.url!=='https://api.test/b'||c2.body!=='{"k":1}')throw Error('Windows cmd cURL 解析错误 '+JSON.stringify(c2));
 const c3=parseCurl("curl -G https://api.test/c -d a=1 -d 'b=2' -u user:pw --max-time 5 --weird");
 if(c3.method!=='GET'||c3.url!=='https://api.test/c?a=1&b=2'||c3.body||c3.headers[0].v!=='Basic dXNlcjpwdw=='||!c3.notes.some((n)=>n.includes('--weird')))throw Error('-G/-u/未知参数解析错误 '+JSON.stringify(c3));
 const c4=parseCurl("curl api.test/d --json '{\"x\":1}'");
 if(c4.method!=='POST'||c4.url!=='http://api.test/d'||!c4.headers.some((h)=>h.k==='Content-Type'&&h.v==='application/json'))throw Error('--json 解析错误 '+JSON.stringify(c4));
 let bad='';try{parseCurl("curl 'https://x")}catch(e){bad=e.message}
 if(!bad.includes('单引号'))throw Error('引号未闭合时应提示');

 // URL 栏粘贴 cURL → 新标签
 const first=R;
 $('#rpUrl').focus();
 const dt=new DataTransfer();dt.setData('text/plain',`curl '${base}/api/pasted?q=1' -H 'X-Device-ID: d1' -H 'X-Test: 1' --data-raw '{"p":1}'`);
 $('#rpUrl').dispatchEvent(new ClipboardEvent('paste',{clipboardData:dt,bubbles:true,cancelable:true}));
 if(WBS.tabs.length!==2||R===first||R.origin!=='curl'||R.method!=='POST'||R.url!==base+'/api/pasted'||R.query[0].v!=='1'||R.signMode!=='raw'||R.body!=='{\n  "p": 1\n}')throw Error('URL 栏粘贴 cURL 未新建标签 '+JSON.stringify(rpTabData(R)));
 if(!$('#rpHead').textContent.includes('粘贴的 cURL')||$('#wbTabs .wb-tab.on .nm').textContent!=='/api/pasted')throw Error('cURL 标签来源或名称错误');
 await rpRun(false);
 if(!R.results[0].ok||JSON.parse(R.results[0].responseBody).data.headers['x-test']!=='1')throw Error('cURL 标签发送失败');
 R.detTab='diff';rpRenderOut();
 if($('#rpOut [data-rd="diff"]'))throw Error('cURL 标签不应有对比原响应');

 // 导入 cURL 对话框
 $('#wbRoot [data-wc="curl"]').click();
 if(!$('#wbCurlDlg').open)throw Error('导入 cURL 对话框未打开');
 $('#wbCurlText').value="curl -X DELETE https://api.test/e";$('#wbCurlText').dispatchEvent(new Event('input'));
 if(!$('#wbCurlHint').textContent.includes('DELETE'))throw Error('导入对话框未实时识别');
 $('#wbRoot [data-wc="curlOk"]').click();
 if($('#wbCurlDlg').open||WBS.tabs.length!==3||R.method!=='DELETE')throw Error('导入 cURL 对话框导入失败');

 // 后台标签继续运行：在第一个标签开始批量，切到别的标签后回来看结果
 wbActivate(first);
 if(!$('#rpHead').textContent.includes('来源日志'))throw Error('切回标签后内容错误');
 R.plan={count:6,intervalMs:60,concurrency:2,durationS:0,stopOnFail:false};
 const bp=rpRun(true);
 await until(()=>first.results.length>=1,'批量开始');
 [...document.querySelectorAll('#wbTabs [data-wt]')][2].click();
 if(R===first||R.method!=='DELETE')throw Error('点击标签未切换');
 if(!$('#wbTabs .wb-tab .st.run'))throw Error('后台标签没有运行中状态');
 await bp;
 if(first.results.length!==6||R.results.length)throw Error('后台标签运行结果错误');
 const bodies=first.results.sort((a,b)=>a.index-b.index).map((r)=>JSON.parse(r.responseBody).data.body);
 if(bodies[1]!=='{"name":"B","i":2}'||bodies[2]!=='{"name":"A","i":3}')throw Error('批量结果错误 '+bodies.join(' | '));
 wbActivate(first);
 if(!$('#rpOut .rp-sum').textContent.includes('成功率 100.0%')||!$('#rpOut .rp-sum').textContent.includes('6 / 6'))throw Error('切回后统计未显示');

 R.plan={count:200,intervalMs:60,concurrency:1,durationS:0,stopOnFail:false};
 const p=rpRun(true);
 await until(()=>R.results.length>=3,'批量开始');
 $('#rpStop').click();
 await p;
 if(R.results.length>=20||!R.done||!R.done.stopReason.includes('停止'))throw Error('停止无效 '+R.results.length+' '+R.error);

 R.url='http://localhost:'+echo+'/api/z';rpRenderHead();
 if(!$('#rpHead .rp-env.prod'))throw Error('生产环境未标红');
 await rpRun(false);
 if(!R.confirm||R.results.length)throw Error('生产环境 POST 未要求确认');
 $('#replayDlg [data-rc="confirm"]').click();
 await until(()=>!R.running&&R.results.length===1,'确认后发送');
 if(!R.results[0].ok)throw Error('确认后发送失败');
 R.url='https://unknown.example/x';rpRenderHead();rpRenderWarn();
 if(!$('#rpWarn').textContent.includes('没有匹配到环境'))throw Error('未匹配环境时缺少提示');
 $('#replayDlg [data-rs="raw"]').click();
 if($('#rpWarn').textContent.includes('没有匹配到环境'))throw Error('原样模式不应要求环境');

 // 复制为新标签、关闭标签、保存与恢复
 $('#replayDlg [data-rc="dupTab"]').click();
 if(WBS.tabs.length!==4||R===first||R.url!==first.url||R.headers===first.headers)throw Error('复制为新标签失败');
 R.headers[0].v='changed';
 if(first.headers[0].v==='changed')throw Error('复制的标签与原标签共用了数据');
 const dupId=R.id;
 $(`#wbTabs [data-wx="${dupId}"]`).click();
 if(WBS.tabs.length!==3||WBS.tabs.some((t)=>t.id===dupId))throw Error('关闭标签失败');
 wbSave();
 const saved=JSON.parse(localStorage.getItem(WB_KEY));
 if(saved.tabs.length!==3||saved.tabs[0].origin!=='log'||saved.tabs[1].origin!=='curl'||saved.tabs[0].results)throw Error('标签没有保存 '+JSON.stringify(saved).slice(0,300));
 for(const t of [...WBS.tabs])wbCloseTab(t);
 if(WBS.tabs.length!==1||WBS.tabs[0].origin!=='blank')throw Error('关掉全部标签后应保留一个空白标签');
 report('PASS 复制 cURL；独立接口调试窗口：多标签（去重、切换、复制、关闭、保存、后台运行）、粘贴 / 导入 cURL 识别（bash / cmd / -G / -u / --json）、跨窗口最新 Token、App 签名、变量、对比原响应、批量、停止、生产确认');
 }catch(e){report('FAIL '+(main?'[日志页] ':'[接口调试窗口] ')+e.message)}
})();
</script>'''

with tempfile.TemporaryDirectory(prefix='console-replay-test-') as temp:
    script = Path(temp) / 'checks.html'
    script.write_text(checks)
    server = subprocess.Popen(['dart', 'run', 'tool/replay_e2e_server.dart', str(script)], cwd=root,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
    try:
        line = ''
        while not line.startswith('READY'):
            line = server.stdout.readline()
            if not line and server.poll() is not None:
                raise SystemExit('FAIL 服务未启动')
        _, port, echo = line.split()
        chrome = subprocess.Popen(['/Applications/Google Chrome.app/Contents/MacOS/Google Chrome', '--headless', '--disable-gpu',
                                   '--no-first-run', '--disable-popup-blocking', '--user-data-dir=' + str(Path(temp) / 'profile'),
                                   f'http://127.0.0.1:{port}/?echo={echo}'], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        timer = threading.Timer(90, lambda: (chrome.kill(), server.stdin.close()))
        timer.start()
        report = 'FAIL 未返回测试结果'
        try:
            for line in server.stdout:
                if line.startswith('RESULT '):
                    report = line[len('RESULT '):].strip()
                    break
                if chrome.poll() is not None:
                    break
        finally:
            timer.cancel()
            chrome.kill()
            chrome.wait()
    finally:
        if not server.stdin.closed:
            server.stdin.close()
        server.wait(timeout=20)
    print(report)
    if not report.startswith('PASS '):
        raise SystemExit(1)
