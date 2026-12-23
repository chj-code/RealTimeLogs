// 「重写请求」端到端测试用：启动分析器服务（临时签名设置）与一个回显接口。
// 用法：dart run tool/replay_e2e_server.dart <注入页面的测试脚本文件>
// 输出一行 `READY <分析器端口> <回显接口端口>`；页面 POST `/__result` 时输出 `RESULT …`。
// stdin 关闭后退出。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_app_console/relay/relay_server.dart';
import 'package:flutter_app_console/replay/replay_api.dart';
import 'package:flutter_app_console/replay/replay_settings.dart';

Future<void> main(List<String> args) async {
  final temp = await Directory.systemTemp.createTemp('replay_e2e');
  final store = ReplaySettingsStore(file: File('${temp.path}/s.json'));
  await store.save(
    const ReplaySettings([
      ReplayEnv(name: 'local', hosts: ['127.0.0.1'], secret: 'e2e-secret'),
      ReplayEnv(
        name: 'prod',
        hosts: ['localhost'],
        secret: 'e2e-secret',
        production: true,
      ),
    ]),
  );
  final echo = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  echo.listen((req) async {
    final body = await utf8.decodeStream(req);
    if (req.uri.path == '/__result') {
      stdout.writeln('RESULT ${body.replaceAll('\n', ' ')}');
      await req.response.close();
      return;
    }
    final headers = <String, String>{};
    req.headers.forEach((k, v) => headers[k] = v.join(','));
    req.response
      ..headers.contentType = ContentType.json
      ..write(
        jsonEncode({
          'code': req.uri.path == '/fail' ? 500 : 200,
          'data': {
            'method': req.method,
            'path': req.uri.path,
            'query': req.uri.query,
            'headers': headers,
            'body': body,
          },
        }),
      );
    await req.response.close();
  });
  final script = await File(args.single).readAsString();
  final html = (await File('assets/viewer/index.html').readAsString())
      .replaceFirst(
        '/* ANALYTICS_DOCUMENT */',
        await File('assets/viewer/analytics_document.js').readAsString(),
      )
      .replaceFirst('</body>', '$script</body>');
  final server = RelayServer(
    loadViewer: () async => html,
    replayApi: ReplayApi(store: store),
  );
  final port = await server.startViewer();
  stdout.writeln('READY $port ${echo.port}');
  await stdin.drain<void>();
  await server.dispose();
  await echo.close(force: true);
  await temp.delete(recursive: true);
}
