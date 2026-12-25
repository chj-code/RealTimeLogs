import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/net_tools/core/probe_batch.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';

void main() {
  test('Ping、授时和证书日志区分成功、失败、超时、提醒与恢复', () {
    final cases = <String, NetState>{
      '#1  12:01:00.100  12.2 ms  TTL=64': NetState.ok,
      '#2  12:01:00.250  丢包 · 请求超时': NetState.timeout,
      '#3  12:01:00.300  丢包 · Request timed out.': NetState.timeout,
      '#4  12:01:00.350  丢包 · 无法访问目标主机': NetState.error,
      '#5  12:01:00.400  NOERROR · 1 条应答': NetState.ok,
      '#6  偏差 +0.008 ms · 往返 1 ms': NetState.ok,
      '#7  无响应（UDP 123 可能被拦截）': NetState.timeout,
      '2026-12-22 12:01:03  恢复响应 · 持续 0h 0m 3s · 4 ms': NetState.ok,
      '2026-12-22 12:01:05  开始监测 localhost · 间隔 500 ms · 超时 2000 ms · 阈值 3 次':
          NetState.running,
      'https://localhost    临近到期 · 剩余 5 天': NetState.warn,
      'https://localhost    系统校验失败 · 剩余 30 天': NetState.error,
      '3/3 · 正常 3 · 提醒 0 · 失败 0 · 最近 3 次': NetState.ok,
    };
    for (final e in cases.entries) {
      expect(NetLog.line(0, e.key), e.value, reason: e.key);
    }
    expect(NetLog.event('订阅失败：代理未在 5 秒内回执'), NetState.timeout);
    expect(NetLog.event('已订阅 test/error（QoS 1）'), NetState.ok);
    expect(NetLog.event('连接失败：拒绝'), NetState.error);
    expect(NetLog.event('5 秒后自动重连'), NetState.running);
    expect(NetLog.line(0, '超时 2000 ms'), isNull);
  });

  test('HTTP 状态码与历史摘要一致，不扫描 HTTP 正文和消息载荷', () {
    for (final entry in {
      200: NetState.ok,
      301: NetState.warn,
      404: NetState.error,
      408: NetState.timeout,
      500: NetState.error,
      504: NetState.timeout,
    }.entries) {
      final code = entry.key;
      expect(NetLog.http('HTTP/1.1 $code OK'), entry.value);
      expect(NetLog.line(0, '20 ms  收齐响应头  50 B  HTTP/1.1 $code'), entry.value);
      expect(
        NetLog.historyState(
          'HTTP / TLS',
          'GET https://example.test/timeout · 第 1/1 次\nHTTP $code · 20 ms',
        ),
        entry.value,
      );
    }
    final batch = ProbeBatch('5');
    addTearDown(batch.dispose);
    expect(batch.logState(0, 'HTTP/1.1 200 OK'), NetState.ok);
    expect(batch.logState(4, 'HTTP 500'), isNull);
    expect(batch.logState(5, '失败：超时'), isNull);
    expect(NetLog.line(0, '{"error":"timeout","status":500}'), isNull);
  });

  testWidgets('多轮检测读取实际状态，保留上轮成功和本轮超时', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final batch = ProbeBatch('1');
    addTearDown(batch.dispose);
    batch.count.text = '2';
    batch.interval.text = '0.25';
    var n = 0;
    final done = batch.start(
      tester.element(find.byType(Scaffold)),
      refresh: () {},
      reset: () {},
      onError: (_) {},
      check: (_, _) async {
        return n++ == 0
            ? const NetStatus.ok('内容自定义')
            : const NetStatus.error('检测超时（1000 ms）\n等待响应头');
      },
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await done;
    final lines = batch.history.split('\n');
    expect(batch.logState(1, lines[1]), NetState.timeout);
    expect(lines[2], '等待响应头');
    expect(batch.logState(2, lines[2]), NetState.timeout);
    expect(batch.logState(3, lines[3]), NetState.ok);
    expect(batch.logState(5, 'HTTP/1.1 404 Not Found'), NetState.error);
    expect(batch.logState(7, '失败：超时'), isNull);
  });

  testWidgets('HTTP 批量摘要与每轮状态一致，408 和 504 计入失败', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final batch = ProbeBatch('1');
    addTearDown(batch.dispose);
    batch.count.text = '2';
    batch.interval.text = '0.25';
    final statuses = [408, 504].iterator;
    final done = batch.start(
      tester.element(find.byType(Scaffold)),
      refresh: () {},
      reset: () {},
      onError: (_) {},
      check: (_, _) async {
        statuses.moveNext();
        return NetStatus.warn('HTTP ${statuses.current} · 100 ms');
      },
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await done;
    expect(batch.summary, '2/2 · 正常 0 · 提醒 0 · 失败 2');
    expect(batch.logState(1, ''), NetState.timeout);
    expect(batch.logState(2, ''), NetState.timeout);
  });

  for (final dark in [true, false]) {
    testWidgets('${dark ? "深" : "浅"}色每种日志颜色可区分，富文本保持原始换行和内容', (tester) async {
      const text = 'HTTP 200\r\nHTTP 500\nHTTP 408\nHTTP 302\n';
      final theme = dark ? ShellTheme.dark() : ShellTheme.light();
      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: const Scaffold(
            body: NetTextBlock(text, lineState: NetLog.line),
          ),
        ),
      );
      final view = tester.widget<SelectableText>(find.byType(SelectableText));
      final span = view.textSpan!;
      expect(span.toPlainText(), text);
      final colors = span.children!.map((e) => e.style!.color!).toSet();
      expect(colors.length, 4);
      final bg = theme.colorScheme.surface.computeLuminance();
      for (final color in colors) {
        final fg = color.computeLuminance();
        expect(
          (max(fg, bg) + .05) / (min(fg, bg) + .05),
          greaterThanOrEqualTo(4.5),
          reason: color.toString(),
        );
      }
      expect(tester.takeException(), isNull);
    });
  }
}
