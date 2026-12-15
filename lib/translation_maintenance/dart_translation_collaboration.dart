import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:flutter/foundation.dart';
import '../translation/translation_checkpoint.dart';

Map<String, dynamic> translationCopy(Map value) =>
    Map<String, dynamic>.from(jsonDecode(jsonEncode(value)) as Map);

Map<String, String> translationValues(Map entry) => {
  for (final field in (entry['templates'] as Map).entries)
    '${field.key}': (field.value as List)
        .map(
          (p) => p['parameter'] != null
              ? '{{${p['parameter']}}}'
              : p['text'] ?? '',
        )
        .join(),
};

bool translationEqual(Object? a, Object? b) {
  if (a is Map && b is Map) {
    return a.length == b.length &&
        a.keys.every((k) => b.containsKey(k) && translationEqual(a[k], b[k]));
  }
  if (a is List && b is List) {
    return a.length == b.length &&
        List.generate(
          a.length,
          (i) => i,
        ).every((i) => translationEqual(a[i], b[i]));
  }
  return a == b;
}

/// Validates plain text without evaluating Dart or accepting executable expressions.
void validateTranslationValues(Map entry, Map values) {
  final fields = (entry['templates'] as Map).keys.toSet();
  if (!setEquals(fields, values.keys.toSet()) ||
      values.values.any((v) => v is! String)) {
    throw const FormatException('翻译字段不匹配');
  }
  if ((values['zh'] as String).trim().isEmpty) {
    throw const FormatException('中文不能为空');
  }
  final names = Set<String>.from(entry['parameterNames'] as List? ?? []);
  final used = <String>{};
  Set<String>? first;
  for (final text in values.values.cast<String>()) {
    if (text.length > 100000) throw const FormatException('单条译文过长');
    final found = RegExp(
      r'\{\{([^{}]+)\}\}',
    ).allMatches(text).map((m) => m[1]!).toSet();
    if (!names.containsAll(found)) throw const FormatException('不能新增或重命名参数');
    if (text.isNotEmpty) {
      if (first != null && !setEquals(first, found)) {
        throw const FormatException('中英文参数不一致');
      }
      first = found;
    }
    used.addAll(found);
  }
  if (entry['countParameter'] != null) {
    used.add(entry['countParameter'] as String);
  }
  if (!setEquals(names, used)) throw const FormatException('不能移除现有参数');
}

class _Connection {
  _Connection(
    this.socket, {
    required this.hostSide,
    required this.editable,
    required this.project,
  });
  final WebSocket socket;
  final bool hostSide, editable;
  final String project;
  String name = '';
  int edits = 0;
  bool accepted = false;
  Future<void> queue = Future.value();
  final ready = Completer<void>();
}

/// Versioned Dart-only collaboration. Remote peers never choose local paths or commands.
class DartTranslationCollaboration extends ChangeNotifier {
  DartTranslationCollaboration(File file) : store = TranslationCheckpoint(file);
  final TranslationCheckpoint store;
  final _random = Random.secure();
  String _id() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  String clientId = '';
  Map<String, dynamic> projects = {}, inbox = {}, drafts = {}, submitted = {};
  Map<String, dynamic>? host, remote, pendingRemote, outbox;
  String? hostRoot;
  Map<String, dynamic> archivedSessions = {};
  bool editable = false,
      submitting = false,
      _disposed = false,
      _offering = false;
  String lastStatus = '';
  int _lastEditCount = -1;
  final _connections = <_Connection>[];
  _Connection? _upstream;
  Completer<void>? _receipt;
  Future<bool> Function(Map<String, dynamic> offer)? onInvite;
  void Function(String message)? onNotice;
  Future<List<Map<String, dynamic>>> Function(String key)? onReferences;
  final _referenceRequests = <String, Completer<List<dynamic>>>{};
  bool get connected => _upstream?.socket.readyState == WebSocket.open;
  int get pendingCount => inbox.values
      .where((s) => s['status'] == 'pending' && s['project'] == host?['id'])
      .length;
  List<Map<String, dynamic>> get peers => [
    for (final c in _connections.where((c) => c.hostSide && c.accepted))
      {'name': c.name, 'edits': c.edits},
  ];
  void changed() {
    if (!_disposed) notifyListeners();
  }

