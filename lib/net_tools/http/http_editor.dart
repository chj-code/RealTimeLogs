import 'dart:convert';

import 'package:flutter/material.dart';

import '../../shared/diagnostics/ui/net_ui.dart';
import 'http_request.dart';

/// 两种 HTTP 检测复用同一个编辑流程。每个模式持有独立的输入和结果，
/// 切换时只把当前请求带到空表单，不联动正在运行的任务。
class HttpProbeInput {
  final url = TextEditingController();
  String method = 'GET';
  ProbeRequest? imported;

  ProbeRequest get request =>
      imported ?? ProbeRequest(url.text, method: method);

  void apply(ProbeRequest value) {
    imported = value;
    method = value.method;
    url.text = value.uri.toString();
  }

  void fillFrom(HttpProbeInput source) {
    if (url.text.isNotEmpty ||
        imported != null ||
        source.url.text.trim().isEmpty) {
      return;
    }
    imported = source.imported;
    method = source.method;
    url.text = source.url.text;
  }

  void clear() {
    imported = null;
    method = 'GET';
    url.clear();
  }

  void dispose() => url.dispose();

  Future<ProbeRequest?> edit(
    BuildContext context,
    CurlParser? parseCurl, {
    Map? fromLog,
    bool fullTrace = false,
  }) {
    final initial = fromLog != null
        ? RequestDraft.fromMap(fromLog)
        : RequestDraft(
            url.text,
            method,
            imported?.headerText ?? '',
            imported?.body ?? '',
            [],
          );
    return showDialog<ProbeRequest>(
      context: context,
      builder: (_) => HttpEditor(
        initial: initial,
        parseCurl: parseCurl,
        follow: fromLog == null && imported?.follow == true,
        fullTrace: fullTrace,
      ),
    );
  }

  List<Widget> controls({
    required bool busy,
    required VoidCallback run,
    required VoidCallback edit,
    required VoidCallback remove,
    required ValueChanged<String> changeMethod,
  }) => [
    NetField(
      enabled: !busy && imported == null,
      controller: url,
      label: 'URL',
      hint: '示例：https://www.example.com/',
      width: 340,
      onSubmitted: (_) => run(),
    ),
    NetDropdown<String>(
      label: '方法',
      value: method,
      width: 100,
      items: {
        for (final m
            in imported == null ? const ['GET', 'HEAD'] : ProbeRequest.methods)
          m: m,
      },
      onChanged: busy || imported != null ? null : changeMethod,
    ),
    NetButton(
      label: imported == null ? '导入接口' : '编辑接口',
      icon: Icons.input,
      primary: false,
      onPressed: busy ? null : edit,
    ),
    if (imported != null)
      NetButton(label: '移除接口', primary: false, onPressed: busy ? null : remove),
  ];
}

class HttpEditor extends StatefulWidget {
  const HttpEditor({
    super.key,
    required this.initial,
    this.parseCurl,
    this.follow = false,
    this.fullTrace = false,
  });
  final RequestDraft initial;
  final CurlParser? parseCurl;
  final bool follow;
  final bool fullTrace;
  @override
  State<HttpEditor> createState() => _HttpEditorState();
}

class _HttpEditorState extends State<HttpEditor> {
  final _paste = TextEditingController(),
      _url = TextEditingController(),
      _headers = TextEditingController(),
      _body = TextEditingController();
  late String _method;
  late List<String> _notes;
  late bool _follow = widget.follow;
  bool _reading = false;
  String? _error;
  bool get _safe => _method == 'GET' || _method == 'HEAD';
  @override
  void initState() {
    super.initState();
    _fill(widget.initial);
  }

  void _fill(RequestDraft draft) {
    _method = draft.method;
    _url.text = draft.url;
    _headers.text = draft.headers;
    _body.text = draft.body;
    _notes = draft.notes;
    _error = null;
  }

