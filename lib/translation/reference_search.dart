import 'dart:async';
import 'dart:isolate';
import 'reference_scanner.dart';

/// 一个可终止的搜索任务；扫描和字符串处理不占用 Flutter UI isolate。
class ReferenceSearch {
  final _port = ReceivePort();
  final _result = Completer<List<Map<String, dynamic>>>();
  Isolate? _isolate;
  bool _disposed = false;
  bool _userCancelled = false;

  /// True when [cancel] was called before a normal result arrived.
  bool get wasCancelled => _userCancelled;

  Future<List<Map<String, dynamic>>> start(String root, String key) =>
      _start([root, key]);

  Future<List<Map<String, dynamic>>> startUnused(
    String root,
    Map<String, dynamic> entries,
  ) => _start([root, entries]);

  Future<List<Map<String, dynamic>>> _start(List<dynamic> arguments) {
    _port.listen((message) {
      if (_result.isCompleted) return;
      if (message is List) {
        _result.complete(message.cast<Map<String, dynamic>>());
      } else if (message is String) {
        _result.completeError(StateError(message));
      } else {
        _result.complete([]);
      }
      _dispose();
    });
    Isolate.spawn(_scan, [_port.sendPort, ...arguments], onExit: _port.sendPort)
        .then((worker) {
          _isolate = worker;
          if (_userCancelled || _disposed) {
            worker.kill(priority: Isolate.immediate);
          }
        })
        .catchError((Object error) {
          if (!_result.isCompleted) _result.completeError(error);
          _dispose();
        });
    return _result.future;
  }

  void cancel() {
    _userCancelled = true;
    _dispose(completeEmpty: true);
  }

  void _dispose({bool completeEmpty = false}) {
    if (_disposed) {
      if (completeEmpty && !_result.isCompleted) _result.complete([]);
      return;
    }
    _disposed = true;
    _isolate?.kill(priority: Isolate.immediate);
    _port.close();
    if (completeEmpty && !_result.isCompleted) _result.complete([]);
  }

  static Future<void> _scan(List<dynamic> args) async {
    final port = args[0] as SendPort;
    try {
      port.send(
        args[2] is Map
            ? await ReferenceScanner(args[1] as String).scanUnusedTranslations(
                Map<String, dynamic>.from(args[2] as Map),
              )
            : await ReferenceScanner(
                args[1] as String,
              ).scanReferences(args[2] as String),
      );
    } catch (e) {
      port.send('$e');
    }
  }
}
