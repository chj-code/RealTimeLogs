import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../relay/peer_client.dart';
import 'translation_collaboration.dart';
import 'translation_project.dart';
import 'translation_preferences.dart';
import 'translation_entry_editor.dart';
import 'reference_search.dart';
import 'translation_sync_state.dart';
import 'translation_refresh_merge.dart';
import 'translation_delete_dialog.dart';
import 'translation_invite_dialog.dart';
import 'translation_changes_dialog.dart';
import 'translation_collaborator_window.dart';
import 'translation_web_view.dart';
import 'translation_python.dart';
import 'translation_local_draft.dart';
import 'translation_checkpoint.dart';
import 'translation_quality.dart';
import 'translation_glossary.dart';
import 'translation_directory_access.dart';
import 'translation_excel.dart';
import '../ui/shell_theme.dart';

class TranslationPage extends StatefulWidget {
  const TranslationPage({
    super.key,
    required this.collaboration,
    this.preferences,
    this.useHtml = true,
    this.accent,
  });
  final TranslationCollaboration collaboration;
  final TranslationPreferences? preferences;

  /// 原生视图仅用于迁移期间的服务回归测试；正式入口使用 HTML。
  final bool useHtml;

  /// 与壳层主题色一致；为空时回退到 Theme.primary。
  final Color? accent;
  @override
  State<TranslationPage> createState() => _TranslationPageState();
}

class _TranslationPageState extends State<TranslationPage> {
  late final TranslationPreferences preferences =
      widget.preferences ?? TranslationPreferences();
  late final localDrafts = TranslationLocalDraft(
    Directory('${preferences.file.parent.path}/translation_drafts'),
  );
  final editorKey = GlobalKey<TranslationEntryEditorState>();
  bool inlineDirty = false, searchEnabled = false, searching = false;
  String? lastProject, searchError;
  int searchRevision = 0;
  ReferenceSearch? searchTask;
  ReferenceSearch? unusedTask;
  bool unusedSearching = false;
  List<String>? unusedKeys;
  String? unusedError, unusedRoot, unusedFingerprint;
  int unusedRevision = 0;

  /// 未引用结果是否仍对应当前 Key 集合（与磁盘译文是否有更新无关）。
  String get referenceFingerprint {
    final keys = snapshot?.entries.keys.toList() ?? <String>[];
    keys.sort();
    return jsonEncode([
      for (final key in keys) [key, snapshot!.entries[key]['legacyKey']],
    ]);
  }

  bool get unusedCurrent =>
      !remoteMode &&
      unusedRoot == project?.root &&
      unusedKeys != null &&
      unusedFingerprint == referenceFingerprint;

  void cancelUnused({bool clear = false}) {
    unusedRevision++;
    unusedTask?.cancel();
    unusedTask = null;
    unusedSearching = false;
    if (clear) {
      unusedKeys = null;
      unusedError = null;
      unusedFingerprint = null;
    }
  }

  Future<void> searchUnused() async {
    if (remoteMode || project == null || snapshot == null) return;
    cancelUnused(clear: true);
    final revision = unusedRevision;
    final root = project!.root;
    final fingerprint = referenceFingerprint;
    final worker = ReferenceSearch();
    unusedTask = worker;
    unusedSearching = true;
    if (mounted) setState(() {});
    try {
      final result = await worker.startUnused(
        root,
        copyJson(snapshot!.entries),
      );
      if (!mounted || revision != unusedRevision) return;
      setState(() {
        unusedRoot = root;
        unusedFingerprint = fingerprint;
        unusedKeys = result.map((item) => item['key'] as String).toList();
        unusedError = null;
      });
    } catch (e) {
      if (mounted && revision == unusedRevision) {
        setState(() {
          unusedError = '$e';
          unusedKeys = null;
          unusedFingerprint = null;
        });
      }
    } finally {
      worker.cancel();
      if (mounted && revision == unusedRevision) {
        setState(() {
          unusedSearching = false;
          unusedTask = null;
        });
      }
    }
  }

  final peerSearches = <String, ReferenceSearch>{};
  double sidebarWidth = 168, listFraction = 5 / 11;
  String? recoveryWarning;
  Map<String, dynamic>? webDraft;
  int webEditorVersion = 0;
  int webRevision = 0;
  Timer? draftSaveTimer;
  Timer? syncUiTimer;
  DateTime? lastDraftAt;
  final syncState = TranslationSyncState();
  TranslationProject? project;
  TranslationSnapshot? snapshot;
  TranslationSnapshot? saved;
  String? selected;
  String module = '', page = '', query = '', output = '';
  String syncStatus = '', syncLog = '';
  int syncRun = 0;
  bool busy = false, remoteMode = false;
  final python = TextEditingController(
    text: Platform.isWindows ? 'python' : 'python3',
  );
  List<Map<String, dynamic>> references = [];
  TranslationSnapshot? lastRemote;
  Timer? diskPoll;
  bool checkingDisk = false;
  String? diskCheckError;
  TranslationRefreshMerge? refreshMerge;
  TranslationProject? refreshProject;
  int refreshMergeId = 0;
  int? refreshRemoteId;
  TranslationSnapshot? latestDisk;
  TranslationProject? latestDiskProject;

  TranslationSnapshot? get comparisonSnapshot =>
      !remoteMode && identical(latestDiskProject, project)
      ? latestDisk ?? saved
      : saved;

  TranslationSnapshot? get pendingSnapshot {
    final current = snapshot;
    if (current == null || webDraft == null || selected == null) return current;
    final next = current.clone();
    final entry = Map<String, dynamic>.from(next.entries[selected] as Map);
    if (editable) {
      entry.addAll({
        'zh': webDraft!['zh'],
        'en': webDraft!['en'],
        'description': webDraft!['description'],
        'parameters': jsonDecode(webDraft!['parameters'] as String),
      });
      applyPluralDraft(entry, webDraft!);
    }
    next.entries[selected!] = entry;
    next.reviews[selected!] = {'en': webDraft!['status']};
    return next;
  }

  bool get dirty {
    if (snapshot == null) return false;
    if (inlineDirty && webDraft == null) return true;
    try {
      final pending = pendingSnapshot;
      final disk = comparisonSnapshot;
      return {...?pending?.entries.keys, ...?disk?.entries.keys}.any(
        (key) =>
            !TranslationSyncState.equal(pending, saved, key) &&
            !TranslationSyncState.equal(pending, disk, key),
      );
    } on FormatException {
      return true;
    }
  }

  bool get diskUpdated =>
      !remoteMode &&
      saved != null &&
      identical(latestDiskProject, project) &&
      latestDisk != null &&
      !TranslationRefreshMerge.sameFiles(saved!, latestDisk!);

  Future<void> pollDisk() async {
    if (busy || checkingDisk || !mounted || remoteMode || project == null) {
      return;
    }
    // 刚写过草稿时跳过，避免击键路径与全项目读盘叠乘。
    final drafted = lastDraftAt;
    if (drafted != null &&
        DateTime.now().difference(drafted) < const Duration(seconds: 2)) {
      return;
    }
    checkingDisk = true;
    try {
      await refreshDiskComparison();
    } catch (e) {
      if (mounted && diskCheckError != '$e') {
        setState(() => diskCheckError = '$e');
      }
    } finally {
      checkingDisk = false;
    }
  }

  /// HTML 模式：有意变更时抬 revision；父级无关 rebuild 不会推 WebView。
  @override
  void setState(VoidCallback fn) {
    if (widget.useHtml) webRevision++;
    super.setState(fn);
  }

  void scheduleRememberLocalDraft() {
    lastDraftAt = DateTime.now();
    draftSaveTimer?.cancel();
    draftSaveTimer = Timer(const Duration(milliseconds: 700), () {
      draftSaveTimer = null;
      unawaited(rememberLocalDraft());
    });
  }

  void reportSyncUi(VoidCallback update) {
    if (!mounted) return;
    update();
    if (!widget.useHtml) {
      setState(() {});
      return;
    }
    syncUiTimer ??= Timer(const Duration(milliseconds: 120), () {
      syncUiTimer = null;
      if (mounted) setState(() {});
    });
  }

  Future<void> refreshDiskComparison() async {
    final current = project;
    if (remoteMode || current == null) return;
    // Use a separate reader: never reset the writer's external-change protection.
    final disk = await TranslationProject(current.root).load();
    if (!mounted || project != current || remoteMode) return;
    widget.collaboration.publishHost(disk);
    if (identical(latestDiskProject, current) &&
        latestDisk != null &&
        TranslationRefreshMerge.sameFiles(latestDisk!, disk) &&
        diskCheckError == null) {
      return;
    }
    setState(() {
      latestDisk = disk;
      latestDiskProject = current;
      diskCheckError = null;
    });
  }

  bool get editable =>
      !remoteMode || widget.collaboration.upstream?.editable == true;
  @override
  void initState() {
    super.initState();
    unawaited(restorePreferences());
    unawaited(loadGlossary());
    widget.collaboration.historyFile = File(
      '${preferences.file.parent.path}/collaboration_history.json',
    );
    if (widget.useHtml) {
      diskPoll = Timer.periodic(
        const Duration(seconds: 8),
        (_) => unawaited(pollDisk()),
      );
    }
    widget.collaboration.addListener(_collaborationChanged);
    widget.collaboration.onReferences = _referencesForPeer;
    widget.collaboration.onReferenceSearch = (id, key) async {
      if (remoteMode ||
          project == null ||
          snapshot?.entries.containsKey(key) != true) {
        return [];
      }
      final worker = ReferenceSearch();
      peerSearches[id] = worker;
      try {
        return await worker.start(
          project!.root,
          key,
          snapshot!.entries[key]['legacyKey'] as String?,
        );
      } finally {
        peerSearches.remove(id);
      }
    };
    widget.collaboration.onCancelReferenceSearch = (id) =>
        peerSearches.remove(id)?.cancel();
    widget.collaboration.onBeforeRemote = () async {
      if (dirty) throw StateError('本地有未保存内容，请先保存');
    };
  }

  @override
  void dispose() {
    diskPoll?.cancel();
    draftSaveTimer?.cancel();
    syncUiTimer?.cancel();
    cancelUnused();
    widget.collaboration.removeListener(_collaborationChanged);
    for (final search in peerSearches.values) {
      search.cancel();
    }
    peerSearches.clear();
    widget.collaboration.onReferenceSearch = null;
    widget.collaboration.onCancelReferenceSearch = null;
    widget.collaboration.onReferences = null;
    widget.collaboration.onBeforeRemote = null;
    cancelSearch();
    python.dispose();
    super.dispose();
  }

