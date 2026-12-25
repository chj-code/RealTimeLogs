import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_app_console/net_tools/local/lan_devices.dart';
import 'package:flutter_app_console/shared/mqtt_lite.dart';
import 'package:flutter_test/flutter_test.dart';

List<int> _tlv(int tag, List<int> value) => [
  tag,
  if (value.length < 0x80) value.length else ...[0x81, value.length],
  ...value,
];

List<int> _ippAttr(int tag, String name, List<int> value) {
  final n = utf8.encode(name);
  return [
    tag,
    n.length >> 8,
    n.length & 0xFF,
    ...n,
    value.length >> 8,
    value.length & 0xFF,
    ...value,
  ];
}

void main() {
  group('MQTT', () {
    Future<(MqttLiteClient, Socket)> connect() async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final client = MqttLiteClient(
        host: '127.0.0.1',
        port: server.port,
        clientId: 'local',
      );
      addTearDown(client.dispose);
      final pending = client.connect();
      final peer = await server.first;
      addTearDown(peer.destroy);
      peer.listen((_) {});
      peer.add([0x20, 2, 0, 0]);
      await pending;
      return (client, peer);
    }

    List<int> publish(int value, {bool dup = false}) => [
      dup ? 0x3c : 0x34,
      6,
      0,
      1,
      97,
      0,
      1,
      value,
    ];

    test('持久会话恢复时仍去重，新会话重新接收相同编号', () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final peers = StreamIterator(server);
      addTearDown(peers.cancel);
      final session = MqttReceiveSession();
      for (final resumed in [false, true, false]) {
        final client = MqttLiteClient(
          host: '127.0.0.1',
          port: server.port,
          clientId: 'local',
          cleanSession: false,
          receiveSession: session,
        );
        addTearDown(client.dispose);
        final pending = client.connect();
        await peers.moveNext();
        final peer = peers.current;
        addTearDown(peer.destroy);
        peer.listen((_) {});
        peer.add([0x20, 2, resumed ? 1 : 0, 0]);
        await pending;
        final next = client.messages.first;
        peer.add([...publish(10, dup: resumed), 48, 4, 0, 1, 97, 20]);
        expect(
          (await next.timeout(const Duration(seconds: 2))).payload.single,
          resumed ? 20 : 10,
        );
        await client.disconnect();
      }
    });

    test('QoS 2 重传去重，PUBREL 后相同编号可再次交付', () async {
      final (client, peer) = await connect();
      final messages = client.messages
          .take(2)
          .map((m) => m.payload.single)
          .toList();
      peer.add([
        ...publish(10),
        ...publish(10, dup: true),
        0x62,
        2,
        0,
        1,
        ...publish(11),
      ]);
      expect(await messages.timeout(const Duration(seconds: 2)), [10, 11]);
    });

    test('分片报文正常接收，非法长度、主题和回执关闭连接并提示', () async {
      for (final bad in [
        [48, 1, 0],
        [48, 3, 0, 2, 97],
        [52, 4, 0, 1, 97, 0],
        [48, 128, 128, 128, 128],
        [64, 1, 0],
        [32, 2, 0, 0],
      ]) {
        final (client, peer) = await connect();
        final msg = client.messages.first;
        peer.add([48, 4, 0]);
        await peer.flush();
        peer.add([1, 97, 42]);
        expect(
          (await msg.timeout(const Duration(seconds: 2))).payload.single,
          42,
        );
        final event = client.events.first;
        peer.add(bad);
        expect(
          await event.timeout(const Duration(seconds: 2)),
          contains('报文异常'),
        );
        expect(client.connected, isFalse);
      }
    });

    test('主题通配符匹配', () {
      bool m(String f, String t) => MqttLiteClient.topicMatches(f, t);
      expect(m('a/b/c', 'a/b/c'), isTrue);
      expect(m('a/+/c', 'a/x/c'), isTrue);
      expect(m('a/+/c', 'a/x/y/c'), isFalse);
      expect(m('a/#', 'a'), isTrue);
      expect(m('a/#', 'a/b/c'), isTrue);
      expect(m('#', 'any/topic'), isTrue);
      expect(m('#', r'$SYS/broker'), isFalse);
      expect(m('+/broker', r'$SYS/broker'), isFalse);
      expect(m(r'$SYS/#', r'$SYS/broker/uptime'), isTrue);
      expect(m('a/b', 'a/b/c'), isFalse);
      expect(m('a/b/c', 'a/b'), isFalse);
    });

    test('CONNECT 报文标志位与载荷', () {
      final body = MqttLiteClient(
        host: 'h',
        port: 1883,
        clientId: 'cid',
        username: 'u',
        password: 'p',
        keepAlive: 30,
        will: const MqttWill('w/t', [1, 2], qos: 1, retain: true),
      ).connectBody();
      expect(body.sublist(0, 7), [0, 4, ...utf8.encode('MQTT'), 4]);
      // username | password | will retain | will QoS 1 | will | clean session
      expect(body[7], 0x80 | 0x40 | 0x20 | 0x08 | 0x04 | 0x02);
      expect(body.sublist(8, 10), [0, 30]);
      expect(body.sublist(10), [
        0, 3, ...utf8.encode('cid'), //
        0, 3, ...utf8.encode('w/t'), 0, 2, 1, 2, //
        0, 1, ...utf8.encode('u'), 0, 1, ...utf8.encode('p'),
      ]);

      final minimal = MqttLiteClient(
        host: 'h',
        port: 1883,
        clientId: 'x',
        cleanSession: false,
      ).connectBody();
      expect(minimal[7], 0);
    });

    test('剩余长度编码', () {
      expect(MqttLiteClient.encodeLength(0), [0]);
      expect(MqttLiteClient.encodeLength(127), [0x7F]);
      expect(MqttLiteClient.encodeLength(128), [0x80, 0x01]);
      expect(MqttLiteClient.encodeLength(16383), [0xFF, 0x7F]);
      expect(MqttLiteClient.encodeLength(2097152), [0x80, 0x80, 0x80, 0x01]);
    });
  });

  group('SNMP', () {
    test('OID 编解码往返', () {
      for (final oid in [
        '1.3.6.1.2.1.1.1.0',
        '1.3.6.1.2.1.43.11.1.1.9.1.1',
        '1.3.6.1.4.1.2699.1.2.1.2.1.1.3.1',
      ]) {
        expect(SnmpClient.decodeOid(SnmpClient.encodeOid(oid)), oid);
      }
      expect(SnmpClient.encodeOid('1.3.6.1.4.1.2699'), [
        0x2B, 6, 1, 4, 1, 0x95, 0x0B, //
      ]);
    });

    test('GET 请求结构', () {
      final req = SnmpClient.request(
        ['1.3.6.1.2.1.1.5.0'],
        community: 'public',
        version: 1,
        requestId: 7,
      );
      expect(req.first, 0x30);
      expect(req.sublist(2, 5), [0x02, 0x01, 0x01]);
      expect(req.sublist(5, 13), [0x04, 6, ...utf8.encode('public')]);
      expect(req[13], 0xA0);
    });

    test('解析 GetResponse', () {
      List<int> bind(String oid, List<int> value) =>
          _tlv(0x30, [..._tlv(0x06, SnmpClient.encodeOid(oid)), ...value]);
      final response = _tlv(0x30, [
        ..._tlv(0x02, [1]),
        ..._tlv(0x04, utf8.encode('public')),
        ..._tlv(0xA2, [
          ..._tlv(0x02, [7]),
          ..._tlv(0x02, [0]),
          ..._tlv(0x02, [0]),
          ..._tlv(0x30, [
            ...bind('1.3.6.1.2.1.1.5.0', _tlv(0x04, utf8.encode('HP-Printer'))),
            ...bind('1.3.6.1.2.1.1.3.0', _tlv(0x43, [0x00, 0x83, 0xD6, 0x00])),
            ...bind('1.3.6.1.2.1.43.11.1.1.9.1.1', _tlv(0x02, [0xFF, 0xFE])),
            ...bind('1.3.6.1.2.1.1.6.0', [0x80, 0x00]),
          ]),
        ]),
      ]);
      final result = SnmpClient.decode(Uint8List.fromList(response));
      expect(result['1.3.6.1.2.1.1.5.0'], 'HP-Printer');
      expect(result['1.3.6.1.2.1.1.3.0'], '1 天 0 时 0 分');
      expect(result['1.3.6.1.2.1.43.11.1.1.9.1.1'], -2);
      expect(result.containsKey('1.3.6.1.2.1.1.6.0'), isFalse);
    });
  });

  test('IPP 响应解析（含多值属性）', () {
    final data = [
      1, 1, 0, 0, 0, 0, 0, 1, // 版本、状态 successful-ok、请求号
      0x01,
      ..._ippAttr(0x47, 'attributes-charset', utf8.encode('utf-8')),
      0x04,
      ..._ippAttr(0x41, 'printer-make-and-model', utf8.encode('HP LaserJet')),
      ..._ippAttr(0x23, 'printer-state', [0, 0, 0, 3]),
      ..._ippAttr(0x21, 'marker-levels', [0, 0, 0, 80]),
      ..._ippAttr(0x21, '', [0, 0, 0, 60]),
      ..._ippAttr(0x22, 'color-supported', [1]),
      0x03,
    ];
    final r = IppClient.decode(Uint8List.fromList(data));
    expect(r.status, 0);
    expect(r.first('printer-make-and-model'), 'HP LaserJet');
    expect(r.attributes['printer-state'], [3]);
    expect(r.attributes['marker-levels'], [80, 60]);
    expect(r.attributes['color-supported'], [true]);
  });

  test('SSDP 头解析', () {
    final headers = SsdpDiscovery.parseHeaders(
      'HTTP/1.1 200 OK\r\n'
      'CACHE-CONTROL: max-age=1800\r\n'
      'Location: http://192.168.1.1:5000/rootDesc.xml\r\n'
      'SERVER: Linux UPnP/1.0 MiniUPnPd\r\n'
      'ST: urn:schemas-upnp-org:device:InternetGatewayDevice:1\r\n'
      'EXT:\r\n\r\n',
    );
    expect(headers['location'], 'http://192.168.1.1:5000/rootDesc.xml');
    expect(headers['st'], contains('InternetGatewayDevice'));
    expect(headers.containsKey('ext'), isFalse);
  });

  test('载荷转义解析', () {
    expect(parsePayload(r'M115\n'), utf8.encode('M115\n'));
    expect(parsePayload(r'a\r\n\t\x41\\'), utf8.encode('a\r\n\tA\\'));
    expect(parsePayload(r'\xZZ'), utf8.encode(r'\xZZ'));
    expect(parsePayload('hex: 1b 40'), [0x1B, 0x40]);
    expect(describeBytes([]), '（无回复）');
    expect(describeBytes(utf8.encode('ok')), contains('ok'));
    expect(describeBytes([0, 1, 2]), contains('HEX'));
  });

  group('设备识别', () {
    LanDevice device(void Function(LanDevice d) setup) {
      final d = LanDevice('192.168.1.50');
      setup(d);
      return d..classify();
    }

    test('网关优先识别为路由器', () {
      final d = device((d) {
        d.isGateway = true;
        d.openPorts.addAll([80, 631]);
      });
      expect(d.kind, LanKind.router);
    });

    test('拓竹打印机', () {
      final d = device((d) => d.openPorts.addAll([8883, 990, 322]));
      expect(d.kind, LanKind.printer3d);
      final ssdp = device(
        (d) => d.ssdp['nt'] = 'urn:bambulab-com:device:3dprinter:1',
      );
      expect(ssdp.kind, LanKind.printer3d);
      expect(ssdp.vendor, 'Bambu Lab');
    });

    test('Klipper 打印机优先于普通 Web 设备', () {
      final d = device((d) {
        d.openPorts.addAll([80, 7125]);
        d.http[80] = const LanHttpInfo(80, 200, 'nginx', 'Mainsail');
      });
      expect(d.kind, LanKind.printer3d);
      expect(d.vendor, 'Klipper');
    });

    test('纸张打印机', () {
      final d = device((d) {
        d.openPorts.addAll([80, 9100]);
        d.http[80] = const LanHttpInfo(80, 200, null, 'HP LaserJet M404');
      });
      expect(d.kind, LanKind.printer);
      expect(d.vendor, 'HP');
      expect(device((d) => d.services.add('ipp')).kind, LanKind.printer);
    });

    test('摄像头、NAS 与随机 MAC 手机', () {
      expect(device((d) => d.openPorts.add(554)).kind, LanKind.camera);
      expect(device((d) => d.openPorts.addAll([5000, 445])).kind, LanKind.nas);
      final phone = device((d) => d.mac = '5a:11:22:33:44:55');
      expect(phone.randomMac, isTrue);
      expect(phone.kind, LanKind.phone);
      expect(device((d) => d.openPorts.add(22)).kind, LanKind.computer);
      expect(device((_) {}).kind, LanKind.unknown);
    });

    test('操作按设备筛选', () {
      final printer = device((d) => d.openPorts.addAll([631, 9100]));
      final ids = lanActions
          .where((a) => a.available(printer))
          .map((a) => a.id);
      expect(ids, containsAll(['ipp', 'raw', 'tcp', 'http']));
      expect(ids, isNot(contains('bambu')));
    });
  });
}
