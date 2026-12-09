import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'translation_project.dart';
import 'translation_sync_state.dart';
import 'translation_checkpoint.dart';

class TranslationPeer {
  TranslationPeer(
    this.socket, {
    required this.name,
    required this.editable,
    required this.hostSide,
  });
  final WebSocket socket;
  final String name;
  final bool editable;
  final bool hostSide;
  bool dirty = false;
  Map<String, int>? editCounts;
}

class TranslationSubmission {
  TranslationSubmission({
    this.peer,
    required this.changes,
    required this.sender,
    required this.senderId,
    this.baseline = const {},
    this.id = '',
    this.createdAt = '',
    this.project = '',
    this.branch = '',
  });
  final TranslationPeer? peer;
  final String sender, senderId;
  final Map<String, dynamic> changes;
  bool unread = true;
  final Map<String, dynamic> baseline;
  final String id, createdAt, project, branch;
  Set<String> conflicts(TranslationSnapshot current) {
    final result = <String>{};
    String encode(Object? v) => jsonEncode(TranslationSyncState.canonical(v));
    for (final item in changes.entries) {
      final original = baseline[item.key];
      if (original is! Map) continue;
      for (final field in (item.value as Map).keys) {
        final now = field == 'entry'
            ? current.entries[item.key]
            : current.reviews[item.key];
        if (encode(now) != encode(original[field]) &&
            encode(now) != encode(item.value[field])) {
          result.add(item.key);
        }
      }
    }
    return result;
  }

  TranslationSnapshot? original(TranslationSnapshot current) {
    if (baseline.isEmpty) return null;
    final result = current.clone();
    for (final item in baseline.entries) {
      for (final field in ['entry', 'review']) {
        final target = field == 'entry' ? result.entries : result.reviews;
        final value = item.value[field];
        if (value == null) {
          target.remove(item.key);
        } else {
          target[item.key] = copyJson(value);
        }
      }
    }
    return result;
  }
}

/// 协作只交换翻译快照、引用片段和待合并提交；不接受远端路径或执行命令。
class TranslationCollaboration extends ChangeNotifier {
  File? historyFile;
  String? lastSubmissionId;
  String clientId = '${DateTime.now().microsecondsSinceEpoch}';
  TranslationCheckpoint? _inbox;
  Future<void> openInbox(File file) async {
    if (_inbox?.file.path == file.path) return;
    final store = TranslationCheckpoint(file);
    final data = await store.read();
    final restored = <TranslationSubmission>[];
    for (final item in (data as List? ?? [])) {
      final submission = TranslationSubmission(
        sender: item['sender'] as String,
        senderId: item['senderId'] as String,
        changes: Map<String, dynamic>.from(item['changes'] as Map),
        baseline: Map<String, dynamic>.from(item['baseline'] as Map? ?? {}),
        id: '${item['id'] ?? ''}',
        createdAt: '${item['createdAt'] ?? ''}',
        project: '${item['project'] ?? ''}',
        branch: '${item['branch'] ?? ''}',
      );
      submission.unread = item['unread'] != false;
      restored.add(submission);
    }
    _inbox = store;
    submissions
      ..clear()
      ..addAll(restored);
    changed();
  }

  Future<void> persistInbox() async {
    await _inbox?.write([
      for (final s in submissions)
        {
          'sender': s.sender,
          'senderId': s.senderId,
          'changes': s.changes,
          'unread': s.unread,
          'baseline': s.baseline,
          'id': s.id,
          'createdAt': s.createdAt,
          'project': s.project,
          'branch': s.branch,
        },
    ]);
  }

  Future<void> rejectSubmission(TranslationSubmission submission) async {
    if (!submissions.contains(submission)) return;
    final remaining = submissions.where((s) => s != submission).toList();
    await _inbox?.write([
      for (final s in remaining)
        {
          'sender': s.sender,
          'senderId': s.senderId,
          'changes': s.changes,
          'unread': s.unread,
          'baseline': s.baseline,
          'id': s.id,
          'createdAt': s.createdAt,
          'project': s.project,
          'branch': s.branch,
        },
    ]);
    await outcome(submission, submission.changes.keys.toList(), '已拒绝');
    submissions.remove(submission);
    await persistInbox();
    if (submission.peer != null) {
      send(submission.peer!, {
        'type': 'translation_rejected',
        'submissionId': submission.id,
      });
    }
    changed();
  }