  Future<void>? _initializing;
  Future<void> restore() {
    final pending = _initializing;
    if (pending != null) return pending;
    final next = _restore();
    // Cache success; clear on failure so a corrupt store can be retried later.
    _initializing = next.then(
      (_) => null,
      onError: (Object error, StackTrace stack) {
        _initializing = null;
        return Future<void>.error(error, stack);
      },
    );
    return _initializing!;
  }

  Future<void> _restore() async {
    final data = await store.read() as Map? ?? {};
    clientId = data['clientId'] as String? ?? _id();
    projects = translationCopy(data['projects'] as Map? ?? {});
    archivedSessions = translationCopy(data['archivedSessions'] as Map? ?? {});
    inbox = translationCopy(data['inbox'] as Map? ?? {});
    drafts = translationCopy(data['drafts'] as Map? ?? {});
    submitted = translationCopy(data['submitted'] as Map? ?? {});
    remote = data['remote'] == null
        ? null
        : translationCopy(data['remote'] as Map);
    pendingRemote = data['pendingRemote'] == null
        ? null
        : translationCopy(data['pendingRemote'] as Map);
    outbox = data['outbox'] == null
        ? null
        : translationCopy(data['outbox'] as Map);
    editable = data['editable'] == true;
    lastStatus = remote == null ? '' : '离线草稿已恢复，等待主端重新邀请';
    await persist();
    changed();
  }

  Future<void> discardAllDrafts() async {
    drafts = {};
    await persist();
    if (connected) sendEditCount();
    changed();
  }

  Future<void> persist() => store.write({
    'clientId': clientId,
    'projects': projects,
    'archivedSessions': archivedSessions,
    'inbox': inbox,
    'drafts': drafts,
    'submitted': submitted,
    'remote': remote,
    'pendingRemote': pendingRemote,
    'outbox': outbox,
    'editable': editable,
  });

  Future<void> publish(
    String root,
    String name,
    String branch,
    Map<String, dynamic> entries,
  ) async {
    await restore();
    final identity = '$root\n$branch';
    projects.putIfAbsent(identity, _id);
    final next = {
      'id': projects[identity],
      'name': name,
      'branch': branch,
      'entries': translationCopy(entries),
    };
    final previous = host;
    hostRoot = root;
    host = next;
    await persist();
    if (!translationEqual(previous, next)) {
      for (final c
          in _connections.where((c) => c.hostSide && c.accepted).toList()) {
        if (c.project == next['id']) {
          _sendNotification(c, {'type': 'snapshot', 'snapshot': next});
        } else {
          _sendNotification(c, {'type': 'stop', 'reason': '主端已切换项目或分支，草稿已保留'});
          unawaited(c.socket.close());
        }
      }
    }
    changed();
  }

  void sendEditCount() {
    if (!connected || _lastEditCount == drafts.length) return;
    _sendNotification(_upstream!, {'type': 'editing', 'count': drafts.length});
    _lastEditCount = drafts.length;
  }

  void _sendNotification(_Connection connection, Map<String, dynamic> message) {
    try {
      _send(connection, message);
    } catch (e) {
      onNotice?.call('协作通知发送失败：$e');
      unawaited(connection.socket.close());
    }
  }

  void _send(_Connection c, Map<String, dynamic> data) {
    final text = jsonEncode({'v': 2, ...data});
    if (utf8.encode(text).length > 16 * 1024 * 1024) {
      throw const FormatException('协作数据超过 16 MB');
    }
    if (c.socket.readyState != WebSocket.open) throw StateError('协作连接已断开');
    c.socket.add(text);
  }

  Map<String, dynamic> _decode(Object? raw) {
    if (raw is! String || raw.length > 16 * 1024 * 1024) {
      throw const FormatException('协作数据过大或格式错误');
    }
    final data = Map<String, dynamic>.from(jsonDecode(raw) as Map);
    if (data['v'] != 2) throw const FormatException('协作版本不一致，请双方更新桌面端');
    return data;
  }

  void _listen(_Connection c) {
    _connections.add(c);
    c.socket.pingInterval = const Duration(seconds: 20);
    c.socket.listen(
      (raw) {
        c.queue = c.queue.then((_) async {
          if (_disposed) return;
          try {
            await _message(c, _decode(raw));
          } catch (e) {
            onNotice?.call('协作处理失败：$e');
            if (!c.ready.isCompleted) c.ready.completeError(e);
            unawaited(c.socket.close());
          }
        });
      },
      onDone: () => _closed(c),
      onError: (Object e) => _closed(c),
    );
  }

