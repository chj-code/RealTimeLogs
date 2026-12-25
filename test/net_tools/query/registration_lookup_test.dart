import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/query/registration_lookup.dart';
import 'package:flutter_app_console/net_tools/query/tools_query.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> record(String name) => {
  'objectClassName': 'domain',
  'ldhName': name.toUpperCase(),
  'entities': [
    {
      'roles': ['registrar'],
      'vcardArray': [
        'vcard',
        [
          ['fn', {}, 'text', 'Test Registrar'],
        ],
      ],
    },
  ],
  'events': [
    {'eventAction': 'registration', 'eventDate': '2020-01-01T00:00:00Z'},
    {'eventAction': 'expiration', 'eventDate': '2030-01-01T00:00:00Z'},
  ],
  'status': ['active'],
  'nameservers': [
    {'ldhName': 'NS.EXAMPLE.COM'},
  ],
  'notices': [
    {
      'description': ['TERMS OF USE'],
    },
  ],
};

void main() {
  test('直接查询注册域名，网址参数不发送，提取主要公开字段', () async {
    final requests = <Uri>[];
    final service = RegistrationLookup(
      fetch: (uri) async {
        requests.add(uri);
        return record('biqu3d.com');
      },
      whois: (_) => fail('不需要 WHOIS'),
    );
    final result = await service.lookup(
      'https://HUB.biqu3d.com:443/path?q=value',
    );
    expect(
      requests.single.toString(),
      'https://rdap.verisign.com/com/v1/domain/biqu3d.com',
    );
    expect(result.target, 'biqu3d.com');
    for (final text in [
      'Test Registrar',
      '2020-01-01',
      '2030-01-01',
      'active',
      'ns.example.com',
    ]) {
      expect(result.text, contains(text));
    }
    expect(result.text, isNot(contains('TERMS OF USE')));
  });

  test('分级后缀只在无匹配时查询上级，保留 co.uk', () async {
    final paths = <String>[];
    final result = await RegistrationLookup(
      fetch: (uri) async {
        paths.add(uri.path);
        if (uri.host == 'data.iana.org') {
          return {
            'services': [
              [
                ['uk'],
                ['https://registry.test/rdap/'],
              ],
            ],
          };
        }
        if (uri.path.endsWith('/example.co.uk')) return record('example.co.uk');
        return null;
      },
      whois: (_) => fail('不需要 WHOIS'),
    ).lookup('api.example.co.uk');
    expect(result.target, 'example.co.uk');
    expect(paths, [
      '/rdap/dns.json',
      '/rdap/domain/api.example.co.uk',
      '/rdap/domain/example.co.uk',
    ]);
  });

  test('注册服务不可用时以所属域名查询 WHOIS', () async {
    final result = await RegistrationLookup(
      fetch: (_) async => throw const SocketException('offline'),
      whois: (target) async =>
          (server: 'whois.example.test', text: 'Domain Name: $target'),
    ).lookup('a.b.example.com.cn');
    expect(result.target, 'example.com.cn');
    expect(result.text, 'Domain Name: example.com.cn');
  });

  test('注册局 404 和限流不重试 WHOIS，不伪造成功', () async {
    for (final limited in [false, true]) {
      final service = RegistrationLookup(
        fetch: (_) async {
          if (limited) throw StateError('查询过于频繁');
          return null;
        },
        whois: (_) => fail('不应再次请求'),
      );
      await expectLater(service.lookup('missing.com'), throwsStateError);
    }
  });

  test('HTTPS 不可用时使用注册域名兜底，对无匹配和条款返回明确失败', () async {
    final service = RegistrationLookup(
      fetch: (_) async => throw const SocketException('offline'),
      whois: (target) async {
        expect(target, 'biqu3d.com');
        return (
          server: 'whois.verisign-grs.com',
          text:
              'No match for "BIQU3D.COM".\r\nNOTICE: ...\r\nTERMS OF USE: ...',
        );
      },
    );
    await expectLater(
      service.lookup('hub.biqu3d.com'),
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'reason',
          contains('未查到 biqu3d.com'),
        ),
      ),
    );
  });

  test('保留 IP 查询，拒绝控制符和包含账户的 URL', () async {
    final service = RegistrationLookup(
      fetch: (_) => fail('IP 不通过域名注册局'),
      whois: (ip) async => (server: 'registry.test', text: 'inetnum: $ip'),
    );
    expect((await service.lookup('2001:db8::1')).text, contains('2001:db8::1'));
    expect(
      () => registrationHost('https://user:pwd@example.com'),
      throwsFormatException,
    );
    expect(() => registrationHost('a.com\r\nsecond'), throwsFormatException);
    expect(registrationHost('https://8.8.8.8/path'), '8.8.8.8');
    expect(registrationHost('http://1.1.1.1:8080'), '1.1.1.1');
    expect(registrationHost('[2001:db8::1]'), '2001:db8::1');
  });

  testWidgets('子域名显示原始主机名与注册域名，历史只保存主机和结果', (tester) async {
    final book = ReportBook();
    addTearDown(book.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReportScope(
            book: book,
            child: WhoisTool(
              service: RegistrationLookup(
                fetch: (_) async => record('biqu3d.com'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == '域名、网址或 IP',
      ),
      'https://hub.biqu3d.com/test?value=1',
    );
    await tester.tap(find.text('查询'));
    await tester.pumpAndSettle();
    final output = tester.widget<NetTextBlock>(find.byType(NetTextBlock)).text;
    expect(output, contains('查询主机：hub.biqu3d.com'));
    expect(output, contains('注册域名：biqu3d.com'));
    expect(book.render(), contains(output));
    expect(book.render(), isNot(contains('value=1')));
  });
}
