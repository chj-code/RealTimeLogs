import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../app_support_paths.dart';
import '../translation/reference_search.dart';
import '../translation/translation_source_opener.dart';
import '../translation/translation_directory_access.dart';
import '../translation/translation_excel.dart';
import '../translation/translation_git_branch.dart';
import '../translation/translation_preferences.dart';
import '../translation/translation_web_view.dart';
import '../ui/shell_theme.dart';
import 'dart_translation_reader.dart';
import 'dart_translation_editor.dart';
import 'dart_translation_collaboration.dart';
import 'dart_translation_merge.dart';
import 'dart_translation_excel.dart';
import '../translation/translation_invite_dialog.dart';
import '../relay/peer_client.dart';

class TranslationMaintenancePage extends StatefulWidget {
  const TranslationMaintenancePage({
    super.key,
    this.accent,
    this.collaboration,
  });
  final DartTranslationCollaboration? collaboration;

  /// 与壳层主题色一致；为空时回退到 Theme.primary。
  final Color? accent;

  @override
  State<TranslationMaintenancePage> createState() =>
      _TranslationMaintenancePageState();
}

class _TranslationMaintenancePageState
    extends State<TranslationMaintenancePage> {
  final reader = DartTranslationReader();
  final editor = DartTranslationEditor();
  final riskReader = DartTranslationReader();
  final access = TranslationDirectoryAccess();
  final settings = AppSupportPaths.file('translation_maintenance.json');
  ReferenceSearch? search;
  ReferenceSearch? unusedRiskSearch;
  Map<String, dynamic> riskEntries = {};
  String? root, sdk;
  String branch = '', python = 'python3';
  String? pendingNotice;
  bool busy = false;
  bool directSync = false;
  int revision = 0;
  int webRevision = 0;
  int riskRevision = 0;
  Map<String, dynamic> entries = {}, changes = {};
  List<String> removed = [];
  Map<String, dynamic>? mergeReview;
  Map<String, dynamic>? excelReview;
  DartTranslationCollaboration? get collaboration => widget.collaboration;

  @override
  void initState() {
    super.initState();
    collaboration?.addListener(collaborationChanged);
    collaboration?.onReferences = referencesForPeer;
    unawaited(restore());
  }

  void collaborationChanged() {
    if (mounted) setState(() {});
  }

  Future<List<Map<String, dynamic>>> referencesForPeer(String key) async {
    if (root == null || !entries.containsKey(key)) return [];
    final worker = ReferenceSearch();
    try {
      return await worker.start(root!, key);
    } finally {
      worker.cancel();
    }
  }

  Future<void> publish() async {
    if (root == null || collaboration == null) return;
    await collaboration!.publish(
      root!,
      root!.replaceAll('\\', '/').split('/').last,
      branch,
      entries,
    );
  }

  Future<void> restore() async {
    final stamp = revision;
    try {
      final previous = await TranslationPreferences().load();
      python = previous['python'] as String? ?? 'python3';
      if (!await settings.exists()) return;
      final data = jsonDecode(await settings.readAsString()) as Map;
      if (!mounted || stamp != revision) return;
      sdk = data['sdk'] as String?;
      final path = data['root'] as String?;
      if (path != null) {
        final restored = await access.restore(path);
        if (mounted && stamp == revision) await load(restored);
      }
    } catch (error) {
      if (mounted) flash('$error');
    }
  }

  void flash(String message) {
    pendingNotice = message;
    if (mounted) setState(() {});
  }

  /// 仅在本页 setState 时抬 revision；build 读状态不自增。
  @override
  void setState(VoidCallback fn) {
    webRevision++;
    super.setState(fn);
  }

  Map<String, dynamic> webState({String? noticeOverride}) {
    final message = noticeOverride ?? pendingNotice;
    // noticeOverride 立即消费；pending 留给本帧 WebView 推送后再清，避免父级 rebuild 误吞。
    if (noticeOverride != null) pendingNotice = null;
    return {
      'revision': webRevision,
      'root': root,
      'sdk': sdk,
      'branch': branch,
      'busy': busy,
      'directSync': directSync,
      'hasLegacyDrafts': editor.hasLegacyDrafts,
      'entries': entries,
      'drafts': editor.drafts,
      'canInvite': collaboration != null,
      'inbox': {
        for (final item
            in collaboration?.inbox.entries ?? <MapEntry<String, dynamic>>[])
          if (item.value['project'] == collaboration?.host?['id'])
            item.key: item.value,
      },
      'peers': collaboration?.peers ?? [],
      'changes': changes,
      'removed': removed,
      'dark': Theme.of(context).brightness == Brightness.dark,
      // 与壳层一致：深色下 Theme.primary 已是提亮强调色。
      'accent': ThemeStore.hex(Theme.of(context).colorScheme.primary),
      if (message != null && message.isNotEmpty) 'notice': message,
    };
  }

  bool _isAutomaticPython(String value) =>
      value == 'python' || value == 'python3' || value.trim().isEmpty;

  bool _looksLikePythonFailure(Object error) {
    final text = '$error';
    return text.contains('Python') ||
        text.contains('python') ||
        text.contains('未找到可运行的 Python');
  }

  /// Retries once after clearing a broken explicit interpreter preference.
  Future<T> _withPythonFallback<T>(
    Future<T> Function() run, {
    String? project,
  }) async {
    try {
      return await run();
    } catch (error) {
      if (!_looksLikePythonFailure(error) || _isAutomaticPython(python)) {
        rethrow;
      }
      final previous = python;
      python = 'python3';
      await TranslationPreferences().save(
        project ?? root,
        false,
        python: python,
      );
      flash('已配置的 Python「$previous」不可用，已改回自动探测并重试');
      return await run();
    }
  }

  Future<void> load(String path) async {
    if (!mounted) return;
    final stamp = ++revision;
    riskRevision++;
    riskReader.cancel();
    unusedRiskSearch?.cancel();
    riskEntries = {};
    search?.cancel();
    setState(() {
      busy = true;
      directSync = false;
      pendingNotice = null;
    });
    try {
      final data = await _withPythonFallback(
        () => reader.read(path, sdk: sdk, python: python),
        project: path,
      );
      final git = await TranslationGitBranch.read(path);
      if (!mounted || stamp != revision) return;
      await editor.load(path, branch: git.branch);
      if (!mounted || stamp != revision) return;
      final next = Map<String, dynamic>.from(data['entries'] as Map);
      final sameProject =
          root == path && branch == git.branch && entries.isNotEmpty;
      final diff = <String, String>{};
      if (sameProject) {
        for (final item in next.entries) {
          if (!entries.containsKey(item.key)) {
            diff[item.key] = '新增';
            continue;
          }
          final old = entries[item.key] as Map, value = item.value as Map;
          if (old['zh'] != value['zh'] ||
              old['en'] != value['en'] ||
              old['mode'] != value['mode'] ||
              jsonEncode(old['plural']) != jsonEncode(value['plural']) ||
              jsonEncode(old['templates']) != jsonEncode(value['templates']) ||
              old['countParameter'] != value['countParameter'] ||
              jsonEncode(old['parameterNames']) !=
                  jsonEncode(value['parameterNames'])) {
            diff[item.key] = '修改';
          }
        }
      }
      setState(() {
        removed = sameProject
            ? entries.keys.where((key) => !next.containsKey(key)).toList()
            : [];
        root = path;
        entries = next;
        changes = diff;
        branch = git.branch;
        pendingNotice = [
          if (git.error != null) git.error!,
          if (editor.notice != null) editor.notice!,
        ].join('\n');
      });
      await publish();
      await settings.parent.create(recursive: true);
      await settings.writeAsString(
        jsonEncode({'root': path, 'sdk': sdk}),
        flush: true,
      );
    } catch (error) {
      if (mounted && stamp == revision) flash('读取失败：$error');
    } finally {
      if (mounted && stamp == revision) setState(() => busy = false);
    }
  }

  Future<Map<String, dynamic>> action(Map<String, dynamic> request) async {
    final kind = request['action'];
    if ([
      'invite',
      'mergePreview',
      'mergeApply',
      'mergeReject',
    ].contains(kind)) {
      if (busy) return {'error': '正在读取或保存，请稍候'};
      try {
        if (kind != 'invite') setState(() => busy = true);
        try {
          return await collaborationAction(request);
        } finally {
          if (mounted && kind != 'invite') setState(() => busy = false);
        }
      } catch (e) {
        return {'error': '$e'};
      }
    }
    if (kind == 'cancelRisk') {
      riskRevision++;
      riskReader.cancel();
      unusedRiskSearch?.cancel();
      return {'cancelled': true};
    }
    if (kind == 'risks') {
      if (root == null) return {'error': '请先选择项目'};
      final stamp = ++riskRevision;
      final checkedRoot = root!;
      final selected = (request['kinds'] as List?)?.whereType<String>().toSet();
      final checkUnused = selected?.contains('unused_translation') ?? false;
      unusedRiskSearch?.cancel();
      try {
        final onlyUnused = checkUnused && selected!.length == 1;
        final report = await _withPythonFallback(
          () => riskReader.read(
            checkedRoot,
            sdk: sdk,
            python: python,
            risks: !onlyUnused,
          ),
        );
        if (!mounted || stamp != riskRevision || root != checkedRoot) {
          return {'cancelled': true};
        }
        if (checkUnused) {
          // Always read current Dart resources, including newly added translations.
          final resources = onlyUnused
              ? report
              : await _withPythonFallback(
                  () => riskReader.read(
                    checkedRoot,
                    sdk: sdk,
                    python: python,
                  ),
                );
          if (!mounted || stamp != riskRevision || root != checkedRoot) {
            return {'cancelled': true};
          }
          final current = Map<String, dynamic>.from(
            resources['entries'] as Map,
          );
          final worker = ReferenceSearch();
          unusedRiskSearch = worker;
          final unused = await worker.startUnused(checkedRoot, current);
          if (!mounted || stamp != riskRevision || root != checkedRoot) {
            return {'cancelled': true};
          }
          if (worker.wasCancelled) return {'cancelled': true};
          riskEntries = current;
          report['entries'] = current;
          report['resourceCount'] = current.length;
          final risks = List<dynamic>.from(report['risks'] as List? ?? []);
          for (final row in unused) {
            final key = row['key'] as String;
            final entry = Map<String, dynamic>.from(current[key] as Map);
            final module = key.split('.').first;
            final scope = {'debug', 'unused', 'logs'}.contains(module)
                ? module
                : entry['fixedChinese'] == true
                ? 'logs'
                : 'business';
            risks.add({
              'kind': 'unused_translation',
              'scope': scope,
              'members': [
                {
                  'key': key,
                  ...entry,
                  ...Map<String, dynamic>.from(entry['source'] as Map? ?? {}),
                },
              ],
              'message':
                  'lib / test 中未找到静态引用（已排除注释及翻译定义）。别名、动态调用或外部工程引用仍需人工核对，不代表可直接删除。',
            });
          }
          report['risks'] = risks;
        }
        if (selected != null) {
          report['risks'] = (report['risks'] as List? ?? [])
              .where((item) => item is Map && selected.contains(item['kind']))
              .toList();
        }
        return report;
      } catch (error) {
        if (!mounted || stamp != riskRevision || root != checkedRoot) {
          return {'cancelled': true};
        }
        return {'error': '风险检测失败：$error'};
      }
    }
    if (kind == 'openSource') {
      if (root == null || request['root'] != root) {
        return {'error': '项目已改变，请刷新后重试'};
      }
      try {
        await TranslationSourceOpener.open(
          root!,
          request['file'] as String,
          request['line'] as int,
          request['editor'] as String,
        );
        return {};
      } catch (error) {
        return {'error': '无法打开源码：$error'};
      }
    }
    if (kind == 'references') {
      search?.cancel();
      final key = request['key'] as String?;
      if (root == null ||
          key == null ||
          (!entries.containsKey(key) && !riskEntries.containsKey(key))) {
        return {'items': []};
      }
      final worker = ReferenceSearch();
      search = worker;
      try {
        final found = await worker.start(root!, key);
        if (worker.wasCancelled) {
          return {'cancelled': true, 'items': []};
        }
        return {'items': found};
      } catch (error) {
        if (worker.wasCancelled) {
          return {'cancelled': true, 'items': []};
        }
        return {'error': '$error'};
      }
    }
    if (kind == 'cancelSearch') {
      search?.cancel();
      return {'cancelled': true};
    }
    if (busy) return {'error': '正在读取或保存，请稍候'};
    if (['excel', 'excelImport', 'excelApply'].contains(kind)) {
      if (root == null || request['root'] != root) {
        return {'error': '项目已切换，请重新操作'};
      }
      setState(() => busy = true);
      Map<String, dynamic> result;
      try {
        result = await excelAction(request);
      } catch (error) {
        result = {'error': '$error'};
      } finally {
        if (mounted) setState(() => busy = false);
      }
      return {
        ...result,
        'state': webState(noticeOverride: result['notice'] as String?),
      };
    }
    if ([
      'draft',
      'discard',
      'discardAll',
      'discardOrphans',
      'restoreLegacy',
      'rebase',
      'save',
      'syncCode',
      'autoSync',
      'directSync',
    ].contains(kind)) {
      if (root == null || request['root'] != root) {
        return {'error': '项目已切换，请重新操作'};
      }
      if (request['branch'] != branch) return {'error': '分支已切换，请刷新后再操作'};
      final key = request['key'] as String?;
      try {
        if (kind == 'restoreLegacy') {
          if (directSync) return {'error': '请先关闭直接同步到代码，再恢复旧版草稿'};
          setState(() => busy = true);
          late final int count;
          try {
            final git = await TranslationGitBranch.read(root!);
            if (git.error != null || git.branch != branch) {
              return {'error': '分支状态已改变或无法确认，请刷新后再恢复'};
            }
            count = await editor.restoreLegacy(entries);
          } finally {
            if (mounted) setState(() => busy = false);
          }
          return {
            'state': webState(
              noticeOverride:
                  '已恢复 $count 条为未保存草稿；已有草稿、已移除或格式无效的词条已跳过，原始旧版记录仍保留。',
            ),
          };
        }
        if (kind == 'directSync') {
          setState(() => directSync = request['enabled'] == true);
          return {'state': webState()};
        }
        if (kind == 'discardAll') {
          setState(() => busy = true);
          try {
            await editor.discardAll();
          } finally {
            if (mounted) setState(() => busy = false);
          }
          return {'state': webState(noticeOverride: '已撤销全部未同步修改，代码未回退')};
        }
        if (kind == 'draft') {
          if (!entries.containsKey(key)) return {'error': '翻译已移除，请刷新'};
          editor.drafts[key!] = {
            'base': editor.drafts[key]?['base'] ?? entries[key],
            'values': Map<String, dynamic>.from(request['values'] as Map),
            'saved': false,
          };
          await editor.persist();
          return {'persisted': true};
        }
        if (kind == 'discard' || kind == 'rebase') {
          if (kind == 'discard') editor.drafts.remove(key);
          if (kind == 'rebase') {
            if (!entries.containsKey(key) || !editor.drafts.containsKey(key)) {
              return {'error': '条目已移除，不能覆盖，请保留草稿并人工处理'};
            }
            editor.drafts[key]['base'] = entries[key];
            editor.drafts[key]['saved'] = false;
          }
          await editor.persist();
          setState(() {});
          return {'state': webState()};
        }
        if (kind == 'discardOrphans') {
          final orphans = editor.drafts.keys
              .where((k) => !entries.containsKey(k))
              .toList();
          for (final orphan in orphans) {
            editor.drafts.remove(orphan);
          }
          await editor.persist();
          setState(() {});
          return {
            'state': webState(
              noticeOverride: orphans.isEmpty
                  ? '没有失效草稿'
                  : '已丢弃 ${orphans.length} 条失效草稿',
            ),
          };
        }
        final keys = (request['keys'] as List).cast<String>();
        if (keys.isEmpty || keys.any((k) => !editor.drafts.containsKey(k))) {
          return {'error': '没有对应草稿'};
        }
        final orphanKeys = keys.where((k) => !entries.containsKey(k)).toList();
        final activeKeys = keys.where((k) => entries.containsKey(k)).toList();
        if (activeKeys.isEmpty) {
          return {
            'error': '所选草稿对应的翻译已移除，请在「失效草稿」中丢弃后重试',
          };
        }
        if (kind == 'save') {
          setState(() => busy = true);
          try {
            await editor.saveDrafts(activeKeys, entries);
          } finally {
            if (mounted) setState(() => busy = false);
          }
          final skipped = orphanKeys.isEmpty
              ? ''
              : '；已跳过 ${orphanKeys.length} 条失效草稿';
          final notice = directSync
              ? '已保存到桌面端，将自动同步到代码$skipped'
              : '已保存到桌面端，待同步修改到代码$skipped';
          return {'state': webState(noticeOverride: notice)};
        }
        if (kind == 'autoSync' && !directSync) {
          return {'error': '直接同步到代码已关闭，修改保留在草稿'};
        }
        if (kind == 'autoSync' || kind == 'syncCode') {
          if (kind == 'syncCode' && directSync) {
            return {'error': '直接同步已开启：请点击保存，确认后会自动写入代码'};
          }
          if (activeKeys.any((key) => editor.drafts[key]['saved'] != true)) {
            return {'error': '请先保存修改，再同步修改到代码'};
          }
        }
        final git = await TranslationGitBranch.read(root!);
        if (git.branch != branch) return {'error': '分支已切换，请刷新后再同步'};
        for (final key in activeKeys) {
          validateTranslationValues(
            entries[key] as Map,
            editor.drafts[key]['values'] as Map,
          );
        }
        riskRevision++;
        riskReader.cancel();
        unusedRiskSearch?.cancel();
        search?.cancel();
        setState(() => busy = true);
        try {
          // Direct auto-sync skips both full-project extracts (uses in-memory
          // baseline + AST patch only). Manual sync keeps post-write verify.
          final fast = kind == 'autoSync';
          final result = await _withPythonFallback(
            () => editor.save(
              activeKeys,
              python: python,
              sdk: sdk,
              baselineEntries: fast ? entries : null,
              verify: !fast,
            ),
          );
          for (final key in activeKeys) {
            editor.drafts.remove(key);
          }
          String notice = orphanKeys.isEmpty
              ? '已同步到 Dart 源码'
              : '已同步到 Dart 源码；已跳过 ${orphanKeys.length} 条失效草稿';
          try {
            await editor.persist();
          } catch (error) {
            notice = '源码已保存，但本地草稿清理失败：$error；刷新后核对';
          }
          if (mounted) {
            setState(() {
              entries = Map<String, dynamic>.from(result['entries'] as Map);
              changes = {};
              removed = [];
              riskEntries = {};
            });
          }
          try {
            await publish();
            await markWritten();
          } catch (e) {
            notice += '；协作状态同步失败：$e';
          }
          if (mounted) setState(() => busy = false);
          return {'state': webState(noticeOverride: notice)};
        } finally {
          if (mounted) setState(() => busy = false);
        }
      } catch (error) {
        return {'error': '$error；本地草稿保留，可刷新核对后重试'};
      }
    }
    if (kind == 'choose') {
      final path = await access.pick(initialPath: root);
      if (path != null && mounted) await load(path);
      return {'state': webState()};
    }
    if (kind == 'refresh' && root != null) {
      await load(root!);
      return {'state': webState()};
    }
    if ((kind == 'excel' || kind == 'json') && entries.isNotEmpty) {
      try {
        final data = {
          for (final item in entries.entries)
            item.key: Map<String, dynamic>.from(item.value as Map),
        };
        final bytes = kind == 'excel'
            ? await TranslationExcel.buildKeyZhEn(data, python: python)
            : Uint8List.fromList(
                utf8.encode(
                  const JsonEncoder.withIndent('  ').convert({
                    'format': 2,
                    'source': 'dart',
                    'entries': entries,
                  }),
                ),
              );
        final saved = await FilePicker.saveFile(
          dialogTitle: '导出 Dart 翻译（只读）',
          fileName: kind == 'excel'
              ? 'dart_translations.xlsx'
              : 'dart_translations.json',
          bytes: bytes,
          mimeType: kind == 'excel'
              ? 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
              : 'application/json',
        );
        return {
          'state': webState(noticeOverride: saved == null ? '已取消导出' : '导出成功'),
        };
      } catch (error) {
        return {'error': '导出失败：$error'};
      }
    }
    return {'state': webState()};
  }

  Future<Map<String, dynamic>> excelAction(Map<String, dynamic> request) async {
    final kind = request['action'];
    if (kind == 'excel') {
      final modules = (request['modules'] as List).cast<String>().toSet();
      final sheets = translationExcelSheets(
        entries,
        editor.drafts,
        modules,
        split: request['split'] == true,
      );
      if (sheets.isEmpty) throw StateError('请至少选择一个有内容的模块');
      final bytes = await TranslationExcel.buildWorkbook(
        sheets,
        python: python,
      );
      final saved = await FilePicker.saveFile(
        dialogTitle: '导出翻译 Excel',
        fileName: 'dart_translations.xlsx',
        bytes: bytes,
        mimeType:
            'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet',
      );
      return {'notice': saved == null ? '已取消导出' : '导出成功'};
    }
    final git = await TranslationGitBranch.read(root!);
    if (git.branch != branch) throw StateError('代码分支已切换，请先刷新项目');
    if (kind == 'excelImport') {
      excelReview = null;
      final selected = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['xlsx'],
      );
      if (selected.isEmpty) return {'notice': '已取消导入'};
      final file = selected.single;
      if (file.path == null) throw StateError('无法读取所选 Excel 文件');
      final input = File(file.path!);
      if (await input.length() > 20 * 1024 * 1024) {
        throw StateError('Excel 文件不能超过 20 MB');
      }
      final bytes = await input.readAsBytes();
      final rows = await TranslationExcel.readWorkbook(bytes, python: python);
      final current = await reader.read(root!, python: python, sdk: sdk);
      final disk = Map<String, dynamic>.from(current['entries'] as Map);
      final differences = translationExcelChanges(rows, disk, editor.drafts);
      excelReview = {
        'root': root,
        'branch': branch,
        'disk': translationCopy(disk),
        'drafts': translationCopy(editor.drafts),
        'rows': differences,
      };
      return {'rows': differences, 'total': rows.length};
    }
    final review = excelReview;
    if (review == null ||
        review['root'] != root ||
        review['branch'] != branch) {
      throw StateError('请重新导入并查看差异');
    }
    final current = await reader.read(root!, python: python, sdk: sdk);
    final keys = (request['keys'] as List).cast<String>().toSet();
    final next = translationExcelDrafts(
      review,
      current['entries'] as Map,
      editor.drafts,
      keys,
    );
    final before = editor.drafts;
    editor.drafts = next;
    try {
      await editor.persist();
    } catch (_) {
      editor.drafts = before;
      rethrow;
    }
    excelReview = null;
    entries = Map<String, dynamic>.from(current['entries'] as Map);
    return {'notice': '已同步 ${keys.length} 条到桌面端草稿，尚未修改代码；请先“保存全部”，再“同步修改到代码”'};
  }

  Future<Map<String, dynamic>> collaborationAction(
    Map<String, dynamic> request,
  ) async {
    final session = collaboration;
    if (session == null || root == null) throw StateError('请先读取翻译项目');
    final kind = request['action'];
    if (kind == 'invite') {
      final invitation = await showDialog<TranslationInvitation>(
        context: context,
        builder: (_) =>
            TranslationInviteDialog(initialTarget: PeerTargetStore.load()),
      );
      if (invitation == null) return {};
      PeerTargetStore.save(invitation.target.display);
      await publish();
      await session.invite(
        invitation.target.host,
        invitation.target.port,
        editable: invitation.editable,
      );
      return {'notice': '邀请已接受，对方已进入翻译协作面板'};
    }
    final currentBranch = await TranslationGitBranch.read(root!);
    if (currentBranch.branch != branch) {
      throw StateError('代码分支已切换，请先刷新翻译项目，再处理提交');
    }
    final id = request['id'] as String;
    final submission = session.inbox[id];
    if (submission == null ||
        submission['project'] != session.host?['id'] ||
        submission['status'] != 'pending') {
      throw StateError('提交已处理或不属于当前项目');
    }
    if (kind == 'mergeReject') {
      await session.markSubmission(id, 'rejected');
      return {'state': webState()};
    }
    if (kind == 'mergePreview') {
      final current = await reader.read(root!, sdk: sdk, python: python);
      final disk = Map<String, dynamic>.from(current['entries'] as Map);
      mergeReview = {
        'id': id,
        'root': root,
        'branch': branch,
        'disk': translationCopy(disk),
        'drafts': translationCopy(editor.drafts),
      };
      final rows = translationMergeRows(
        submission['changes'] as Map,
        disk,
        editor.drafts,
      );
      return {'rows': rows, 'sender': submission['sender']};
    }
    final review = mergeReview;
    if (review == null ||
        review['id'] != id ||
        review['root'] != root ||
        review['branch'] != branch) {
      throw StateError('请重新查看提交差异');
    }
    final current = await reader.read(root!, sdk: sdk, python: python);
    if (!translationEqual(current['entries'], review['disk']) ||
        !translationEqual(editor.drafts, review['drafts'])) {
      throw StateError('原文或本地草稿已改变，请重新查看提交差异');
    }
    final selected = (request['keys'] as List).cast<String>();
    final before = translationCopy(editor.drafts);
    final accepted = <String, dynamic>{};
    for (final key in selected) {
      final change = submission['changes'][key];
      final entry = current['entries'][key];
      if (change == null || entry == null) throw StateError('翻译已删除，不能合入：$key');
      validateTranslationValues(entry as Map, change['values'] as Map);
      editor.drafts[key] = {
        'base': translationCopy(entry),
        'values': translationCopy(change['values'] as Map),
      };
      accepted[key] = translationCopy(change['values'] as Map);
    }
    try {
      await editor.persist();
    } catch (_) {
      editor.drafts = before;
      rethrow;
    }
    submission['acceptedValues'] = accepted;
    await session.markSubmission(id, selected.isEmpty ? 'rejected' : 'merged');
    mergeReview = null;
    setState(
      () => entries = Map<String, dynamic>.from(current['entries'] as Map),
    );
    return {'state': webState(noticeOverride: '已合入本地草稿，尚未写入源码；请先保存，再同步修改到代码')};
  }

  Future<void> markWritten() async {
    final session = collaboration;
    if (session == null) return;
    for (final item in session.inbox.entries.toList()) {
      final submission = item.value as Map;
      if (submission['project'] != session.host?['id'] ||
          submission['status'] != 'merged') {
        continue;
      }
      final values = submission['acceptedValues'] as Map? ?? {};
      if (values.isNotEmpty &&
          values.entries.every(
            (e) =>
                entries[e.key] != null &&
                translationEqual(
                  translationValues(entries[e.key] as Map),
                  e.value,
                ),
          )) {
        await session.markSubmission(item.key, 'written');
      }
    }
  }

  @override
  void dispose() {
    collaboration?.removeListener(collaborationChanged);
    collaboration?.onReferences = null;
    revision++;
    reader.cancel();
    riskReader.cancel();
    unusedRiskSearch?.cancel();
    search?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = webState();
    if (state.containsKey('notice')) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) pendingNotice = null;
      });
    }
    return TranslationWebView(
      assetPath: 'assets/translation/maintenance.html',
      state: state,
      onAction: action,
    );
  }
}
