import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Imported documentation is independent from logs and from the source workbook.
class AnalyticsDocumentStore {
  AnalyticsDocumentStore(this.file);
  final File file;

  Future<void> _pending = Future.value();

  Future<T> _serial<T>(Future<T> Function() operation) {
    final result = _pending.then((_) => operation());
    _pending = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  File get _backup => File('${file.path}.bak');
  File get _temporary => File('${file.path}.tmp');

  Future<Object?> load() => _serial(_read);

  Future<Object?> _read() async {
    Object? failure;
    // The temporary file is never committed; only main/backup are recoverable.
    for (final source in [file, _backup]) {
      if (!await source.exists()) continue;
      try {
        final document = jsonDecode(await source.readAsString());
        _validate(document);
        return document;
      } catch (error) {
        failure = error;
      }
    }
    if (failure != null) throw StateError('埋点文档恢复失败：$failure');
    return null;
  }

  void _validate(Object? document) {
    if (document is! Map ||
        document['version'] != 1 ||
        document['rows'] is! List) {
      throw const FormatException('无效埋点文档快照');
    }
  }

  Future<void> save(Object? document) {
    return _serial(() async {
      _validate(document);
      final data = jsonEncode(document);
      if (utf8.encode(data).length > 16 * 1024 * 1024) {
        throw const FormatException('埋点表内容超过 16 MB');
      }
      await file.parent.create(recursive: true);
      // Recover a previously interrupted save before replacing its backup.
      final previous = await _read();
      var primaryValid = false;
      if (await file.exists()) {
        try {
          _validate(jsonDecode(await file.readAsString()));
          primaryValid = true;
        } catch (_) {
          // _read already verified the fallback. Never truncate the only good copy.
        }
      }
      if (previous != null && primaryValid) {
        await _backup.writeAsString(jsonEncode(previous), flush: true);
      }
      await _temporary.writeAsString(data, flush: true);
      // Windows may reject replacing an existing target. The flushed backup
      // remains recoverable throughout this gap and after a process interruption.
      if (await file.exists()) await file.delete();
      try {
        await _temporary.rename(file.path);
      } catch (_) {
        if (previous != null && !await file.exists()) {
          await file.writeAsString(jsonEncode(previous), flush: true);
        }
        rethrow;
      }
    });
  }

  Future<void> clear() {
    return _serial(() async {
      // Delete recovery files first so a successful clear cannot revive old data.
      for (final source in [_backup, _temporary, file]) {
        if (await source.exists()) await source.delete();
      }
    });
  }
}

/// Read only workbook XML from ordinary XLSX ZIPs. No extraction to disk, no
/// Python or platform-specific command. XML decoding belongs to the WebView.
Map<String, String> extractAnalyticsWorkbook(Uint8List bytes) {
  const maxBytes = 32 * 1024 * 1024;
  if (bytes.length > 16 * 1024 * 1024 || bytes.length < 22) {
    throw const FormatException('请选择不超过 16 MB 的 XLSX 文件');
  }
  final data = ByteData.sublistView(bytes);
  int u16(int p) => data.getUint16(p, Endian.little);
  int u32(int p) => data.getUint32(p, Endian.little);
  var end = bytes.length - 22;
  final minimum = end - 65535 < 0 ? 0 : end - 65535;
  while (end >= minimum && u32(end) != 0x06054b50) {
    end--;
  }
  if (end < minimum) throw const FormatException('文件不是有效 XLSX');
  if (u16(end + 4) != 0 || u16(end + 6) != 0) {
    throw const FormatException('不支持分卷文件');
  }
  final count = u16(end + 10);
  if (count > 2000) throw const FormatException('工作簿文件数量过多');
  var offset = u32(end + 16);
  var total = 0;
  final files = <String, String>{};
  for (var i = 0; i < count; i++) {
    if (offset + 46 > bytes.length || u32(offset) != 0x02014b50) {
      throw const FormatException('工作簿目录损坏');
    }
    final flags = u16(offset + 8);
    final method = u16(offset + 10);
    final packed = u32(offset + 20);
    final size = u32(offset + 24);
    final nameLength = u16(offset + 28);
    final next = offset + 46 + nameLength + u16(offset + 30) + u16(offset + 32);
    if (next > bytes.length) throw const FormatException('工作簿目录不完整');
    final name = utf8.decode(
      bytes.sublist(offset + 46, offset + 46 + nameLength),
    );
    final local = u32(offset + 42);
    offset = next;
    if (!name.startsWith('xl/') ||
        !(name.endsWith('.xml') || name.endsWith('.rels'))) {
      continue;
    }
    total += size;
    if (total > maxBytes || flags & 1 != 0 || (method != 0 && method != 8)) {
      throw const FormatException('工作簿过大、已加密或压缩格式不支持');
    }
    if (local + 30 > bytes.length || u32(local) != 0x04034b50) {
      throw const FormatException('工作簿内容损坏');
    }
    final start = local + 30 + u16(local + 26) + u16(local + 28);
    if (start + packed > bytes.length) throw const FormatException('工作簿内容不完整');
    final compressed = bytes.sublist(start, start + packed);
    final sink = _BoundedBytes(size);
    if (method == 0) {
      sink.add(compressed);
    } else {
      final decoder = ZLibDecoder(raw: true).startChunkedConversion(sink);
      decoder.add(compressed);
      decoder.close();
    }
    final decoded = sink.bytes.takeBytes();
    if (decoded.length != size) throw const FormatException('工作簿内容长度不一致');
    if (files.containsKey(name)) throw const FormatException('工作簿包含重复文件');
    files[name] = utf8.decode(decoded);
  }
  if (!files.containsKey('xl/workbook.xml') ||
      !files.containsKey('xl/_rels/workbook.xml.rels')) {
    throw const FormatException('缺少工作簿定义');
  }
  return files;
}

class _BoundedBytes implements Sink<List<int>> {
  _BoundedBytes(this.limit);
  final int limit;
  final bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> data) {
    if (bytes.length + data.length > limit) {
      throw const FormatException('解压数据超过声明长度');
    }
    bytes.add(data);
  }

  @override
  void close() {}
}
