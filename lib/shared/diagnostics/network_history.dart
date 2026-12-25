import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../../core/app_identity.dart';
import '../../core/app_support_paths.dart';
import 'observations.dart';
import 'trend_data.dart';
import 'ui/tool_labels.dart';

/// 每次检测一个文件。连续采样共用一个编号，定期覆盖同一份快照。
class HistoryRun {
  static final _random = Random.secure();
  final id =
      '${DateTime.now().microsecondsSinceEpoch}_${_random.nextInt(1 << 30)}';
  final _checkpoint = Stopwatch();
  bool shouldSave(bool finished) {
    if (!finished &&
        _checkpoint.isRunning &&
        _checkpoint.elapsed.inSeconds < 30) {
      return false;
    }
    _checkpoint
      ..reset()
      ..start();
    return true;
  }
}

class HistoryEntry {
  HistoryEntry(
    this.tool,
    this.text,
    this.time, {
    this.id,
    this.samples = const [],
    this.observations = const [],
  });
  final List<Observation> observations;
  final List<TrendPoint> samples;
  List<TrendPoint> get trends =>
      samples.isNotEmpty ? samples : legacySamples(tool, text);
  final String tool, text;
  final DateTime time;
  // 外部文件的记录没有本地文件标识。
  final String? id;
  String get stamp =>
      time.toLocal().toIso8601String().substring(0, 23).replaceFirst('T', ' ');
  String get label => netToolLabel(tool);
  String get display => '【$label】  $stamp\n$text';
  Map<String, Object> toJson() => {
    if (samples.isNotEmpty) 'samples': samples,
    if (observations.isNotEmpty) 'observations': observations,
    'tool': tool,
    'text': text,
    'time': time.toUtc().toIso8601String(),
  };

  static HistoryEntry parse(Object? value, {String? id}) {
    if (value case {
      'tool': String tool,
      'text': String text,
      'time': String stamp,
    }) {
      final time = DateTime.tryParse(stamp);
      if (time != null &&
          time.isUtc &&
          time.year >= 1970 &&
          time.year <= 9999 &&
          tool.trim().isNotEmpty &&
          tool.length <= 80 &&
          text.trim().isNotEmpty) {
        final raw = value['samples'];
        final samples = <TrendPoint>[];
        if (raw is List && raw.length <= 20000) {
          for (final item in raw) {
            try {
              samples.add(TrendPoint.parse(item));
            } on FormatException {
              // 损坏的可选图表不应导致整条历史无法读取。
              samples.clear();
              break;
            }
          }
        }
        return HistoryEntry(
          tool,
          text,
          time,
          id: id,
          samples: samples,
          observations: Observation.read(value['observations']),
        );
      }
    }
    throw const FormatException('检测历史记录格式错误');
  }
}

abstract final class HistoryExchange {
  static const maxBytes = 32 * 1024 * 1024;
  static const _format = 'FlutterAppConsole.network.v1';
  static String encode(List<HistoryEntry> rows, {required bool json}) {
    if (!json) {
      return '$appDisplayName · 网络检测历史（本机时间）\n\n${rows.map((e) => e.display).join("\n\n")}';
    }
    if (rows.length > 50000) throw const FormatException('请分批导出');
    final result = jsonEncode({'format': _format, 'records': rows});
    if (utf8.encode(result).length > maxBytes) {
      throw const FormatException('超过 32 MB，请分批导出');
    }
    return result;
  }

  static List<HistoryEntry> decode(String input) {
    if (jsonDecode(input) case {'format': _format, 'records': List rows}) {
      if (rows.isNotEmpty && rows.length <= 50000) {
        return rows.map((e) => HistoryEntry.parse(e)).toList();
      }
    }
    throw const FormatException('请选择本应用导出的检测历史 JSON');
  }
}

class NetworkHistory extends ChangeNotifier {
  NetworkHistory({Directory? folder})
    : folder = folder ?? AppSupportPaths.directory('network_history');
  final Directory folder;
  final _entries = <String, HistoryEntry>{};
  List<HistoryEntry> get entries =>
      _entries.values.toList()..sort((a, b) => b.time.compareTo(a.time));
  final _pending = <File>[];
  int get remaining => _pending.length;
  int unreadable = 0;
  bool _loaded = false, _closed = false;
  String? error;
  Future<void> _tail = Future.value();
  Future<void> get idle => _tail;
  static final _name = RegExp(r'^(\d+_\d+)\.json$');
  File _file(String id) => File.fromUri(folder.uri.resolve('$id.json'));

  Future<void> _enqueue(Future<void> Function() action) {
    _tail = _tail.then((_) async {
      try {
        await action();
      } catch (e) {
        error = '检测历史读写失败 · $e';
      }
      if (!_closed) notifyListeners();
    });
    return _tail;
  }

  Future<void> save(
    String tool,
    String text, {
    HistoryRun? run,
    bool finished = true,
    List<TrendPoint> Function()? trends,
    List<Observation> Function()? observations,
  }) {
    final session = run ?? HistoryRun();
    if (!session.shouldSave(finished)) return _tail;
    final id = session.id;
    final row = HistoryEntry(
      tool,
      text,
      DateTime.now(),
      id: id,
      observations: observations == null
          ? const []
          : List.unmodifiable(observations()),
      samples: trends == null ? const [] : List.unmodifiable(trends()),
    );
    return _enqueue(() async {
      await folder.create(recursive: true);
      final file = _file(id);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(jsonEncode(row), flush: true);
      await tmp.rename(file.path);
      if (_loaded) _entries[id] = row;
    });
  }

  Future<void> load({bool more = false}) => _enqueue(() async {
    if (!_loaded) {
      final files = <File>[];
      if (await folder.exists()) {
        await for (final f in folder.list(followLinks: false)) {
          if (f is File && _name.hasMatch(f.uri.pathSegments.last)) {
            files.add(f);
          }
        }
      }
      files.sort((a, b) => a.path.compareTo(b.path));
      _pending.addAll(files);
      _loaded = true;
    } else if (!more) {
      return;
    }
    for (var i = 0; i < 200 && _pending.isNotEmpty; i++) {
      final file = _pending.removeLast();
      final id = _name.firstMatch(file.uri.pathSegments.last)!.group(1)!;
      if (_entries.containsKey(id)) continue;
      try {
        _entries[id] = HistoryEntry.parse(
          jsonDecode(await file.readAsString()),
          id: id,
        );
      } on FormatException {
        unreadable++;
      } on FileSystemException {
        unreadable++;
      }
    }
  });

  Future<void> remove(List<HistoryEntry> rows) => _enqueue(() async {
    for (final entry in rows) {
      final id = entry.id;
      if (id == null || _entries[id] != entry) continue;
      final file = _file(id);
      if (await file.exists()) await file.delete();
      _entries.remove(id);
    }
  });

  @override
  void dispose() {
    _closed = true;
    super.dispose();
  }
}