  void _closed(_Connection c) {
    _connections.remove(c);
    if (identical(_upstream, c)) {
      _upstream = null;
      lastStatus = '连接已断开，草稿保留，可由主端重新邀请';
      if (_receipt != null && !_receipt!.isCompleted) {
        _receipt!.completeError(StateError('连接中断，提交结果待确认；重试将沿用原提交编号'));
      }
      for (final request in _referenceRequests.values) {
        if (!request.isCompleted) request.completeError(StateError('连接已断开'));
      }
      _referenceRequests.clear();
    }
    if (!c.ready.isCompleted) c.ready.completeError(StateError('邀请被拒绝或连接断开'));
    changed();
  }

  Future<void> invite(
    String address,
    int port, {
    required bool editable,
  }) async {
    if (host == null) throw StateError('请先在翻译维护中读取项目');
    final socket = await WebSocket.connect(
      Uri(
        scheme: 'ws',
        host: address,
        port: port,
        path: '/dart-translations',
      ).toString(),
    ).timeout(const Duration(seconds: 12));
    final c = _Connection(
      socket,
      hostSide: true,
      editable: editable,
      project: host!['id'] as String,
    );
    _listen(c);
    try {
      _send(c, {
        'type': 'offer',
        'project': host!['id'],
        'name': Platform.localHostname,
        'projectName': host!['name'],
        'branch': host!['branch'],
        'editable': editable,
      });
      await c.ready.future.timeout(const Duration(seconds: 65));
    } catch (_) {
      await socket.close();
      rethrow;
    }
  }

  Future<void> accept(HttpRequest request) async {
    if (!WebSocketTransformer.isUpgradeRequest(request)) {
      request.response.statusCode = 400;
      await request.response.close();
      return;
    }
    final socket = await WebSocketTransformer.upgrade(request);
    // Incoming permissions and project are established only after the user accepts an offer.
    final c = _Connection(
      socket,
      hostSide: false,
      editable: false,
      project: '',
    );
    c.name = request.connectionInfo?.remoteAddress.address ?? '未知地址';
    _listen(c);
    // Incoming connections have no caller awaiting ready; consume errors explicitly.
    unawaited(c.ready.future.catchError((Object _) {}));
    unawaited(
      Future<void>.delayed(const Duration(seconds: 65), () {
        if (!c.accepted) unawaited(socket.close());
      }),
    );
  }

