"""Desktop WebView checks with mock projects and no native side effects."""
import html
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[3]
CHROME = shutil.which('google-chrome') or shutil.which('chromium') or '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
CASES = {
    'viewer/index': """
      toast('独立浏览器提示');
      check(document.getElementById('toast').offsetHeight,'missing standalone viewer toast');
      window.__facHost=true;
      await checkToast(toast);
      check(!document.getElementById('toast').offsetHeight,'duplicate viewer toast');
      check(!window.themeEvents.length, 'cached theme overrode host during startup');
      checkThemes();
      U.side.w = 400; U.detail.w = 500; applyLayout();
      const body = $('#body');
      check(body.scrollWidth <= body.clientWidth, 'saved widths clip details');
      for (const pane of ['side','detail']) {
        const node = $('#'+pane);
        if(node.classList.contains('collapsed'))node.querySelector('.rail').click();
        check(!node.classList.contains('collapsed') && node.getBoundingClientRect().right<=innerWidth, pane+' inaccessible');
      }
      if(innerWidth<695){
        $('#detail [data-act="fold"]').click();
        check($('main').clientWidth>innerWidth-100,'list did not expand');
      }
      const e=toEntry({id:1,time:'2026-12-08T12:00:00',type:'route',message:'home'},{name:'s',label:'A'});
      S.imports=[{id:'example',name:'sample',entries:[e]}]; S.source='example';
      S.f.q=S.qInput='absent'; refresh();
      check($('#btnFilterJsonl').disabled && !$('#btnJsonl').disabled, 'empty export enabled');
      const clear=$('#listBox [data-act="resetAll"]');
      check(!!clear,'missing empty list reset');
      clear?.click();
      check(!$('#btnFilterJsonl').disabled, 'filtered export stays disabled');
      check(S.view.length===1 && S.source==='example','reset changed source or missed logs');
      if(innerWidth<695){
        selectEntry(e,false);
        check(!$('#detail').classList.contains('collapsed'),'selection did not show details');
      }
    """,
    'translation/maintenance': """
      await checkToast(notify);
      check($('toast').classList.contains('hidden'),'duplicate translation toast');
      document.documentElement.style.setProperty('--filters','420px');
      document.documentElement.style.setProperty('--aside','560px');
      for(const mode of ['maintenance','collaboration']){
        const entry={zh:'设置',en:'Settings',mode:'resolve',parameterNames:[],source:{file:'lib/lang/generated/app.dart',line:1}};
        window.translationHost({mode,root:'/project',branch:'dev',entries:{'app.settings':entry},changes:{},removed:[],busy:false,canInvite:true});
        checkThemes();
        check(document.querySelector('.mainCol').clientWidth>=300 && $('workspace').scrollWidth<=$('workspace').clientWidth,mode+' table clipped');
        $('query').value='absent'; $('query').dispatchEvent(new Event('input'));
        $('changeChips').querySelector('[data-change="changed"]').click();
        const reset=$('empty').querySelector('button');
        check(!!reset,mode+' missing reset'); reset?.click();
        check($('rows').children.length && !$('query').value,mode+' filters not cleared');
      }
    """,
    'packaging/index': """
      await checkToast(notify);
      const state={revision:1,ready:true,busy:false,mac:true,root:'/project',connected:false,status:{branch:'stale',recent_jobs:['job-1']},draft:{},job:{},log:''};
      window.translationHost(state);
      checkThemes();
      check($('build').disabled && $('preview').disabled && $('branchName').textContent==='未连接','offline controls or stale branch');
      check(!$('refresh').disabled,'retry unavailable');
      const reconnect=[];
      window.flutter_inappwebview={callHandler:async(_,request)=>{reconnect.push(request);return {}}};
      $('refresh').click();
      check(reconnect[0]?.action==='connect','retry should reconnect');
      await new Promise(resolve=>setTimeout(resolve,10));
      window.translationHost({...state,revision:2,connected:true});
      check(!$('build').disabled && $('branchName').textContent==='stale','reconnect failed');
      check($('historyList').querySelector('button')?.textContent==='查看结果','history result action missing');
      const calls=[];
      window.flutter_inappwebview={callHandler:async(_,request)=>{calls.push(request);return {}}};
      $('historyList').querySelector('button').click();
      check(calls[0]?.action==='history' && calls[0].jobId==='job-1','wrong history request');
      window.translationHost({...state,revision:3,connected:true,historyBrowse:true,job:{job_id:'job-1',state:'failed'},
        lastResult:{buildJob:{artifacts:[{path:'other.apk'}]}}});
      check($('resultDialog').open && $('resultTitle').textContent==='历史结果 · 失败' &&
        !$('resultArtifacts').textContent.includes('other.apk'),'stale history artifacts');
      $('resultDialog').close();
      const split=$('split');
      if(innerWidth<1100){
        $('jumpToLog').click();
        check(split.scrollTop>0,'progress shortcut unavailable');
      }
      fitActions();
      check(split.getBoundingClientRect().bottom<=document.querySelector('.actions').getBoundingClientRect().top,'actions overlap content');
      split.scrollTop=split.scrollHeight;
      check($('logPane').getBoundingClientRect().bottom<=split.getBoundingClientRect().bottom+1 &&
        (split.scrollHeight<=split.clientHeight+1 || getComputedStyle(split).overflowY==='auto'),'progress pane inaccessible');
    """,
}
SCRIPT = """
<script>
(async() => {
  const errors=[];
  const check=(ok,message)=>{if(!ok)errors.push(message)};
  async function checkToast(show){
    const previous=window.flutter_inappwebview;
    const calls=[];
    window.flutter_inappwebview={callHandler:async (name,text)=>{calls.push([name,text]);return true}};
    await show('操作完成');
    check(calls.length===1 && calls[0][0]==='facToast' && calls[0][1]==='操作完成','missing global toast');
    window.flutter_inappwebview=previous;
  }
  function checkThemes(){
    for(const theme of ['dark','light','dark']){
      window.__facSetTheme(theme);
      const style=getComputedStyle(document.body);
      const dark=theme==='dark';
      check(style.colorScheme===theme && style.backgroundColor===(dark?'rgb(18, 22, 29)':'rgb(244, 247, 251)') &&
        style.color===(dark?'rgb(230, 235, 242)':'rgb(28, 36, 48)'), 'incorrect '+theme+' colors');
    }
  }
  try { CHECKS } catch(e){errors.push(e.stack)}
  const report=document.createElement('output');
  report.id='desktop-check'; report.textContent=errors.join(' / ')||'PASS';
  document.body.append(report);
})();
</script>
"""
with tempfile.TemporaryDirectory() as tmp:
    failures = []
    for page, checks in CASES.items():
        source = (ROOT/'assets'/(page+'.html')).read_text()
        if page.startswith('viewer'):
            source = source.replace('<head>', '''<head><script>
              window.themeEvents=[];
              window.flutter_inappwebview={callHandler:async (name, theme)=>{
                if(name==='facTheme')window.themeEvents.push(theme);
              }};
              localStorage.setItem('flutter-app-console-ui', JSON.stringify({theme:'light'}));
            </script>''')
            source = source.replace('/* ANALYTICS_DOCUMENT */', (ROOT/'assets/viewer/analytics_document.js').read_text())
        path = Path(tmp)/(page.replace('/', '_')+'.html')
        path.write_text(source.replace('</body>', SCRIPT.replace('CHECKS', checks)+'</body>'))
        widths = (550, 760, 1280) if page.startswith('viewer') else (760, 1280)
        for width in widths:
            result = subprocess.run([CHROME, '--headless', '--disable-gpu', '--no-first-run',
                '--user-data-dir='+str(Path(tmp)/'profile'), f'--window-size={width},670',
                '--virtual-time-budget=1500', '--dump-dom', path.as_uri()],
                capture_output=True, text=True, timeout=40, check=True)
            report = re.search(r'<output id="desktop-check">(.*?)</output>', result.stdout, re.S)
            message = html.unescape(report[1]) if report else 'missing report'
            print(page, width, message)
            if message != 'PASS':
                failures.append((page, width))
    if failures:
        raise SystemExit(f'Failed {failures}')


    # 直接给 iframe 设置分屏后的内容尺寸，避免浏览器最小窗口尺寸掩盖溢出。
    sizes = [(330, 630), (860, 210), (1190, 285), (1280, 148)]
    frames = []
    for panel in ['viewer', 'device_log']:
        source = (ROOT/'assets'/panel/'index.html').read_text()
        (Path(tmp)/f'{panel}.html').write_text(source)
        frames.extend(f'<iframe src="{panel}.html" width="{w}" height="{h}"></iframe>'
                      for w, h in sizes)
    path = Path(tmp)/'split.html'
    path.write_text(''.join(frames) + '''<script>
      window.onload = () => setTimeout(() => {
        const errors = [];
        for (const frame of document.querySelectorAll('iframe')) {
          const doc = frame.contentDocument;
          const get = id => doc.getElementById(id);
          const check = (ok, message) => {
            if (!ok) errors.push(frame.src + ' ' + frame.width + 'x' + frame.height + ' ' + message);
          };
          const rect = (get('loglist') || get('listBox')).getBoundingClientRect();
          check(Math.min(+frame.height, rect.bottom) - rect.top >= 32, 'no visible log rows');
          if (get('start')) {
            check(get('start').getBoundingClientRect().bottom <= +frame.height, 'capture hidden');
            if (+frame.height <= 430) {
              const toggle = get('filterToggle');
              check(toggle.offsetWidth && !get('search').offsetWidth, 'compact filters');
              toggle.click();
              check(get('search').offsetWidth, 'filter controls inaccessible');
              toggle.click();
              const bar = doc.querySelector('.toolbar');
              bar.scrollLeft = bar.scrollWidth;
              check(get('openEnv').getBoundingClientRect().right <= +frame.width, 'environment hidden');
            }
          } else {
            get('menuExport').open = true;
            const popup = get('menuExport').querySelector('.mp');
            check(popup.getBoundingClientRect().bottom <= +frame.height, 'export clipped');
          }
        }
        document.body.dataset.split = errors.join(' / ') || 'PASS';
      }, 350);
    </script>''')
    result = subprocess.run([CHROME, '--headless', '--disable-gpu', '--no-first-run',
        '--allow-file-access-from-files', '--user-data-dir='+str(Path(tmp)/'profile'),
        '--virtual-time-budget=2500', '--dump-dom', path.as_uri()],
        capture_output=True, text=True, timeout=40, check=True)
    report = re.search(r'data-split="([^"]*)"', result.stdout)
    if not report or report[1] != 'PASS':
        raise SystemExit(report[1] if report else 'missing split report')
    print('split panes', sizes, 'PASS')
