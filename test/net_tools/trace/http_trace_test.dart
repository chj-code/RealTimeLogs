import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/core/probe_attempt.dart';
import 'package:flutter_app_console/net_tools/http/http_chain.dart';
import 'package:flutter_app_console/net_tools/http/http_request.dart';
import 'package:flutter_app_console/net_tools/http/http_tool.dart';
import 'package:flutter_app_console/net_tools/net_tools_page.dart';
import 'package:flutter_test/flutter_test.dart';

Future<HttpChain> run(ProbeRequest req) async {
  final chain = HttpChain(req);
  final attempt = ProbeAttempt();
  const timeout = Duration(seconds: 3);
  await attempt.run(timeout, () => chain.run(attempt, timeout, (_) {}));
  return chain;
}

void main() {
  test('导入接口保留重复参数与中文正文，按 UTF-8 字节写入，历史不含请求头值和请求体', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final draft = RequestDraft.fromMap({
      'url': 'http://127.0.0.1:${server.port}/api?fixed=ok',
      'query': {
        'q': ['A B', '中文'],
      },
      'headers': {'X-Test': 'only-on-wire', 'Content-Length': '1'},
      'body': {'message': '中文正文'},
    });
    expect(draft.notes.join(), contains('Content-Length'));
    final req = ProbeRequest(
      draft.url,
      method: draft.method,
      headers: draft.headers,
      body: draft.body,
    );
    server.listen((r) async {
      expect(r.method, 'POST');
      expect(r.uri.queryParametersAll['q'], ['A B', '中文']);
      expect(r.uri.queryParameters['fixed'], 'ok');
      expect(r.headers.value('X-Test'), 'only-on-wire');
      expect(r.contentLength, utf8.encode(draft.body).length);
      expect(await utf8.decodeStream(r), draft.body);
      r.response.headers.set('Server-Timing', 'db;dur=5');
      r.response.write('ok');
      await r.response.close();
    });
    final chain = await run(req);
    expect(chain.hops.single.timing.bodyPreview, 'ok');
    expect(chain.trace.toLowerCase(), contains('server-timing'));
    expect(chain.trace, contains('已写入请求头'));
    expect(chain.trace, isNot(contains('only-on-wire')));
    expect(chain.trace, isNot(contains('中文正文')));
  });
  test('同源跳转逐跳记录，循环、不同端口和非 GET 请求不自动重发', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    addTearDown(() => other.close(force: true));
    var crossed = 0;
    other.listen((r) {
      crossed++;
      r.response.close();
    });
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((r) async {
      await r.drain<void>();
      final path = r.uri.path;
      if (path == '/done') {
        r.response.write('done');
      } else {
        r.response.statusCode = 307;
        r.response.headers.set('location', switch (path) {
          '/start' => '/next',
          '/loop' => '/loop',
          '/cross' => 'http://127.0.0.1:${other.port}/other',
          _ => '/done',
        });
      }
      await r.response.close();
    });
    final ok = await run(ProbeRequest('$base/start', follow: true));
    expect(ok.hops.length, 3);
    expect(ok.trace, contains('第 3 跳'));
    expect(ok.hops.last.timing.bodyPreview, 'done');
    expect(
      (await run(ProbeRequest('$base/loop', follow: true))).stopped,
      contains('循环'),
    );
    expect(
      (await run(ProbeRequest('$base/cross', follow: true))).stopped,
      contains('跨源'),
    );
    expect(crossed, 0);
    expect(
      (await run(
        ProbeRequest('$base/start', method: 'POST', follow: true),
      )).hops.length,
      1,
    );
  });
  test('拒绝不支持的方法、相对路径、非法请求头和 GET 正文', () {
    const url = 'https://example.test';
    expect(() => ProbeRequest(url, method: 'UNKNOWN'), throwsFormatException);
    expect(() => ProbeRequest('/api'), throwsFormatException);
    expect(() => ProbeRequest(url, body: 'a'), throwsFormatException);
    expect(
      () => ProbeRequest(url, headers: 'Host: test'),
      throwsFormatException,
    );
    expect(
      () => RequestDraft.fromMap({
        'url': url,
        'headers': {'X-Test': 'a\nb'},
      }),
      throwsFormatException,
    );
  });
  test('分块长度、扩展和尾部跨包，服务端保持连接时也能结束，保留服务端追踪标识', () async {
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close());
    Socket? client;
    addTearDown(() => client?.destroy());
    server.listen((socket) {
      client = socket;
      var sent = false;
      socket.listen((_) async {
        if (sent) return;
        sent = true;
        for (final text in [
          'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nX-Trace-ID: server-test\r\n\r\n2;ext=x\r',
          '\nhi\r\n1\r\n!\r',
          '\n0\r\nExtra: test\r\n\r\n',
        ]) {
          socket.write(text);
          await socket.flush();
          await Future<void>.delayed(const Duration(milliseconds: 8));
        }
      });
    });
    final result = await run(
      ProbeRequest(
        'http://127.0.0.1:${server.port}/',
        headers: 'X-Request-ID: local-test',
      ),
    );
    expect(result.hops.single.timing.bodyPreview, 'hi!');
    expect(result.hops.single.timing.bodyBytes, 3);
    expect(result.trace, contains('server-test'));
    expect(result.trace, contains('local-test'));
  });
  testWidgets('从 App 端日志直达编辑页，应用后需手动确认写入，取消不发送', (tester) async {
    final key = GlobalKey<NetToolsPageState>();
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData.dark(),
        home: Scaffold(body: NetToolsPage(key: key, active: true)),
      ),
    );
    key.currentState!.openHttp({
      'method': 'POST',
      'url': 'https://example.test/api?a=1',
      'headers': [
        {'k': 'X-Test', 'v': 'sample'},
      ],
      'body': '{"k":1}',
    });
    await tester.pumpAndSettle();
    expect(find.text('X-Test: sample'), findsOneWidget);
    expect(find.text('{"k":1}'), findsOneWidget);
    await tester.tap(find.text('应用到检查页'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('发送并跟踪'));
    await tester.pumpAndSettle();
    expect(find.text('确认发送 1 次 POST 请求？'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移除接口'));
    await tester.pumpAndSettle();
    expect(find.text('导入接口'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
  testWidgets('cURL 通过解析器填入编辑器，不自动发送', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: HttpTool(
            parseCurl: (input) async {
              expect(input, 'curl https://example.test/api');
              return {
                'url': 'https://example.test/api',
                'method': 'GET',
                'body': '',
                'headers': [],
              };
            },
          ),
        ),
      ),
    );
    await tester.tap(find.text('导入接口'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(TextField),
          )
          .first,
      'curl https://example.test/api',
    );
    await tester.tap(find.text('解析'));
    await tester.pumpAndSettle();
    expect(find.text('https://example.test/api'), findsOneWidget);
    await tester.tap(find.text('应用到检查页'));
    await tester.pumpAndSettle();
    expect(find.text('发送并跟踪'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
