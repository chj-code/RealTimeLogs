"""HTML 翻译页浏览器回归：python3 tool/test_translation_html.py [--chrome 可执行文件]

不依赖第三方 Python 包；使用独立临时 Chrome 配置和模拟桥接，不写入真实项目。
"""
import argparse
import html
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--chrome', default=shutil.which('google-chrome') or shutil.which('chromium') or '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome')
    args = parser.parse_args()
    snapshot = {
        'name': 'iot-app', 'branch': 'dev',
        'entries': {
            'account.settings.title': {'zh': '设置', 'en': 'Settings'},
            'account.settings.language': {'zh': '语言切换', 'en': 'Language'},
            'account.settings.theme': {'zh': '选择浅色或者深色模式', 'en': 'Choose a light or dark appearance'},
            'account.about.title': {'zh': '关于我们', 'en': 'About us'},
        },
        'reviews': {}, 'pages': {'account.settings': {'name': '设置'}, 'account.about': {'name': '关于我们'}},
    }
    state = {'revision': 1, 'editorVersion': 0, 'snapshot': snapshot, 'path': '/preview/iot-app',
             'selected': 'account.settings.theme', 'editable': True, 'busy': False, 'dirty': False,
             'remote': False, 'statuses': {}, 'references': [], 'peers': []}
    mock = '''window.translationRequests=[];window.flutter_inappwebview={callHandler:async(_,r)=>{window.lastTranslationRequest=r;window.translationRequests.push(r);
      if(r.action==='resolveRefresh'||r.action==='cancelRefresh')preview.refreshMerge=null;
      if(r.action==='select'){preview.selected=r.key;preview.editorVersion++;preview.draft=null}
      if(r.action==='draft'){preview.draft=r.value;preview.dirty=true;preview.statuses[r.key]='未保存'}
      if(r.action==='searchUnused'){preview.unusedKeys=['account.settings.language'];preview.unusedCurrent=true;preview.unusedSearching=false}
      if(r.action==='cancelUnused'){preview.unusedKeys=null;preview.unusedCurrent=false;preview.unusedSearching=false;preview.unusedError=null}
      if(r.action==='search'){preview.searched=true;preview.references=[{file:'lib/page.dart',line:12,code:'Text(L10n.account.settings.theme)'}]}
      preview.revision++;return {state:structuredClone(preview)}}};window.translationHost(preview);'''
    source = (ROOT / 'assets/translation/index.html').read_text()
    assertions = (ROOT / 'tool/translation_html_assertions.js').read_text()
    source = source.replace('</body>', '<script>const preview=' + json.dumps(state, ensure_ascii=False) + ';' + mock + '</script><script>' + assertions + '</script></body>')
    with tempfile.TemporaryDirectory(prefix='biqu-html-test-') as temp:
        target = Path(temp) / 'test.html'
        target.write_text(source)
        result = subprocess.run([args.chrome, '--headless', '--disable-gpu', '--no-first-run',
                                 '--user-data-dir=' + str(Path(temp) / 'profile'), '--window-size=800,900',
                                 '--virtual-time-budget=8000', '--dump-dom', target.as_uri()],
                                capture_output=True, text=True, timeout=45)
        match = re.search(r'data-test-result="([^"]*)"', result.stdout)
        report = html.unescape(match.group(1)) if match else 'FAIL 浏览器未返回验证结果\n' + result.stderr[-2000:]
        print(report)
        if result.returncode or not report.startswith('PASS '):
            raise SystemExit(1)


if __name__ == '__main__':
    main()
