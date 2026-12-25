import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';

const hashAlgorithms = ['md5', 'sha1', 'sha224', 'sha256', 'sha384', 'sha512'];

Hash _hash(String name) => switch (name) {
  'md5' => md5,
  'sha1' => sha1,
  'sha224' => sha224,
  'sha256' => sha256,
  'sha384' => sha384,
  'sha512' => sha512,
  _ => throw ArgumentError('不支持的算法 $name'),
};

/// 计算文本的各种摘要；提供 [key] 时计算对应的 HMAC。
Map<String, String> hashText(String text, {String? key}) {
  final bytes = utf8.encode(text);
  final secret = key == null ? null : utf8.encode(key);
  return {
    for (final name in hashAlgorithms)
      name: (secret == null ? _hash(name) : Hmac(_hash(name), secret))
          .convert(bytes)
          .toString(),
  };
}

class _DigestSink implements Sink<Digest> {
  Digest? value;
  @override
  void add(Digest data) => value = data;
  @override
  void close() {}
}

/// 分块读取文件计算摘要，大文件也不会一次性读入内存。
Future<Map<String, String>> hashFile(String path, {String? key}) =>
    Isolate.run(() async {
      final secret = key == null ? null : utf8.encode(key);
      final sinks = {for (final name in hashAlgorithms) name: _DigestSink()};
      final inputs = {
        for (final name in hashAlgorithms)
          name: (secret == null ? _hash(name) : Hmac(_hash(name), secret))
              .startChunkedConversion(sinks[name]!),
      };
      await for (final chunk in File(path).openRead()) {
        for (final input in inputs.values) {
          input.add(chunk);
        }
      }
      for (final input in inputs.values) {
        input.close();
      }
      return {for (final e in sinks.entries) e.key: e.value.value.toString()};
    });
