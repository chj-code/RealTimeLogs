// 开发调试用：模拟手机，把一份 jsonl 日志按批次通过 /ingest 推送到中转。
// 用法：dart run tool/fake_phone.dart <jsonl路径> [端口] [会话名]
import 'dart:convert';
import 'dart:io';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln('用法：dart run tool/fake_phone.dart <jsonl路径> [端口] [会话名]');
    exit(64);
  }
  final port = args.length > 1 ? int.parse(args[1]) : 8787;
  final session = args.length > 2
      ? args[2]
      : 'fake-${DateTime.now().millisecondsSinceEpoch}';
  final entries = [
    for (final line in await File(args[0]).readAsLines())
      if (line.trim().isNotEmpty) jsonDecode(line),
  ];
  final ws = await WebSocket.connect('ws://127.0.0.1:$port/ingest');
  const batchSize = 25;
  for (var i = 0; i < entries.length; i += batchSize) {
    final end = i + batchSize < entries.length ? i + batchSize : entries.length;
    ws.add(jsonEncode({
      'v': 1,
      'session': session,
      'entries': entries.sublist(i, end),
    }));
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
  await ws.close();
  stdout.writeln('已推送 ${entries.length} 条，会话 $session');
}