  final history = <Map<String, dynamic>>[];
  TranslationCheckpoint? _historyStore;
  Future<void> _historyWork = Future.value();
  Future<void> loadHistory() async {
    if (_historyStore != null) return;
    final file = historyFile;
    if (file == null) return;
    final store = TranslationCheckpoint(file);
    final existing = await store.read();
    history.addAll(
      (existing as List? ?? []).map((v) => Map<String, dynamic>.from(v as Map)),
    );
    _historyStore = store;
  }

  Future<void> recordHistory(Map<String, dynamic> value) {
    final next = _historyWork.then((_) async {
      await loadHistory();
      history.add({...value, 'time': DateTime.now().toIso8601String()});
      while (history.length > 100 ||
          (history.length > 1 &&
              utf8.encode(jsonEncode(history)).length > 8 * 1024 * 1024)) {
        history.removeAt(0);
      }
      await _historyStore?.write(history);
    });
    _historyWork = next.catchError((Object _) {});
    return next;
  }

  Future<void> outcome(
    TranslationSubmission submission,
    List<String> keys,
    String status,
  ) async {
    final record = {
      'id': submission.id,
      'sender': submission.sender,
      'project': submission.project,
      'branch': submission.branch,
      'status': status,
      'keys': keys,
      'baseline': submission.baseline,
      'changes': {for (final key in keys) key: submission.changes[key]},
    };
    await recordHistory(record);
    if (submission.peer != null) {
      send(submission.peer!, {'type': 'translation_outcome', ...record});
    }
  }

  Future<void> notifySynced(
    TranslationSnapshot snapshot,
    List<String> keys,
  ) async {
    final record = {
      'status': '已同步代码',
      'project': snapshot.name,
      'branch': snapshot.branch,
      'keys': keys,
    };
    await recordHistory(record);
    for (final peer in peers.where((p) => p.hostSide)) {
      send(peer, {'type': 'translation_outcome', ...record});
    }
  }

  final peers = <TranslationPeer>[];
  final submissions = <TranslationSubmission>[];
  int get unreadSubmissions => submissions.where((s) => s.unread).length;
  TranslationSnapshot? pendingRemote, lastSubmitted;
  int remoteUpdateId = 0;
  String? _hostFingerprint;
  bool submitting = false;
  TranslationSnapshot? _sending;
  int _submissionId = 0;
  Timer? _submitTimer;

  bool canSubmit(TranslationSnapshot draft) =>
      upstream != null &&
      remoteBaseline != null &&
      pendingRemote == null &&
      !submitting &&
      changes(
        lastSubmitted ?? remoteBaseline!,
        draft,
        upstream!.editable,
      ).isNotEmpty;

  Future<void> markRead(TranslationSubmission submission) async {
    submission.unread = false;
    await persistInbox();
    changed();
  }

  void publishHost(TranslationSnapshot snapshot) {
    if (upstream != null) return;
    final fingerprint = jsonEncode(
      TranslationSyncState.canonical(snapshot.toJson()),
    );
    if (_hostFingerprint == fingerprint) return;
    if (utf8.encode(fingerprint).length > 7 * 1024 * 1024) {
      onNotice?.call('翻译快照过大，无法通知协作端更新');
      return;
    }
    _hostFingerprint = fingerprint;
    for (final peer in peers.where((p) => p.hostSide)) {
      send(peer, {
        'type': 'translation_host_update',
        'snapshot': snapshot.toJson(),
      });
    }
  }

  void acceptHostUpdate() {
    if (pendingRemote == null) throw StateError('没有待同步的主端更新');
    remoteBaseline = pendingRemote!.clone();
    pendingRemote = null;
    lastSubmitted = null;
    changed();
  }