  Future<void> restorePreferences() async {
    if (widget.useHtml) {
      try {
        await TranslationDirectoryAccess().restorePython();
      } catch (_) {
        // 非沙箱构建下旧 Python bookmark 可忽略。
      }
    }
    try {
      final data = await preferences.load();
      if (!mounted || snapshot != null) return;
      final configuredPython = data['python'];
      if (configuredPython is String && configuredPython.trim().isNotEmpty) {
        python.text = configuredPython;
      }
      lastProject = data['project'] as String?;
      setState(() => searchEnabled = false);
      if (lastProject == null || lastProject!.isEmpty) return;
      // 正式 HTML 入口恢复记住的项目路径（非沙箱下不再强依赖 scoped bookmark）。
      if (widget.useHtml) {
        lastProject = await TranslationDirectoryAccess().restore(lastProject!);
      }
      final next = TranslationProject(lastProject!);
      final dataSnapshot = await next.load();
      await syncState.load(next);
      await openInbox(next.root);
      final restored = await localDrafts.restore(next.root, dataSnapshot);
      if (!mounted || snapshot != null) return;
      setState(() {
        project = next;
        recoveryWarning = restored.warning;
        snapshot = restored.snapshot;
        saved = dataSnapshot.clone();
        selected = restored.selected;
        webDraft = restored.input;
        inlineDirty = webDraft != null;
        webEditorVersion++;
        output =
            restored.warning ??
            (dirty ? '已读取最新本地代码，并恢复本机未保存草稿。' : '已读取最新本地代码。');
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          recoveryWarning = '恢复上次项目失败，请点击更改项目重新授权：$e';
          output = recoveryWarning!;
        });
      }
    }
  }

  Future<void> openInbox(String root) => widget.collaboration.openInbox(
    File(
      '${preferences.file.parent.path}/translation_inbox/${base64Url.encode(utf8.encode(root))}.json',
    ),
  );

  TranslationCheckpoint? guestCheckpoint;
  Future<void> guestRecovery = Future.value();
  bool recoveringGuest = false;
  Future<void> rememberGuestDraft() async {
    final collab = widget.collaboration;
    if (snapshot == null ||
        collab.remoteBaseline == null ||
        guestCheckpoint == null) {
      return;
    }
    await guestCheckpoint!.write({
      'snapshot': snapshot!.toJson(),
      'baseline': collab.remoteBaseline!.toJson(),
      'selected': selected,
      'input': webDraft,
      'clientId': collab.clientId,
      'lastSubmitted': collab.lastSubmitted?.toJson(),
      'lastSubmissionId': collab.lastSubmissionId,
      'pendingRemote': collab.pendingRemote?.toJson(),
    });
  }

  Future<void> recoverGuestDraft(TranslationSnapshot incoming) async {
    // Separate windows can be reopened and recover the same project draft after invitation.
    final folder = TranslationCollaboratorWindow.enabled
        ? Directory(preferences.file.parent.path).parent.parent.path
        : preferences.file.parent.path;
    final identity =
        '${widget.collaboration.upstream?.name}/${incoming.name}/${incoming.branch}';
    final directory = Directory(
      '$folder/collaboration_drafts/${base64Url.encode(utf8.encode(identity))}',
    );
    final checkpoint = TranslationCheckpoint(
      File(
        '${directory.path}/${TranslationCollaboratorWindow.session ?? 'main'}.json',
      ),
    );
    var data = await checkpoint.read();
    final ownSession = data != null;
    if (data == null && await directory.exists()) {
      final files = await directory
          .list()
          .where((f) => f is File && f.path.endsWith('.json'))
          .cast<File>()
          .toList();
      final dated = <({File file, DateTime modified})>[];
      for (final file in files) {
        dated.add((file: file, modified: (await file.stat()).modified));
      }
      dated.sort((a, b) => b.modified.compareTo(a.modified));
      if (dated.isNotEmpty) {
        data = await TranslationCheckpoint(dated.first.file).read();
      }
    }
    if (!mounted || !identical(lastRemote, incoming)) return;
    guestCheckpoint = checkpoint;
    if (data is Map) {
      final base = TranslationSnapshot.fromJson(
        Map<String, dynamic>.from(data['baseline'] as Map),
      );
      final draft = TranslationSnapshot.fromJson(
        Map<String, dynamic>.from(data['snapshot'] as Map),
      );
      setState(() {
        snapshot = draft;
        saved = draft.clone();
        selected = data['selected'] as String?;
        webDraft = data['input'] == null
            ? null
            : Map<String, dynamic>.from(data['input'] as Map);
        inlineDirty = webDraft != null;
        // Cross-window recovery copies edits, never the active sender identity.
        if (ownSession) {
          widget.collaboration.clientId =
              data['clientId'] as String? ?? widget.collaboration.clientId;
        }
        widget.collaboration.remoteBaseline = base;
        widget.collaboration.lastSubmissionId = ownSession
            ? data['lastSubmissionId'] as String?
            : null;
        widget.collaboration.lastSubmitted =
            !ownSession || data['lastSubmitted'] == null
            ? null
            : TranslationSnapshot.fromJson(
                Map<String, dynamic>.from(data['lastSubmitted'] as Map),
              );
        if (!TranslationRefreshMerge.sameFiles(base, incoming)) {
          widget.collaboration.pendingRemote ??= incoming.clone();
          widget.collaboration.remoteUpdateId++;
        }
        webEditorVersion++;
      });
      notice('已恢复协作草稿；如主端有更新，请点击同步处理');
    }
    await rememberGuestDraft();
    reportCollaborationEdits();
  }

  Future<void> rememberLocalDraft() async {
    draftSaveTimer?.cancel();
    draftSaveTimer = null;
    if (remoteMode) {
      await guestRecovery;
      await rememberGuestDraft();
      return;
    }
    if (project == null || saved == null || snapshot == null) {
      return;
    }
    await localDrafts.write(
      project!.root,
      saved!,
      snapshot!,
      selected,
      webDraft,
    );
  }

  Future<void> rememberPreferences() async {
    try {
      await preferences.save(
        lastProject,
        searchEnabled,
        python: python.text.trim(),
      );
    } catch (e) {
      notice('本机偏好保存失败：$e');
    }
  }

  // Older persisted drafts have no pluralOf field; preserve their existing relation.
  void applyPluralDraft(
    Map<String, dynamic> entry,
    Map<String, dynamic> draft,
  ) {
    if (!draft.containsKey('pluralOf')) return;
    final target = (draft['pluralOf'] as String).trim();
    if (target.isEmpty) {
      entry.remove('pluralOf');
    } else {
      entry['pluralOf'] = target;
    }
  }

  bool flushEditor() {
    final draft = webDraft;
    if (draft != null && selected != null && snapshot != null) {
      final value = Map<String, dynamic>.from(
        snapshot!.entries[selected] as Map,
      );
      if (editable) {
        value.addAll({
          'zh': draft['zh'],
          'en': draft['en'],
          'description': draft['description'],
        });
        applyPluralDraft(value, draft);
        final parameters = jsonDecode(draft['parameters'] as String);
        if (parameters is! Map) throw const FormatException('参数必须为 JSON 对象');
        if (parameters.isEmpty) {
          value.remove('parameters');
        } else {
          value['parameters'] = parameters;
        }
      }
      applyEntry(value, draft['status'] as String);
      webDraft = null;
      webEditorVersion++;
    }
    return editorKey.currentState?.apply() ?? true;
  }

  void applyEntry(Map<String, dynamic> value, String status) {
    final next = snapshot!.clone();
    next.entries[selected!] = value;
    next.reviews[selected!] = {'en': status};
    TranslationProject.validate(next);
    setState(() {
      snapshot = next;
      inlineDirty = false;
    });
    reportCollaborationEdits();
  }

  void cancelSearch() {
    searchRevision++;
    widget.collaboration.cancelReferenceRequests();
    searchTask?.cancel();
    searchTask = null;
    searching = false;
    searchError = null;
    references = [];
  }

  Future<void> searchSelected() async {
    cancelSearch();
    final key = selected;
    if (!searchEnabled ||
        key == null ||
        snapshot?.entries.containsKey(key) != true) {
      if (mounted) setState(() {});
      return;
    }
    final revision = searchRevision;
    setState(() => searching = true);
    try {
      final List<Map<String, dynamic>> result;
      if (remoteMode) {
        result = await widget.collaboration.references(key);
      } else {
        final worker = ReferenceSearch();
        searchTask = worker;
        result = await worker.start(
          project!.root,
          key,
          snapshot!.entries[key]['legacyKey'] as String?,
        );
      }
      if (mounted && revision == searchRevision) {
        setState(() => references = result);
      }
    } catch (e) {
      if (mounted && revision == searchRevision) {
        setState(() => searchError = '$e');
      }
    } finally {
      if (mounted && revision == searchRevision) {
        setState(() => searching = false);
      }
    }
  }

  Future<List<Map<String, dynamic>>> _referencesForPeer(String key) async {
    if (remoteMode ||
        project == null ||
        snapshot?.entries.containsKey(key) != true) {
      return [];
    }
    return project!.references(
      key,
      snapshot!.entries[key]['legacyKey'] as String?,
    );
  }

  void _collaborationChanged() {
    if (!mounted) return;
    final next = widget.collaboration.remote;
    setState(() {
      if (next != null && !identical(next, lastRemote)) {
        cancelSearch();
        inlineDirty = false;
        webDraft = null;
        webEditorVersion++;
        lastRemote = next;
        cancelUnused(clear: true);
        remoteMode = true;
        snapshot = next.clone();
        saved = next.clone();
        selected = null;
        module = '';
        page = '';
        references = [];
        guestCheckpoint = null;
        if (widget.collaboration.remoteBaseline != null &&
            widget.collaboration.upstream != null) {
          recoveringGuest = true;
          guestRecovery = recoverGuestDraft(next)
              .catchError((Object e) {
                notice('协作草稿恢复失败：$e');
              })
              .whenComplete(() {
                if (mounted) setState(() => recoveringGuest = false);
              });
        }
      } else if (remoteMode && guestCheckpoint != null) {
        unawaited(
          rememberGuestDraft().catchError((Object e) {
            notice('协作草稿保存失败：$e');
          }),
        );
      }
    });
    reportCollaborationEdits();
  }

  void notice(String message) {
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> task(Future<void> Function() action) async {
    if (busy) return;
    setState(() => busy = true);
    try {
      await action();
    } catch (e) {
      notice('$e');
      if (mounted) setState(() => output = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<bool> confirm(String title, String message) async =>
      await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(title),
          content: SingleChildScrollView(child: Text(message)),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
              onPressed: () => Navigator.pop(c, true),
              child: const Text('确认'),
            ),
          ],
        ),
      ) ??
      false;
  Future<void> chooseProject() async {
    if (!flushEditor()) return;
    if (dirty && !await confirm('切换项目', '当前草稿将保存在本机，是否切换项目？')) return;
    final path = await TranslationDirectoryAccess().pick();
    if (path == null) return;
    await rememberLocalDraft();
    cancelUnused(clear: true);
    final next = TranslationProject(path);
    final data = await next.load();
    await syncState.load(next);
    final restored = await localDrafts.restore(next.root, data);
    cancelSearch();
    widget.collaboration.resetProject();
    await openInbox(next.root);
    if (!mounted) return;
    setState(() {
      project = next;
      lastProject = next.root;
      inlineDirty = false;
      recoveryWarning = restored.warning;
      snapshot = restored.snapshot;
      saved = data.clone();
      remoteMode = false;
      selected = restored.selected;
      webDraft = restored.input;
      inlineDirty = webDraft != null;
      webEditorVersion++;
      references = [];
      module = '';
      page = '';
      output = restored.warning ?? (dirty ? '已恢复该项目本机草稿。' : '');
    });
    await rememberPreferences();
  }

  Future<void> refresh() async {
    if (remoteMode) {
      await syncHost();
      return;
    }
    final oldPath = project?.root ?? lastProject;
    if (oldPath == null) throw StateError('请先选择项目，再刷新翻译');
    if (!flushEditor()) return;
    await rememberLocalDraft();
    // Refresh reads the current project only. Directory selection belongs to “更改项目”.
    final path = widget.useHtml && project == null
        ? await TranslationDirectoryAccess().restore(oldPath)
        : oldPath;
    if (!mounted) return;
    cancelUnused(clear: true);
    final next = TranslationProject(path);
    final data = await next.load();
    refreshRemoteId = null;
    widget.collaboration.publishHost(data);
    if (project?.root == next.root && snapshot != null && saved != null) {
      final merge = TranslationRefreshMerge(saved!, snapshot!, data);
      if (merge.conflicts.isNotEmpty) {
        setState(() {
          refreshMerge = merge;
          refreshProject = next;
          refreshMergeId++;
          latestDisk = data;
          latestDiskProject = project;
        });
        return;
      }
      await acceptRefresh(next, data, merge.merged);
      return;
    }
    await syncState.load(next);
    await openInbox(next.root);
    final restoreDraft = project == null || project!.root != next.root;
    final restored = restoreDraft
        ? await localDrafts.restore(next.root, data)
        : null;
    if (!mounted) return;
    setState(() {
      cancelSearch();
      project = next;
      lastProject = next.root;
      snapshot = restored?.snapshot ?? data;
      saved = data.clone();
      selected = restored?.selected;
      webDraft = restored?.input;
      inlineDirty = webDraft != null;
      webEditorVersion++;
      recoveryWarning = restored?.warning;
      output = recoveryWarning ?? '目录授权有效，已重新读取最新本地翻译。';
    });
    await rememberPreferences();
  }

  Future<void> acceptRefresh(
    TranslationProject next,
    TranslationSnapshot disk,
    TranslationSnapshot merged,
  ) async {
    await syncState.load(next);
    await openInbox(next.root);
    widget.collaboration.publishHost(disk);
    if (!mounted) return;
    setState(() {
      cancelSearch();
      project = next;
      lastProject = next.root;
      saved = disk.clone();
      snapshot = merged;
      latestDisk = disk.clone();
      latestDiskProject = next;
      diskCheckError = null;
      refreshMerge = null;
      refreshProject = null;
      if (!merged.entries.containsKey(selected)) selected = null;
      webDraft = null;
      inlineDirty = false;
      webEditorVersion++;
      recoveryWarning = null;
      output = '已合并最新翻译；本地编辑和新增已保留，尚未写入项目文件。';
    });
    await rememberLocalDraft();
    await rememberPreferences();
  }

  Future<void> resolveRefresh(Map<String, dynamic> request) async {
    final merge = refreshMerge;
    final candidate = refreshProject;
    if (merge == null || request['id'] != refreshMergeId) {
      throw StateError('合并内容已变化，请重新刷新');
    }
    final decisions = request['decisions'];
    if (decisions is! Map) throw const FormatException('请选择每项冲突的处理方式');
    final result = merge.resolve(Map<String, dynamic>.from(decisions));
    if (refreshRemoteId != null) {
      await acceptRemoteRefresh(result);
      return;
    }
    if (candidate == null) throw StateError('请重新刷新');
    final verified = TranslationProject(candidate.root);
    final disk = await verified.load();
    if (!TranslationRefreshMerge.sameFiles(merge.disk, disk)) {
      throw StateError('处理冲突期间磁盘再次更新，请点击“重新读取”重新合并；本地编辑仍保留');
    }
    await acceptRefresh(verified, disk, result);
  }

  Future<void> select(String key) async {
    if (busy || !flushEditor()) return;
    if (remoteMode && dirty) await persistDraft();
    if (!mounted) return;
    setState(() {
      cancelSearch();
      selected = key;
      searchEnabled = false;
    });
  }

  Future<void> edit({String? key}) async {
    if (!flushEditor()) return;
    final original = key == null
        ? <String, dynamic>{'zh': '', 'en': '', 'description': ''}
        : Map<String, dynamic>.from(snapshot!.entries[key]);
    final keyField = TextEditingController(
      text: key ?? '${module.isEmpty ? 'account' : module}.',
    );
    final zh = TextEditingController(text: original['zh']);
    final en = TextEditingController(text: original['en']);
    final description = TextEditingController(
      text: original['description'] ?? '',
    );
    final parameters = TextEditingController(
      text: const JsonEncoder.withIndent(
        '  ',
      ).convert(original['parameters'] ?? {}),
    );
    String status = snapshot!.reviews[key]?['en']?.toString() ?? 'needs_review';
    String? error;
    final accepted = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => StatefulBuilder(
        builder: (c, update) => AlertDialog(
          title: Text(
            key == null
                ? '新增翻译'
                : editable
                ? '编辑翻译'
                : '审核翻译',
          ),
          content: SizedBox(
            width: 560,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 10,
                children: [
                  TextField(
                    controller: keyField,
                    readOnly: key != null,
                    autofocus: key == null,
                    style: const TextStyle(fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      labelText: 'Key（新增后不可在此改名）',
                    ),
                  ),
                  TextField(
                    controller: zh,
                    readOnly: !editable,
                    minLines: 1,
                    maxLines: 4,
                    style: const TextStyle(fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      labelText: '中文 *',
                    ),
                  ),
                  TextField(
                    controller: en,
                    readOnly: !editable,
                    autofocus: key != null && editable,
                    minLines: 1,
                    maxLines: 4,
                    style: const TextStyle(fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      labelText: '英文（允许为空，待翻译）',
                    ),
                  ),
                  TextField(
                    controller: description,
                    readOnly: !editable,
                    style: const TextStyle(fontSize: 13),
                    decoration: const InputDecoration(
                      isDense: true,
                      labelText: '场景描述',
                    ),
                  ),
                  TextField(
                    controller: parameters,
                    readOnly: !editable,
                    minLines: 1,
                    maxLines: 4,
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 12,
                    ),
                    decoration: const InputDecoration(
                      isDense: true,
                      labelText: '参数定义 JSON（无参数填 {}）',
                    ),
                  ),
                  DropdownButtonFormField<String>(
                    initialValue: status,
                    items:
                        [
                              'needs_review',
                              'translated',
                              'approved',
                              'untranslated',
                            ]
                            .map(
                              (v) => DropdownMenuItem(
                                value: v,
                                child: Text(reviewLabel(v)),
                              ),
                            )
                            .toList(),
                    onChanged: (v) => status = v!,
                    decoration: const InputDecoration(
                      isDense: true,
                      labelText: '审核状态',
                    ),
                  ),
                  if (error != null)
                    Text(
                      error!,
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(c).colorScheme.error,
                      ),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('取消'),
            ),
            FilledButton(
              style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
              onPressed: () {
                try {
                  final id = keyField.text.trim();
                  if (key == null && snapshot!.entries.containsKey(id)) {
                    throw StateError('Key已存在');
                  }
                  final next = snapshot!.clone();
                  if (editable) {
                    final value = {
                      ...original,
                      'zh': zh.text,
                      'en': en.text,
                      'description': description.text,
                    };
                    final ps = jsonDecode(parameters.text);
                    if (ps is! Map) throw const FormatException('参数必须为JSON对象');
                    if (ps.isEmpty) {
                      value.remove('parameters');
                    } else {
                      value['parameters'] = ps;
                    }
                    next.entries[id] = value;
                  }
                  next.reviews[id] = {'en': status};
                  TranslationProject.validate(next);
                  setState(() {
                    snapshot = next;
                    cancelSearch();
                    selected = id;
                  });
                  Navigator.pop(c, true);
                } catch (e) {
                  update(() => error = '$e');
                }
              },
              child: const Text('保存到草稿'),
            ),
          ],
        ),
      ),
    );
    keyField.dispose();
    zh.dispose();
    en.dispose();
    description.dispose();
    parameters.dispose();
    if (accepted == true) {
      reportCollaborationEdits();
      if (remoteMode) await persistDraft();
    }
  }

  Future<void> delete() async {
    if (selected == null || !editable || snapshot == null) return;
    final key = selected!;
    final linked = snapshot!.entries.entries
        .where((entry) => entry.value['pluralOf'] == key)
        .map((entry) => entry.key)
        .toList();
    if (linked.isNotEmpty) {
      throw StateError('请先解除复数条目的关联后再删除：${linked.join('、')}');
    }
    cancelSearch();
    final worker = remoteMode ? null : ReferenceSearch();
    try {
      final references = remoteMode
          ? widget.collaboration.references(key)
          : worker!.start(
              project!.root,
              key,
              snapshot!.entries[key]['legacyKey'] as String?,
            );
      final accepted = await showDialog<bool>(
        context: context,
        builder: (_) => TranslationDeleteDialog(
          translationKey: key,
          references: references,
        ),
      );
      if (accepted != true || !mounted || !editable) return;
      setState(() {
        snapshot!.entries.remove(key);
        snapshot!.reviews.remove(key);
        selected = null;
        webDraft = null;
        inlineDirty = false;
        cancelSearch();
        output = '已从草稿删除 $key；引用代码未修改，同步到代码后生效。';
      });
      reportCollaborationEdits();
      if (remoteMode) await persistDraft();
    } finally {
      worker?.cancel();
      if (remoteMode) widget.collaboration.cancelReferenceRequests();
    }
  }

  File get draftFile =>
      File('${preferences.file.parent.path}/translation_draft.json');

  Future<void> persistDraft({TranslationSnapshot? value}) async {
    if (!flushEditor()) throw StateError('请先修正翻译输入');
    final data = {
      'snapshot': (value ?? snapshot!).toJson(),
      'baseline': widget.collaboration.remoteBaseline?.toJson(),
    };
    final file = draftFile;
    await file.parent.create(recursive: true);
    await TranslationCheckpoint(file).write(data);
    await rememberGuestDraft();
    if (mounted) {
      setState(() {
        saved = (value ?? snapshot!).clone();
        output = '协作草稿已保存：${file.path}\n仅保存在本机，未修改主端文件。';
      });
    }
    reportCollaborationEdits();
  }

  Future<void> restoreDraft() async {
    if (!remoteMode || snapshot == null) throw StateError('请先连接对应主端，再恢复草稿');
    final data = Map<String, dynamic>.from(
      jsonDecode(await draftFile.readAsString()) as Map,
    );
    final restored = TranslationSnapshot.fromJson(
      Map<String, dynamic>.from(data['snapshot'] as Map),
    );
    final baseline = TranslationSnapshot.fromJson(
      Map<String, dynamic>.from(data['baseline'] as Map),
    );
    if (jsonEncode(baseline.toJson()) !=
        jsonEncode(widget.collaboration.remoteBaseline?.toJson())) {
      throw StateError('主端快照已变化，不能直接恢复旧草稿；旧文件保留');
    }
    if (!editable &&
        jsonEncode(restored.entries) != jsonEncode(snapshot!.entries)) {
      throw StateError('审核模式不可恢复译文编辑草稿');
    }
    TranslationProject.validate(restored);
    setState(() {
      cancelSearch();
      selected = null;
      inlineDirty = false;
      snapshot = restored;
    });
    reportCollaborationEdits();
  }

  TranslationSnapshot? _pendingForStatus() {
    try {
      return pendingSnapshot;
    } on FormatException {
      return snapshot;
    }
  }

  Map<String, int> get collaborationEditCounts {
    if (snapshot == null) return {'total': 0, 'unsaved': 0, 'saved': 0};
    TranslationSnapshot pending;
    String? invalidKey;
    try {
      pending = pendingSnapshot!;
    } on FormatException {
      pending = snapshot!;
      invalidKey = selected;
    }
    return TranslationSyncState.editCounts(
      pending: pending,
      saved: saved,
      submitted:
          widget.collaboration.lastSubmitted ??
          widget.collaboration.remoteBaseline,
      invalidInputKey: invalidKey,
    );
  }

  void reportCollaborationEdits() {
    if (!remoteMode) return;
    final counts = collaborationEditCounts;
    widget.collaboration.markDirty(counts['total']! > 0, counts: counts);
  }

  String entryState(
    String key, {
    TranslationSnapshot? pending,
    Set<String>? unsynced,
  }) {
    final candidate = pending ?? _pendingForStatus();
    if ((selected == key && inlineDirty && webDraft == null) ||
        (!TranslationSyncState.equal(candidate, saved, key) &&
            !TranslationSyncState.equal(candidate, comparisonSnapshot, key))) {
      return '未保存';
    }
    if (remoteMode) {
      final submitted = widget.collaboration.lastSubmitted;
      if (TranslationSyncState.equal(
        candidate,
        submitted ?? widget.collaboration.remoteBaseline,
        key,
      )) {
        return submitted == null ? '正常 · 无修改' : '正常 · 已提交';
      }
      return '已保存 · 待提交';
    }
    if (syncState.baseline == null && syncState.translations == null) {
      return '已保存 · 同步待确认';
    }
    return !(unsynced ?? syncState.changes(snapshot!).toSet()).contains(key)
        ? '正常 · 已同步'
        : '已保存 · 待同步';
  }

  Future<void> save({bool currentOnly = false}) async {
    if (snapshot == null || !flushEditor()) return;
    await refreshDiskComparison();
    if (!dirty) return;
    final target = currentOnly ? saved!.clone() : snapshot!.clone();
    if (currentOnly) {
      final key = selected;
      if (key == null) return;
      target.entries[key] = snapshot!.entries[key];
      if (snapshot!.reviews.containsKey(key)) {
        target.reviews[key] = snapshot!.reviews[key];
      } else {
        target.reviews.remove(key);
      }
    }
    if (remoteMode) {
      await persistDraft(value: target);
      notice('草稿已保存，点击“提交主端”发送');
      return;
    }
    await project!.save(target);
    final written = await TranslationProject(project!.root).load();
    widget.collaboration.publishHost(written);
    if (mounted) {
      setState(() {
        saved = written.clone();
        if (!currentOnly) snapshot = written.clone();
        latestDisk = written.clone();
        latestDiskProject = project;
        output = currentOnly ? '当前翻译已保存，等待同步到代码。' : '全部翻译已保存，等待同步到代码。';
      });
    }
  }

  Future<void> syncToCode() async {
    if (project == null || remoteMode || !flushEditor()) return;
    await syncState.load(project!);
    final keys = syncState.changes(snapshot!);
    if (!mounted) return;
    final accepted = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('同步到代码 · ${keys.length} 项'),
        content: SizedBox(
          width: 640,
          height: 400,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                syncState.baseline == null
                    ? '按当前生成代码核对翻译；确认后保存并生成 Dart。'
                    : '确认后保存全部修改并生成 Dart；取消不会写入文件。',
              ),
              const SizedBox(height: 12),
              Expanded(
                child: keys.isEmpty
                    ? const Center(child: Text('无翻译改动，可重新生成代码'))
                    : ListView.separated(
                        itemCount: keys.length,
                        separatorBuilder: (_, _) => const Divider(),
                        itemBuilder: (_, i) {
                          final key = keys[i];
                          final entry = snapshot!.entries[key];
                          return ListTile(
                            contentPadding: EdgeInsets.zero,
                            title: Text(key),
                            subtitle: Text(
                              entry == null
                                  ? '删除条目'
                                  : '中文：${entry['zh']}\n英文：${entry['en']}',
                            ),
                            trailing: Text(
                              entry == null ? '删除' : entryState(key),
                              style: const TextStyle(fontSize: 11),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
            onPressed: () => Navigator.pop(c, true),
            child: const Text('确认同步'),
          ),
        ],
      ),
    );
    if (accepted != true || !mounted) return;
    final target = project!;
    syncRun++;
    syncLog = '';
    void report(String text) {
      reportSyncUi(() => syncLog += text);
    }

    void step(String text) {
      reportSyncUi(() => syncStatus = text);
      report('\n$text\n');
    }

    var jsonSaved = false;
    try {
      step('1/5 检查 Python 运行环境');
      final interpreter = await TranslationPython.command(
        python.text.trim(),
        onOutput: report,
      );
      step('2/5 保存翻译 JSON');
      await save();
      final source = await TranslationProject(target.root).load();
      if (!TranslationRefreshMerge.sameFiles(snapshot!, source)) {
        throw StateError('项目翻译已变化，请刷新核对后重新同步');
      }
      jsonSaved = true;
      report('JSON 已保存。\n');
      step('3/5 校验翻译并生成 Dart');
      await target.run(interpreter.first, 'generate', onOutput: report);
      step('4/5 核对生成结果与源翻译');
      final latest = await TranslationProject(target.root).load();
      if (!TranslationRefreshMerge.sameFiles(source, latest)) {
        throw StateError('生成期间源文件发生变化，请刷新后重新同步');
      }
      final code = await TranslationSyncState.readSource(target);
      final verification = TranslationSyncState()..readGenerated(code);
      if (verification.translations == null ||
          verification.changes(source).isNotEmpty) {
        throw StateError('生成结果与源翻译不一致，未标记同步成功，请检查生成器');
      }
      step('5/5 记录同步结果并通知协作者');
      await syncState.record(target, source);
      await widget.collaboration.notifySynced(source, keys);
      step('同步成功，全部条目已更新为正常状态');
      if (mounted) setState(() => output = syncStatus);
    } catch (e) {
      report('\n失败详情：$e\n');
      step(
        jsonSaved
            ? '同步未完成：JSON 已保存，请修复错误后重试；尚未确认代码同步成功'
            : '同步未完成：请查看失败步骤，编辑内容仍保留',
      );
      notice('同步未完成，请查看同步步骤中的详细错误。');
    }
  }

  Future<void> command(String action) async {
    if (project == null || remoteMode) return;
    if (dirty) throw StateError('请先保存草稿，再执行项目命令');
    final result = await project!.run(python.text.trim(), action);
    if (mounted) setState(() => output = result);
  }

  Future<void> exportExcel() async {
    if (project == null || remoteMode) return;
    if (dirty) throw StateError('请先保存本地草稿，再导出 Excel');
    final result = await project!.run(python.text.trim(), 'export');
    final paths = result
        .split('\n')
        .map((line) => line.trim())
        .where((line) => line.endsWith('.xlsx'))
        .toList();
    if (paths.isEmpty) throw StateError('导出命令没有返回 Excel 文件路径：$result');
    final file = File(paths.last);
    if (!await file.exists()) throw StateError('未找到导出的 Excel：${file.path}');
    // 另存给用户的表格只保留 key / 中文 / 英文；项目内导出基线仍由 CLI 完整保留。
    final entries = <String, Map<String, dynamic>>{
      for (final item in snapshot!.entries.entries)
        item.key: Map<String, dynamic>.from(item.value as Map),
    };
    final bytes = await TranslationExcel.buildKeyZhEn(
      entries,
      python: python.text.trim(),
    );
    final uri = await FilePicker.saveFile(
      dialogTitle: '导出翻译 Excel（仅 key / 中文 / 英文）',
      fileName: 'translations.xlsx',
      bytes: bytes,
      mimeType:
          'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
    );
    if (!mounted) return;
    setState(() {
      output = uri == null
          ? '已取消另存；完整导出基线仍保留在：${file.path}'
          : 'Excel 已导出（仅 key / 中文 / 英文）：${uri.scheme == 'file' ? uri.toFilePath() : uri}\n完整导出基线保留在项目中，可用于导入回传。';
    });
    notice(uri == null ? '已取消另存 Excel' : 'Excel 导出成功（仅 key / 中文 / 英文）');
  }

  Future<void> importExcel() async {
    if (project == null || remoteMode) return;
    if (dirty) throw StateError('请先保存本地草稿');
    final files = await FilePicker.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['xlsx'],
    );
    if (files.isEmpty || files.first.path == null) return;
    final path = files.first.path!;
    final preview = await project!.run(
      python.text.trim(),
      'import',
      importPath: path,
    );
    if (!mounted) return;
    setState(() => output = preview);
    final summary = jsonDecode(preview.trim()) as Map;
    if ((summary['changes'] as List).isEmpty) {
      notice('Excel 与当前翻译一致，无需导入');
      return;
    }
    if (!await confirm('导入并同步 Excel 中的翻译变更', preview)) return;
    final result = await project!.run(
      python.text.trim(),
      'import',
      importPath: path,
      applyImport: true,
    );
    final data = await project!.load();
    await syncState.record(project!, data);
    if (mounted) {
      setState(() {
        snapshot = data;
        saved = data.clone();
        latestDisk = data.clone();
        widget.collaboration.publishHost(data);
        latestDiskProject = project;
        diskCheckError = null;
        webDraft = null;
        inlineDirty = false;
        output = result;
      });
    }
  }

  Future<void> invite() async {
    if (project == null || remoteMode) return;
    if (dirty) throw StateError('请先保存项目，再邀请');
    final invitation = await showDialog<TranslationInvitation>(
      context: context,
      builder: (_) =>
          TranslationInviteDialog(initialTarget: PeerTargetStore.load()),
    );
    if (invitation == null || !mounted) return;
    await widget.collaboration.invite(
      invitation.target.host,
      invitation.target.port,
      invitation.editable,
      snapshot!.clone(),
    );
    PeerTargetStore.save(invitation.target.display);
    notice('协作者已接受');
  }

  Future<void> submitChanges() async {
    if (!flushEditor()) return;
    final collab = widget.collaboration;
    if (!collab.canSubmit(snapshot!)) return;
    final draft = snapshot!.clone();
    final base = collab.lastSubmitted ?? collab.remoteBaseline!;
    await rememberGuestDraft();
    if (!mounted) return;
    final changes = TranslationCollaboration.changes(base, draft, editable);
    final accepted = await showTranslationChanges(
      context,
      title: '确认提交主端',
      before: base,
      after: draft,
      keys: changes.keys.toList(),
      confirm: '确认推送主端',
    );
    if (accepted == null) return;
    if (!collab.canSubmit(draft)) throw StateError('主端状态已变化，请同步后重新提交');
    await persistDraft();
    collab.submit(draft);
  }

  Future<void> syncHost() async {
    if (!flushEditor()) return;
    final collab = widget.collaboration;
    final remote = collab.pendingRemote;
    if (remote == null || collab.remoteBaseline == null) return;
    final merge = TranslationRefreshMerge(
      collab.remoteBaseline!,
      snapshot!,
      remote,
    );
    refreshRemoteId = collab.remoteUpdateId;
    if (merge.conflicts.isNotEmpty) {
      setState(() {
        refreshMerge = merge;
        refreshProject = null;
        refreshMergeId++;
      });
    } else {
      await acceptRemoteRefresh(merge.merged);
    }
  }

  Future<void> acceptRemoteRefresh(TranslationSnapshot merged) async {
    final collab = widget.collaboration;
    if (refreshRemoteId != collab.remoteUpdateId ||
        collab.pendingRemote == null) {
      throw StateError('主端再次更新，请重新同步；本地修改仍保留');
    }
    setState(() {
      cancelSearch();
      snapshot = merged;
      webDraft = null;
      inlineDirty = false;
      refreshMerge = null;
      refreshProject = null;
      refreshRemoteId = null;
      if (!merged.entries.containsKey(selected)) selected = null;
      webEditorVersion++;
    });
    // Notify listeners only after both the draft and its baseline match.
    collab.acceptHostUpdate();
    await persistDraft();
    notice('已同步主端最新翻译，本地修改已保留');
  }

  Future<void> merge() async {
    final collab = widget.collaboration;
    if (collab.submissions.isEmpty || remoteMode) return;
    if (dirty) throw StateError('请先保存本地草稿，再处理协作提交');
    TranslationSubmission? submission;
    if (collab.submissions.length == 1) {
      submission = collab.submissions.first;
    } else {
      submission = await showDialog<TranslationSubmission>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('选择待合并提交'),
          content: SizedBox(
            width: 560,
            height: 320,
            child: ListView(
              children: [
                for (final item in collab.submissions.toList())
                  ListTile(
                    title: Text(item.sender),
                    subtitle: Text(
                      '${item.changes.length} 项修改 · ${item.branch}\n${item.createdAt} · ${item.id}',
                    ),
                    trailing: item.unread
                        ? const Icon(Icons.circle, color: Colors.red, size: 8)
                        : null,
                    onTap: () => Navigator.pop(c, item),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('取消'),
            ),
          ],
        ),
      );
    }
    if (submission == null || !collab.submissions.contains(submission)) return;
    final selectedSubmission = submission;
    final current = await project!.load();
    final blocked = <String, String>{};
    var proposed = current.clone();
    for (final item in selectedSubmission.changes.entries) {
      try {
        proposed = TranslationCollaboration.applyChanges(proposed, {
          item.key: item.value,
        });
      } catch (error) {
        blocked[item.key] = '$error';
      }
    }
    if (!mounted) return;
    await collab.markRead(selectedSubmission);
    if (!mounted) return;
    final keys = await showTranslationChanges(
      context,
      title: '合并 ${selectedSubmission.sender} 的提交',
      before: current,
      after: proposed,
      keys: selectedSubmission.changes.keys.toList(),
      confirm: '合并选中项并保存',
      selectable: true,
      blocked: blocked,
      original: selectedSubmission.original(current),
      conflicts: selectedSubmission.conflicts(current),
      allowReject: true,
    );
    if (keys == null) return;
    if (keys.isEmpty) {
      if (await confirm('拒绝本次提交', '拒绝后从待合并列表移除，协作者本地草稿仍保留。')) {
        await collab.rejectSubmission(selectedSubmission);
      }
      return;
    }
    final verified = await project!.load();
    if (!collab.submissions.contains(selectedSubmission) ||
        !TranslationRefreshMerge.sameFiles(current, verified)) {
      throw StateError('提交或本地文件已更新，请重新查看后合并');
    }
    final result = TranslationCollaboration.applyChanges(verified, {
      for (final key in keys) key: selectedSubmission.changes[key],
    });
    await project!.save(result);
    await collab.outcome(
      selectedSubmission,
      keys,
      keys.length == selectedSubmission.changes.length ? '全部合并' : '部分合并',
    );
    if (!mounted) return;
    setState(() {
      snapshot = result;
      saved = result.clone();
      latestDisk = result.clone();
      latestDiskProject = project;
      for (final key in keys) {
        selectedSubmission.changes.remove(key);
      }
      if (selectedSubmission.changes.isEmpty) {
        collab.submissions.remove(selectedSubmission);
      }
      output = '选中项已合并保存，等待同步到代码。';
    });
    await collab.persistInbox();
    if (selectedSubmission.peer != null) {
      collab.send(selectedSubmission.peer!, {'type': 'translation_merged'});
    }
    collab.publishHost(result);
    collab.changed();
  }

  final glossary = <String, String>{};
  TranslationCheckpoint? glossaryStore;
  Future<void> loadGlossary() async {
    glossaryStore = TranslationCheckpoint(
      File('${preferences.file.parent.path}/translation_glossary.json'),
    );
    try {
      final data = await glossaryStore!.read();
      if (!mounted) return;
      setState(() {
        glossary.addAll(Map<String, String>.from(data as Map? ?? {}));
      });
    } catch (error) {
      if (mounted) notice('术语库读取失败，原文件保留：$error');
    }
  }

  Future<void> editGlossary() async {
    final zh = TextEditingController(), en = TextEditingController();
    final draft = Map<String, String>.from(glossary);
    try {
      final result = await showDialog<bool>(
        context: context,
        builder: (c) => StatefulBuilder(
          builder: (c, update) => AlertDialog(
            title: const Text('本地术语库'),
            content: SizedBox(
              width: 600,
              height: 420,
              child: Column(
                children: [
                  const Text('仅保存在本机，推荐不会自动替换译文。最多 1000 项。'),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: zh,
                          decoration: const InputDecoration(labelText: '中文术语'),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          controller: en,
                          decoration: const InputDecoration(labelText: '英文术语'),
                        ),
                      ),
                      IconButton(
                        tooltip: '添加或更新',
                        onPressed: () {
                          if (zh.text.trim().isEmpty ||
                              en.text.trim().isEmpty) {
                            return;
                          }
                          if (draft.length >= 1000 &&
                              !draft.containsKey(zh.text.trim())) {
                            return;
                          }
                          update(() => draft[zh.text.trim()] = en.text.trim());
                          zh.clear();
                          en.clear();
                        },
                        icon: const Icon(Icons.add),
                      ),
                    ],
                  ),
                  Expanded(
                    child: ListView(
                      children: [
                        for (final item in draft.entries.toList())
                          ListTile(
                            title: Text(item.key),
                            subtitle: Text(item.value),
                            trailing: IconButton(
                              tooltip: '移除（保存后生效）',
                              icon: const Icon(Icons.remove_circle_outline),
                              onPressed: () =>
                                  update(() => draft.remove(item.key)),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('保存术语库'),
              ),
            ],
          ),
        ),
      );
      if (result == true) {
        if (glossaryStore == null) await loadGlossary();
        await glossaryStore!.write(draft);
        if (mounted) {
          setState(() {
            glossary
              ..clear()
              ..addAll(draft);
          });
        }
      }
    } finally {
      zh.dispose();
      en.dispose();
    }
  }

  Future<void> reviewBatch(List<dynamic> requested) async {
    if (!flushEditor() || snapshot == null) return;
    final keys = requested
        .whereType<String>()
        .toSet()
        .where(snapshot!.entries.containsKey)
        .toList();
    if (keys.isEmpty || keys.length > 200) throw StateError('请选择当前页 1–200 条翻译');
    final before = snapshot!.clone(), next = snapshot!.clone();
    for (final key in keys) {
      next.reviews[key] = {'en': 'approved'};
    }
    final accepted = await showTranslationChanges(
      context,
      title: '批量设为已审核（仅修改草稿）',
      before: before,
      after: next,
      keys: keys,
      confirm: '确认审核',
      selectable: true,
    );
    if (accepted == null || !mounted) return;
    for (final key in accepted) {
      snapshot!.reviews[key] = {'en': 'approved'};
    }
    webDraft = null;
    webEditorVersion++;
    await rememberLocalDraft();
    reportCollaborationEdits();
    notice('已更新 ${accepted.length} 条审核状态，请保存后同步或提交');
  }

  Future<void> qualityCheck() async {
    if (!flushEditor() || snapshot == null) return;
    final issues = TranslationQuality.inspect(snapshot!);
    final key = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text('翻译质量检查 · ${issues.length} 项提示'),
        content: SizedBox(
          width: 640,
          height: 440,
          child: issues.isEmpty
              ? const Center(child: Text('未发现问题；英文留空允许回退中文'))
              : ListView.builder(
                  itemCount: issues.length,
                  itemBuilder: (_, i) => ListTile(
                    title: Text(issues[i]['message']!),
                    subtitle: Text(issues[i]['key']!),
                    onTap: () => Navigator.pop(c, issues[i]['key']),
                  ),
                ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (key != null && mounted) {
      setState(() {
        selected = key;
        webDraft = null;
        webEditorVersion++;
      });
    }
  }

  Future<void> showSubmissionHistory() async {
    final collab = widget.collaboration;
    await collab.loadHistory();
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('提交记录 · 最近 100 次'),
        content: SizedBox(
          width: 700,
          height: 480,
          child: ListView(
            children: [
              for (final item in collab.history.reversed)
                ExpansionTile(
                  title: Text(
                    '${item['status']} · ${(item['keys'] as List? ?? []).length} 项',
                  ),
                  subtitle: Text(
                    '${item['project'] ?? ''} · ${item['branch'] ?? ''} · ${item['sender'] ?? ''}\n${item['time']} · ${item['id'] ?? ''}',
                  ),
                  children: [
                    for (final key in item['keys'] as List? ?? [])
                      ListTile(dense: true, title: Text('$key')),
                  ],
                ),
              if (collab.history.isEmpty) const Text('暂无提交记录'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Map<String, dynamic> webState() {
    final pending = _pendingForStatus();
    final unsynced = snapshot == null
        ? <String>{}
        : syncState.changes(snapshot!).toSet();
    return {
      'revision': webRevision,
      'snapshot': snapshot?.toJson(),
      'selected': selected,
      'path': lastProject,
      'remote': remoteMode,
      'collaboratorWindow': TranslationCollaboratorWindow.enabled,
      'editable': editable,
      'dirty': dirty,
      'diskUpdated': diskUpdated,
      'diskCheckError': diskCheckError,
      'refreshMerge': refreshMerge == null
          ? null
          : {
              'id': refreshMergeId,
              'remote': refreshRemoteId != null,
              'conflicts': refreshMerge!.details,
            },
      'busy': busy || recoveringGuest,
      'python': python.text,
      // 已关闭 App Sandbox，默认隐藏「授权 Python」；保留桥接供可选浏览安装目录。
      'canAuthorizePython': false,
      'dark': Theme.of(context).brightness == Brightness.dark,
      // 与壳层一致：深色下 Theme.primary 已是提亮强调色。
      'accent': ThemeStore.hex(Theme.of(context).colorScheme.primary),
      'editorVersion': webEditorVersion,
      'draft': webDraft,
      'statuses': {
        for (final key in snapshot?.entries.keys ?? <String>[])
          key: entryState(key, pending: pending, unsynced: unsynced),
      },
      'languageStatuses': {
        for (final key in snapshot?.entries.keys ?? <String>[])
          key: {
            for (final language in ['zh', 'en'])
              language: syncState.languageState(
                key: key,
                language: language,
                pending: pending ?? snapshot!,
                saved: saved,
                disk: comparisonSnapshot,
                remote: remoteMode,
                remoteBase:
                    widget.collaboration.lastSubmitted ??
                    widget.collaboration.remoteBaseline,
              ),
          },
      },
      'suggestions': snapshot == null
          ? const []
          : TranslationGlossary.suggest(snapshot!, selected, glossary),
      'references': references,
      'unusedSearching': unusedSearching,
      'unusedKeys': unusedKeys,
      'unusedCurrent': unusedCurrent,
      'unusedError': unusedError,
      'searching': searching,
      'searched': searchEnabled,
      'searchError': searchError,
      'recoveryWarning': recoveryWarning,
      'output': output,
      'syncStatus': syncStatus,
      'syncLog': syncLog,
      'syncRun': syncRun,
      'submissions': widget.collaboration.submissions.length,
      'unreadSubmissions': widget.collaboration.unreadSubmissions,
      'hostUpdated': widget.collaboration.pendingRemote != null,
      'canSubmit': pending != null && widget.collaboration.canSubmit(pending),
      'editCounts': remoteMode ? collaborationEditCounts : null,
      'connected': widget.collaboration.upstream != null,
      'peers': widget.collaboration.peers
          .map(
            (p) => {
              'name': p.name,
              'editable': p.editable,
              'dirty': p.dirty,
              'counts': p.editCounts,
            },
          )
          .toList(),
    };
  }

  Future<Map<String, dynamic>> webAction(Map<String, dynamic> request) async {
    await guestRecovery;
    final action = request['action'];
    if (TranslationCollaboratorWindow.enabled && action == 'choose') {
      throw StateError('请在主窗口选择项目，此窗口等待协作邀请');
    }
    if (action == 'state') {
      await pollDisk();
      return {'state': webState()};
    }
    if (busy) throw StateError('正在处理，请稍候');
    if (refreshMerge != null &&
        ![
          'refresh',
          'syncHost',
          'resolveRefresh',
          'cancelRefresh',
        ].contains(action)) {
      throw StateError('请先处理或取消当前刷新合并');
    }
    if (action == 'draft') {
      if (snapshot == null ||
          selected != request['key'] ||
          request['value'] is! Map) {
        throw StateError('编辑条目已变化');
      }
      final value = Map<String, dynamic>.from(request['value'] as Map);
      if (value.containsKey('pluralOf') && value['pluralOf'] is! String) {
        throw const FormatException('单复数关联格式错误');
      }
      if ([
        'zh',
        'en',
        'description',
        'parameters',
        'status',
      ].any((k) => value[k] is! String)) {
        throw const FormatException('表单格式错误');
      }
      if (!editable &&
          (value['zh'] != snapshot!.entries[selected]['zh'] ||
              value['en'] != snapshot!.entries[selected]['en'])) {
        throw StateError('审核模式不可编辑译文');
      }
      // 桥接用 patch 回写；草稿写盘防抖，击键路径不再全项目读盘。
      webDraft = value;
      inlineDirty = true;
      webRevision++;
      scheduleRememberLocalDraft();
      reportCollaborationEdits();
      final pending = _pendingForStatus();
      final unsynced = snapshot == null
          ? <String>{}
          : syncState.changes(snapshot!).toSet();
      final key = selected!;
      return {
        'patch': {
          'revision': webRevision,
          'dirty': true,
          'draft': webDraft,
          'statuses': {
            key: entryState(key, pending: pending, unsynced: unsynced),
          },
          'languageStatuses': {
            key: {
              for (final language in ['zh', 'en'])
                language: syncState.languageState(
                  key: key,
                  language: language,
                  pending: pending ?? snapshot!,
                  saved: saved,
                  disk: comparisonSnapshot,
                  remote: remoteMode,
                  remoteBase:
                      widget.collaboration.lastSubmitted ??
                      widget.collaboration.remoteBaseline,
                ),
            },
          },
          if (remoteMode) 'editCounts': collaborationEditCounts,
        },
      };
    }
    if (action == 'searchUnused') {
      if (remoteMode || project == null) throw StateError('未引用检索仅支持本地项目');
      unawaited(searchUnused());
      // 立刻回传检索中状态，避免首包仍带旧结果被当成「已过期」。
      return {
        'state': {
          ...webState(),
          'unusedSearching': true,
          'unusedKeys': null,
          'unusedCurrent': false,
          'unusedError': null,
        },
      };
    }
    if (action == 'cancelUnused') {
      setState(() => cancelUnused(clear: true));
      return {'state': webState()};
    }
    if (action == 'search') {
      if (selected != null) {
        setState(() => searchEnabled = true);
        unawaited(searchSelected());
      }
      return {'state': webState()};
    }
    setState(() => busy = true);
    try {
      switch (action) {
        case 'choose':
          await chooseProject();
        case 'refresh':
          await refresh();
        case 'resolveRefresh':
          await resolveRefresh(request);
        case 'cancelRefresh':
          setState(() {
            refreshMerge = null;
            refreshProject = null;
          });
        case 'save':
          await save();
        case 'saveCurrent':
          await save(currentOnly: true);
        case 'sync':
          await syncToCode();
        case 'check':
          await command('check');
        case 'export':
          await exportExcel();
        case 'import':
          await importExcel();
        case 'invite':
          await invite();
        case 'restore':
          await restoreDraft();
        case 'submit':
          await submitChanges();
        case 'syncHost':
          await syncHost();
        case 'merge':
          await merge();
        case 'history':
          await showSubmissionHistory();
        case 'quality':
          await qualityCheck();
        case 'glossary':
          await editGlossary();
        case 'reviewBatch':
          await reviewBatch(request['keys'] as List? ?? []);
        case 'disconnect':
          widget.collaboration.disconnectAll();
        case 'delete':
          if (!flushEditor()) break;
          await delete();
        case 'authorizePython':
          final directory = await TranslationDirectoryAccess()
              .authorizePython();
          if (directory == null) {
            output = '已取消 Python 目录授权，原配置不变。';
            break;
          }
          final candidate = File('$directory/bin/python3');
          if (await candidate.exists()) python.text = candidate.path;
          final details = StringBuffer();
          try {
            final command = await TranslationPython.command(
              python.text.trim(),
              onOutput: details.write,
            );
            python.text = command.first;
            await preferences.save(
              lastProject,
              searchEnabled,
              python: python.text,
            );
            output = 'Python 目录已授权，解释器已验证并保存。\n$details';
          } catch (error) {
            throw StateError(
              '已选择目录 $directory，但无法执行解释器。\n'
              '请填写完整路径（如 /opt/homebrew/bin/python3）后检测保存。\n$error',
            );
          }
        case 'python':
          final value = request['value'];
          if (value is! String || value.trim().isEmpty) {
            throw const FormatException('Python 路径不能为空');
          }
          final details = StringBuffer();
          try {
            final command = await TranslationPython.command(
              value.trim(),
              onOutput: details.write,
            );
            python.text = command.first;
            await preferences.save(
              lastProject,
              searchEnabled,
              python: python.text,
            );
            output = 'Python 配置已验证并保存。\n$details';
          } catch (error) {
            final message = '$error';
            if (message.contains('Operation not permitted')) {
              throw StateError(
                '无法执行该解释器。请确认路径正确（Homebrew 常用 /opt/homebrew/bin/python3），'
                '若仍失败请到系统设置授予「完全磁盘访问权限」后重试。\n$message',
              );
            }
            rethrow;
          }
        case 'select':
          final key = request['key'];
          if (key is! String || snapshot?.entries.containsKey(key) != true) {
            throw StateError('条目不存在');
          }
          // select 的原生点击防重入检查不适用于已串行化的桥接调用。
          if (!flushEditor()) break;
          if (remoteMode && dirty) await persistDraft();
          setState(() {
            cancelSearch();
            selected = key;
            searchEnabled = false;
          });
        case 'create':
          if (!editable || snapshot == null) throw StateError('当前不可新增');
          if (!flushEditor()) break;
          final key = request['key'];
          if (key is! String || snapshot!.entries.containsKey(key)) {
            throw const FormatException('Key 已存在或无效');
          }
          final next = snapshot!.clone();
          next.entries[key] = {
            'zh': request['zh'],
            'en': request['en'],
            'description': '',
          };
          next.reviews[key] = {'en': 'needs_review'};
          TranslationProject.validate(next);
          setState(() {
            cancelSearch();
            snapshot = next;
            selected = key;
          });
          reportCollaborationEdits();
        default:
          throw StateError('不支持的翻译操作');
      }
      await rememberLocalDraft();
      reportCollaborationEdits();
      if (mounted) {
        setState(() {
          webEditorVersion++;
        });
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
    return {'state': webState()};
  }

  Widget button(
    String label,
    Future<void> Function() action, {
    bool enabled = true,
    IconData? icon,
    bool primary = false,
    bool destructive = false,
  }) {
    final colors = Theme.of(context).colorScheme;
    final onPressed = busy || !enabled ? null : () => task(action);
    final style = OutlinedButton.styleFrom(
      minimumSize: const Size(0, 30),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      visualDensity: VisualDensity.compact,
      foregroundColor: destructive ? colors.error : colors.onSurface,
      side: BorderSide(color: colors.outlineVariant),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
      textStyle: const TextStyle(fontSize: 12.5),
    );
    if (primary) {
      return FilledButton.icon(
        onPressed: onPressed,
        style: FilledButton.styleFrom(
          minimumSize: const Size(0, 30),
          padding: const EdgeInsets.symmetric(horizontal: 12),
          visualDensity: VisualDensity.compact,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
          textStyle: const TextStyle(fontSize: 12.5),
        ),
        icon: Icon(icon ?? Icons.check, size: 15),
        label: Text(label),
      );
    }
    return OutlinedButton.icon(
      onPressed: onPressed,
      style: style,
      icon: Icon(icon ?? Icons.chevron_right, size: 15),
      label: Text(label),
    );
  }

  Widget badge(String label, {bool accent = false}) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: accent
            ? colors.primaryContainer
            : colors.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          color: accent ? colors.onPrimaryContainer : colors.onSurfaceVariant,
        ),
      ),
    );
  }

  String reviewLabel(String? status) => switch (status) {
    'approved' => '已审核',
    'translated' => '已翻译',
    'untranslated' => '未翻译',
    'needs_review' || null => '待审核',
    _ => status,
  };

  String pageLabel(String id) {
    final metadata = snapshot?.pages[id];
    return metadata is Map ? (metadata['name'] as String? ?? id) : id;
  }

  Future<void> configurePython() async {
    await showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('生成工具设置'),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: python,
            decoration: const InputDecoration(
              labelText: 'Python 可执行文件',
              helperText: '填写命令名称或 Python 3 的完整路径',
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('完成'),
          ),
        ],
      ),
    );
  }

  Widget resizeHandle(String label, ValueChanged<double> onDrag) {
    return Semantics(
      label: label,
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        child: GestureDetector(
          key: ValueKey(label),
          behavior: HitTestBehavior.opaque,
          onHorizontalDragUpdate: (details) => onDrag(details.delta.dx),
          child: SizedBox(
            width: 8,
            child: Center(
              child: Container(
                width: 1,
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget projectToolbar() {
    final s = snapshot;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.translate_rounded,
                color: Theme.of(context).colorScheme.primary,
                size: 20,
              ),
              const SizedBox(width: 8),
              Text(
                remoteMode || TranslationCollaboratorWindow.enabled
                    ? '翻译协作'
                    : '翻译编辑',
                style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: s == null
                    ? Text(
                        '选择项目，开始维护翻译',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                      )
                    : Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Tooltip(
                            message: project?.root ?? '协作项目',
                            child: Text(
                              s.name,
                              style: const TextStyle(
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                          badge('分支：${s.branch}'),
                          if (remoteMode) badge('协作草稿'),
                          badge(dirty ? '有未保存修改' : '未修改', accent: dirty),
                        ],
                      ),
              ),
            ],
          ),
          if (!remoteMode && lastProject != null)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: SelectableText(
                '项目目录：$lastProject',
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              button(
                lastProject != null || snapshot != null ? '更改项目' : '选择项目',
                chooseProject,
                icon: Icons.folder_open_rounded,
              ),
              button(
                '刷新',
                refresh,
                enabled: (s != null || lastProject != null) && !remoteMode,
                icon: Icons.refresh_rounded,
              ),
              button(
                '保存全部',
                save,
                enabled: s != null,
                icon: Icons.save_outlined,
                primary: true,
              ),
              button(
                '新增',
                () => edit(),
                enabled: s != null && editable,
                icon: Icons.add_rounded,
              ),
              button(
                '邀请协作',
                invite,
                enabled: s != null && !remoteMode,
                icon: Icons.person_add_alt_rounded,
              ),
              if (remoteMode) ...[
                button('恢复本地草稿', restoreDraft, icon: Icons.restore_rounded),
                button(
                  '提交主端',
                  submitChanges,
                  primary: true,
                  enabled:
                      _pendingForStatus() != null &&
                      widget.collaboration.canSubmit(_pendingForStatus()!),
                  icon: Icons.send_outlined,
                ),
              ],
              if (widget.collaboration.submissions.isNotEmpty)
                button(
                  '待合并 ${widget.collaboration.submissions.length}',
                  merge,
                  enabled: project != null && !remoteMode,
                  icon: Icons.merge_rounded,
                ),
              if (widget.collaboration.peers.isNotEmpty)
                button('断开协作', () async {
                  widget.collaboration.disconnectAll();
                }, icon: Icons.link_off_rounded),
            ],
          ),
        ],
      ),
    );
  }

  Widget toolsToolbar() {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      color: Theme.of(context).colorScheme.surfaceContainerLow,
      child: Wrap(
        spacing: 6,
        runSpacing: 6,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const Padding(
            padding: EdgeInsets.only(right: 4),
            child: Text('项目工具', style: TextStyle(fontSize: 11)),
          ),
          Tooltip(
            message: 'iot l10n check',
            child: button(
              '校验',
              () => command('check'),
              enabled: snapshot != null,
              icon: Icons.fact_check_outlined,
            ),
          ),
          Tooltip(
            message: 'iot l10n generate',
            child: button(
              '同步到代码',
              syncToCode,
              enabled: snapshot != null,
              icon: Icons.code_rounded,
            ),
          ),
          button(
            '导出 Excel',
            exportExcel,
            enabled: snapshot != null,
            icon: Icons.file_download_outlined,
          ),
          button(
            '导入 Excel',
            importExcel,
            enabled: snapshot != null,
            icon: Icons.file_upload_outlined,
          ),
          IconButton(
            tooltip: '生成工具设置',
            onPressed: busy ? null : configurePython,
            icon: const Icon(Icons.settings_outlined, size: 19),
          ),
        ],
      ),
    );
  }

  Widget filterItem(
    String label,
    bool active,
    VoidCallback onTap, {
    String? count,
  }) {
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 0),
      child: Material(
        color: active ? colors.primaryContainer : Colors.transparent,
        borderRadius: BorderRadius.circular(6),
        child: ListTile(
          dense: true,
          visualDensity: const VisualDensity(horizontal: -2, vertical: -3),
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 10,
            vertical: 0,
          ),
          minVerticalPadding: 0,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
          selectedTileColor: colors.primaryContainer,
          selectedColor: colors.onPrimaryContainer,
          selected: active,
          title: Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12),
          ),
          trailing: count == null
              ? null
              : Text(
                  count,
                  style: TextStyle(
                    fontSize: 10.5,
                    color: colors.onSurfaceVariant,
                  ),
                ),
          onTap: onTap,
        ),
      ),
    );
  }

  Widget sectionLabel(String label) => Padding(
    padding: const EdgeInsets.fromLTRB(14, 10, 10, 4),
    child: Text(
      label,
      style: TextStyle(
        fontSize: 10.5,
        fontWeight: FontWeight.w600,
        color: Theme.of(context).colorScheme.onSurfaceVariant,
      ),
    ),
  );

  Widget translationField(
    String label,
    String text, {
    String? placeholder,
    VoidCallback? onEdit,
  }) {
    final colors = Theme.of(context).colorScheme;
    final body = Container(
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 10),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        border: Border.all(color: colors.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: 10.5,
                    fontWeight: FontWeight.w600,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
              if (onEdit != null)
                Icon(
                  Icons.edit_outlined,
                  size: 13,
                  color: colors.onSurfaceVariant.withValues(alpha: 0.7),
                ),
            ],
          ),
          const SizedBox(height: 4),
          SelectableText(
            text.isEmpty ? (placeholder ?? '—') : text,
            style: TextStyle(
              fontSize: 13,
              height: 1.4,
              color: text.isEmpty ? colors.onSurfaceVariant : colors.onSurface,
            ),
          ),
        ],
      ),
    );
    if (onEdit == null) return body;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(onDoubleTap: onEdit, child: body),
    );
  }

  Widget detailsPanel(Map entry) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      children: [
        Container(
          padding: const EdgeInsets.fromLTRB(16, 8, 12, 8),
          decoration: BoxDecoration(
            border: Border(bottom: BorderSide(color: colors.outlineVariant)),
          ),
          child: Row(
            children: [
              const Expanded(
                child: Text(
                  '翻译详情',
                  style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                ),
              ),
              button(
                '保存当前',
                () => save(currentOnly: true),
                icon: Icons.save_outlined,
              ),
              IconButton(
                tooltip: '删除翻译',
                onPressed: busy || !editable ? null : () => task(delete),
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 18,
                  color: colors.error,
                ),
              ),
            ],
          ),
        ),
        Expanded(
          child: SingleChildScrollView(
            key: ValueKey(selected),
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(
                  selected!,
                  style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
                ),
                const SizedBox(height: 8),
                badge(pageLabel(snapshot!.page(selected!))),
                const SizedBox(height: 16),
                TranslationEntryEditor(
                  key: editorKey,
                  id: selected!,
                  entry: Map<String, dynamic>.from(entry),
                  status:
                      snapshot!.reviews[selected]?['en']?.toString() ??
                      'needs_review',
                  editable: editable,
                  busy: busy,
                  onApply: applyEntry,
                  onDirty: () {
                    setState(() => inlineDirty = true);
                    reportCollaborationEdits();
                  },
                ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    const Text(
                      '代码引用',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      // Row 的非弹性子项没有宽度上限，不能继承全宽按钮主题。
                      style: OutlinedButton.styleFrom(
                        minimumSize: const Size(0, 32),
                      ),
                      onPressed: searching
                          ? null
                          : () {
                              setState(() => searchEnabled = true);
                              unawaited(searchSelected());
                            },
                      icon: const Icon(Icons.search, size: 15),
                      label: const Text('搜索'),
                    ),
                  ],
                ),
                if (searching)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Row(
                      children: [
                        SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        SizedBox(width: 8),
                        Text('搜索中…', style: TextStyle(fontSize: 12)),
                      ],
                    ),
                  ),
                if (searchError != null)
                  Text(
                    '搜索失败：$searchError',
                    style: TextStyle(color: colors.error),
                  ),
                if (searchEnabled &&
                    !searching &&
                    searchError == null &&
                    references.isEmpty)
                  const Text(
                    '未发现静态引用，动态引用需人工核对。',
                    style: TextStyle(fontSize: 11),
                  ),
                ...references.map(
                  (r) => Container(
                    width: double.infinity,
                    margin: const EdgeInsets.only(top: 8),
                    decoration: BoxDecoration(
                      border: Border.all(color: colors.outlineVariant),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 6, 8, 6),
                          child: SelectableText(
                            '${r['file']}:${r['line']}',
                            style: TextStyle(
                              fontSize: 10.5,
                              color: colors.primary,
                            ),
                          ),
                        ),
                        const Divider(height: 1),
                        Padding(
                          padding: const EdgeInsets.fromLTRB(8, 8, 8, 8),
                          child: SelectableText(
                            '${r['code']}',
                            style: const TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 11.5,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  Widget translationTile(String key) {
    final colors = Theme.of(context).colorScheme;
    final item = snapshot!.entries[key];
    final active = selected == key;
    final zh = '${item['zh'] ?? ''}';
    final en = '${item['en'] ?? ''}';
    return Material(
      color: active
          ? colors.primaryContainer.withValues(alpha: 0.45)
          : colors.surface,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => select(key),
        child: Container(
          padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          decoration: BoxDecoration(
            border: Border(
              left: BorderSide(
                width: 2.5,
                color: active ? colors.primary : Colors.transparent,
              ),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      key,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: 'monospace',
                        fontSize: 10.5,
                        height: 1.25,
                        color: colors.onSurfaceVariant,
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  badge(reviewLabel(snapshot!.reviews[key]?['en']?.toString())),
                ],
              ),
              const SizedBox(height: 4),
              translationLine('中', zh),
              const SizedBox(height: 2),
              translationLine('英', en, emptyLabel: '待翻译'),
              const SizedBox(height: 5),
              Text(
                entryState(key),
                style: TextStyle(
                  fontSize: 10.5,
                  color: colors.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget translationLine(
    String language,
    String text, {
    String emptyLabel = '—',
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 16,
          child: Text(
            language,
            style: TextStyle(
              fontSize: 10.5,
              height: 1.35,
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(
          child: Text(
            text.isEmpty ? emptyLabel : text,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12.5,
              height: 1.35,
              color: text.isEmpty
                  ? translationLanguageColor(context, language == '英')
                  : translationLanguageColor(context, language == '英'),
            ),
          ),
        ),
      ],
    );
  }

  Widget emptyPanel(IconData icon, String title, String description) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 42, color: colors.outline),
            const SizedBox(height: 16),
            Text(
              title,
              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 8),
            Text(
              description,
              textAlign: TextAlign.center,
              style: TextStyle(
                fontSize: 12,
                height: 1.6,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.useHtml) {
      return TranslationWebView(state: webState(), onAction: webAction);
    }

    final s = snapshot;
    final colors = Theme.of(context).colorScheme;
    final modules =
        s?.entries.keys.map((k) => k.split('.').first).toSet().toList() ?? [];
    final pages =
        s?.entries.keys
            .where((k) => module.isEmpty || k.startsWith('$module.'))
            .map((k) => s.page(k))
            .toSet()
            .toList() ??
        [];
    final keys =
        s?.entries.keys
            .where(
              (k) =>
                  (module.isEmpty || k.startsWith('$module.')) &&
                  (page.isEmpty || s.page(k) == page) &&
                  (query.isEmpty ||
                      '$k ${s.entries[k]['zh']} ${s.entries[k]['en']}'
                          .toLowerCase()
                          .contains(query.toLowerCase())),
            )
            .toList() ??
        [];
    final entry = s?.entries[selected];
    return ColoredBox(
      color: colors.surface,
      child: Column(
        children: [
          projectToolbar(),
          if (!remoteMode) toolsToolbar(),
          if (widget.collaboration.peers.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 6,
                children: widget.collaboration.peers
                    .map(
                      (p) => badge(
                        '${p.name} · ${p.editable ? '编辑' : '审核'} · ${p.dirty ? '有未提交修改' : '未报告修改'}',
                        accent: p.dirty,
                      ),
                    )
                    .toList(),
              ),
            ),
          SizedBox(
            height: 2,
            child: busy ? const LinearProgressIndicator(minHeight: 2) : null,
          ),
          const Divider(height: 1),
          Expanded(
            child: s == null
                ? emptyPanel(
                    Icons.folder_open_rounded,
                    '打开你的翻译项目',
                    '选择含 localization 的项目，或接收同事的翻译协作邀请',
                  )
                : LayoutBuilder(
                    builder: (context, constraints) {
                      final side = sidebarWidth
                          .clamp(
                            110.0,
                            (constraints.maxWidth - 500).clamp(110.0, 400.0),
                          )
                          .toDouble();
                      final available = (constraints.maxWidth - side - 16)
                          .clamp(1.0, double.infinity);
                      final minimum = available >= 480 ? 220.0 : available * .3;
                      final listWidth = (available * listFraction)
                          .clamp(minimum, available - minimum)
                          .toDouble();
                      return Row(
                        children: [
                          SizedBox(
                            width: side,
                            child: ColoredBox(
                              color: colors.surfaceContainerLow,
                              child: ListView(
                                padding: const EdgeInsets.only(bottom: 12),
                                children: [
                                  sectionLabel('模块'),
                                  filterItem(
                                    '全部模块',
                                    module.isEmpty,
                                    () => setState(() {
                                      module = '';
                                      page = '';
                                    }),
                                    count: '${s.entries.length}',
                                  ),
                                  ...modules.map(
                                    (m) => filterItem(
                                      m,
                                      module == m,
                                      () => setState(() {
                                        module = m;
                                        page = '';
                                      }),
                                      count:
                                          '${s.entries.keys.where((k) => k.startsWith('$m.')).length}',
                                    ),
                                  ),
                                  sectionLabel('页面'),
                                  filterItem(
                                    '全部页面',
                                    page.isEmpty,
                                    () => setState(() => page = ''),
                                  ),
                                  ...pages.map(
                                    (p) => filterItem(
                                      pageLabel(p),
                                      page == p,
                                      () => setState(() => page = p),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                          resizeHandle(
                            '模块分隔线',
                            (delta) => setState(
                              () => sidebarWidth = (side + delta)
                                  .clamp(
                                    110.0,
                                    (constraints.maxWidth - 500).clamp(
                                      110.0,
                                      400.0,
                                    ),
                                  )
                                  .toDouble(),
                            ),
                          ),
                          SizedBox(
                            width: listWidth,
                            child: Column(
                              children: [
                                Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    10,
                                    8,
                                    10,
                                    8,
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Row(
                                        children: [
                                          const Expanded(
                                            child: Text(
                                              '翻译条目',
                                              style: TextStyle(
                                                fontSize: 13,
                                                fontWeight: FontWeight.w600,
                                              ),
                                            ),
                                          ),
                                          badge('${keys.length} 条'),
                                          const SizedBox(width: 6),
                                          Text(
                                            '单击查看与编辑',
                                            style: TextStyle(
                                              fontSize: 10.5,
                                              color: colors.onSurfaceVariant,
                                            ),
                                          ),
                                        ],
                                      ),
                                      const SizedBox(height: 6),
                                      TextField(
                                        style: const TextStyle(fontSize: 13),
                                        decoration: const InputDecoration(
                                          prefixIcon: Icon(
                                            Icons.search,
                                            size: 17,
                                          ),
                                          hintText: '搜索 Key、中文或英文',
                                          isDense: true,
                                          contentPadding: EdgeInsets.symmetric(
                                            horizontal: 10,
                                            vertical: 8,
                                          ),
                                          border: OutlineInputBorder(),
                                        ),
                                        onChanged: (v) =>
                                            setState(() => query = v),
                                      ),
                                    ],
                                  ),
                                ),
                                const Divider(height: 1),
                                Expanded(
                                  child: keys.isEmpty
                                      ? emptyPanel(
                                          Icons.search_off_rounded,
                                          '没有匹配的翻译',
                                          '试试其他关键词，或切换模块与页面',
                                        )
                                      : ListView.separated(
                                          padding: const EdgeInsets.only(
                                            bottom: 8,
                                          ),
                                          itemCount: keys.length,
                                          separatorBuilder: (_, _) => Divider(
                                            height: 1,
                                            color: colors.outlineVariant
                                                .withValues(alpha: 0.4),
                                          ),
                                          itemBuilder: (c, i) =>
                                              translationTile(keys[i]),
                                        ),
                                ),
                              ],
                            ),
                          ),
                          resizeHandle(
                            '详情分隔线',
                            (delta) => setState(
                              () => listFraction =
                                  ((listWidth + delta) / available).clamp(
                                    minimum / available,
                                    1 - minimum / available,
                                  ),
                            ),
                          ),
                          Expanded(
                            child: entry == null
                                ? emptyPanel(
                                    Icons.article_outlined,
                                    '查看翻译详情',
                                    '从左侧选择条目，查看译文与代码引用',
                                  )
                                : detailsPanel(entry),
                          ),
                        ],
                      );
                    },
                  ),
          ),
          if (output.isNotEmpty)
            Container(
              decoration: BoxDecoration(
                border: Border(top: BorderSide(color: colors.outlineVariant)),
              ),
              child: ExpansionTile(
                dense: true,
                title: const Text('执行结果', style: TextStyle(fontSize: 12)),
                leading: const Icon(Icons.terminal_rounded, size: 18),
                trailing: IconButton(
                  tooltip: '清除结果',
                  icon: const Icon(Icons.close, size: 16),
                  onPressed: () => setState(() => output = ''),
                ),
                children: [
                  SizedBox(
                    height: 100,
                    width: double.infinity,
                    child: SingleChildScrollView(
                      padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                      child: SelectableText(
                        output,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
