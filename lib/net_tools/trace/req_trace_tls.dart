import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../core/probe_attempt.dart';

/// ServerHello 中能读到的协商结果。TLS 1.3 的 ALPN 在加密扩展里，读不到。
typedef TlsHello = ({
  String? version,
  String? cipher,
  String? alpn,
  bool retry,
  String? alert,
});

/// Dart 的 SecureSocket 不提供协商出的 TLS 版本和加密套件，这里单独发一个
/// ClientHello，读取 ServerHello 后立即断开，不完成握手。
abstract final class TlsHelloProbe {
  static const _retryRandom = [
    0xCF, 0x21, 0xAD, 0x74, 0xE5, 0x9A, 0x61, 0x11, 0xBE, 0x1D, 0x8C, 0x02, //
    0x1E, 0x65, 0xB8, 0x91, 0xC2, 0xA2, 0x11, 0x16, 0x7A, 0xBB, 0x8C, 0x5E, //
    0x07, 0x9E, 0x09, 0xE2, 0xC8, 0xA8, 0x33, 0x9C,
  ];

  static const ciphers = <int, String>{
    0x1301: 'TLS_AES_128_GCM_SHA256',
    0x1302: 'TLS_AES_256_GCM_SHA384',
    0x1303: 'TLS_CHACHA20_POLY1305_SHA256',
    0xC02B: 'ECDHE-ECDSA-AES128-GCM-SHA256',
    0xC02F: 'ECDHE-RSA-AES128-GCM-SHA256',
    0xC02C: 'ECDHE-ECDSA-AES256-GCM-SHA384',
    0xC030: 'ECDHE-RSA-AES256-GCM-SHA384',
    0xCCA9: 'ECDHE-ECDSA-CHACHA20-POLY1305',
    0xCCA8: 'ECDHE-RSA-CHACHA20-POLY1305',
    0xC013: 'ECDHE-RSA-AES128-SHA',
    0xC014: 'ECDHE-RSA-AES256-SHA',
    0x009C: 'RSA-AES128-GCM-SHA256',
    0x009D: 'RSA-AES256-GCM-SHA384',
    0x002F: 'RSA-AES128-SHA',
    0x0035: 'RSA-AES256-SHA',
  };

  static String versionLabel(int v) => switch (v) {
    0x0304 => 'TLS 1.3',
    0x0303 => 'TLS 1.2',
    0x0302 => 'TLS 1.1',
    0x0301 => 'TLS 1.0',
    _ => '0x${v.toRadixString(16)}',
  };

  static const _alerts = {
    40: 'handshake_failure',
    42: 'bad_certificate',
    47: 'illegal_parameter',
    70: 'protocol_version',
    71: 'insufficient_security',
    80: 'internal_error',
    112: 'unrecognized_name',
    120: 'no_application_protocol',
  };

  static Future<TlsHello> run(
    String host,
    InternetAddress address,
    int port, {
    Duration timeout = const Duration(seconds: 5),
    ProbeAttempt? attempt,
  }) async {
    final socket = await Socket.connect(address, port, timeout: timeout);
    attempt?.attach(socket.destroy);
    try {
      socket.add(clientHello(host));
      await socket.flush().timeout(timeout);
      final buffer = BytesBuilder(copy: false);
      await for (final chunk in socket.timeout(timeout)) {
        buffer.add(chunk);
        final result = parse(buffer.toBytes());
        if (result != null) return result;
        if (buffer.length > 65536) break;
      }
      throw const FormatException('服务器未返回 ServerHello');
    } finally {
      socket.destroy();
    }
  }

  /// 用系统 TLS 另做一次握手，同时提供 h2 与 http/1.1，看服务器是否支持 HTTP/2。
  static Future<String?> alpn(
    String host,
    InternetAddress address,
    int port, {
    Duration timeout = const Duration(seconds: 5),
    ProbeAttempt? attempt,
  }) async {
    final raw = await Socket.connect(address, port, timeout: timeout);
    attempt?.attach(raw.destroy);
    try {
      final secure = await SecureSocket.secure(
        raw,
        host: host,
        supportedProtocols: const ['h2', 'http/1.1'],
        onBadCertificate: (_) => true,
      ).timeout(timeout);
      final protocol = secure.selectedProtocol;
      secure.destroy();
      return protocol;
    } finally {
      raw.destroy();
    }
  }