  static TranslationSnapshot applyChanges(
    TranslationSnapshot base,
    Map<String, dynamic> changes,
  ) {
    final next = base.clone();
    for (final item in changes.entries) {
      final change = item.value as Map;
      if (change.containsKey('entry')) {
        if (change['entry'] == null) {
          next.entries.remove(item.key);
          next.reviews.remove(item.key);
        } else {
          next.entries[item.key] = copyJson(
            Map<String, dynamic>.from(change['entry'] as Map),
          );
        }
      }
      if (change.containsKey('review')) {
        if (change['review'] == null) {
          next.reviews.remove(item.key);
        } else {
          if (!next.entries.containsKey(item.key)) {
            throw FormatException('${item.key} 不存在，不能修改审核状态');
          }
          next.reviews[item.key] = copyJson(
            Map<String, dynamic>.from(change['review'] as Map),
          );
        }
      }
    }
    TranslationProject.validate(next);
    return next;
  }

  TranslationSnapshot? remote;
  TranslationSnapshot? remoteBaseline;
  TranslationPeer? upstream;
  Future<bool> Function(String name, bool editable)? onInvite;
  Future<List<Map<String, dynamic>>> Function(String key)? onReferences;
  Future<List<Map<String, dynamic>>> Function(String id, String key)?
  onReferenceSearch;
  void Function(String id)? onCancelReferenceSearch;
  final _activeSearches = <String, TranslationPeer>{};
  void Function(String)? onNotice;
  Future<void> Function()? onBeforeRemote;
  final _pending = <String, Completer<List<Map<String, dynamic>>>>{};
  int _request = 0;
  bool _disposed = false;
  void changed() {
    if (!_disposed) notifyListeners();
  }

  void send(TranslationPeer peer, Map<String, dynamic> data) {
    if (peer.socket.readyState == WebSocket.open) {
      peer.socket.add(jsonEncode(data));
    }
  }

  Future<void> accept(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = 400;
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    socket.pingInterval = const Duration(seconds: 20);
    TranslationPeer? peer;
    bool offered = false;
    final timer = Timer(const Duration(seconds: 60), () {
      if (peer == null) socket.close();
    });
    socket.listen(
      (raw) async {
        try {
          final data = _decode(raw);
          if (peer == null) {
            if (offered || data['type'] != 'translation_offer') return;
            offered = true;
            final editable = data['editable'] == true;
            final name =
                '${data['name']} (${request.connectionInfo?.remoteAddress.address ?? '未知来源'})';
            if (peers.isNotEmpty ||
                upstream != null ||
                !(await onInvite?.call(name, editable) ?? false) ||
                socket.readyState != WebSocket.open) {
              await socket.close();
              return;
            }
            await onBeforeRemote?.call();
            remote = null;
            remoteBaseline = null;
            pendingRemote = null;
            lastSubmitted = null;
            peer = TranslationPeer(
              socket,
              name: name,
              editable: editable,
              hostSide: false,
            );
            peers.add(peer!);
            upstream = peer;
            timer.cancel();
            send(peer!, {'type': 'translation_accept'});
            changed();
            return;
          }
          await _message(peer!, data);
        } catch (e) {
          onNotice?.call('协作消息失败：$e');
          await socket.close();
        }
      },
      onDone: () {
        timer.cancel();
        if (peer != null) _closed(peer!);
      },
      onError: (Object e) {
        timer.cancel();
        if (peer != null) _closed(peer!);
      },
    );
  }

  Map<String, dynamic> _decode(Object? raw) {
    if (raw is! String || raw.length > 8 * 1024 * 1024) {
      throw const FormatException('消息过大或格式错误');
    }
    return Map<String, dynamic>.from(jsonDecode(raw) as Map);
  }

