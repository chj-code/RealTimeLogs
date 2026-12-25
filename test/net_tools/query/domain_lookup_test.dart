import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/core/probe_attempt.dart';
import 'package:flutter_app_console/net_tools/query/dns_client.dart';
import 'package:flutter_app_console/net_tools/query/domain_lookup.dart';
import 'package:flutter_app_console/net_tools/query/tools_domain.dart';
import 'package:flutter_app_console/shared/diagnostics/network_history.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_test/flutter_test.dart';

DnsResponse response(List<DnsRecord> records) => DnsResponse(
  id: 1,
  rcode: 0,
  truncated: false,
  answers: records,
  authority: const [],
  additional: const [DnsRecord('example.test', 1, 300, '192.0.2.80')],
);

void main() {
  test('UDP 回包在地址记录中间截断时直接改用 TCP，普通损坏回包仍报错', () {
    final data = Uint8List.fromList([
      0,
      1,
      0x83,
      0x80,
      0,
      0,
      0,
      1,
      0,
      0,
      0,
      0,
      0,
      0,
      1,
      0,
      1,
      0,
      0,
      0,
      60,
      0,
      4,
      192,
    ]);
    expect(DnsCodec.decodeUdpReply(data), isNull);
    data[2] = 0x81;
    expect(() => DnsCodec.decodeUdpReply(data), throwsFormatException);
    final full = Uint8List.fromList([...data, 0, 2, 5]);
    expect(DnsCodec.decodeUdpReply(full)!.answers.single.data, '192.0.2.5');
  });
  test('域名和网址只保留主机名，拒绝 IP、账号、无效标签与非 HTTP 网址', () {
    expect(
      domainHost(' https://EXAMPLE.test.:8443/p?key=private#hash '),
      'example.test',
    );
    expect(
      domainHost('example.test:80/path?next=https://example.org'),
      'example.test',
    );
    for (final value in [
      '',
      '1.2.3.4',
      '[::1]',
      'https://[::1]',
      'test..net',
      'a b',
      '-test.net',
      'https://a:b@test.net',
      'ftp://example.test',
      'a:99999',
    ]) {
      expect(() => domainHost(value), throwsFormatException, reason: value);
    }
  });

  test('额外 DNS 仅使用明确输入的 IP，去重并限量', () {
    expect(domainServers(''), isEmpty);
    expect(domainServers('192.0.2.1， ::1;192.0.2.1'), ['192.0.2.1', '::1']);
    expect(() => domainServers('example.test'), throwsFormatException);
    expect(() => domainServers('::1 ::2 ::3 ::4 ::5'), throwsFormatException);
  });

  test('CNAME 仅跟随当前主机的别名，过滤错族、无关和附加记录', () async {
    final calls = <String>[];
    final steps = <String>[];
    final result = await resolveDomainRecords('example.test', DnsType.a, (
      name,
    ) async {
      calls.add(name);
      if (name == 'example.test') {
        return response(const [
          DnsRecord('Example.test', 5, 30, 'Cdn.test.'),
          DnsRecord('other.test', 1, 30, '192.0.2.20'),
        ]);
      }
      return response(const [
        DnsRecord('cdn.test', 5, 30, 'edge.test'),
        DnsRecord('edge.test', 1, 30, '192.0.2.2'),
        DnsRecord('edge.test', 1, 30, '192.0.2.2'),
        DnsRecord('edge.test', 1, 30, '192.0.2.3'),
        DnsRecord('edge.test', 28, 30, '2001:db8::1'),
      ]);
    }, onStep: steps.add);
    expect(steps.first, contains('example.test · A · UDP · NOERROR'));
    expect(steps, contains('example.test → cdn.test · CNAME · TTL 30 秒'));
    expect(steps, contains('cdn.test → edge.test · CNAME · TTL 30 秒'));
    expect(
      steps.where((s) => s.contains('192.0.2.2 · A · TTL 30 秒')),
      hasLength(1),
    );
    expect(steps.join(), isNot(contains('other.test')));
    expect(steps.join(), isNot(contains('192.0.2.80')));
    expect(calls, ['example.test', 'cdn.test']);
    expect(result, {'192.0.2.2', '192.0.2.3'});
    expect(
      await resolveDomainRecords(
        'example.test',
        DnsType.aaaa,
        (name) async => response([DnsRecord(name, 28, 60, '2001:db8::1')]),
      ),
      {'2001:db8::1'},
    );
  });

  test('空记录和别名循环均会终止', () async {
    expect(
      await resolveDomainRecords(
        'example.test',
        DnsType.a,
        (_) async => response([]),
      ),
      isEmpty,
    );
    await expectLater(
      resolveDomainRecords(
        'example.test',
        DnsType.a,
        (name) async => response([DnsRecord(name, 5, 30, name)]),
      ),
      throwsFormatException,
    );
  });

  test('使用系统解析器验证本机回环地址', () async {
    final round = DomainRound([]);
    final parent = ProbeAttempt();
    addTearDown(parent.cancel);
    await round.run(
      'localhost',
      const Duration(seconds: 5),
      parent,
      resolveDomain,
    );
    expect(round.errors, isEmpty);
    expect(
      round.addresses.keys.any((ip) => InternetAddress(ip).isLoopback),
      isTrue,
    );
  });

  test('旧记录用新名称显示，JSON 保留原始工具标识', () {
    final row = HistoryEntry('HTTP / TLS', 'GET', DateTime.now());
    expect(row.display, contains('HTTP 跟踪'));
    expect(
      HistoryExchange.decode(
        HistoryExchange.encode([row], json: true),
      ).single.tool,
      'HTTP / TLS',
    );
  });

  testWidgets('连续两轮合并 IP 和来源，额外 DNS 出错仍可查看结果，报告不含 URL 参数', (tester) async {
    final book = ReportBook();
    addTearDown(book.dispose);
    var lookups = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReportScope(
            book: book,
            child: DomainTool(
              resolve: (host, source, timeout, attempt) async {
                expect(host, 'example.test');
                if (source.server == null) {
                  return {++lookups == 1 ? '192.0.2.1' : '192.0.2.2'};
                }
                if (source.type == DnsType.a) return {'192.0.2.1'};
                if (lookups == 2) throw const FormatException('SERVFAIL');
                return {'2001:db8::1'};
              },
            ),
          ),
        ),
      ),
    );
    final fields = find.byType(TextField);
    await tester.enterText(
      fields.at(0),
      'https://example.test/path?token=private',
    );
    await tester.enterText(fields.at(1), '192.0.2.30');
    await tester.enterText(fields.at(2), '2');
    await tester.tap(find.text('查询 IP'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    final text = tester.widget<NetTextBlock>(find.byType(NetTextBlock)).text;
    expect(text, contains('共 3 个 IP · IPv4 2 · IPv6 1'));
    expect(text, contains('SERVFAIL'));
    expect(text, contains('本机系统、192.0.2.30'));
    expect(book.render(), contains('2001:db8::1'));
    expect(book.render(), isNot(contains('private')));
    expect(tester.takeException(), isNull);
  });

  for (final stop in [true, false]) {
    testWidgets(stop ? '手动停止时保留已返回结果，忽略迟到结果' : '某个解析器超时后不丢失其他结果', (
      tester,
    ) async {
      final slow = Completer<Set<String>>();
      var releases = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: DomainTool(
              resolve: (host, source, timeout, attempt) async {
                if (source.server == null) return {'192.0.2.1'};
                attempt.attach(() => releases++);
                return slow.future;
              },
            ),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField).first, 'example.test');
      await tester.enterText(find.byType(TextField).at(1), '192.0.2.30');
      await tester.tap(find.text('查询 IP'));
      await tester.pump();
      if (stop) await tester.tap(find.text('停止'));
      await tester.pump(const Duration(seconds: 6));
      slow.complete({'192.0.2.75'});
      await tester.pump();
      final text = tester.widget<NetTextBlock>(find.byType(NetTextBlock)).text;
      expect(text, contains('192.0.2.1'));
      expect(text, contains(stop ? '手动停止' : '检测超时'));
      expect(text, isNot(contains('192.0.2.75')));
      expect(releases, 2);
      expect(tester.takeException(), isNull);
    });
  }
}
