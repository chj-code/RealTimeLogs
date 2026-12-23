"""硬件设备页：左右面板分隔线可调宽度（键盘 / 双击恢复 / 持久化）。"""
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import threading
from urllib.parse import unquote
import shutil
import subprocess
import tempfile

page = (Path(__file__).resolve().parents[1] / "assets/device_log/index.html").read_text(encoding="utf-8")
browser = os.getenv("CHROME") or shutil.which("chrome") or shutil.which("chromium")
if not browser:
    browser = (r"C:\Program Files\Google\Chrome\Application\chrome.exe" if os.name == "nt"
               else "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome")
checks = r"""
window.__calls = [];
window.flutter_inappwebview = {callHandler: async (_, r) => { window.__calls.push(r); return {}; }};
(async () => {
  try {
    const check = (v, m) => { if (!v) throw Error(m); };
    const settle = () => new Promise(r => setTimeout(r, 60));
    await settle();
    const handles = document.querySelectorAll('.split-handle');
    check(handles.length === 3, '日志/烧录/诊断三处都有分隔线');
    const side = document.querySelector('#viewLogs > .side');
    const h = document.querySelector('#viewLogs > .split-handle');
    check(getComputedStyle(h).display !== 'none', '日志页分隔线可见');
    const w0 = side.getBoundingClientRect().width;
    h.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowRight', bubbles: true}));
    await settle();
    const w1 = side.getBoundingClientRect().width;
    check(w1 > w0 + 8, '右移后概览变宽 ' + w0 + '→' + w1);
    check(JSON.parse(localStorage.getItem('flutter-app-console-device-log-layout')).side > w0, '宽度已记住');
    h.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowLeft', bubbles: true}));
    for (let i = 0; i < 20; i++) h.dispatchEvent(new KeyboardEvent('keydown', {key: 'ArrowLeft', bubbles: true}));
    await settle();
    check(side.getBoundingClientRect().width >= 199, '不会小于最小宽度');
    h.dispatchEvent(new MouseEvent('dblclick', {bubbles: true}));
    await settle();
    check(Math.abs(side.getBoundingClientRect().width - w0) < 2, '双击恢复默认宽度');
    check(!JSON.parse(localStorage.getItem('flutter-app-console-device-log-layout') || '{}').side, '默认宽度不再保存');
    document.querySelector('#viewLogs').classList.add('wide');
    await settle();
    check(getComputedStyle(h).display === 'none', '全屏日志时隐藏分隔线');
    // 拖入固件：分块上传，非 .bin 被拒绝
    const flash = document.querySelector('#viewFlash');
    flash.classList.remove('hidden');
    document.querySelector('#pickFw').disabled = false;
    const drop = (files) => {
      const dt = new DataTransfer();
      files.forEach(f => dt.items.add(f));
      flash.dispatchEvent(new DragEvent('drop', {dataTransfer: dt, bubbles: true, cancelable: true}));
    };
    const big = new File([new Uint8Array(800 * 1024)], 'firmware.bin');
    drop([big]);
    // 等待实际的分块传输结束，不能仅靠调用次数判断（还有别的宿主事件）。
    check(flash.classList.contains('drop-busy'), '拖入固件后进入读取状态');
    await new Promise(resolve => {
      const observer = new MutationObserver(() => {
        if (!flash.classList.contains('drop-busy')) {
          observer.disconnect();
          resolve();
        }
      });
      observer.observe(flash, {attributes:true, attributeFilter:['class']});
    });
    const chunks = window.__calls.filter(c => c.action === 'dropFirmware');
    check(chunks.length === 2 && chunks[0].total === 2 && chunks[1].index === 1 && chunks[0].name === 'firmware.bin', '拖入 .bin 按块交给桌面端 ' + JSON.stringify(window.__calls.map(c => c.action)));
    check(chunks[0].data.length > 0, '块内容为 base64');
    window.__calls.length = 0;
    drop([new File(['x'], 'notes.txt')]);
    await new Promise(r => setTimeout(r, 200));
    check(!window.__calls.some(c => c.action === 'dropFirmware'), '非 .bin 不上传');
    // 设备诊断页：滚轮不能被全局拦截，且能真正滚动
    flash.classList.add('hidden');
    const diag = document.querySelector('#viewDiagnosis');
    diag.classList.remove('hidden');
    const filler = document.createElement('div');
    filler.style.height = '3000px';
    diag.append(filler);
    await settle();
    const ev = new WheelEvent('wheel', {deltaY: 120, bubbles: true, cancelable: true});
    diag.querySelector('.flash-card').dispatchEvent(ev);
    check(!ev.defaultPrevented, '诊断页滚轮不被拦截');
    document.querySelector('#viewLogs').classList.add('hidden');
    await new Promise(res => setTimeout(res, 120));   // 原生滚轮刚触发过，兜底滚动会在 60ms 内让位
    const r = diag.getBoundingClientRect();
    window.__facWheel(r.left + 40, r.top + 40, 0, 200);
    await new Promise(res => setTimeout(res, 120));
    check(diag.scrollTop > 0, '诊断页可滚动 ' + diag.scrollTop);
    filler.remove();
    document.body.dataset.testResult = 'PASS device log splitters';
  } catch (e) { document.body.dataset.testResult = 'FAIL ' + e.stack; }
  location.replace('/result?'+encodeURIComponent(document.body.dataset.testResult));
})();
"""

# FileReader 按真实时间异步读取，使用本机回执避免虚拟计时器提前结束页面。
class SplitTest(BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path.startswith('/result?'):
            self.server.report = unquote(self.path.split('?', 1)[1])
            self.send_response(204)
            self.end_headers()
            self.server.done.set()
            return
        if self.path != '/':
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header('Content-Type', 'text/html; charset=utf-8')
        self.end_headers()
        self.wfile.write(page.replace("</body>", "<script>" + checks + "</script></body>").encode())

    def log_message(self, *args):
        pass


with tempfile.TemporaryDirectory() as tmp, ThreadingHTTPServer(('127.0.0.1', 0), SplitTest) as server:
    server.done = threading.Event()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    chrome = subprocess.Popen([browser, "--headless", "--disable-gpu", "--no-first-run",
        "--user-data-dir=" + str(Path(tmp) / "profile"), "--window-size=1280,800",
        f"http://127.0.0.1:{server.server_port}/"], stderr=subprocess.DEVNULL)
    try:
        if not server.done.wait(30):
            raise SystemExit('未收到硬件分屏测试结果')
        print(server.report)
        if not server.report.startswith('PASS'):
            raise SystemExit(1)
    finally:
        chrome.terminate()
        chrome.wait(timeout=10)
        server.shutdown()