  Future<void> invite(
    String host,
    int port,
    bool editable,
    TranslationSnapshot snapshot,
  ) async {
    if (upstream != null) throw StateError('协作端不能转邀请');
    if (utf8.encode(jsonEncode(snapshot.toJson())).length > 7 * 1024 * 1024) {
      throw StateError('翻译快照过大，暂不支持共享');
    }
    _hostFingerprint = jsonEncode(
      TranslationSyncState.canonical(snapshot.toJson()),
    );
    final socket = await WebSocket.connect(
      Uri(
        scheme: 'ws',
        host: host,
        port: port,
        path: '/translations',
      ).toString(),
    ).timeout(const Duration(seconds: 8));
    socket.pingInterval = const Duration(seconds: 20);
    final accepted = Completer<void>();
    final peer = TranslationPeer(
      socket,
      name: host,
      editable: editable,
      hostSide: true,
    );
    socket.listen(
      (raw) async {
        try {
          final data = _decode(raw);
          if (!accepted.isCompleted) {
            if (data['type'] != 'translation_accept') return;
            peers.add(peer);
            send(peer, {
              'type': 'translation_snapshot',
              'snapshot': snapshot.toJson(),
            });
            accepted.complete();
            changed();
          } else {
            await _message(peer, data);
          }
        } catch (e) {
          if (!accepted.isCompleted) accepted.completeError(e);
          onNotice?.call('$e');
          socket.close();
        }
      },
      onDone: () {
        if (!accepted.isCompleted) {
          accepted.completeError(StateError('邀请被拒绝或连接断开'));
        }
        _closed(peer);
      },
      onError: (Object e) {
        if (!accepted.isCompleted) accepted.completeError(e);
        _closed(peer);
      },
    );
    send(peer, {
      'type': 'translation_offer',
      'name': Platform.localHostname,
      'editable': editable,
    });
    try {
      await accepted.future.timeout(const Duration(seconds: 60));
    } catch (_) {
      await socket.close();
      rethrow;
    }
  }

