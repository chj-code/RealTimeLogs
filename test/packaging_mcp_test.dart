import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/packaging/packaging_mcp_client.dart';

void main() {
  test('stdio 握手、结构化结果、服务错误和带空格项目路径', () async {
    final dir = await Directory.systemTemp.createTemp('packaging bridge ');
    final client = PackagingMcpClient();
    try {
      final script = File('${dir.path}/tool/mcp/server.py');
      await script.parent.create(recursive: true);
      await script.writeAsString(r'''
import json,sys
initialized=False
for line in sys.stdin:
 r=json.loads(line)
 if r['method']=='notifications/initialized':
  initialized=True
  continue
 if r['method']=='initialize':
  result={'protocolVersion':'2025-06-18'}
 else:
  assert initialized
  if r['params']['name']=='fail':
   result={'isError':True,'content':[{'type':'text','text':'explicit failure'}]}
  else:
   result={'structuredContent':{'state':'partial','log':'中文日志','arguments':r['params']['arguments']}}
 print(json.dumps({'jsonrpc':'2.0','id':r['id'],'result':result}),flush=True)
''');
      await client.connect(dir.path);
      final result = await client.call('iot_status', {
        'text': r'shell $() 不执行',
      });
      expect(result['state'], 'partial');
      expect(result['log'], '中文日志');
      expect((result['arguments'] as Map)['text'], r'shell $() 不执行');
      await expectLater(client.call('fail'), throwsA(isA<StateError>()));
    } finally {
      await client.close();
      await dir.delete(recursive: true);
    }
  });
  test('缺少项目 MCP 时不启动其它命令', () async {
    final dir = await Directory.systemTemp.createTemp('packaging-missing');
    final client = PackagingMcpClient();
    try {
      await expectLater(client.connect(dir.path), throwsA(isA<StateError>()));
    } finally {
      await client.close();
      await dir.delete(recursive: true);
    }
  });
}