  Future<void> _message(_Connection c, Map<String, dynamic> data) async {
    final type = data['type'];
    if (!c.accepted) {
      if (c.hostSide) {
        if (type != 'accept') throw StateError('邀请未被接受');
        if (host?['id'] != c.project) throw StateError('邀请期间主端项目已切换');
        c.name = '${data['name'] ?? '协作者'}';
        c.accepted = true;
        _send(c, {'type': 'snapshot', 'snapshot': host});
        c.ready.complete();
        changed();
        return;
      }
      if (type != 'offer' || _offering || connected) {
        throw StateError('已有协作连接或正在确认邀请');
      }
      final willArchiveLocalWork =
          (drafts.isNotEmpty || outbox != null) &&
          remote?['id'] != data['project'];
      _offering = true;
      try {
        if (!(await onInvite?.call({
              ...data,
              'address': c.name,
              if (willArchiveLocalWork) 'willArchiveLocalWork': true,
              'localDraftCount': drafts.length,
              'hasPendingSubmission': outbox != null,
            }) ??
            false)) {
          await c.socket.close();
          return;
        }
        if (c.socket.readyState != WebSocket.open) return;
        if (remote?['id'] != data['project']) {
          if (remote != null) {
            archivedSessions[remote!['id'] as String] = translationCopy({
              'remote': remote,
              'pendingRemote': pendingRemote,
              'drafts': drafts,
              'submitted': submitted,
              'outbox': outbox,
            });
          }
          final previous = archivedSessions[data['project']] as Map?;
          remote = previous?['remote'] == null
              ? null
              : translationCopy(previous!['remote'] as Map);
          pendingRemote = previous?['pendingRemote'] == null
              ? null
              : translationCopy(previous!['pendingRemote'] as Map);
          drafts = translationCopy(previous?['drafts'] as Map? ?? {});
          submitted = translationCopy(previous?['submitted'] as Map? ?? {});
          outbox = previous?['outbox'] == null
              ? null
              : translationCopy(previous!['outbox'] as Map);
        }
        editable = data['editable'] == true;
        c.accepted = true;
        _lastEditCount = -1;
        _upstream = c;
        c.ready.complete();
        // Keep the accepted identity independent of untrusted subsequent snapshots.
        _acceptedProject = '${data['project']}';
        lastStatus = '已接受邀请，正在读取翻译';
        await persist();
        changed();
        _send(c, {'type': 'accept', 'name': Platform.localHostname});
      } finally {
        _offering = false;
      }
      return;
    }
    if (type == 'stop') {
      onNotice?.call('${data['reason'] ?? '对方结束协作'}');
      await c.socket.close();
      return;
    }
    if (c.hostSide) {
      await _fromCollaborator(c, data);
      return;
    }
    if (!identical(c, _upstream)) throw StateError('过期协作连接');
    switch (type) {
      case 'snapshot':
        final next = translationCopy(data['snapshot'] as Map);
        if (next['id'] != _acceptedProject || next['entries'] is! Map) {
          throw const FormatException('项目快照不匹配');
        }
        for (final entry in (next['entries'] as Map).values) {
          translationValues(entry as Map);
        }
        if (remote == null || (drafts.isEmpty && outbox == null)) {
          remote = next;
          pendingRemote = null;
        } else if (!translationEqual(remote, next)) {
          pendingRemote = next;
        }
        lastStatus = pendingRemote == null ? '已连接' : '主端有更新，点击同步后保留草稿并刷新';
        await persist();
        _send(c, {'type': 'statusRequest', 'ids': submitted.keys.toList()});
        sendEditCount();
        changed();
      case 'statuses':
        final statuses = data['statuses'] as Map;
        for (final item in statuses.entries) {
          if (submitted[item.key] is Map) {
            submitted[item.key]['status'] = item.value;
          }
        }
        await persist();
        changed();
      case 'receipt':
        if (outbox == null || data['id'] != outbox!['id']) return;
        final acknowledged = translationCopy(outbox!);
        final previousDrafts = translationCopy(drafts),
            previousSubmitted = translationCopy(submitted);
        for (final item in (acknowledged['changes'] as Map).entries) {
          if (translationEqual(drafts[item.key], item.value)) {
            drafts.remove(item.key);
          }
        }
        submitted[acknowledged['id'] as String] = {
          ...acknowledged,
          'status': data['status'] ?? 'pending',
        };
        outbox = null;
        lastStatus = '已提交，等待主端审核';
        try {
          await persist();
        } catch (_) {
          drafts = previousDrafts;
          submitted = previousSubmitted;
          outbox = acknowledged;
          rethrow;
        }
        if (_receipt != null && !_receipt!.isCompleted) _receipt!.complete();
        sendEditCount();
        changed();
      case 'result':
        final id = data['id'];
        if (submitted[id] is Map) {
          submitted[id]['status'] = data['status'];
          await persist();
          lastStatus =
              '提交状态：${{'pending': '待审核', 'merged': '已合入主端草稿', 'written': '已写入源码', 'rejected': '主端未采用'}[data['status']] ?? data['status']}';
          changed();
        }
      case 'references':
        _referenceRequests
            .remove(data['id'])
            ?.complete(List<dynamic>.from(data['items'] as List? ?? []));
      default:
        throw const FormatException('不支持的协作消息');
    }
  }

