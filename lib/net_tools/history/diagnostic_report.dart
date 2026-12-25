import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../shared/diagnostics/report_book.dart';
import '../../shared/diagnostics/ui/net_ui.dart';
import '../../shared/diagnostics/ui/tool_labels.dart';
import '../../ui/app_toast.dart';
import '../core/net_system.dart';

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

  Future<void> _export(String snapshot, {bool html = false}) async {
    setState(() => _saving = true);
    try {
      final saved = await FilePicker.saveFile(
        dialogTitle: '导出网络诊断报告',
        fileName:
            'network_${DateTime.now().millisecondsSinceEpoch}.${html ? "html" : "txt"}',
        bytes: utf8.encode(snapshot),
        mimeType: html ? 'text/html' : 'text/plain',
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
    return NetVisibleBuilder(
      listenable: book,
      builder: (context) {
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
              label: '导出 HTML',
              icon: Icons.web_outlined,
              primary: false,
              onPressed: _saving || text.isEmpty
                  ? null
                  : () => _export(book.html(), html: true),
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
