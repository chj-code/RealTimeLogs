import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:markdown/markdown.dart' as md;
import '../shared/json_text.dart';
import '../shared/note_actions.dart';
import 'note_store.dart';
import 'note_format.dart';
import 'note_code.dart';

/// Only local attachments are loaded. HTML remains inert, including in pasted logs.
class GithubPreview extends StatefulWidget {
  const GithubPreview({
    super.key,
    required this.text,
    required this.store,
    required this.depth,
    required this.onTask,
    required this.scroll,
  });
  final String text;
  final NoteStore store;
  final int depth;
  final ScrollController scroll;
  final void Function(String, int) onTask;
  @override
  State<GithubPreview> createState() => _GithubPreviewState();
}

class _GithubPreviewState extends State<GithubPreview> {
  late List<md.Node> blocks;
  final json = <String>[];
  final offsets = <md.Node, int>{};
  late Color fg, muted, border, subtle, link;
  late bool dark;
  late TextStyle base;
  @override
  void initState() {
    super.initState();
    parse();
  }

  @override
  void didUpdateWidget(GithubPreview oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.text != widget.text) parse();
  }

  String marker = '';
  void parse() {
    json.clear();
    offsets.clear();
    final text = widget.text;
    marker = '\uE701';
    while (text.contains(marker)) {
      marker += '\uE702';
    }
    // Preserve JSON punctuation in prose without changing fenced or inline code.
    final pieces = StringBuffer();
    var last = 0;
    final codeRanges = RegExp(
      r'^( {0,3})(\x60{3,}|~{3,})[^\n]*\n[\s\S]*?^( {0,3})\2[ \t]*\r?$|(\x60+)[^\n]*?\4',
      multiLine: true,
    ).allMatches(text).toList();
    final code = codeRanges.iterator;
    var more = code.moveNext();
    for (final r in noteJsonRanges(text)) {
      while (more && code.current.end <= r.start) {
        more = code.moveNext();
      }
      if (more && code.current.start < r.end) continue;
      pieces.write(text.substring(last, r.start));
      pieces.write('$marker${json.length}\uE703');
      json.add(r.textInside(text));
      last = r.end;
    }
    pieces.write(text.substring(last));
    try {
      blocks = md.Document(
        encodeHtml: false,
        extensionSet: md.ExtensionSet.gitHubWeb,
      ).parse(pieces.toString());
    } catch (_) {
      blocks = [md.Text(text)];
    }
    final tasks = <md.Element>[];
    void visit(md.Node el) {
      if (el is! md.Element) return;
      if (el.tag == 'input' && el.attributes['type'] == 'checkbox') {
        tasks.add(el);
      }
      el.children?.forEach(visit);
    }

    blocks.forEach(visit);
    var range = 0;
    final source =
        RegExp(
          r'^[ \t>]*(?:[-*+]|\d+[.)])[ \t]+\[[ xX]\](?=\s|$)',
          multiLine: true,
        ).allMatches(text).where((match) {
          while (range < codeRanges.length &&
              codeRanges[range].end <= match.start) {
            range++;
          }
          return range == codeRanges.length ||
              codeRanges[range].start >= match.end;
        }).toList();
    // Only write back when the rendered tasks map unambiguously to source lines.
    if (source.length == tasks.length) {
      for (var i = 0; i < source.length; i++) {
        offsets[tasks[i]] = source[i].end - 2;
      }
    }
  }

  String raw(String s) => s.replaceAllMapped(
    RegExp('$marker([0-9]+)\uE703'),
    (m) => json[int.parse(m[1]!)],
  );
  Iterable<md.Element> elements(md.Element n) =>
      n.children?.whereType<md.Element>() ?? const [];
  InlineSpan inline(md.Node n, TextStyle style) {
    if (n is! md.Element) {
      final spans = <InlineSpan>[];
      n.textContent.splitMapJoin(
        RegExp('$marker([0-9]+)\uE703'),
        onMatch: (m) {
          spans.add(
            jsonTextSpan(
              json[int.parse(m[1]!)],
              dark,
              foldDepth: widget.depth == 0 ? null : widget.depth,
            ),
          );
          return '';
        },
        onNonMatch: (s) {
          spans.add(TextSpan(text: s.replaceAll('\n', ' ')));
          return '';
        },
      );
      return TextSpan(style: style, children: spans);
    }
    final a = n.attributes;
    switch (n.tag) {
      case 'strong':
        style = style.copyWith(fontWeight: FontWeight.w600);
      case 'em':
        style = style.copyWith(fontStyle: FontStyle.italic);
      case 'del':
        style = style.copyWith(decoration: TextDecoration.lineThrough);
      case 'br':
        return const TextSpan(text: '\n');
      case 'code':
        return TextSpan(
          text: ' ${raw(n.textContent)} ',
          style: noteStyle.copyWith(
            fontSize: (style.fontSize ?? 16) * .85,
            color: fg,
            backgroundColor: dark
                ? const Color(0xff30363d)
                : const Color(0xffeff1f3),
          ),
        );
      case 'sup':
        style = style.copyWith(fontSize: 12, color: link);
      case 'input':
        final at = offsets[n];
        return WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: SizedBox(
            width: 22,
            height: 20,
            child: Checkbox(
              value: a.containsKey('checked'),
              onChanged: at == null
                  ? null
                  : (_) => widget.onTask(widget.text, at),
            ),
          ),
        );
      case 'a':
        final url = a['href'] ?? '';
        final uri = Uri.tryParse(url);
        if (uri != null &&
            ['http', 'https'].contains(uri.scheme) &&
            uri.host.isNotEmpty) {
          return WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Tooltip(
              message: url,
              child: InkWell(
                onTap: () => context
                    .getInheritedWidgetOfExactType<NoteActions>()
                    ?.openUrl(uri.toString()),
                onLongPress: () => Clipboard.setData(ClipboardData(text: url)),
                child: Text(
                  raw(n.textContent),
                  style: style.copyWith(
                    color: link,
                    decoration: TextDecoration.underline,
                    decorationColor: link,
                  ),
                ),
              ),
            ),
          );
        }
        style = style.copyWith(color: link);
      case 'img':
        final src = a['src'] ?? '';
        if (RegExp(r'^attachment:[0-9a-f]{64}$').hasMatch(src)) {
          final file = widget.store.image(src.substring(11));
          return WidgetSpan(
            child: InkWell(
              onTap: () => showDialog<void>(
                context: context,
                builder: (c) => Dialog(
                  child: InteractiveViewer(
                    maxScale: 8,
                    child: Image.file(file, fit: BoxFit.contain),
                  ),
                ),
              ),
              child: Image.file(
                file,
                cacheWidth: 1200,
                errorBuilder: (_, _, _) => const Text('图片不可用'),
              ),
            ),
          );
        }
        return TextSpan(
          text: '[图片] $src',
          style: style.copyWith(color: muted),
        );
    }
    return TextSpan(
      style: style,
      children: [
        for (final x in n.children ?? const <md.Node>[]) inline(x, style),
      ],
    );
  }

  Widget table(md.Element node) {
    final rows = [for (final section in elements(node)) ...elements(section)];
    if (rows.isEmpty) return const SizedBox.shrink();
    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      primary: false,
      child: Table(
        defaultColumnWidth: const IntrinsicColumnWidth(),
        border: TableBorder.all(color: border),
        defaultVerticalAlignment: TableCellVerticalAlignment.middle,
        children: [
          for (final (i, row) in rows.indexed)
            TableRow(
              decoration: BoxDecoration(color: i.isOdd ? subtle : null),
              children: [
                for (final cell in elements(row))
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 13,
                      vertical: 6,
                    ),
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: Text.rich(
                      inline(
                        cell,
                        i == 0
                            ? base.copyWith(fontWeight: FontWeight.w600)
                            : base,
                      ),
                      textAlign: switch (cell.attributes['align']) {
                        'center' => TextAlign.center,
                        'right' => TextAlign.right,
                        _ => TextAlign.left,
                      },
                    ),
                  ),
              ],
            ),
        ],
      ),
    );
  }

  Widget block(md.Node n, {TextStyle? style, int level = 0}) {
    final normal = style ?? base;
    if (n is! md.Element) return Text.rich(inline(n, normal));
    final children = n.children ?? const <md.Node>[];
    final attr = n.attributes['class'] ?? '';
    if (RegExp(r'^h[1-6]$').hasMatch(n.tag)) {
      final h = int.parse(n.tag[1]);
      return Container(
        padding: EdgeInsets.only(top: 8, bottom: h < 3 ? 8 : 0),
        decoration: BoxDecoration(
          border: h < 3 ? Border(bottom: BorderSide(color: border)) : null,
        ),
        child: Text.rich(
          inline(
            n,
            base.copyWith(
              fontSize: const [32.0, 24.0, 20.0, 16.0, 14.0, 13.6][h - 1],
              height: 1.25,
              fontWeight: FontWeight.w600,
              color: h == 6 ? muted : fg,
            ),
          ),
        ),
      );
    }
    switch (n.tag) {
      case 'hr':
        return Divider(thickness: 4, color: border);
      case 'table':
        return table(n);
      case 'pre':
        final source = raw(n.textContent).replaceFirst(RegExp(r'\n$'), '');
        final name = (elements(n).firstOrNull?.attributes['class'] ?? '')
            .replaceFirst('language-', '')
            .toLowerCase();
        final lang =
            const {
              'js': 'javascript',
              'ts': 'typescript',
              'py': 'python',
              'sh': 'bash',
              'yml': 'yaml',
              'html': 'xml',
              'cs': 'csharp',
            }[name] ??
            name;
        return Container(
          decoration: BoxDecoration(
            color: subtle,
            borderRadius: BorderRadius.circular(6),
          ),
          padding: const EdgeInsets.fromLTRB(16, 12, 6, 12),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: SingleChildScrollView(
                  primary: false,
                  scrollDirection: Axis.horizontal,
                  child: Text.rich(
                    codeSpan(
                      source,
                      lang,
                      dark,
                      base: noteStyle.copyWith(fontSize: 13.6, color: fg),
                    ),
                  ),
                ),
              ),
              IconButton(
                tooltip: '复制代码',
                visualDensity: VisualDensity.compact,
                onPressed: () => Clipboard.setData(ClipboardData(text: source)),
                icon: const Icon(Icons.copy_outlined, size: 16),
              ),
            ],
          ),
        );
      case 'blockquote':
      case 'div':
      case 'section':
        final alert = attr.startsWith('markdown-alert ');
        final color = alert
            ? switch (attr.split('-').last) {
                'warning' => dark ? Colors.amber : Colors.orange.shade900,
                'important' =>
                  dark ? Colors.deepPurpleAccent.shade100 : Colors.deepPurple,
                'tip' => dark ? Colors.greenAccent : Colors.green.shade800,
                'caution' => dark ? Colors.redAccent.shade100 : Colors.red,
                _ => link,
              }
            : border;
        return Container(
          padding: const EdgeInsets.only(left: 16),
          decoration: BoxDecoration(
            border: Border(left: BorderSide(width: 4, color: color)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final (i, node) in children.indexed)
                Padding(
                  padding: EdgeInsets.only(top: i == 0 ? 0 : 8),
                  child: alert && i == 0
                      ? Text(
                          node.textContent,
                          style: base.copyWith(
                            color: color,
                            fontWeight: FontWeight.w600,
                          ),
                        )
                      : block(
                          node,
                          style: alert ? base : base.copyWith(color: muted),
                          level: level + 1,
                        ),
                ),
            ],
          ),
        );
      case 'ul':
      case 'ol':
        final start = int.tryParse(n.attributes['start'] ?? '1') ?? 1;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (final (i, li) in elements(n).indexed)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (!(li.attributes['class'] ?? '').contains('task-list'))
                      Text(
                        n.tag == 'ol'
                            ? '${start + i}.  '
                            : ['•  ', '◦  ', '▪  '][level % 3],
                        style: normal,
                      ),
                    Expanded(
                      child: block(li, style: normal, level: level + 1),
                    ),
                  ],
                ),
              ),
          ],
        );
      case 'li':
        final parts = <Widget>[], spans = <InlineSpan>[];
        void flush() {
          if (spans.isNotEmpty) {
            parts.add(Text.rich(TextSpan(children: List.of(spans))));
            spans.clear();
          }
        }
        for (final item in children) {
          if (item is md.Element &&
              {
                'p',
                'pre',
                'ul',
                'ol',
                'blockquote',
                'table',
              }.contains(item.tag)) {
            flush();
            parts.add(block(item, style: normal, level: level));
          } else {
            spans.add(inline(item, normal));
          }
        }
        flush();
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: parts,
        );
    }
    return Text.rich(inline(n, normal));
  }

  @override
  Widget build(BuildContext context) {
    dark = Theme.of(context).brightness == Brightness.dark;
    fg = dark ? const Color(0xffe6edf3) : const Color(0xff1f2328);
    muted = dark ? const Color(0xff9198a1) : const Color(0xff59636e);
    subtle = dark ? const Color(0xff151b23) : const Color(0xfff6f8fa);
    border = dark ? const Color(0xff3d444d) : const Color(0xffd1d9e0);
    link = dark ? const Color(0xff4493f8) : const Color(0xff0969da);
    base = TextStyle(fontSize: 16, height: 1.5, color: fg);
    return ColoredBox(
      color: dark ? const Color(0xff0d1117) : Colors.white,
      child: SelectionArea(
        key: ValueKey((widget.text, widget.depth)),
        child: ListView.separated(
          controller: widget.scroll,
          padding: const EdgeInsets.all(20),
          itemCount: blocks.length,
          separatorBuilder: (_, _) => const SizedBox(height: 16),
          itemBuilder: (_, i) => block(blocks[i]),
        ),
      ),
    );
  }
}