  String? _acceptedProject;
  Future<void> _fromCollaborator(
    _Connection c,
    Map<String, dynamic> data,
  ) async {
    if (c.project != host?['id']) throw StateError('主端项目已改变');
    switch (data['type']) {
      case 'statusRequest':
        final ids = data['ids'] as List;
        final statuses = <String, dynamic>{};
        for (final id in ids) {
          if (id is String && inbox[id]?['project'] == c.project) {
            statuses[id] = inbox[id]['status'];
          }
        }
        _send(c, {'type': 'statuses', 'statuses': statuses});
      case 'editing':
        c.edits = (data['count'] as int).clamp(0, 100000);
        changed();
      case 'submit':
        if (!c.editable) throw StateError('只读协作者不能提交修改');
        final id = data['id'];
        if (id is! String || id.length > 100 || data['project'] != c.project) {
          throw const FormatException('提交项目或编号错误');
        }
        if (inbox.containsKey(id)) {
          if (!translationEqual(inbox[id]['changes'], data['changes']) ||
              inbox[id]['project'] != c.project) {
            throw StateError('提交编号内容冲突');
          }
        } else {
          final changes = translationCopy(data['changes'] as Map);
          if (changes.isEmpty || changes.length > 10000) {
            throw const FormatException('提交数量无效');
          }
          for (final item in changes.entries) {
            final entry = host!['entries'][item.key];
            if (entry == null) throw StateError('翻译已移除：${item.key}；请同步主端');
            validateTranslationValues(
              entry as Map,
              item.value['values'] as Map,
            );
            if (item.value['base'] is! Map) {
              throw const FormatException('缺少修改基线');
            }
          }
          inbox[id] = {
            'id': id,
            'project': c.project,
            'sender': c.name,
            'changes': changes,
            'status': 'pending',
            'time': DateTime.now().toIso8601String(),
          };
          try {
            await persist();
          } catch (_) {
            inbox.remove(id);
            rethrow;
          }
          onNotice?.call('收到 ${c.name} 的翻译提交，共 ${changes.length} 条');
        }
        _send(c, {'type': 'receipt', 'id': id, 'status': inbox[id]['status']});
        changed();
      case 'references':
        final key = data['key'];
        if (key is! String || !(host!['entries'] as Map).containsKey(key)) {
          throw const FormatException('无效翻译引用');
        }
        final items = await onReferences?.call(key) ?? [];
        _send(c, {
          'type': 'references',
          'id': data['id'],
          'items': items.take(80).toList(),
        });
      default:
        throw const FormatException('不支持的协作消息');
    }
  }

  Future<void> edit(String key, Map<String, dynamic> values) async {
    if (!editable) throw StateError('当前邀请为只读权限');
    final entry = remote?['entries'][key];
    if (entry == null) throw StateError('翻译已移除');
    // Partial parameter input is allowed in drafts; validate on submission.
    if (!setEquals(
          (entry['templates'] as Map).keys.toSet(),
          values.keys.toSet(),
        ) ||
        values.values.any((v) => v is! String)) {
      throw const FormatException('草稿字段不匹配');
    }
    if (translationEqual(values, translationValues(viewEntries[key] as Map))) {
      drafts.remove(key);
    } else {
      drafts[key] = {
        'base': drafts[key]?['base'] ?? translationCopy(entry as Map),
        'values': translationCopy(values),
      };
    }
    await persist();
    if (connected) {
      sendEditCount();
    }
  }

  Future<void> discard(String key) async {
    drafts.remove(key);
    await persist();
    if (connected) {
      sendEditCount();
    }
    changed();
  }

  Future<void> rebase(String key) async {
    if (!editable ||
        remote?['entries'][key] == null ||
        !drafts.containsKey(key)) {
      throw StateError('条目不可覆盖');
    }
    drafts[key]['base'] = translationCopy(remote!['entries'][key] as Map);
    drafts[key]['saved'] = false;
    await persist();
    changed();
  }

  /// Archive the current session work so another project invitation can be accepted.
  Future<void> abandonLocalWork({String reason = '已放弃本地草稿与待确认提交'}) async {
    if (remote != null) {
      archivedSessions[remote!['id'] as String] = translationCopy({
        'remote': remote,
        'pendingRemote': pendingRemote,
        'drafts': drafts,
        'submitted': submitted,
        'outbox': outbox,
      });
    }
    drafts = {};
    submitted = {};
    outbox = null;
    pendingRemote = null;
    lastStatus = reason;
    await persist();
    changed();
  }

  Future<void> sync() async {
    if (pendingRemote != null) {
      remote = pendingRemote;
      pendingRemote = null;
      await persist();
      changed();
    }
  }

