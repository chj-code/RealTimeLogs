import 'dart:io';

import 'package:flutter/widgets.dart';

import '../../core/app_identity.dart';
import 'network_history.dart';
import 'observations.dart';
import 'report_html.dart';
import 'trend_data.dart';
import 'ui/tool_labels.dart';

/// 两个顶栏页签共享同一份报告和历史，MQTT 分析结果仍可在网络工具中查看。
class NetworkReports {
  NetworkReports({NetworkHistory? history})
    : history = history ?? NetworkHistory();
  final NetworkHistory history;
  late final book = ReportBook(history: history);

  void dispose() {
    book.dispose();
    history.dispose();
  }
}

String reportTime(DateTime time) =>
    time.toLocal().toIso8601String().substring(0, 19).replaceFirst('T', ' ');

/// 每个工具只保留本次应用会话的最近一份摘要；导出前可选择章节。
class ReportBook extends ChangeNotifier {
  ReportBook({this.history});
  final NetworkHistory? history;
  final _sections = <String, ({DateTime time, String text})>{};
  final _data = <String, List<Observation>>{};
  String html() => networkHtml([
    for (final e in _sections.entries)
      if (includes(e.key))
        (
          '${netToolLabel(e.key)} · ${reportTime(e.value.time)}',
          e.value.text,
          _data[e.key] ?? const <Observation>[],
        ),
  ]);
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
    List<TrendPoint> Function()? trends,
    List<Observation> Function()? observations,
  }) {
    if (text.trim().isEmpty) return;
    // 持续监测期间只在历史检查点复制样本，避免每一轮重复转换整个日志。
    List<Observation> snapshot() {
      final rows = observations == null
          ? const <Observation>[]
          : List<Observation>.unmodifiable(observations());
      _data[title] = rows;
      return rows;
    }

    final frozen = finished || !archive || history == null ? snapshot() : null;
    if (archive) {
      history?.save(
        title,
        detail ?? text.trim(),
        run: run,
        finished: finished,
        trends: trends,
        observations: () => frozen ?? snapshot(),
      );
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
    _data.clear();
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