  static Uint8List clientHello(String host, {Random? random}) {
    final rng = random ?? Random.secure();
    List<int> bytes(int n) => [for (var i = 0; i < n; i++) rng.nextInt(256)];
    List<int> u16(int v) => [(v >> 8) & 0xFF, v & 0xFF];
    List<int> vector16(List<int> data) => [...u16(data.length), ...data];
    List<int> ext(int type, List<int> data) => [
      ...u16(type),
      ...vector16(data),
    ];

    final name = InternetAddress.tryParse(host) == null
        ? utf8.encode(host)
        : null;
    final extensions = [
      if (name != null) ...ext(0x0000, vector16([0, ...vector16(name)])),
      ...ext(0x000A, vector16([0x00, 0x1D, 0x00, 0x17, 0x00, 0x18])),
      ...ext(0x000B, [1, 0]),
      ...ext(
        0x000D,
        vector16([
          for (final v in const [
            0x0403,
            0x0804,
            0x0401,
            0x0503,
            0x0805,
            0x0501,
            0x0806,
            0x0601,
          ])
            ...u16(v),
        ]),
      ),
      ...ext(
        0x0010,
        vector16([2, ...ascii.encode('h2'), 8, ...ascii.encode('http/1.1')]),
      ),
      ...ext(0x002B, [4, 0x03, 0x04, 0x03, 0x03]),
      ...ext(0x002D, [1, 1]),
      ...ext(0x0033, vector16([0x00, 0x1D, ...vector16(bytes(32))])),
    ];
    final body = [
      0x03,
      0x03,
      ...bytes(32),
      32,
      ...bytes(32),
      ...vector16([for (final c in ciphers.keys) ...u16(c)]),
      1,
      0,
      ...vector16(extensions),
    ];
    final handshake = [
      0x01,
      (body.length >> 16) & 0xFF,
      ...u16(body.length & 0xFFFF),
      ...body,
    ];
    return Uint8List.fromList([0x16, 0x03, 0x01, ...vector16(handshake)]);
  }

  /// 数据不足时返回 null。
  static TlsHello? parse(Uint8List data) {
    if (data.length < 5) return null;
    final view = ByteData.sublistView(data);
    final type = data[0];
    final length = view.getUint16(3);
    if (data.length < 5 + length) return null;
    if (type == 0x15 && length >= 2) {
      final code = data[6];
      return (
        version: null,
        cipher: null,
        alpn: null,
        retry: false,
        alert: '服务器拒绝握手：${_alerts[code] ?? 'alert $code'}',
      );
    }
    if (type != 0x16 || length < 4 || data[5] != 0x02) {
      throw const FormatException('响应不是 TLS ServerHello');
    }
    final end = 5 + length;
    var p = 9;
    if (p + 35 > end) throw const FormatException('ServerHello 不完整');
    var version = view.getUint16(p);
    final random = data.sublist(p + 2, p + 34);
    var retry = true;
    for (var i = 0; i < 32; i++) {
      if (random[i] != _retryRandom[i]) {
        retry = false;
        break;
      }
    }
    p += 34;
    p += 1 + data[p];
    if (p + 3 > end) throw const FormatException('ServerHello 不完整');
    final cipher = view.getUint16(p);
    p += 3;
    String? alpn;
    if (p + 2 <= end) {
      final extEnd = min(end, p + 2 + view.getUint16(p));
      p += 2;
      while (p + 4 <= extEnd) {
        final extType = view.getUint16(p);
        final extLength = view.getUint16(p + 2);
        final start = p + 4;
        if (start + extLength > extEnd) break;
        if (extType == 0x002B && extLength == 2) {
          version = view.getUint16(start);
        } else if (extType == 0x0010 &&
            extLength > 3 &&
            3 + data[start + 2] <= extLength) {
          final n = data[start + 2];
          alpn = ascii.decode(
            data.sublist(start + 3, start + 3 + n),
            allowInvalid: true,
          );
        }
        p = start + extLength;
      }
    }
    return (
      version: versionLabel(version),
      cipher:
          ciphers[cipher] ?? '0x${cipher.toRadixString(16).padLeft(4, '0')}',
      alpn: alpn,
      retry: retry,
      alert: null,
    );
  }
}