  Future<void> submit(List<String> keys) async {
    if (!editable) throw StateError('只读协作者不能提交修改');
    if (!connected || remote == null) throw StateError('未连接主端，草稿已保留');
    if (submitting) throw StateError('正在提交');
    submitting = true;
    changed();
    try {
      if (outbox != null) {
        final pending = (outbox!['changes'] as Map).keys.toSet();
        final requested = keys.toSet();
        if (requested.isNotEmpty &&
            (pending.difference(requested).isNotEmpty ||
                requested.difference(pending).isNotEmpty)) {
          throw StateError('仍有待确认的上次提交，请等待回执或放弃后再提交其它修改');
        }
      } else {
        final changes = <String, dynamic>{};
        for (final key in keys) {
          final draft = drafts[key];
          if (draft == null) continue;
          final entry = remote!['entries'][key];
          if (entry == null) throw StateError('条目已删除：$key');
          validateTranslationValues(entry as Map, draft['values'] as Map);
          changes[key] = translationCopy(draft as Map);
        }
        if (changes.isEmpty) throw StateError('没有待提交修改');
        outbox = {
          'type': 'submit',
          'id': _id(),
          'project': remote!['id'],
          'changes': changes,
        };
        await persist();
      }
      _receipt = Completer<void>();
      _send(_upstream!, outbox!);
      await _receipt!.future.timeout(const Duration(seconds: 25));
    } finally {
      submitting = false;
      _receipt = null;
      changed();
    }
  }

  Future<List<dynamic>> references(String key) async {
    if (!connected) throw StateError('请连接主端后搜索引用');
    final id = _id();
    final result = Completer<List<dynamic>>();
    _referenceRequests[id] = result;
    try {
      _send(_upstream!, {'type': 'references', 'id': id, 'key': key});
      return await result.future.timeout(const Duration(seconds: 30));
    } finally {
      _referenceRequests.remove(id);
    }
  }

  Map<String, dynamic> get viewEntries {
    final entries = translationCopy(remote?['entries'] as Map? ?? {});
    // A later outcome supersedes older submissions for the same translation.
    final latest = <dynamic, MapEntry<dynamic, dynamic>>{};
    final status = <dynamic, dynamic>{};
    for (final submission in submitted.values) {
      for (final item in (submission['changes'] as Map).entries) {
        latest[item.key] = item;
        status[item.key] = submission['status'];
      }
    }
    for (final item in latest.values) {
      if (['pending', 'merged'].contains(status[item.key])) {
        final entry = entries[item.key];
        if (entry == null) continue;
        final values = item.value['values'] as Map;
        final templates = <String, dynamic>{};
        for (final field in values.entries) {
          final text = field.value as String;
          final parts = <Map<String, String>>[];
          var end = 0;
          for (final match in RegExp(r'\{\{([^{}]+)\}\}').allMatches(text)) {
            if (match.start > end) {
              parts.add({'text': text.substring(end, match.start)});
            }
            parts.add({'parameter': match[1]!});
            end = match.end;
          }
          if (end < text.length) parts.add({'text': text.substring(end)});
          templates['${field.key}'] = parts;
        }
        entry['templates'] = templates;
        entry['zh'] = values['zh'];
        entry['en'] = values['en'] ?? values['other'];
        if (entry['mode'] == 'plural') {
          entry['plural'] = {'one': values['one'], 'other': values['other']};
        }
      }
    }
    return entries;
  }

  Future<void> markSubmission(String id, String status) async {
    if (inbox[id] == null || inbox[id]['project'] != host?['id']) {
      throw StateError('提交所属项目不匹配');
    }
    final previous = inbox[id]['status'];
    inbox[id]['status'] = status;
    try {
      await persist();
    } catch (_) {
      inbox[id]['status'] = previous;
      rethrow;
    }
    for (final c in _connections.where(
      (c) => c.hostSide && c.accepted && c.project == host?['id'],
    )) {
      _sendNotification(c, {'type': 'result', 'id': id, 'status': status});
    }
    changed();
  }

  Future<void> disconnect() async {
    // Leaving an invited session must not disconnect collaborators we host.
    final connection = _upstream;
    if (connection != null) {
      try {
        _send(connection, {'type': 'stop', 'reason': '对方主动结束协作，草稿已保留'});
      } catch (_) {}
      _closed(connection);
      unawaited(connection.socket.close());
    }
    lastStatus = '已断开，草稿和提交记录已保留；请负责人重新邀请';
    await persist();
    changed();
  }

  @override
  void dispose() {
    _disposed = true;
    for (final c in _connections.toList()) {
      unawaited(c.socket.close());
    }
    super.dispose();
  }
}
