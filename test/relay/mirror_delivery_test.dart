import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/relay/relay_server.dart';

void main() {
  test(
    'display failure retries without acknowledgement, then delivers in order',
    () async {
      final server = RelayServer(loadViewer: () async => '');
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      addTearDown(server.dispose);
      server.onMirrorOffer = (_) async => true;
      var ready = false;
      final attempted = Completer<void>();
      final delivered = <int>[];
      server.onMirrorEntries = (_, _, entries) async {
        if (!attempted.isCompleted) attempted.complete();
        if (!ready) throw StateError('WebView unavailable');
        delivered.add((entries.first as Map)['id'] as int);
      };
      final socket = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/peer',
      );
      addTearDown(() => socket.close());
      final accepted = Completer<void>();
      final finished = Completer<void>();
      final acks = <int>[];
      socket.listen((raw) {
        final data = jsonDecode(raw as String);
        if (data['type'] == 'mirror_accept') accepted.complete();
        if (data['type'] == 'mirror_ack') {
          acks.add(data['seq'] as int);
          if (data['seq'] == 2) finished.complete();
        }
      });
      socket.add(jsonEncode({'type': 'mirror_offer', 'mirrorId': 'retry'}));
      await accepted.future.timeout(const Duration(seconds: 3));
      for (var id = 1; id <= 2; id++) {
        socket.add(
          jsonEncode({
            'type': 'mirror_entries',
            'session': 's',
            'seq': id,
            'entries': [
              {'id': id},
            ],
          }),
        );
      }
      await attempted.future;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(acks, isEmpty);
      expect(delivered, isEmpty);
      ready = true;
      await finished.future.timeout(const Duration(seconds: 3));
      expect(acks, [1, 2]);
      expect(delivered, [1, 2]);
    },
  );

  test(
    'persistent display failure closes without advancing resume cursor',
    () async {
      final server = RelayServer(loadViewer: () async => '');
      await server.start(port: 0, address: InternetAddress.loopbackIPv4);
      addTearDown(server.dispose);
      server.onMirrorOffer = (_) async => true;
      server.onMirrorEntries = (_, _, _) async =>
          throw StateError('unavailable');
      final first = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/peer',
      );
      final accepted = Completer<void>(), closed = Completer<void>();
      var acks = 0;
      first.listen((raw) {
        final data = jsonDecode(raw as String);
        if (data['type'] == 'mirror_accept') accepted.complete();
        if (data['type'] == 'mirror_ack') acks++;
      }, onDone: closed.complete);
      first.add(jsonEncode({'type': 'mirror_offer', 'mirrorId': 'resume'}));
      await accepted.future.timeout(const Duration(seconds: 3));
      first.add(
        jsonEncode({
          'type': 'mirror_entries',
          'session': 's',
          'seq': 1,
          'entries': [
            {'id': 1},
          ],
        }),
      );
      await closed.future.timeout(const Duration(seconds: 5));
      expect(acks, 0);
      final second = await WebSocket.connect(
        'ws://127.0.0.1:${server.port}/peer',
      );
      addTearDown(() => second.close());
      final resumed = Completer<int>();
      second.listen((raw) {
        final data = jsonDecode(raw as String);
        if (data['type'] == 'mirror_accept') {
          resumed.complete(data['seq'] as int);
        }
      });
      second.add(
        jsonEncode({
          'type': 'mirror_offer',
          'mirrorId': 'resume',
          'reconnect': true,
        }),
      );
      expect(await resumed.future.timeout(const Duration(seconds: 3)), 0);
    },
  );
}
