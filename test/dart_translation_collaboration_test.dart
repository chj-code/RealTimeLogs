import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_collaboration.dart';
import 'package:flutter_app_console/translation_maintenance/dart_translation_merge.dart';

Map<String, dynamic> entry(String en) => {
  'zh': '标题',
  'en': en,
  'mode': 'resolve',
  'parameterNames': [],
  'templates': {
    'zh': [
      {'text': '标题'},
    ],
    'en': [
      {'text': en},
    ],
  },
  'source': {'file': 'lib/lang/texts/common.dart', 'line': 8},
};
Future<void> until(bool Function() predicate) async {
  for (var i = 0; i < 100; i++) {
    if (predicate()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  expect(predicate(), isTrue);
}

void main() {
  late Directory dir;
  late DartTranslationCollaboration host, remote;
  late HttpServer server;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('fac_collab');
    host = DartTranslationCollaboration(File('${dir.path}/host.json'));
    remote = DartTranslationCollaboration(File('${dir.path}/remote.json'));
    await host.restore();
    await remote.restore();
    await host.publish('/project', 'Project', 'main', {
      'common.title': entry('Title'),
    });
    remote.onInvite = (_) async => true;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen(remote.accept);
  });
  tearDown(() async {
    host.dispose();
    remote.dispose();
    await server.close(force: true);
    await dir.delete(recursive: true);
  });
  test(
    'accept snapshot, submit durable changes, deduplicate retries and preserve edits',
    () async {
      await host.invite('127.0.0.1', server.port, editable: true);
      await until(() => remote.remote != null);
      await remote.edit('common.title', {'zh': '标题', 'en': 'New title'});
      await remote.submit(['common.title']);
      expect(host.inbox.length, 1);
      expect(remote.drafts, isEmpty);
      expect(remote.lastStatus, '已提交，等待主端审核');
      final restarted = DartTranslationCollaboration(
        File('${dir.path}/host.json'),
      );
      await restarted.restore();
      expect(restarted.inbox.length, 1);
      restarted.dispose();
      await remote.edit('common.title', {'zh': '标题', 'en': 'Next title'});
      await remote.disconnect();
      final recovered = DartTranslationCollaboration(
        File('${dir.path}/remote.json'),
      );
      await recovered.restore();
      expect(recovered.drafts['common.title']['values']['en'], 'Next title');
      recovered.dispose();
    },
  );
  test('readonly invitation forbids editing and submission', () async {
    await host.invite('127.0.0.1', server.port, editable: false);
    await until(() => remote.remote != null);
    await expectLater(
      remote.edit('common.title', {'zh': '标题', 'en': 'Bad'}),
      throwsStateError,
    );
    await expectLater(remote.submit(['common.title']), throwsStateError);
    expect(host.inbox, isEmpty);
  });
  test('rejected invite sends no snapshot', () async {
    remote.onInvite = (_) async => false;
    await expectLater(
      host.invite('127.0.0.1', server.port, editable: true),
      throwsA(anything),
    );
    expect(remote.remote, isNull);
  });
  test('host updates preserve draft baseline until explicit rebase', () async {
    await host.invite('127.0.0.1', server.port, editable: true);
    await until(() => remote.remote != null);
    await remote.edit('common.title', {'zh': '标题', 'en': 'Mine'});
    await host.publish('/project', 'Project', 'main', {
      'common.title': entry('Theirs'),
    });
    await until(() => remote.pendingRemote != null);
    await remote.sync();
    expect(remote.remote!['entries']['common.title']['en'], 'Theirs');
    expect(remote.drafts['common.title']['base']['en'], 'Title');
    expect(remote.drafts['common.title']['values']['en'], 'Mine');
  });
  test('late receipt never discards edits made while submitting', () async {
    await host.invite('127.0.0.1', server.port, editable: true);
    await until(() => remote.remote != null);
    await remote.edit('common.title', {'zh': '标题', 'en': 'Submitted'});
    host.onNotice = (_) {
      unawaited(remote.edit('common.title', {'zh': '标题', 'en': 'New draft'}));
    };
    await remote.submit(['common.title']);
    expect(remote.drafts['common.title']['values']['en'], 'New draft');
    expect(
      host.inbox.values.single['changes']['common.title']['values']['en'],
      'Submitted',
    );
  });
  test(
    'switching host branch disconnects old session and isolates inbox',
    () async {
      await host.invite('127.0.0.1', server.port, editable: true);
      await until(() => remote.remote != null);
      await remote.edit('common.title', {'zh': '标题', 'en': 'Change'});
      await remote.submit(['common.title']);
      expect(host.pendingCount, 1);
      await host.publish('/project', 'Project', 'other', {
        'common.title': entry('Title'),
      });
      await until(() => !remote.connected);
      expect(host.pendingCount, 0);
      expect(host.inbox.length, 1);
    },
  );
  test(
    'wire protocol rejects read-only write and deduplicates identical IDs',
    () async {
      await server.close(force: true);
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      WebSocket? socket;
      final messages = <Map>[];
      server.listen((r) async {
        socket = await WebSocketTransformer.upgrade(r);
        socket!.listen((raw) {
          final m = jsonDecode(raw as String) as Map;
          messages.add(m);
          if (m['type'] == 'offer') {
            socket!.add(
              jsonEncode({'v': 2, 'type': 'accept', 'name': 'Wire test'}),
            );
          }
        });
      });
      await host.invite('127.0.0.1', server.port, editable: true);
      await until(() => messages.any((m) => m['type'] == 'snapshot'));
      final payload = {
        'v': 2,
        'type': 'submit',
        'id': 'stable-id',
        'project': host.host!['id'],
        'changes': {
          'common.title': {
            'base': entry('Title'),
            'values': {'zh': '标题', 'en': 'Wire'},
          },
        },
      };
      socket!.add(jsonEncode(payload));
      await until(() => messages.any((m) => m['type'] == 'receipt'));
      socket!.add(jsonEncode(payload));
      await until(
        () => messages.where((m) => m['type'] == 'receipt').length == 2,
      );
      expect(host.inbox.length, 1);
      await socket!.close();
      messages.clear();
      await host.invite('127.0.0.1', server.port, editable: false);
      await until(() => messages.any((m) => m['type'] == 'snapshot'));
      String? error;
      host.onNotice = (s) => error = s;
      socket!.add(jsonEncode({...payload, 'id': 'readonly-write'}));
      await until(() => error != null);
      expect(error, contains('只读'));
      expect(host.inbox.length, 1);
      await socket!.close();
    },
  );
  test(
    'merge review detects local drafts, moved definitions and removed keys',
    () {
      final changes = {
        'common.title': {
          'base': entry('Title'),
          'values': {'zh': '标题', 'en': 'Remote'},
        },
      };
      expect(
        translationMergeRows(changes, {
          'common.title': entry('Title'),
        }, {}).single['conflict'],
        false,
      );
      expect(
        translationMergeRows(changes, {
          'common.title': entry('Changed'),
        }, {}).single['conflict'],
        true,
      );
      expect(
        translationMergeRows(
          changes,
          {'common.title': entry('Title')},
          {
            'common.title': {
              'values': {'zh': '标题', 'en': 'Local'},
            },
          },
        ).single['conflict'],
        true,
      );
      final moved = entry('Title');
      moved['source'] = {'file': 'lib/other.dart', 'line': 1};
      expect(
        translationMergeRows(changes, {
          'common.title': moved,
        }, {}).single['conflict'],
        true,
      );
      expect(translationMergeRows(changes, {}, {}).single['missing'], true);
    },
  );
  test(
    'archived project submissions survive joining another project',
    () async {
      await host.invite('127.0.0.1', server.port, editable: true);
      await until(() => remote.remote != null);
      await remote.edit('common.title', {'zh': '标题', 'en': 'Saved submission'});
      await remote.submit(['common.title']);
      await host.publish('/another', 'Another', 'main', {
        'common.title': entry('Title'),
      });
      await until(() => !remote.connected);
      await host.invite('127.0.0.1', server.port, editable: true);
      await until(() => remote.remote?['name'] == 'Another');
      expect(remote.submitted, isEmpty);
      await host.publish('/project', 'Project', 'main', {
        'common.title': entry('Title'),
      });
      await until(() => !remote.connected);
      await host.invite('127.0.0.1', server.port, editable: true);
      await until(() => remote.remote?['name'] == 'Project');
      expect(remote.submitted.length, 1);
    },
  );
  test('clean collaborator automatically receives latest text', () async {
    await host.invite('127.0.0.1', server.port, editable: true);
    await until(() => remote.remote != null);
    await host.publish('/project', 'Project', 'main', {
      'common.title': entry('Latest'),
    });
    await until(
      () => remote.remote!['entries']['common.title']['en'] == 'Latest',
    );
    expect(remote.pendingRemote, isNull);
  });
  test(
    'reconnect reconciles outcomes completed while collaborator was offline',
    () async {
      await host.invite('127.0.0.1', server.port, editable: true);
      await until(() => remote.remote != null);
      await remote.edit('common.title', {'zh': '标题', 'en': 'Submitted'});
      await remote.submit(['common.title']);
      final id = host.inbox.keys.single;
      await remote.disconnect();
      await until(() => host.peers.isEmpty);
      await host.markSubmission(id, 'rejected');
      await host.invite('127.0.0.1', server.port, editable: true);
      await until(() => remote.submitted[id]['status'] == 'rejected');
    },
  );
  test('older pending submission cannot hide newer accepted text', () async {
    await host.invite('127.0.0.1', server.port, editable: true);
    await until(() => remote.remote != null);
    await remote.edit('common.title', {'zh': '标题', 'en': 'First'});
    await remote.submit(['common.title']);
    await remote.edit('common.title', {'zh': '标题', 'en': 'Second'});
    await remote.submit(['common.title']);
    final latest = host.inbox.keys.last;
    await host.publish('/project', 'Project', 'main', {
      'common.title': entry('Second'),
    });
    await host.markSubmission(latest, 'written');
    await until(() => remote.submitted[latest]['status'] == 'written');
    await remote.sync();
    expect(remote.viewEntries['common.title']['en'], 'Second');
  });

  test(
    'leaving a guest session preserves independently hosted collaborators',
    () async {
      final other = DartTranslationCollaboration(
        File('${dir.path}/other.json'),
      );
      await other.restore();
      other.onInvite = (_) async => true;
      final listener = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      listener.listen(other.accept);
      try {
        await host.invite('127.0.0.1', server.port, editable: true);
        await until(() => remote.remote != null);
        await remote.publish('/other', 'Other', 'main', {
          'common.title': entry('Other'),
        });
        await remote.invite('127.0.0.1', listener.port, editable: true);
        await until(() => other.connected);
        await remote.disconnect();
        expect(remote.connected, isFalse);
        await other.edit('common.title', {'zh': '标题', 'en': 'Still connected'});
        await other.submit(['common.title']);
        expect(remote.inbox.length, 1);
      } finally {
        other.dispose();
        await listener.close(force: true);
      }
    },
  );
}
