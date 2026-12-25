import 'dart:convert';
import 'dart:math' as math;

import 'observations.dart';
import 'trend_data.dart';

typedef HtmlSection = (String, String, List<Observation>);

String networkHtml(List<HtmlSection> sections) {
  String esc(String text) => const HtmlEscape().convert(text);
  final html = StringBuffer(
    '''<!doctype html><html lang="zh-CN"><meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="Content-Security-Policy" content="default-src 'none';style-src 'unsafe-inline'">
<title>网络诊断报告</title>
<style>body{max-width:1060px;margin:2em auto;padding:0 18px;font:15px/1.65 system-ui;color:#203042;background:#f3f6fa}section{background:white;padding:20px;border:1px solid #dbe5ee;border-radius:14px;margin:18px 0;overflow-wrap:anywhere}h2{margin:0;color:#15527d}pre{white-space:pre-wrap;overflow-wrap:anywhere;font:13px/1.6 monospace}summary{cursor:pointer;color:#216daf}svg{width:100%;height:85px;background:#f3f9fd}article{break-inside:avoid;margin:14px 0}table{width:100%;border-collapse:collapse}td,th{text-align:left;border-bottom:1px solid #ddd;padding:6px}small{color:#526881}.bad{color:#b43421}</style>
<h1>网络诊断报告</h1><small>${trendStamp(DateTime.now())} · 本机时间 · 共 ${sections.length} 项</small>''',
  );
  for (final (title, text, rows) in sections) {
    html.write('<section><h2>${esc(title)}</h2>');
    if (rows.isNotEmpty) {
      final stats = SeriesAnalysis(rows);
      html.write(
        '<p>采样 ${rows.length} 条 · 成功率 ${stats.availability} · 失败 ${stats.failures} 次</p><pre>${esc(rates(rows))}\n${esc(diagnosis(stats))}</pre>',
      );
      final objects = <String, List<Observation>>{};
      for (final r in stats.rows) {
        (objects[r.source] ??= []).add(r);
      }
      var charts = 0;
      for (final entry in objects.entries) {
        if (charts >= 24) break;
        for (final key in entry.value.expand((r) => r.metrics.keys).toSet()) {
          if (charts++ >= 24) break;
          final values = entry.value.map((r) => r.metrics[key]).toList();
          final d = Distribution(values.whereType<double>());
          final min = d.sorted.first, max = d.sorted.last;
          html.write(
            '<article><strong>${esc(entry.key)} · ${esc(key)}</strong><br>最低 ${number(min)}　均值 ${number(d.average)}　P95 ${number(d.percentile(95))}　峰值 ${number(max)}',
          );
          if (values.length > 1) {
            final path = StringBuffer();
            bool move = true;
            for (final (i, v) in values.indexed) {
              if (i > 0 &&
                  entry.value[i].segment != entry.value[i - 1].segment) {
                move = true;
              }
              if (v == null) {
                move = true;
                continue;
              }
              final y = max == min ? 40 : 76 - 72 * (v - min) / (max - min);
              path.write(
                '${move ? "M" : "L"}${number(900 * i / math.max(1, values.length - 1))} ${number(y)} ',
              );
              if (move) path.write('l0 0 ');
              move = false;
            }
            html.write(
              '<svg viewBox="0 0 900 80" preserveAspectRatio="none"><path fill="none" stroke="#127eac" stroke-width="3" stroke-linecap="round" d="$path"/></svg>',
            );
          }
          html.write('</article>');
        }
      }
      if (charts >= 24) html.write('<small>单项最多展示 24 张图，按采样顺序绘制。</small>');
      html.write('<table><tr><th>最近采样</th><th>对象</th><th>结果</th></tr>');
      for (final row in stats.rows.reversed.take(50)) {
        html.write(
          '<tr><td>${trendStamp(row.at)}</td><td>${esc(row.source)}</td><td class="${row.abnormal ? "bad" : ""}">${esc(row.status)}</td></tr>',
        );
      }
      html.write('</table>');
    }
    html.write(
      '<details ${rows.isEmpty ? "open" : ""}><summary>检测明细</summary><pre>${esc(text)}</pre></details></section>',
    );
  }
  return '$html</html>';
}
