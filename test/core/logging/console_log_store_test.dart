import 'dart:io';

import 'package:flutter_app_console/core/logging/console_log_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;
  late ConsoleLogStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('console_logs_');
    store = ConsoleLogStore(root: root);
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  test('按会话写入 jsonl，列表可见当前会话', () async {
    final file = await store.startSession();
    await store.append(
      level: 'info',
      module: 'test',
      message: 'hello',
      data: 'x=1',
    );
    final text = await file.readAsString();
    expect(text, contains('"type":"console"'));
    expect(text, contains('"module":"test"'));
    expect(text, contains('hello'));
    final sessions = await store.listSessions();
    expect(sessions, hasLength(1));
    expect(sessions.first.isCurrent, isTrue);
    expect(sessions.first.name, endsWith('.jsonl'));
  });

  test('不能删除当前会话，可删除历史会话', () async {
    final current = await store.startSession();
    await store.append(level: 'info', module: 'a', message: '1');
    final old = File('${root.path}${Platform.pathSeparator}old_session.jsonl');
    await old.writeAsString(
      '{"id":1,"time":"2026-01-01T00:00:00.000","type":"console","level":"info","module":"a","message":"old","session":"old"}\n',
    );
    await expectLater(store.deleteSession(current), throwsStateError);
    await store.deleteSession(old);
    expect(await old.exists(), isFalse);
    expect(await current.exists(), isTrue);
  });

  test('清空历史保留当前会话', () async {
    await store.startSession();
    await store.append(level: 'info', module: 'a', message: 'now');
    final old = File('${root.path}${Platform.pathSeparator}history.jsonl');
    await old.writeAsString('{"id":1,"type":"console","message":"x"}\n');
    final removed = await store.deleteAllExceptCurrent();
    expect(removed, 1);
    expect(await old.exists(), isFalse);
    final sessions = await store.listSessions();
    expect(sessions, hasLength(1));
    expect(sessions.first.isCurrent, isTrue);
  });

  test('目录独立于 received_logs', () {
    expect(store.root.path, contains('console_logs'));
    expect(store.root.path.contains('received_logs'), isFalse);
  });
}
