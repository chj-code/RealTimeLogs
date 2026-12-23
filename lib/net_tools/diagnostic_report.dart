import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../app_identity.dart';
import '../ui/app_toast.dart';
import 'net_system.dart';
import 'network_history.dart';
import 'net_ui.dart';
import 'tool_labels.dart';

String reportTime(DateTime time) =>
    time.toLocal().toIso8601String().substring(0, 19).replaceFirst('T', ' ');

/// 每个工具只保留本次应用会话的最近一份摘要；导出前可选择章节。
class ReportBook extends ChangeNotifier {
  ReportBook({this.history});
  final NetworkHistory? history;
  final _sections = <String, ({DateTime time, String text})>{};
  final _hidden = <String>{};
  Iterable<String> get titles => _sections.keys;
  bool includes(String title) => !_hidden.contains(title);
  void record(
    String title,
    String text, {
    bool archive = true,
    HistoryRun? run,
    bool finished = true,
    String? detail,
  }) {
    if (text.trim().isEmpty) return;
    if (archive) {
      history?.save(title, detail ?? text.trim(), run: run, finished: finished);
    }
    _sections[title] = (time: DateTime.now(), text: text.trim());
    notifyListeners();
  }

  void include(String title, bool selected) {
    if (selected) {
      _hidden.remove(title);
    } else {
      _hidden.add(title);
    }
    notifyListeners();
  }

  void clear() {
    _sections.clear();
    _hidden.clear();
    notifyListeners();
  }

  String render() {
    final rows = [
      for (final e in _sections.entries)
        if (includes(e.key))
          '【${netToolLabel(e.key)}】  ${reportTime(e.value.time)}\n${e.value.text}',
    ];
    return rows.isEmpty
        ? ''
        : '$appDisplayName · 网络诊断报告\n${Platform.operatingSystem}  ·  本机时间\n\n${rows.join("\n\n")}';
  }
}

class ReportScope extends InheritedWidget {
  const ReportScope({super.key, required this.book, required super.child});
  final ReportBook book;
  static ReportBook? read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ReportScope>()?.book;
  @override
  bool updateShouldNotify(ReportScope oldWidget) => book != oldWidget.book;
}

class DiagnosticReportTool extends StatefulWidget {
  const DiagnosticReportTool({super.key, required this.book});
  final ReportBook book;
  @override
  State<DiagnosticReportTool> createState() => _DiagnosticReportToolState();
}

class _DiagnosticReportToolState extends State<DiagnosticReportTool> {
  bool _loading = false, _saving = false;
  Future<void> _local() async {
    setState(() => _loading = true);
    try {
      final cards = await NetworkInterface.list();
      final gateway = await NetSystem.defaultGateway();
      final dns = await NetSystem.dnsServers();
      if (!mounted) return;
      widget.book.record(
        '本机网络',
        [
          '默认网关  ${gateway ?? "未获取"}',
          'DNS  ${dns.isEmpty ? "未获取" : dns.join(", ")}',
          for (final card in cards)
            '${card.name}  ${card.addresses.map((a) => a.address).join(", ")}',
        ].join('\n'),
      );
    } catch (e) {
      if (mounted) AppToast.show(context, '读取本机网络失败，${errorText(e)}');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _export(String snapshot) async {
    setState(() => _saving = true);
    try {
      final saved = await FilePicker.saveFile(
        dialogTitle: '导出网络诊断报告',
        fileName: 'network_${DateTime.now().millisecondsSinceEpoch}.txt',
        bytes: utf8.encode(snapshot),
        mimeType: 'text/plain',
      );
      if (mounted && saved != null) {
        AppToast.show(context, '已保存到 ${saved.path}');
      }
    } catch (e) {
      if (mounted) AppToast.show(context, '导出失败，${errorText(e)}');
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final book = widget.book;
    return ListenableBuilder(
      listenable: book,
      builder: (context, _) {
        final text = book.render();
        final count = book.titles.where(book.includes).length;
        return NetToolFrame(
          title: '诊断报告',
          status: NetStatus.idle('已选 $count / ${book.titles.length} 项'),
          description:
              '自动汇总本次会话的最近检测结果。勾选要分享的章节，导出前请核对地址、域名和设备信息。查看往期结果请打开「检测历史」，清空报告会保留历史。',
          controls: [
            NetButton(
              label: '汇总本机网络',
              icon: Icons.lan_outlined,
              primary: false,
              busy: _loading,
              onPressed: _loading ? null : _local,
            ),
            NetButton(
              label: '导出 TXT',
              icon: Icons.save_alt,
              busy: _saving,
              onPressed: text.isEmpty || _saving ? null : () => _export(text),
            ),
            NetButton(
              label: '清空报告',
              primary: false,
              onPressed: book.titles.isEmpty || _loading ? null : book.clear,
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (book.titles.isNotEmpty)
                Container(
                  constraints: const BoxConstraints(maxHeight: 116),
                  margin: const EdgeInsets.only(bottom: 10),
                  child: SingleChildScrollView(
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      children: [
                        for (final title in book.titles)
                          FilterChip(
                            label: Text(netToolLabel(title)),
                            selected: book.includes(title),
                            onSelected: (v) => book.include(title, v),
                          ),
                      ],
                    ),
                  ),
                ),
              Expanded(
                child: NetTextBlock(
                  text,
                  lineState: NetLog.line,
                  placeholder: book.titles.isEmpty
                      ? '点击「汇总本机网络」，或先进行 Ping、DNS、HTTP、测速、授时、环境对比等检测。'
                      : '请选择要导出的章节',
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