  Future<void> _message(TranslationPeer peer, Map<String, dynamic> data) async {
    if (!peers.contains(peer)) return;
    switch (data['type']) {
      case 'translation_snapshot':
        if (peer.hostSide) return;
        final snapshot = TranslationSnapshot.fromJson(
          Map<String, dynamic>.from(data['snapshot'] as Map),
        );
        TranslationProject.validate(snapshot);
        if (remote == null) {
          remoteBaseline = snapshot.clone();
          remote = snapshot;
          lastSubmitted = null;
          changed();
        } else {
          pendingRemote = snapshot;
          remoteUpdateId++;
          onNotice?.call('主端翻译有更新，请点击“同步主端更新”');
          changed();
        }
      case 'translation_host_update':
        if (peer.hostSide) return;
        final latest = TranslationSnapshot.fromJson(
          Map<String, dynamic>.from(data['snapshot'] as Map),
        );
        TranslationProject.validate(latest);
        pendingRemote = latest;
        remoteUpdateId++;
        onNotice?.call('主端翻译有更新，请点击“同步主端更新”；本地编辑会保留');
        changed();
      case 'translation_dirty':
        if (!peer.hostSide) return;
        final counts = data['counts'];
        if (counts is Map &&
            [
              'total',
              'unsaved',
              'saved',
            ].every((key) => counts[key] is int && counts[key] >= 0) &&
            counts['total'] == counts['unsaved'] + counts['saved']) {
          peer.editCounts = {
            for (final key in ['total', 'unsaved', 'saved'])
              key: counts[key] as int,
          };
          peer.dirty = counts['total'] > 0;
        } else {
          peer.editCounts = null;
          peer.dirty = data['dirty'] == true;
        }
        changed();
      case 'translation_submit':
        if (!peer.hostSide) return;
        final changes = Map<String, dynamic>.from(data['changes'] as Map);
        if (changes.length > 3000) throw const FormatException('提交条数过多');
        for (final value in changes.values) {
          if (value is! Map ||
              value.keys.any((k) => !['entry', 'review'].contains(k))) {
            throw const FormatException('提交格式错误');
          }
          if (!peer.editable && value.containsKey('entry')) {
            throw StateError('审核模式不允许修改译文');
          }
        }
        final senderId = '${data['senderId'] ?? identityHashCode(peer)}';
        submissions.removeWhere(
          (s) =>
              s.peer == peer ||
              (s.senderId == senderId &&
                  (s.peer == null || !peers.contains(s.peer))),
        );
        if (changes.isNotEmpty) {
          submissions.add(
            TranslationSubmission(
              peer: peer,
              changes: changes,
              sender: peer.name,
              senderId: senderId,
              baseline: Map<String, dynamic>.from(
                data['baseline'] as Map? ?? {},
              ),
              id: '${data['submissionId'] ?? ''}',
              createdAt: '${data['createdAt'] ?? ''}',
              project: '${data['project'] ?? ''}',
              branch: '${data['branch'] ?? ''}',
            ),
          );
        }
        await persistInbox();
        await recordHistory({
          'id': data['submissionId'],
          'sender': peer.name,
          'status': '主端已接收',
          'project': data['project'],
          'branch': data['branch'],
          'keys': changes.keys.toList(),
        });
        onNotice?.call(
          changes.isNotEmpty
              ? '收到 ${peer.name} 的翻译提交，共 ${changes.length} 项待合并（已保存本机）'
              : '${peer.name} 已撤回待合并修改',
        );
        send(peer, {
          'type': 'translation_received',
          'id': data['id'],
          'submissionId': data['submissionId'],
        });
        changed();
      case 'translation_received':
        if (!peer.hostSide &&
            (data['id'] == null || data['id'] == _submissionId)) {
          _submitTimer?.cancel();
          lastSubmissionId = data['submissionId'] as String?;
          await recordHistory({
            'id': lastSubmissionId,
            'status': '主端已接收',
            'project': remoteBaseline?.name,
            'branch': remoteBaseline?.branch,
            'keys': _sending == null || remoteBaseline == null
                ? <String>[]
                : changes(
                    remoteBaseline!,
                    _sending!,
                    peer.editable,
                  ).keys.toList(),
          });
          lastSubmitted = _sending?.clone() ?? lastSubmitted;
          _sending = null;
          submitting = false;
          onNotice?.call('主端已收到提交，等待主端合并；本地草稿继续保留');
          changed();
        }
      case 'translation_references':
        if (!peer.hostSide) return;
        final id = '${identityHashCode(peer)}:${data['req']}';
        _activeSearches[id] = peer;
        try {
          final refs = onReferenceSearch != null
              ? await onReferenceSearch!(id, data['key'].toString())
              : await onReferences?.call(data['key'].toString()) ?? [];
          if (_activeSearches.containsKey(id)) {
            send(peer, {
              'type': 'translation_reference_result',
              'req': data['req'],
              'references': refs,
            });
          }
        } finally {
          _activeSearches.remove(id);
        }
      case 'translation_cancel_references':
        if (!peer.hostSide) return;
        final id = '${identityHashCode(peer)}:${data['req']}';
        if (_activeSearches.remove(id) != null) {
          onCancelReferenceSearch?.call(id);
        }
      case 'translation_reference_result':
        if (peer.hostSide) return;
        final completer = _pending.remove(data['req']);
        if (completer != null) {
          completer.complete(
            (data['references'] as List)
                .map((r) => Map<String, dynamic>.from(r as Map))
                .toList(),
          );
        }
      case 'translation_outcome':
        if (!peer.hostSide) {
          await recordHistory(Map<String, dynamic>.from(data)..remove('type'));
          onNotice?.call(
            '${data['status']}：${(data['keys'] as List? ?? []).length} 项，可在提交记录查看',
          );
          changed();
        }
      case 'translation_rejected':
        if (!peer.hostSide &&
            (data['submissionId'] == null ||
                data['submissionId'] == lastSubmissionId)) {
          lastSubmitted = null;
          onNotice?.call('主端已拒绝本次提交，本地草稿保留，可修改后重新提交');
          changed();
        }
      case 'translation_merged':
        if (!peer.hostSide) onNotice?.call('主端已处理本次提交，请核对主端结果；本地草稿仍保留');
    }
  }

  Future<List<Map<String, dynamic>>> references(String key) async {
    final peer = upstream;
    if (peer == null) throw StateError('未连接主端');
    final id = '${++_request}';
    final c = Completer<List<Map<String, dynamic>>>();
    _pending[id] = c;
    send(peer, {'type': 'translation_references', 'req': id, 'key': key});
    try {
      return await c.future.timeout(const Duration(seconds: 15));
    } finally {
      _pending.remove(id);
      send(peer, {'type': 'translation_cancel_references', 'req': id});
    }
  }

  void cancelReferenceRequests() {
    final peer = upstream;
    for (final request in _pending.entries) {
      if (peer != null) {
        send(peer, {
          'type': 'translation_cancel_references',
          'req': request.key,
        });
      }
      if (!request.value.isCompleted) request.value.complete([]);
    }
    _pending.clear();
  }

