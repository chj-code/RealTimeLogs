"""用界面同款参数直连项目的打包 MCP 服务，检查状态、代码变更与命令预览。

用法：python3 tool/e2e_packaging_mcp.py <项目根目录> [--preflight]
--preflight 额外调用一次真实构建入口，只到 Git 预检确认为止，不会真正开始打包。
"""
import json
import subprocess
import sys
import time

root = sys.argv[1]
preflight = '--preflight' in sys.argv
proc = subprocess.Popen([sys.executable, '-u', '-X', 'utf8', f'{root}/tool/mcp/server.py'], cwd=root,
                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
seq = 0


def request(method, params):
    global seq
    seq += 1
    proc.stdin.write(json.dumps({'jsonrpc': '2.0', 'id': seq, 'method': method, 'params': params}) + '\n')
    proc.stdin.flush()
    while True:
        line = proc.stdout.readline()
        if not line:
            raise SystemExit('服务退出：' + proc.stderr.read()[-3000:])
        reply = json.loads(line)
        if reply.get('id') == seq:
            if reply.get('error'):
                raise SystemExit(f'{method} 失败：{reply["error"]}')
            return reply['result']


def call(name, args=None):
    result = request('tools/call', {'name': name, 'arguments': args or {}})
    if result.get('isError'):
        raise SystemExit(f'{name} 报错：' + '\n'.join(c.get('text', '') for c in result.get('content', [])))
    return result.get('structuredContent') or json.loads(result['content'][0]['text'])


def wait(job_id):
    cursor, log = 0, ''
    for _ in range(600):
        status = call('iot_job_status', {'job_id': job_id, 'cursor': cursor})
        cursor, log = status.get('cursor', cursor), log + (status.get('log') or '')
        if status['state'] not in ('running', 'querying', 'cancelling') and not status.get('has_more'):
            return status, log
        time.sleep(0.2)
    raise SystemExit('预览超时')


request('initialize', {'protocolVersion': '2025-06-18', 'capabilities': {}, 'clientInfo': {'name': 'e2e', 'version': '1'}})
proc.stdin.write(json.dumps({'jsonrpc': '2.0', 'method': 'notifications/initialized'}) + '\n')
proc.stdin.flush()

status = call('iot_status')
print('分支:', status['branch'], '| 调试入口支持:', status.get('debug_entry_supported'),
      '| 工作区:', status['working_tree'].strip() or '干净', '| 运行中任务:', status['active_jobs'])
missing = [k for k, v in status['tools'].items() if not v]
print('本机工具缺失:', missing or '无')

# 与 index.html「查看代码变更」相同：内测 + 预发布，平台 all 时按 apk 记录查基准。
changes = call('iot_changes', {'artifact': 'apk', 'internal': True, 'include_diff': True, 'environment': 'preprod'})
head = subprocess.run(['git', 'rev-parse', 'HEAD'], cwd=root, capture_output=True, text=True).stdout.strip()
print('变更基准:', changes.get('baseline_source'), (changes.get('base') or '')[:8], '| 文件数:', changes.get('total_files', len(changes.get('files', []))),
      '| 提交:', len(changes.get('commit_subjects') or []), '| HEAD:', head[:8])

# 与 index.html args(preview) 相同：内测 + 预发布 + 调试入口，双平台。
build = {'artifact': 'all', 'internal': True, 'beta': False, 'upload': False, 'dry_run': True,
         'debug_entry': True, 'environment': 'preprod', 'ios_export_method': 'development', 'include_aab': False}
started = call('iot_build_start', build)
final, log = wait(started['job_id'])
print('预览结果:', final['state'], '退出码', final.get('exit_code'))
print(log.strip()[-2500:])

if preflight:
    real = dict(build, dry_run=False)
    real.pop('upload')
    real['upload'] = False
    result = call('iot_build_start', real)
    if result.get('state') == 'awaiting_confirmation':
        print('真实构建入口：Git 预检需要确认（未继续）:', result.get('warnings'))
    else:
        print('真实构建已启动，立即取消:', result.get('job_id'))
        print(call('iot_job_cancel', {'job_id': result['job_id']}))
        wait(result['job_id'])

proc.stdin.close()
proc.wait(timeout=60)
