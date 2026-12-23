import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// 请求头（保留顺序与原始大小写）。
typedef ReplayHeaders = List<MapEntry<String, String>>;

/// App 通用签名的原文字段与对应请求头，顺序与 App `AppInfo._buildRequestSign` 一致。
const appSignFields = <(String, String)>[
  ('app_version', 'X-App-Version'),
  ('app_build', 'X-App-Build'),
  ('platform', 'X-Platform'),
  ('os_version', 'X-OS-Version'),
  ('device_model', 'X-Device-Model'),
  ('device_id', 'X-Device-ID'),
  ('language', 'X-Language'),
  ('request_id', 'X-Request-ID'),
  ('timestamp', 'X-Timestamp'),
];

String? headerValue(ReplayHeaders headers, String name) {
  final key = name.toLowerCase();
  for (final h in headers) {
    if (h.key.toLowerCase() == key) return h.value;
  }
  return null;
}

/// 替换同名头（不区分大小写，保留第一处位置）；不存在则追加。
ReplayHeaders setHeader(ReplayHeaders headers, String name, String value) {
  final key = name.toLowerCase();
  final out = <MapEntry<String, String>>[];
  var replaced = false;
  for (final h in headers) {
    if (h.key.toLowerCase() != key) {
      out.add(h);
    } else if (!replaced) {
      out.add(MapEntry(h.key, value));
      replaced = true;
    }
  }
  if (!replaced) out.add(MapEntry(name, value));
  return out;
}

ReplayHeaders removeHeader(ReplayHeaders headers, String name) {
  final key = name.toLowerCase();
  return [
    for (final h in headers)
      if (h.key.toLowerCase() != key) h,
  ];
}

/// 签名原文缺少的请求头（request_id / timestamp 由签名时生成，不算缺失）。
List<String> missingSignHeaders(ReplayHeaders headers) => [
  for (final (field, header) in appSignFields)
    if (field != 'request_id' &&
        field != 'timestamp' &&
        headerValue(headers, header) == null)
      header,
];

String appSignPayload(ReplayHeaders headers) => [
  for (final (field, header) in appSignFields)
    '$field=${headerValue(headers, header) ?? ''}',
].join('&');

String hmacSha256Hex(String secret, String payload) =>
    Hmac(sha256, utf8.encode(secret)).convert(utf8.encode(payload)).toString();

/// 按 App 算法刷新 X-Request-ID、X-Timestamp（秒）并重新计算 X-Sign。
ReplayHeaders applyAppSign(
  ReplayHeaders headers,
  String secret, {
  DateTime? now,
  String? requestId,
  Random? random,
}) {
  final ts = ((now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000)
      .toString();
  var out = setHeader(
    headers,
    'X-Request-ID',
    requestId ?? uuidV4(random ?? Random.secure()),
  );
  out = setHeader(out, 'X-Timestamp', ts);
  return setHeader(out, 'X-Sign', hmacSha256Hex(secret, appSignPayload(out)));
}

String uuidV4(Random random) {
  final b = List<int>.generate(16, (_) => random.nextInt(256));
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  final hex = b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
      '${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}
