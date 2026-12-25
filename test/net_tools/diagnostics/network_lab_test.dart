import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/diagnostics/tools_lab.dart';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/net_tools/core/net_system.dart';
import 'package:flutter_app_console/net_tools/diagnostics/network_lab.dart';
import 'package:flutter_app_console/shared/diagnostics/observations.dart';
import 'package:flutter_app_console/shared/diagnostics/report_html.dart';

void main() {
  test('系统流量按接口分别计数，重置不产生负速率', () {
    final before = macCounters(
      'en0 1500 <Link#5> xx 2 0 1000 2 0 2000 0\nlo0 16384 <Link#1> 2 0 300 2 0 400 0',
    );
    expect(before['en0'], (1000, 2000));
    expect(before['lo0'], (300, 400));
    expect(trafficRates(before, {'en0': (1010, 2020)}, 2)['en0'], (5.0, 10.0));
    expect(trafficRates(before, {'en0': (10, 20)}, 1), isEmpty);
    expect(
      winCounters('[{"Name":"以太网","ReceivedBytes":20,"SentBytes":30}]')['以太网'],
      (20, 30),
    );
  });
  test('信号百分比与 dBm 不混用', () {
    expect(
      wifiMetrics(
        ' Signal / Noise: -49 dBm / -93 dBm\n Transmit Rate: 523',
      )['信噪比 dB'],
      44,
    );
    expect(wifiMetrics('信号 : 87%\n接收速率(Mbps) : 500')['信号 %'], 87);
  });
  test('路径 MTU 必须有实测回复，超时不能断言需要分片', () async {
    final a = await estimateMtu((n) async => n <= 1440 ? true : false);
    expect(a, (1440, true));
    expect(await estimateMtu((n) async => null), (null, false));
    expect(await estimateMtu((n) async => n == 576 ? true : null), (
      576,
      false,
    ));
  });
  test('HTML 报告转义动态数据，保留实测值', () {
    final page = networkHtml([
      (
        '<script>',
        '</pre><script>alert(1)</script>',
        [
          Observation(DateTime.now(), 'a', 'ok', metrics: {'延迟 ms': 42}),
        ],
      ),
    ]);
    expect(page, contains('&lt;script&gt;'));
    expect(page, isNot(contains('<script>')));
    expect(page, contains('42'));
  });
  test('curl 实际连接本机，区分首次请求与连接复用', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) {
      r.response.statusCode = 200;
      r.response.close();
    });
    try {
      final rows = await compareConnections(
        Uri.parse('http://127.0.0.1:${server.port}'),
        NetProcesses(),
        proxy: null,
      );
      expect(rows.length, 2);
      expect(rows.first.facts['协议'], '1.1');
      expect(rows.last.facts['连接'], '复用');
    } finally {
      await server.close(force: true);
    }
  }, skip: !(Platform.isWindows || Platform.isMacOS));

  testWidgets('四种专项诊断在暗色窄屏依次可打开', (t) async {
    t.view.physicalSize = const Size(540, 460);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    for (final mode in LabMode.values) {
      await t.pumpWidget(
        MaterialApp(
          theme: ThemeData.dark(),
          home: Scaffold(body: NetworkLabTool(mode, key: ValueKey(mode))),
        ),
      );
      await t.pumpAndSettle();
      expect(find.text(mode.title), findsOneWidget);
      expect(t.takeException(), isNull);
    }
  });

  test('读取显式系统代理，PAC 与 URL 凭据不进入命令参数', () {
    expect(
      proxyAddress('系统代理 HTTPS 127.0.0.1:8050，HTTP 127.0.0.1:8051', 'https'),
      'http://127.0.0.1:8050',
    );
    expect(
      proxyAddress('系统代理 代理 http=localhost:8080;https=localhost:8090', 'https'),
      'http://localhost:8090',
    );
    expect(proxyAddress('http://a:b@host:5555', 'https'), isNull);
    expect(proxyAddress('系统代理 PAC https://host/auto.pac', 'https'), isNull);
  });
}
