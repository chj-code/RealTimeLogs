import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../translation/translation_web_view.dart';
import '../ui/shell_theme.dart';
import 'dart_translation_collaboration.dart';

/// Snapshot-only editor. This panel never reads a project or starts Python/Dart.
class DartTranslationCollaborationPage extends StatefulWidget {
  const DartTranslationCollaborationPage({
    super.key,
    required this.collaboration,
    this.prepareReceiver,
  });
  final DartTranslationCollaboration collaboration;
  final Future<List<String>> Function()? prepareReceiver;
  @override
  State<DartTranslationCollaborationPage> createState() =>
      _CollaborationPageState();
}

class _CollaborationPageState extends State<DartTranslationCollaborationPage> {
  int revision = 0;
  List<String> addresses = [];
  DartTranslationCollaboration get session => widget.collaboration;
  @override
  void initState() {
    super.initState();
    session.addListener(changed);
  }

  void changed() {
    if (mounted) setState(() => revision++);
  }

  @override
  void dispose() {
    session.removeListener(changed);
    super.dispose();
  }

  Map<String, dynamic> state() => {
    'revision': revision,
    'mode': 'collaboration',
    'canPrepareReceiver': widget.prepareReceiver != null,
    'receiverAddresses': addresses,
    'root': session.remote?['id'],
    'projectName': session.remote?['name'],
    'branch': session.remote?['branch'] ?? '',
    'entries': session.viewEntries,
    'drafts': session.drafts,
    'changes': {},
    'removed': [],
    'busy': session.submitting,
    'editable': session.editable,
    'connected': session.connected,
    'pendingUpdate': session.pendingRemote != null,
    'retrySubmission': session.outbox != null,
    'retryChanges': session.outbox?['changes'],
    'sessionStatus': session.lastStatus,
    'submitted': session.submitted,
    'dark': Theme.of(context).brightness == Brightness.dark,
    'accent': ThemeStore.hex(Theme.of(context).colorScheme.primary),
  };
  Future<Map<String, dynamic>> action(Map<String, dynamic> request) async {
    final kind = request['action'];
    try {
      if (kind == 'prepareReceiver') {
        addresses = await widget.prepareReceiver!();
        changed();
        return {'state': state()};
      }
      if (kind == 'copyReceiver') {
        await Clipboard.setData(ClipboardData(text: addresses.join('\n')));
        return {};
      }
      if (kind == 'copySource') {
        await Clipboard.setData(
          ClipboardData(text: '${request['file']}:${request['line']}'),
        );
        return {'notice': '已复制主端源码位置'};
      }
      if (kind == 'cancelSearch') return {};
      if (kind == 'references') {
        return {'items': await session.references(request['key'] as String)};
      }
      if (kind == 'sync') {
        await session.sync();
        return {'state': state()};
      }
      if (kind == 'disconnect') {
        await session.disconnect();
        return {'state': state()};
      }
      if (kind == 'discardAll') {
        await session.discardAllDrafts();
        return {'state': state(), 'notice': '已撤销全部本地草稿'};
      }
      if (kind == 'abandonLocalWork') {
        await session.abandonLocalWork();
        return {
          'state': state(),
          'notice': '已归档并清空本地草稿与待确认提交',
        };
      }
      if (request['root'] != session.remote?['id']) {
        throw StateError('协作项目已变化，请重新操作');
      }
      final key = request['key'] as String?;
      switch (kind) {
        case 'draft':
          await session.edit(
            key!,
            Map<String, dynamic>.from(request['values'] as Map),
          );
          return {'persisted': true};
        case 'discard':
          await session.discard(key!);
        case 'rebase':
          await session.rebase(key!);
        case 'save':
          await session.submit((request['keys'] as List).cast<String>());
        default:
          throw StateError('协作面板不支持此操作');
      }
      return {'state': state()};
    } catch (e) {
      return {'error': '$e'};
    }
  }

  @override
  Widget build(BuildContext context) => TranslationWebView(
    assetPath: 'assets/translation/maintenance.html',
    state: state(),
    onAction: action,
  );
}