  void _cancelPeerSearches(TranslationPeer peer) {
    for (final id
        in _activeSearches.keys
            .where((id) => _activeSearches[id] == peer)
            .toList()) {
      _activeSearches.remove(id);
      onCancelReferenceSearch?.call(id);
    }
  }

  void markDirty(bool value, {Map<String, int>? counts}) {
    final p = upstream;
    if (p != null) {
      send(p, {'type': 'translation_dirty', 'dirty': value, 'counts': ?counts});
    }
  }

  static Map<String, dynamic> changes(
    TranslationSnapshot base,
    TranslationSnapshot draft,
    bool editable,
  ) {
    final changes = <String, dynamic>{};
    for (final key in {
      ...base.entries.keys,
      ...draft.entries.keys,
      ...base.reviews.keys,
      ...draft.reviews.keys,
    }) {
      final row = <String, dynamic>{};
      if (editable &&
          jsonEncode(
                TranslationSyncState.canonical(
                  TranslationSyncState.normalizedEntry(base.entries[key]),
                ),
              ) !=
              jsonEncode(
                TranslationSyncState.canonical(
                  TranslationSyncState.normalizedEntry(draft.entries[key]),
                ),
              )) {
        row['entry'] = draft.entries[key];
      }
      if (jsonEncode(
            TranslationSyncState.canonical(
              base.reviews[key] ?? {'en': 'needs_review'},
            ),
          ) !=
          jsonEncode(
            TranslationSyncState.canonical(
              draft.reviews[key] ?? {'en': 'needs_review'},
            ),
          )) {
        row['review'] = draft.reviews[key];
      }
      if (row.isNotEmpty) changes[key] = row;
    }
    return changes;
  }

  void submit(TranslationSnapshot draft) {
    final p = upstream;
    final base = remoteBaseline;
    if (p == null || base == null) throw StateError('主端已断开，请保留本地草稿');
    if (!canSubmit(draft)) throw StateError('暂无可提交修改，或请先同步主端更新');
    TranslationProject.validate(draft);
    _sending = draft.clone();
    submitting = true;
    final id = ++_submissionId;
    _submitTimer?.cancel();
    _submitTimer = Timer(const Duration(seconds: 20), () {
      if (_submissionId != id || !submitting) return;
      submitting = false;
      onNotice?.call('主端暂未确认收到提交，请检查连接后重试；草稿已保留');
      changed();
    });
    send(p, {
      'type': 'translation_submit',
      'senderId': clientId,
      'id': id,
      'submissionId': '$clientId-$id-${DateTime.now().microsecondsSinceEpoch}',
      'createdAt': DateTime.now().toIso8601String(),
      'project': base.name,
      'branch': base.branch,
      'baseline': {
        for (final key in changes(base, draft, p.editable).keys)
          key: {'entry': base.entries[key], 'review': base.reviews[key]},
      },
      'changes': changes(base, draft, p.editable),
    });
    changed();
  }

  void _closed(TranslationPeer peer) {
    peers.remove(peer);
    _cancelPeerSearches(peer);
    if (upstream == peer) {
      cancelReferenceRequests();
      upstream = null;
      _submitTimer?.cancel();
      submitting = false;
      _sending = null;
    }
    changed();
  }

  void disconnectAll() {
    _submitTimer?.cancel();
    submitting = false;
    _sending = null;
    cancelReferenceRequests();
    for (final p in peers.toList()) {
      _cancelPeerSearches(p);
      p.socket.close();
    }
    peers.clear();
    upstream = null;
    for (final request in _pending.values) {
      if (!request.isCompleted) request.complete([]);
    }
    _pending.clear();
    changed();
  }

  /// 切换项目时丢弃旧项目的快照和待合并内容。普通断开仍保留草稿。
  void resetProject() {
    disconnectAll();
    submissions.clear();
    _inbox = null;
    remote = null;
    remoteBaseline = null;
    pendingRemote = null;
    lastSubmitted = null;
    _hostFingerprint = null;
    changed();
  }

  @override
  void dispose() {
    _disposed = true;
    disconnectAll();
    super.dispose();
  }
}