  @override
  void dispose() {
    for (final c in [_paste, _url, _headers, _body]) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _read() async {
    if (_reading) return;
    final input = _paste.text.trim();
    setState(() => _reading = true);
    try {
      final RequestDraft draft;
      if (RegExp(r'^curl(?:\.exe)?\s', caseSensitive: false).hasMatch(input)) {
        final parse = widget.parseCurl;
        if (parse == null) {
          throw const FormatException('日志分析器尚未就绪，请使用 JSON 或手动填写');
        }
        draft = RequestDraft.fromMap(await parse(input));
      } else if (input.startsWith('{')) {
        draft = RequestDraft.fromMap(jsonDecode(input) as Map);
      } else if (RegExp('^https?://', caseSensitive: false).hasMatch(input)) {
        draft = RequestDraft(input, 'GET', '', '', []);
      } else {
        throw const FormatException('请粘贴 cURL、完整网址或包含 url 的 JSON 对象');
      }
      if (!mounted) return;
      setState(() {
        _fill(draft);
        _follow = false;
        _paste.clear();
      });
    } on FormatException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } catch (_) {
      if (mounted) setState(() => _error = '无法解析，请检查输入格式');
    } finally {
      if (mounted) setState(() => _reading = false);
    }
  }

  void _apply() {
    try {
      if (_paste.text.trim().isNotEmpty) {
        throw const FormatException('请先点击「解析」或清空粘贴框');
      }
      Navigator.pop(
        context,
        ProbeRequest(
          _url.text,
          method: _method,
          headers: _headers.text,
          body: _body.text,
          follow: _follow,
        ),
      );
    } on FormatException catch (e) {
      setState(() => _error = e.message);
    }
  }

  Widget field(
    TextEditingController controller,
    String label,
    String hint, {
    int lines = 1,
  }) => TextField(
    controller: controller,
    enabled: !_reading,
    autofocus: controller == _paste,
    minLines: lines,
    maxLines: lines == 1 ? 1 : 6,
    style: const TextStyle(fontSize: 13),
    decoration: InputDecoration(
      labelText: label,
      hintText: hint,
      alignLabelWithHint: true,
      border: const OutlineInputBorder(),
      isDense: true,
    ),
  );

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('导入或编辑接口'),
    content: SizedBox(
      width: 670,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: field(
                    _paste,
                    '粘贴 cURL、URL 或请求 JSON',
                    '{"method":"POST","url":"https://example.com","query":{"id":1},"body":{"name":"test"}}',
                    lines: 2,
                  ),
                ),
                const SizedBox(width: 12),
                NetButton(
                  label: '解析',
                  busy: _reading,
                  onPressed: _reading ? null : _read,
                ),
              ],
            ),
            const SizedBox(height: 10),
            const Text(
              '仅导入文本，不执行命令或读取本地文件。请检查参数与原签名，工具不会刷新签名。',
              style: TextStyle(fontSize: 12),
            ),
            if (_notes.isNotEmpty) NetBanner(_notes.join('\n')),
            const SizedBox(height: 16),
            Row(
              children: [
                NetDropdown<String>(
                  label: '方法',
                  value: _method,
                  width: 122,
                  items: {for (final m in ProbeRequest.methods) m: m},
                  onChanged: _reading
                      ? null
                      : (m) => setState(() => _method = m),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: field(
                    _url,
                    '接口地址和 Query 参数',
                    'https://example.com/api?name=test',
                  ),
                ),
              ],
            ),
            const SizedBox(height: 14),
            field(
              _headers,
              '请求头 · 每行一个',
              'Content-Type: application/json',
              lines: 3,
            ),
            const SizedBox(height: 14),
            field(_body, '请求体 · UTF-8 文本', 'JSON、表单或其他文本', lines: 3),
            if (widget.fullTrace)
              const Text(
                '完整追踪会记录跳转过程。是否跟随跨源跳转由追踪页控制。',
                style: TextStyle(fontSize: 12),
              )
            else if (_safe)
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                value: _follow,
                onChanged: (v) => setState(() => _follow = v == true),
                title: const Text(
                  '跟踪同源重定向（最多 5 次）',
                  style: TextStyle(fontSize: 13),
                ),
              ),
          ],
        ),
      ),
    ),
    actions: [
      if (_error != null)
        Text(
          _error!,
          style: TextStyle(color: Theme.of(context).colorScheme.error),
        ),
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: _reading ? null : _apply,
        child: const Text('应用到检查页'),
      ),
    ],
  );
}
