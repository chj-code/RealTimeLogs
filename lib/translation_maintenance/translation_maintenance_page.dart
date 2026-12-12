import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../app_support_paths.dart';
import '../translation/reference_search.dart';
import '../translation/translation_directory_access.dart';
import '../translation/translation_excel.dart';
import '../translation/translation_git_branch.dart';
import '../translation/translation_preferences.dart';
import '../translation/translation_web_view.dart';
import '../ui/shell_theme.dart';
import 'dart_translation_reader.dart';

class TranslationMaintenancePage extends StatefulWidget {
  const TranslationMaintenancePage({super.key, this.accent});

  /// 与壳层主题色一致；为空时回退到 Theme.primary。
  final Color? accent;

  @override
  State<TranslationMaintenancePage> createState() =>
      _TranslationMaintenancePageState();
}

class _TranslationMaintenancePageState
    extends State<TranslationMaintenancePage> {
  final reader = DartTranslationReader();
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
  int revision = 0;
  int webRevision = 0;
  int riskRevision = 0;
  Map<String, dynamic> entries = {}, changes = {};
  List<String> removed = [];

  @override
  void initState() {
    super.initState();
    unawaited(restore());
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
      'entries': entries,
      'changes': changes,
      'removed': removed,
      'dark': Theme.of(context).brightness == Brightness.dark,
      // 与壳层一致：深色下 Theme.primary 已是提亮强调色。
      'accent': ThemeStore.hex(Theme.of(context).colorScheme.primary),
      if (message != null && message.isNotEmpty) 'notice': message,
    };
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
      pendingNotice = null;
    });
    try {
      final data = await reader.read(path, sdk: sdk, python: python);
      final git = await TranslationGitBranch.read(path);
      if (!mounted || stamp != revision) return;
      final next = Map<String, dynamic>.from(data['entries'] as Map);
      final sameProject = root == path && entries.isNotEmpty;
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
        if (git.error != null) pendingNotice = git.error;
      });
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
    if (kind == 'cancelRisk') {
      riskRevision++;
      riskReader.cancel();
      unusedRiskSearch?.cancel();
      return {};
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
        final report = await riskReader.read(
          checkedRoot,
          sdk: sdk,
          python: python,
          risks: !onlyUnused,
        );
        if (!mounted || stamp != riskRevision || root != checkedRoot) return {};
        if (checkUnused) {
          // Always read current Dart resources, including newly added translations.
          final resources = onlyUnused
              ? report
              : await riskReader.read(checkedRoot, sdk: sdk, python: python);
          if (!mounted || stamp != riskRevision || root != checkedRoot) {
            return {};
          }
          final current = Map<String, dynamic>.from(
            resources['entries'] as Map,
          );
          final worker = ReferenceSearch();
          unusedRiskSearch = worker;
          final unused = await worker.startUnused(checkedRoot, current);
          if (!mounted || stamp != riskRevision || root != checkedRoot) {
            return {};
          }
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
        if (!mounted || stamp != riskRevision || root != checkedRoot) return {};
        return {'error': '风险检测失败：$error'};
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
        final found = await worker.start(root!, key, null);
        return {'items': found};
      } catch (error) {
        return {'error': '$error'};
      }
    }
    if (kind == 'cancelSearch') {
      search?.cancel();
      return {};
    }
    if (busy) return {'state': webState()};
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

  @override
  void dispose() {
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
