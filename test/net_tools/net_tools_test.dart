import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/core/latency_stats.dart';
import 'package:flutter_app_console/net_tools/core/net_parsers.dart';
import 'package:flutter_app_console/net_tools/core/net_probes.dart';
import 'package:flutter_app_console/net_tools/core/probe_attempt.dart';
import 'package:flutter_app_console/net_tools/core/probe_batch.dart';
import 'package:flutter_app_console/net_tools/net_tools_page.dart';
import 'package:flutter_app_console/net_tools/query/dns_client.dart';
import 'package:flutter_app_console/net_tools/query/net_time.dart';
import 'package:flutter_app_console/net_tools/query/tools_subnet.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/shared/hex_bytes.dart';
import 'package:flutter_app_console/shared/mqtt_lite.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

// Widget 测试默认拦截 HttpClient。仅为本机测速回环测试恢复标准客户端。
class _LocalHttpOverrides extends HttpOverrides {}

void main() {
  test('小数秒和显式毫秒精确转换，拒绝无效次数和过高精度', () {
    for (final value in ['0.125', '.125', '125ms', '125 毫秒', '0.125 秒']) {
      expect(parseNetMilliseconds(value), 125);
    }
    for (final value in ['1.1234', '-1', 'NaN', '1e3', '0x10', '0.5ms', '']) {
      expect(parseNetMilliseconds(value), isNull);
    }
    expect(parseNetMilliseconds('10'), 10000);
    expect(netSeconds(10000), '10');
    final n = NetNumber('次数', '0', 1, 100, const ['1'], zeroLabel: '持续');
    addTearDown(n.dispose);
    expect(n.parsed, 0);
    for (final value in ['-2', '1.5', '101', 'abc', '']) {
      n.text = value;
      expect(n.parsed, isNull);
    }
  });

  test('同网段判断和点对点边界', () {
    final net = Ipv4Subnet('192.168.1.200', 25);
    expect(Ipv4Subnet.format(net.mask), '255.255.255.128');
    expect(net.contains('192.168.1.129'), isTrue);
    expect(net.contains('192.168.1.127'), isFalse);
    expect(net.last - net.first + 1, 126);
    expect(Ipv4Subnet('0.0.0.0', 0).size, 4294967296);
    final pair = Ipv4Subnet('10.0.0.0', 31);
    expect(pair.last - pair.first, 1);
    final one = Ipv4Subnet('10.0.0.1', 32);
    expect(one.first, one.last);
    expect(() => Ipv4Subnet('192.168.0.300', 24), throwsFormatException);
  });

  testWidgets('循环检测按实际完成时间等待，失败继续，停止后不再触发', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    final batch = ProbeBatch('1');
    addTearDown(batch.dispose);
    batch.count.text = '3';
    batch.interval.text = '0.25';
    var calls = 0;
    Future<void> run() => batch.start(
      context,
      refresh: () {},
      reset: () {},
      onError: (_) {},
      check: (attempt, t) async {
        calls++;
        await Future<void>.delayed(const Duration(milliseconds: 50));
        if (calls == 2) throw const FormatException('模拟失败');
        return const NetStatus.ok('正常');
      },
    );
    final first = run();
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 249));
    expect(calls, 1);
    await tester.pump(const Duration(milliseconds: 1));
    expect(calls, 2);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump(const Duration(milliseconds: 50));
    await first;
    expect(batch.busy, isFalse);
    expect(batch.history, contains('正常 2'));
    expect(batch.history, contains('失败 1'));
    final next = run();
    await tester.pump(const Duration(milliseconds: 50));
    batch.stop();
    await tester.pump(const Duration(seconds: 2));
    await next;
    expect(calls, 4);
  });

  test('HTTP 本机回环支持查询参数，超时和停止会关闭挂起连接', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final received = Completer<void>();
    server.listen((req) async {
      if (req.uri.path == '/hold') {
        if (!received.isCompleted) received.complete();
        return;
      }
      req.response.write(req.uri.query);
      await req.response.close();
    });
    final uri = Uri.parse('http://127.0.0.1:${server.port}?test=ok');
    final t = await HttpProbe.run(uri);
    expect(t.bodyPreview, contains('test=ok'));
    final attempt = ProbeAttempt();
    final pending = attempt.run(
      const Duration(seconds: 10),
      () => HttpProbe.run(uri.resolve('/hold'), attempt: attempt),
    );
    await received.future.timeout(const Duration(seconds: 2));
    attempt.cancel();
    await expectLater(pending, throwsStateError);
    final slow = ProbeAttempt();
    await expectLater(
      slow.run(
        const Duration(milliseconds: 100),
        () => HttpProbe.run(uri.resolve('/hold'), attempt: slow),
      ),
      throwsA(isA<TimeoutException>()),
    );
  });

  testWidgets('定时发送只执行指定次数，等待异步操作，失败即停', (tester) async {
    final loop = TimedSend();
    addTearDown(loop.cancel);
    var calls = 0;
    var ended = 0;
    const tick = Duration(milliseconds: 125);
    loop.start(tick, 2, () async {
      calls++;
      await Future<void>.delayed(const Duration(milliseconds: 175));
      return true;
    }, () => ended++);
    await tester.pump(const Duration(milliseconds: 280));
    expect(calls, 1);
    await tester.pump(const Duration(milliseconds: 600));
    expect(calls, 2);
    expect(ended, 1);
    expect(loop.active, isFalse);
    loop.start(tick, 0, () => false, () => ended++);
    await tester.pump(tick);
    expect(ended, 2);
  });

  testWidgets('深色窄窗口支持手输、选择、子网计算及切页', (tester) async {
    tester.view.physicalSize = const Size(960, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ShellTheme.dark(),
        home: const Scaffold(body: NetToolsPage(active: true)),
      ),
    );
    await tester.tap(find.byTooltip('选择间隔'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('0.5 秒').last);
    await tester.pumpAndSettle();
    expect(find.text('0.5'), findsOneWidget);
    await tester.enterText(find.byType(TextField).at(3), '0.375');
    for (final tool in [
      '网络监测',
      '网址对比',
      '诊断报告',
      '证书监测',
      '带宽换算',
      '连通性检测',
      '路由追踪',
      '网速测试',
      '时钟偏差',
      '域名解析',
      '域名查 IP',
      'DNS 记录',
      'HTTP 诊断',
      'HTTP 跟踪',
      '子网计算器',
    ]) {
      await tester.ensureVisible(find.text(tool).first);
      await tester.pump();
      await tester.tap(find.text(tool).first);
      await tester.pump();
      expect(tester.takeException(), isNull, reason: tool);
    }
    await tester.enterText(find.byType(TextField).first, '192.168.1.99/25');
    await tester.enterText(find.byType(TextField).last, '192.168.1.128');
    await tester.tap(find.text('计算'));
    await tester.pump();
    expect(find.text('不同网段'), findsOneWidget);
    await tester.ensureVisible(find.text('连通性检测'));
    await tester.pump();
    await tester.tap(find.text('连通性检测'));
    await tester.pump();
    await tester.ensureVisible(find.text('Ping 测试').first);
    await tester.pump();
    await tester.tap(find.text('Ping 测试').first);
    await tester.pump();
    expect(find.text('0.375'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  });

  test('本机测速按指定次数测延迟、上传精确字节数并按时结束慢下载', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var heads = 0, uploaded = 0;
    server.listen((req) async {
      if (req.method == 'HEAD') {
        heads++;
      } else if (req.method == 'POST') {
        uploaded = await req.fold<int>(0, (n, b) => n + b.length);
      } else {
        // 显式发送一部分响应，然后保持连接，模拟正在下载时服务端停顿。
        req.response.bufferOutput = false;
        req.response.contentLength = 131072;
        req.response.add(Uint8List(65536));
        await req.response.flush();
        return;
      }
      await req.response.close();
    });
    final uri = Uri.parse('http://127.0.0.1:${server.port}/');
    await HttpOverrides.runWithHttpOverrides(() async {
      await SpeedTest.latency(uri, samples: 4);
      expect(heads, 4);
      await SpeedTest.upload(
        uri,
        totalBytes: 70001,
        onSample: (_) {},
        cancelled: () => false,
      );
      expect(uploaded, 70001);
      final speed = await SpeedTest.download(
        uri,
        limit: const Duration(milliseconds: 500),
        onSample: (_) {},
        cancelled: () => false,
      ).timeout(const Duration(seconds: 2));
      expect(speed, greaterThan(0));
    }, _LocalHttpOverrides());
  });

  test('本地 NTP 按轮次和间隔采样并支持停止后续轮次', () async {
    final udp = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(udp.close);
    final starts = <int>[];
    final watch = Stopwatch()..start();
    udp.listen((event) {
      if (event != RawSocketEvent.read) return;
      final d = udp.receive();
      if (d == null) return;
      starts.add(watch.elapsedMilliseconds);
      final reply = Uint8List(48)
        ..[0] = 0x24
        ..[1] = 1;
      for (final offset in [24, 32, 40]) {
        reply.setRange(offset, offset + 8, d.data, 40);
      }
      udp.send(reply, d.address, d.port);
    });
    final source = TimeSource.custom('127.0.0.1:${udp.port}');
    final result = await inspectTime(
      source,
      ntpSamples: 3,
      interval: const Duration(milliseconds: 80),
    );
    expect(result.best, isNotNull);
    expect(starts.length, 3);
    expect(starts.last - starts.first, greaterThanOrEqualTo(145));
    await inspectTime(
      source,
      ntpSamples: 5,
      cancelled: () => starts.length >= 4,
    );
    expect(starts.length, 4);
  });

  group('ping 回复', () {
    test('macOS 英文输出', () {
      final reply = NetParsers.pingReply(
        '64 bytes from 223.5.5.5: icmp_seq=0 ttl=50 time=8.192 ms',
      );
      expect(reply?.ms, 8.192);
      expect(reply?.ttl, 50);
    });

    test('Windows 中文与英文输出', () {
      expect(
        NetParsers.pingReply('来自 1.1.1.1 的回复: 字节=32 时间=12ms TTL=57')?.ms,
        12,
      );
      expect(
        NetParsers.pingReply(
          'Reply from 10.0.0.1: bytes=32 time<1ms TTL=64',
        )?.ms,
        1,
      );
    });

    test('Windows IPv6 无 TTL、带接口编号以及 macOS hlim', () {
      expect(NetParsers.pingReply('Reply from ::1: time<1ms')?.ms, 1);
      expect(NetParsers.pingReply('来自 2001:db8::1 的回复: 时间=17ms')?.ms, 17);
      expect(
        NetParsers.pingReply('Reply from fe80::a%5: time=3ms')?.ttl,
        isNull,
      );
      expect(NetParsers.pingReply('Reply from fe80::a%5: time=3ms')?.ms, 3);
      expect(
        NetParsers.pingReply(
          '16 bytes from ::1, icmp_seq=0 hlim=64 time=0.022 ms',
        )?.ttl,
        64,
      );
      expect(
        NetParsers.pingReply('Minimum = 1ms, Maximum = 3ms, Average = 2ms'),
        isNull,
      );
      expect(
        NetParsers.pingReply('Reply from ::1: Destination host unreachable.'),
        isNull,
      );
    });
    test('超时与不可达不算回复', () {
      expect(NetParsers.pingReply('Request timeout for icmp_seq 1'), isNull);
      expect(NetParsers.pingReply('请求超时。'), isNull);
      expect(NetParsers.pingReply('来自 192.168.1.1 的回复: 无法访问目标主机。'), isNull);
    });
  });

  group('路由追踪', () {
    test('macOS traceroute', () {
      final hop = NetParsers.traceHop(' 1  10.1.110.1  4.489 ms');
      expect(hop?.hop, 1);
      expect(hop?.address, '10.1.110.1');
      expect(hop?.times, [4.489]);
      final silent = NetParsers.traceHop(' 4  *');
      expect(silent?.address, isNull);
      expect(
        NetParsers.traceHop('traceroute to 223.5.5.5 (223.5.5.5), 6 hops max'),
        isNull,
      );
    });

    test('Windows tracert', () {
      final hop = NetParsers.traceHop(
        '  2    <1 ms     3 ms     2 ms  192.168.0.1',
      );
      expect(hop?.address, '192.168.0.1');
      expect(hop?.times, [1, 3, 2]);
      final timeout = NetParsers.traceHop(
        '  3     *        *        *     请求超时。',
      );
      expect(timeout?.hop, 3);
      expect(timeout?.address, isNull);
      expect(NetParsers.traceHop('通过最多 30 个跃点跟踪到 1.1.1.1 的路由'), isNull);
    });
  });

  test('lsof 字段输出', () {
    const output =
        'p720\ncControlCenter\nf11\nPTCP\nn*:7000\nTST=LISTEN\n'
        'f12\nPTCP\nn127.0.0.1:5000->127.0.0.1:60000\nTST=ESTABLISHED\n'
        'p99\ncmDNSResponder\nf3\nPUDP\nn*:5353\n';
    final list = NetParsers.lsof(output);
    expect(list, hasLength(3));
    expect(list[0].state, 'LISTEN');
    expect(list[0].process, 'ControlCenter');
    expect(list[1].remote, '127.0.0.1:60000');
    expect(list[2].protocol, 'UDP');
    expect(list[2].pid, 99);
  });

  test('Windows netstat 与 tasklist', () {
    final names = NetParsers.tasklist(
      '"System","4","Services","0","144 K"\n"chrome.exe","1234","Console","1","100,000 K"',
    );
    expect(names[1234], 'chrome.exe');
    final list = NetParsers.netstat('''
活动连接

  协议  本地地址          外部地址        状态           PID
  TCP    0.0.0.0:135            0.0.0.0:0              LISTENING       4
  TCP    192.168.1.5:50000      1.1.1.1:443            ESTABLISHED     1234
  UDP    0.0.0.0:5353           *:*                                    1234
''', names);
    expect(list, hasLength(3));
    expect(list[0].remote, '');
    expect(list[1].process, 'chrome.exe');
    expect(list[2].state, '');
  });

  test('ARP 表与网关', () {
    final mac = NetParsers.arp(
      '? (192.168.1.1) at a:b:c:d:e:f on en0 ifscope [ethernet]\n'
      '  192.168.1.20          aa-bb-cc-dd-ee-ff     动态\n'
      '  192.168.1.255         ff-ff-ff-ff-ff-ff     静态\n',
    );
    expect(mac['192.168.1.1'], '0a:0b:0c:0d:0e:0f');
    expect(mac['192.168.1.20'], 'aa:bb:cc:dd:ee:ff');
    expect(mac.containsKey('192.168.1.255'), isFalse);
    expect(
      NetParsers.defaultGateway('    gateway: 10.1.110.1\n'),
      '10.1.110.1',
    );
    expect(
      NetParsers.defaultGateway(
        '          0.0.0.0          0.0.0.0      192.168.1.1    192.168.1.5     25',
      ),
      '192.168.1.1',
    );
  });

  test('端口、地址范围、MAC 与 HEX', () {
    expect(NetParsers.ports('22, 80,8000-8002'), [22, 80, 8000, 8001, 8002]);
    expect(() => NetParsers.ports('90-80'), throwsFormatException);
    expect(() => NetParsers.ports('70000'), throwsFormatException);
    expect(NetParsers.ipv4Range('192.168.1.1-3'), [
      '192.168.1.1',
      '192.168.1.2',
      '192.168.1.3',
    ]);
    expect(NetParsers.ipv4Range('10.0.0.0/30'), ['10.0.0.1', '10.0.0.2']);
    expect(NetParsers.ipv4Range('10.0.0.0/24'), hasLength(254));
    expect(() => NetParsers.ipv4Range('10.0.0.0/16'), throwsFormatException);
    expect(() => NetParsers.ipv4Range('10.0.0.1-300'), throwsFormatException);
    expect(NetParsers.mac('AA-BB-CC-dd-ee-ff'), [
      0xAA,
      0xBB,
      0xCC,
      0xDD,
      0xEE,
      0xFF,
    ]);
    expect(() => NetParsers.mac('aa:bb'), throwsFormatException);
    expect(HexBytes.parse('01 03 0a FF'), [1, 3, 10, 255]);
    expect(() => HexBytes.parse('0'), throwsFormatException);
    expect(HexBytes.format([1, 255]), '01 FF');
  });

  group('DNS 编解码', () {
    test('查询报文与反向域名', () {
      final packet = DnsCodec.query('a.bc', DnsType.mx.code, id: 0x1234);
      expect(packet.sublist(0, 4), [0x12, 0x34, 0x01, 0x00]);
      expect(packet.sublist(12), [1, 97, 2, 98, 99, 0, 0, 15, 0, 1]);
      expect(DnsCodec.reverseName('1.2.3.4'), '4.3.2.1.in-addr.arpa');
    });

    test('解析带压缩指针的应答', () {
      final question = [...DnsCodec.encodeName('example.com'), 0, 1, 0, 1];
      final bytes = Uint8List.fromList([
        0xAB, 0xCD, 0x81, 0x80, 0, 1, 0, 3, 0, 0, 0, 0,
        ...question,
        // A 记录，名称指向偏移 12
        0xC0, 12, 0, 1, 0, 1, 0, 0, 0x0E, 0x10, 0, 4, 93, 184, 216, 34,
        // CNAME → www.example.com（www + 指针）
        0xC0, 12, 0, 5, 0, 1, 0, 0, 0, 60, 0, 6, 3, 119, 119, 119, 0xC0, 12,
        // TXT
        0xC0, 12, 0, 16, 0, 1, 0, 0, 0, 60, 0, 3, 2, 104, 105,
      ]);
      final response = DnsCodec.decode(bytes);
      expect(response.id, 0xABCD);
      expect(response.rcode, 0);
      expect(response.answers[0].data, '93.184.216.34');
      expect(response.answers[0].ttl, 3600);
      expect(response.answers[1].data, 'www.example.com');
      expect(response.answers[2].data, '"hi"');
    });

    test('截断数据抛出格式错误', () {
      expect(() => DnsCodec.decode(Uint8List(5)), throwsFormatException);
    });
  });

  test('MQTT 剩余长度编码', () {
    expect(MqttLiteClient.encodeLength(0), [0]);
    expect(MqttLiteClient.encodeLength(127), [0x7F]);
    expect(MqttLiteClient.encodeLength(128), [0x80, 0x01]);
    expect(MqttLiteClient.encodeLength(16383), [0xFF, 0x7F]);
    expect(MqttLiteClient.encodeLength(2097152), [0x80, 0x80, 0x80, 0x01]);
  });

  test('网络唤醒魔术包', () {
    final packet = WakeOnLan.packet([1, 2, 3, 4, 5, 6]);
    expect(packet, hasLength(102));
    expect(packet.sublist(0, 6), List.filled(6, 0xFF));
    expect(packet.sublist(96), [1, 2, 3, 4, 5, 6]);
  });

  group('网络授时', () {
    test('NTP 时间戳编解码', () {
      final data = ByteData(8);
      const us = 1797916839123456;
      NtpClient.writeTimestamp(data, 0, us);
      expect((NtpClient.readTimestamp(data, 0) - us).abs(), lessThan(2));
    });

    test('NTP 响应计算偏差与往返', () {
      const t1 = 1797916839000000;
      final sent = NtpClient.request(t1);
      final reply = Uint8List(48);
      reply[0] = 0x24;
      reply[1] = 1;
      reply.setRange(12, 15, 'GPS'.codeUnits);
      reply.setRange(24, 32, sent.sublist(40, 48));
      final data = ByteData.sublistView(reply);
      NtpClient.writeTimestamp(data, 32, t1 + 110000);
      NtpClient.writeTimestamp(data, 40, t1 + 111000);
      final sample = NtpClient.parse(reply, sent, t1, t1 + 21000);
      expect(sample.offsetMs, closeTo(100, 0.01));
      expect(sample.rttMs, closeTo(20, 0.01));
      expect(sample.stratum, 1);
      expect(sample.refId, 'GPS');
    });

    test('NTP 拒绝服务与请求不匹配', () {
      final sent = NtpClient.request(1797916839000000);
      final reply = Uint8List(48)..[0] = 0x24;
      reply.setRange(24, 32, sent.sublist(40, 48));
      reply.setRange(12, 16, 'RATE'.codeUnits);
      expect(
        () => NtpClient.parse(reply, sent, 0, 0),
        throwsA(isA<StateError>()),
      );
      reply[1] = 2;
      reply[24] ^= 0xFF;
      expect(
        () => NtpClient.parse(reply, sent, 0, 0),
        throwsA(isA<FormatException>()),
      );
    });

    test('HTTP 授时接口解析', () {
      DateTime? parse(String name, String body) =>
          timeSources.firstWhere((s) => s.name == name).parse!(body);
      const ms = 1797916839240;
      final expected = DateTime.fromMillisecondsSinceEpoch(ms, isUtc: true);
      expect(parse('淘宝', '{"data":{"t":"$ms"}}'), expected);
      expect(parse('拼多多', '{"server_time":$ms}'), expected);
      expect(parse('美团', '{"data":$ms,"status":0}'), expected);
      expect(
        parse('腾讯视频', 'QZOutputJson={"s":"o","t":1797916839};'),
        DateTime.fromMillisecondsSinceEpoch(1797916839000, isUtc: true),
      );
      expect(
        parse('TimeAPI.io', '{"dateTime":"2026-12-22T05:21:25.5263795"}'),
        DateTime.utc(2026, 12, 22, 5, 21, 25, 526, 379),
      );
      expect(
        parse('Akamai', '2026-12-22T05:21:27.018Z\n'),
        DateTime.utc(2026, 12, 22, 5, 21, 27, 18),
      );
    });

    test('自定义授时源', () {
      expect(TimeSource.custom('ntp.example.com').protocol, TimeProtocol.ntp);
      final http = TimeSource.custom('https://www.example.com');
      expect(http.protocol, TimeProtocol.http);
      expect(http.coarse, isTrue);
    });

    test('接口详情', () {
      expect(TimeSource.custom('ntp.example.com').ntpEndpoint, (
        'ntp.example.com',
        123,
      ));
      expect(TimeSource.custom('10.0.0.1:1123').ntpEndpoint, (
        '10.0.0.1',
        1123,
      ));
      expect(TimeSource.custom('[::1]').ntpEndpoint, ('::1', 123));
      for (final s in timeSources) {
        if (s.protocol == TimeProtocol.http && s.parse != null) {
          expect(s.field, isNotNull, reason: s.name);
        }
      }
      expect(
        TimeSource.custom('https://www.example.com').fieldLabel,
        contains('Date'),
      );
    });
  });

  test('延迟统计', () {
    final stats = LatencyStats()
      ..add(10)
      ..add(null)
      ..add(20);
    expect(stats.sent, 3);
    expect(stats.lost, 1);
    expect(stats.avg, 15);
    expect(stats.min, 10);
    expect(stats.max, 20);
    expect(stats.jitter, 10);
    stats.add(null);
    expect(stats.last, isNull);
    expect(stats.avg, 15);
    expect(stats.lossPercent, 50);
  });

  test('有界并发在停止后不再派发', () async {
    var started = 0;
    await runPool<int>(List.generate(100, (i) => i), 4, (_) async {
      started++;
      await Future<void>.delayed(Duration.zero);
    }, shouldStop: () => started >= 10);
    expect(started, lessThan(15));
  });

  testWidgets('网络工具页可切换各工具且无布局错误', (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: ShellTheme.light(),
        home: const Scaffold(body: NetToolsPage(active: true)),
      ),
    );
    for (final protocol in ['TCP/UDP', 'WebSocket', 'MQTT']) {
      expect(find.text(protocol), findsNothing);
    }
    for (final label in [
      '网络监测',
      '网址对比',
      '诊断报告',
      '证书监测',
      '带宽换算',
      '连通性检测',
      '路由追踪',
      '网速测试',
      '域名解析',
      '域名查 IP',
      'DNS 记录',
      'HTTP 诊断',
      'HTTP 跟踪',
      '请求链路追踪',
      '端口检测',
      '注册查询',
      '时钟偏差',
      '设备唤醒',
      '子网计算器',
    ]) {
      await tester.ensureVisible(find.text(label).first);
      await tester.pump();
      await tester.tap(find.text(label).first);
      await tester.pump();
      expect(tester.takeException(), isNull, reason: label);
    }
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 70));
  });
}
