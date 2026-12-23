import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/app_toast.dart';
import 'note_store.dart';
import 'note_txt.dart';
import 'note_format.dart';
import 'note_code.dart';
import 'note_cursors.dart';
import 'note_picture.dart';

enum _Mode { edit, compare, preview }

enum _TxtAction { open, save }

class NotePage extends StatefulWidget {
  const NotePage({super.key, required this.active, this.store});
  final bool active;
  final NoteStore? store;

  @override
  State<NotePage> createState() => NotePageState();
}

class NotePageState extends State<NotePage> {
  late final _store = widget.store ?? NoteStore();
  final _title = TextEditingController(), _query = TextEditingController();
  // 将按键交给当前焦点的编辑动作，保留系统选区、输入法合成、撤销和 onChanged。
  static final _editingShortcuts = <ShortcutActivator, Intent>{
    for (final mac in [true, false]) ...{
      SingleActivator(LogicalKeyboardKey.keyC, meta: mac, control: !mac):
          CopySelectionTextIntent.copy,
      SingleActivator(LogicalKeyboardKey.keyV, meta: mac, control: !mac):
          const PasteTextIntent(SelectionChangedCause.keyboard),
      SingleActivator(LogicalKeyboardKey.keyX, meta: mac, control: !mac):
          const CopySelectionTextIntent.cut(SelectionChangedCause.keyboard),
      SingleActivator(LogicalKeyboardKey.keyA, meta: mac, control: !mac):
          const SelectAllTextIntent(SelectionChangedCause.keyboard),
    },
  };

  final _body = NoteEditorController();
  late final _cursors = NoteCursors(_body);
  bool _refreshing = false;
  final _search = FocusNode(), _focus = FocusNode();
  final _previewFocus = FocusNode();
  final _scroll = ScrollController();
  final _items = <Note>[];
  Note _note = Note.blank();
  _Mode? _mode;
  int _zoom = 100;
  TextScaler get _readerScale => TextScaler.linear(
    MediaQuery.textScalerOf(context).scale(noteStyle.fontSize!) /
        noteStyle.fontSize! *
        _zoom /
        100,
  );
  void _zoomBy(int delta) => setState(() {
    _zoom = delta == 0 ? 100 : (_zoom + delta).clamp(60, 250);
  });
  bool _loaded = false,
      _busy = false,
      _locked = false,
      _dirty = false,
      _trash = false,
      _sidebar = true;
  bool get _frozen => _busy || _locked;
  String? _problem;
  int _match = -1;
  List<Match> _hits = [];
  Timer? _saveTimer, _previewTimer;
  Future<bool>? _writing;
  TextEditingValue? _beforeFormat;
  late final AppLifecycleListener _life;
  int _edit = 0;
  bool _pickingFile = false;
  _NotePreview? _preview;
  String _previewText = '';

  @override
  void initState() {
    super.initState();
    _life = AppLifecycleListener(
      onInactive: () => unawaited(flush()),
      onResume: () {
        if (widget.active && !_pickingFile) refresh();
      },
      onExitRequested: () async =>
          await flush() ? AppExitResponse.exit : AppExitResponse.cancel,
    );
    if (widget.active) refresh();
  }

  @override
  void didUpdateWidget(NotePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) {
      if (widget.active) {
        if (_loaded) _focusArticle();
        refresh();
      } else {
        unawaited(flush());
      }
    }
  }

  @override
  void dispose() {
    _life.dispose();
    _saveTimer?.cancel();
    _previewTimer?.cancel();
    // 关窗保存之后到销毁之前仍可能有输入；销毁时再落盘一次。
    unawaited(flush());
    _cursors.dispose();
    _body.dispose();
    _title.dispose();
    _query.dispose();
    _search.dispose();
    _focus.dispose();
    _previewFocus.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _tell(String text) {
    if (mounted) AppToast.show(context, text);
  }

  void _changed({bool body = false}) {
    if (_locked) return;
    _edit++;
    if (body) {
      _beforeFormat = null;
      if (_query.text.isNotEmpty) _find();
    }
    if (!_dirty) _saveTimer = Timer(const Duration(seconds: 2), flush);
    _dirty = true;
    _previewTimer?.cancel();
    _previewTimer = Timer(const Duration(milliseconds: 280), () {
      if (!mounted) return;
      setState(() {
        _previewText = _note.text;
      });
      unawaited(flush());
    });
    setState(() {});
  }

  Future<bool> flush() {
    _saveTimer?.cancel();
    if (_writing != null) return _writing!;
    if (!_dirty) return Future.value(true);
    return _writing = _write().whenComplete(() => _writing = null);
  }

  /// 关窗流程保存成功后锁住编辑，避免销毁前的新输入来不及落盘。
  Future<bool> flushAndLock() async {
    _locked = true;
    if (mounted) setState(() {});
    final ok = await flush();
    if (!ok) unlock();
    return ok;
  }

  void unlock() {
    if (!_locked) return;
    _locked = false;
    if (mounted) setState(() {});
  }

  Future<bool> _write() async {
    try {
      while (_dirty) {
        final version = _edit, pending = _note;
        final saved = await _store.save(pending);
        final conflict = saved.id != pending.id;
        final newer = _edit != version;
        if (conflict && mounted) {
          _tell('另一窗口已修改原笔记，当前内容已另存为冲突副本');
          await _reloadOriginal(pending.id);
        }
        if (mounted) {
          _items.removeWhere((n) => n.id == saved.id);
          _items.insert(0, saved);
        }
        // 页面销毁后仍要把保存期间的新输入写完，且不能再碰已释放的输入框。
        _note = newer
            ? saved.change(
                title: conflict && _note.title == pending.title
                    ? saved.title
                    : _note.title,
                text: _note.text,
                format: _note.format,
                language: _note.language,
                pinned: _note.pinned,
              )
            : saved;
        if (mounted && _title.text != _note.title) _title.text = _note.title;
        _dirty = newer;
        if (mounted) {
          setState(() {
            _problem = null;
          });
        }
      }
      return true;
    } catch (e) {
      if (mounted) setState(() => _problem = '保存失败，修改仍在编辑区 · $e');
      return false;
    }
  }

  void _select(Note n) {
    _cursors.clear();
    _previewTimer?.cancel();
    _beforeFormat = null;
    _preview = null;
    _note = n;
    _title.text = n.title;
    _body.configure(n);
    _body.text = n.text;
    _previewText = n.text;
    if (_scroll.hasClients) _scroll.jumpTo(0);
    _find();
  }

  Future<void> refresh() async {
    if (_busy || _refreshing) return;
    // 窗口恢复时保持输入连接，避免切换只读状态中断输入法。
    _refreshing = true;
    final edit = _edit;
    final id = _note.id;
    try {
      if (!await flush() || !mounted) return;
      final data = await _store.load();
      if (!mounted || _busy || _dirty || _edit != edit || _note.id != id) {
        return;
      }
      _items
        ..clear()
        ..addAll(data.notes);
      final available = _items.where((n) => !n.deleted);
      final current = available.where((n) => n.id == _note.id).firstOrNull;
      if (!_loaded ||
          current == null && _note.revision != 0 ||
          current != null && current.revision != _note.revision) {
        _select(current ?? available.firstOrNull ?? Note.blank());
      }
      if (!_loaded && widget.active) _focusArticle();
      _loaded = true;
      _problem = null;
      if (data.recovered > 0 || data.unreadable > 0) {
        _tell('已从备份恢复 ${data.recovered} 篇，${data.unreadable} 篇无法读取，原文件保留');
      }
    } catch (e) {
      if (mounted) setState(() => _problem = '读取失败 · $e');
    } finally {
      _refreshing = false;
      if (mounted) setState(() {});
    }
  }

  void _focusArticle() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.active || _busy) return;
      (_mode == _Mode.preview && _note.format != NoteFormat.plain
              ? _previewFocus
              : _focus)
          .requestFocus();
    });
  }

  Future<void> _open({Note? target, Note? imported}) async {
    if (_busy || !_loaded) return;
    setState(() => _busy = true);
    try {
      if (!await flush() || !mounted) return;
      if (target == null) {
        _query.clear();
        _trash = false;
        _select(imported ?? Note.blank());
        _mode = _mode == _Mode.preview ? _Mode.edit : _mode;
        _dirty = true;
        unawaited(flush());
      } else if (target.id != _note.id) {
        _select(target);
      }
      _showNarrow = false;
      _focusArticle();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _move(Note target) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      if (!await flush() || !mounted) return;
      final current = _items.where((e) => e.id == target.id).firstOrNull;
      if (current == null) return;
      final saved = await _store.save(
        current.change(deleted: !current.deleted),
      );
      if (!mounted) return;
      if (saved.id != target.id) {
        _tell('原笔记有变更，已保留副本，请刷新后重试');
        _items.insert(0, saved);
        await _reloadOriginal(target.id);
        if (mounted) setState(() {});
        return;
      }
      _items.removeWhere((e) => e.id == saved.id);
      _items.insert(0, saved);
      if (!saved.deleted) {
        _query.clear();
        _trash = false;
        _select(saved);
        _showNarrow = false;
      } else if (saved.id == _note.id) {
        _select(_items.where((n) => !n.deleted).firstOrNull ?? Note.blank());
      }
    } catch (e) {
      _tell('移动失败 · $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _reloadOriginal(String id) async {
    try {
      final data = await _store.load();
      if (!mounted) return;
      final disk = data.notes.where((n) => n.id == id).firstOrNull;
      if (disk == null) return;
      final index = _items.indexWhere((n) => n.id == id);
      if (index >= 0) {
        _items[index] = disk;
      } else {
        _items.add(disk);
      }
    } catch (_) {}
  }

  void _find() {
    final q = _query.text;
    _hits = q.isEmpty
        ? []
        : RegExp(
            RegExp.escape(q),
            caseSensitive: false,
          ).allMatches(_note.text).toList();
    _match = -1;
  }

  void _jump(bool previous) {
    _cursors.clear();
    if (_hits.isEmpty) return;
    setState(() {
      _showNarrow = false;
      _match = _match < 0
          ? (previous ? _hits.length - 1 : 0)
          : (_match + (previous ? -1 : 1)) % _hits.length;
      _mode = _Mode.edit;
    });
    final hit = _hits[_match];
    _focus.requestFocus();
    _body.selection = TextSelection(
      baseOffset: hit.start,
      extentOffset: hit.end,
    );
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_scroll.hasClients || !mounted || hit.end > _body.text.length) {
        return;
      }
      final view =
          _scroll.position.context.storageContext.findRenderObject()
              as RenderBox?;
      if (view == null) return;
      final painter = TextPainter(
        text: TextSpan(text: _body.text, style: noteStyle),
        textScaler: _readerScale,
        textDirection: TextDirection.ltr,
      );
      try {
        painter.layout(maxWidth: view.size.width);
        final y = painter
            .getOffsetForCaret(TextPosition(offset: hit.start), Rect.zero)
            .dy;
        _scroll.jumpTo(
          (y - view.size.height / 3).clamp(
            0.0,
            _scroll.position.maxScrollExtent,
          ),
        );
      } finally {
        painter.dispose();
      }
    });
  }

  void _update(TextEditingValue value) {
    _body.value = value;
    _note = _note.change(text: value.text);
    _changed(body: true);
    _previewText = value.text;
    _focus.requestFocus();
  }

  void _format() {
    _cursors.clear();
    final old = _body.value;
    if (old.composing.isValid && !old.composing.isCollapsed) return;
    final next = formatNote(old.text);
    if (old.text == next) {
      _tell('没有需要整理的完整 JSON');
      return;
    }
    _update(
      TextEditingValue(
        text: next,
        selection: TextSelection.collapsed(
          offset: old.selection.extentOffset.clamp(0, next.length),
        ),
      ),
    );
    _beforeFormat = old;
  }

  void _insert(String prefix, [String suffix = '']) {
    _cursors.clear();
    final old = _body.value;
    final range = old.selection.isValid
        ? old.selection
        : TextSelection.collapsed(offset: old.text.length);
    final text = old.text.replaceRange(
      range.start,
      range.end,
      prefix + range.textInside(old.text) + suffix,
    );
    if (_mode == _Mode.preview) _mode = _Mode.compare;
    _update(
      TextEditingValue(
        text: text,
        selection: TextSelection(
          baseOffset: range.start + prefix.length,
          extentOffset: range.end + prefix.length,
        ),
      ),
    );
  }

  Future<void> _image() async {
    if (_pickingFile || _busy) return;
    _pickingFile = true;
    final id = _note.id;
    try {
      final files = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['png', 'jpg', 'jpeg', 'webp', 'gif'],
      );
      final path = files.firstOrNull?.path;
      if (path == null) return;
      final file = File(path);
      if (await file.length() > 24 * 1024 * 1024) {
        throw const FormatException('请选择小于 24 MB 的图片');
      }
      final bytes = await file.readAsBytes();
      final image = await decodeNoteImage(bytes, 256);
      image.dispose();
      final key = await _store.addImage(bytes);
      if (!mounted || id != _note.id || _busy) {
        _tell('当前笔记已切换，请重新插入图片');
        return;
      }
      _mode = _Mode.compare;
      _insert('\n![图片](attachment:$key)\n');
      await flush();
    } catch (e) {
      _tell('无法插入图片 · $e');
    } finally {
      _pickingFile = false;
    }
  }

  Future<void> _txt(_TxtAction action) async {
    if (_busy || _pickingFile) return;
    _pickingFile = true;
    try {
      if (action == _TxtAction.open) {
        final selected = await FilePicker.pickFiles(
          dialogTitle: '导入为新笔记',
          type: FileType.custom,
          allowedExtensions: const ['txt'],
        );
        if (selected.isEmpty || !mounted) return;
        final file = selected.first;
        final bytes = await file.readAsBytes();
        if (!mounted) return;
        final imported = importTxt(file.name, bytes);
        await _open(imported: imported);
      } else {
        final saved = await FilePicker.saveFile(
          dialogTitle: '导出纯文本',
          fileName: txtFileName(_note),
          mimeType: 'text/plain',
          bytes: utf8.encode(_note.text),
        );
        if (saved != null) _tell('已导出 UTF-8 纯文本');
      }
    } catch (e) {
      _tell('TXT ${action == _TxtAction.open ? "导入" : "导出"}失败 · $e');
    } finally {
      _pickingFile = false;
    }
  }

  Future<void> _export() async {
    final snapshot = _note;
    final result = await showDialog<bool>(
      context: context,
      builder: (_) => NoteExportDialog(snapshot, _store),
    );
    if (result == true) _tell('长图已保存');
  }

  Widget _icon(
    String tip,
    IconData icon,
    VoidCallback? action, {
    bool selected = false,
  }) => IconButton(
    tooltip: tip,
    visualDensity: VisualDensity.compact,
    onPressed: action,
    icon: Icon(
      icon,
      size: 18,
      color: selected ? Theme.of(context).colorScheme.primary : null,
    ),
  );

  Widget _list() {
    final colors = Theme.of(context).colorScheme;
    final search = _query.text.toLowerCase();
    final notes =
        [
              for (final n in _items)
                if (n.deleted == _trash) n.id == _note.id ? _note : n,
            ]
            .where(
              (n) =>
                  search.isEmpty ||
                  n.label.toLowerCase().contains(search) ||
                  n.text.toLowerCase().contains(search),
            )
            .toList()
          ..sort(
            (a, b) => a.pinned == b.pinned
                ? b.modified.compareTo(a.modified)
                : a.pinned
                ? -1
                : 1,
          );
    return ColoredBox(
      color: colors.surfaceContainerLow,
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '${_trash ? "回收站" : "全部笔记"} · ${notes.length}',
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                ),
                _icon('刷新笔记', Icons.refresh, refresh),
                _icon(
                  _trash ? '返回笔记' : '回收站',
                  _trash ? Icons.arrow_back : Icons.delete_outline,
                  () => setState(() => _trash = !_trash),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: TextField(
              controller: _query,
              focusNode: _search,
              decoration: InputDecoration(
                isDense: true,
                hintText: '搜索标题或正文',
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 10,
                ),
                prefixIcon: const Icon(Icons.search, size: 17),
                suffixIcon: search.isEmpty
                    ? null
                    : _icon('清除搜索', Icons.close, () {
                        _query.clear();
                        setState(_find);
                      }),
              ),
              onSubmitted: (_) => _jump(false),
              onChanged: (_) => setState(_find),
            ),
          ),
          if (search.isNotEmpty)
            Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Text(
                  '本篇 ${_match + 1}/${_hits.length}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                _icon(
                  '上一处',
                  Icons.keyboard_arrow_up,
                  _hits.isEmpty ? null : () => _jump(true),
                ),
                _icon(
                  '下一处',
                  Icons.keyboard_arrow_down,
                  _hits.isEmpty ? null : () => _jump(false),
                ),
              ],
            ),
          const SizedBox(height: 6),
          Expanded(
            child: notes.isEmpty
                ? Center(
                    child: Text(
                      _trash
                          ? '回收站为空'
                          : search.isEmpty
                          ? '输入正文后自动保存'
                          : '没有匹配的笔记',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                  )
                : ListView.builder(
                    itemCount: notes.length,
                    itemBuilder: (_, i) {
                      final n = notes[i];
                      final date = DateTime.fromMicrosecondsSinceEpoch(
                        n.modified,
                      ).toString().substring(0, 16);
                      final selected = n.id == _note.id;
                      return Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 6,
                          vertical: 2,
                        ),
                        child: Material(
                          color: selected
                              ? colors.primaryContainer
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(8),
                          clipBehavior: Clip.antiAlias,
                          child: InkWell(
                            onTap: _trash ? null : () => _open(target: n),
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(9, 7, 2, 8),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      if (n.pinned)
                                        Icon(
                                          Icons.push_pin,
                                          size: 14,
                                          color: colors.primary,
                                        ),
                                      Expanded(
                                        child: Text(
                                          n.label,
                                          style: const TextStyle(
                                            fontSize: 13,
                                            fontWeight: FontWeight.w600,
                                          ),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                      _icon(
                                        _trash ? '恢复笔记' : '移入回收站',
                                        _trash
                                            ? Icons.restore
                                            : Icons.delete_outline,
                                        () => _move(n),
                                      ),
                                    ],
                                  ),
                                  Text(
                                    n.text.isEmpty
                                        ? '空白笔记'
                                        : n.text
                                              .substring(
                                                0,
                                                n.text.length.clamp(0, 120),
                                              )
                                              .trimLeft(),
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    date,
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: colors.onSurfaceVariant,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Widget _cursorButton() => ListenableBuilder(
    listenable: _cursors,
    builder: (context, _) => _cursors.multiple
        ? TextButton.icon(
            icon: const Icon(Icons.close, size: 15),
            label: Text('${_cursors.ranges.length} 个光标'),
            onPressed: () {
              _cursors.clear();
              _focus.requestFocus();
            },
          )
        : PopupMenuButton<bool>(
            tooltip: '多光标编辑',
            icon: const Icon(Icons.playlist_add, size: 20),
            position: PopupMenuPosition.under,
            popUpAnimationStyle: AnimationStyle.noAnimation,
            onSelected: (down) {
              _focus.requestFocus();
              _cursors.addLine(down);
            },
            itemBuilder: (_) => const [
              PopupMenuItem(value: false, child: Text('向上添加光标')),
              PopupMenuItem(value: true, child: Text('向下添加光标')),
              PopupMenuItem(
                enabled: false,
                child: Text('Option / Alt + 点击或拖动'),
              ),
            ],
          ),
  );

  Widget _editor() => Focus(
    canRequestFocus: false,
    skipTraversal: true,
    onKeyEvent: (_, event) =>
        _busy ? KeyEventResult.ignored : _cursors.key(event, _update),
    child: TextFieldTapRegion(
      child: NoteCursorLayer(
        cursors: _cursors,
        focus: _focus,
        scroll: _scroll,
        child: TextField(
          inputFormatters: [_cursors],
          key: ValueKey(_note.id),
          controller: _body,
          focusNode: _focus,
          scrollController: _scroll,
          style: noteStyle,
          expands: true,
          maxLines: null,
          minLines: null,
          readOnly: _frozen,
          keyboardType: TextInputType.multiline,
          autocorrect: false,
          enableSuggestions: false,
          smartDashesType: SmartDashesType.disabled,
          smartQuotesType: SmartQuotesType.disabled,
          textAlignVertical: TextAlignVertical.top,
          decoration: InputDecoration(
            hintText: _note.format == NoteFormat.plain
                ? '输入或粘贴纯文本…'
                : _note.format == NoteFormat.code
                ? '输入或粘贴代码…'
                : '输入或粘贴文本、JSON、链接…',
            hintMaxLines: 1,
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 12,
            ),
            border: const OutlineInputBorder(),
          ),
          onChanged: (v) {
            _note = _note.change(text: v);
            _changed(body: true);
          },
        ),
      ),
    ),
  );

  // 文字输入和保存状态会刷新工具栏，预览只在防抖后的正文或渲染模式变化时重排。
  Widget _renderPreview() {
    final cached = _preview;
    if (cached != null &&
        cached.text == _previewText &&
        cached.language == _note.language &&
        cached.format == _note.format) {
      return cached;
    }
    return _preview = _NotePreview(
      key: ValueKey('preview-${_note.id}'),
      text: _previewText,
      language: _note.language,
      format: _note.format,
      store: _store,
    );
  }

  Widget _formatPicker() => PopupMenuButton<NoteFormat>(
    tooltip: '笔记格式',
    position: PopupMenuPosition.under,
    popUpAnimationStyle: AnimationStyle.noAnimation,
    onSelected: (format) {
      if (_locked || _note.format == format) return;
      _note = _note.change(format: format);
      _body.configure(_note);
      if (format == NoteFormat.code) _mode = _Mode.edit;
      _focusArticle();
      _previewText = _note.text;
      _changed();
    },
    itemBuilder: (_) => [
      for (final format in NoteFormat.values)
        CheckedPopupMenuItem(
          value: format,
          checked: _note.format == format,
          child: Text(format.label),
        ),
    ],
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
      child: Row(
        children: [
          Icon(
            Icons.description_outlined,
            size: 16,
            color: Theme.of(context).colorScheme.primary,
          ),
          const SizedBox(width: 5),
          Text(
            _note.format.label,
            style: Theme.of(context).textTheme.labelLarge,
          ),
          const Icon(Icons.arrow_drop_down, size: 18),
        ],
      ),
    ),
  );

  Widget _zoomControls() => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      _icon('缩小正文', Icons.remove, _zoom > 60 ? () => _zoomBy(-10) : null),
      Tooltip(
        message: '恢复默认字号',
        child: TextButton(
          style: TextButton.styleFrom(
            minimumSize: const Size(48, 30),
            padding: EdgeInsets.zero,
          ),
          onPressed: () => _zoomBy(0),
          child: Text('$_zoom%'),
        ),
      ),
      _icon('放大正文', Icons.add, _zoom < 250 ? () => _zoomBy(10) : null),
    ],
  );

  Widget _article(_Mode mode, {required bool compact}) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                key: ValueKey('title-${_note.id}'),
                controller: _title,
                readOnly: _frozen,
                style: Theme.of(
                  context,
                ).textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w600),
                decoration: const InputDecoration(
                  hintText: '未命名笔记',
                  isDense: true,
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                ),
                onChanged: (v) {
                  _note = _note.change(title: v);
                  _changed();
                },
              ),
            ),
            _icon(
              _note.pinned ? '取消置顶' : '置顶笔记',
              _note.pinned ? Icons.push_pin : Icons.push_pin_outlined,
              _locked
                  ? null
                  : () {
                      _note = _note.change(pinned: !_note.pinned);
                      _changed();
                    },
              selected: _note.pinned,
            ),
            _icon(
              '立即保存',
              _dirty ? Icons.save_outlined : Icons.check_circle_outline,
              flush,
            ),
            Text(
              _problem != null
                  ? '待处理'
                  : _dirty
                  ? '保存中…'
                  : _note.revision == 0
                  ? '自动保存'
                  : '已保存',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
        const SizedBox(height: 6),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          primary: false,
          child: Row(
            children: [
              _formatPicker(),
              if (_note.format == NoteFormat.code)
                PopupMenuButton<String>(
                  tooltip: '代码语言',
                  position: PopupMenuPosition.under,
                  popUpAnimationStyle: AnimationStyle.noAnimation,
                  onSelected: (language) {
                    if (_locked) return;
                    _note = _note.change(language: language);
                    _body.configure(_note);
                    _focusArticle();
                    _changed();
                  },
                  itemBuilder: (_) => [
                    for (final e in codeLanguages.entries)
                      CheckedPopupMenuItem(
                        value: e.key,
                        checked: e.key == _note.language,
                        child: Text(e.value),
                      ),
                  ],
                  child: Padding(
                    padding: const EdgeInsets.all(6),
                    child: Row(
                      children: [
                        Text(
                          _note.language == 'auto' && _previewText.isNotEmpty
                              ? '自动 · ${codeLanguages[detectCode(_previewText)]}'
                              : codeLanguages[_note.language] ?? '自动识别',
                        ),
                        const Icon(Icons.arrow_drop_down, size: 18),
                      ],
                    ),
                  ),
                ),
              if (mode != _Mode.preview) _cursorButton(),
              if (compact) _zoomControls(),
              const SizedBox(width: 6),
              if (_note.format != NoteFormat.plain) ...[
                SegmentedButton<_Mode>(
                  showSelectedIcon: false,
                  selected: {mode},
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    minimumSize: WidgetStatePropertyAll(Size(0, 32)),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    padding: WidgetStatePropertyAll(
                      EdgeInsets.symmetric(horizontal: 10),
                    ),
                  ),
                  segments: const [
                    ButtonSegment(value: _Mode.edit, label: Text('编辑')),
                    ButtonSegment(value: _Mode.compare, label: Text('对照')),
                    ButtonSegment(value: _Mode.preview, label: Text('预览')),
                  ],
                  onSelectionChanged: (v) => setState(() {
                    _mode = v.single;
                    _cursors.clear();
                    _focusArticle();
                    _previewText = _note.text;
                  }),
                ),
                const SizedBox(width: 10),
                if (_note.format != NoteFormat.code || _note.language == 'json')
                  TextButton.icon(
                    style: TextButton.styleFrom(minimumSize: const Size(0, 32)),
                    icon: const Icon(Icons.data_object, size: 17),
                    onPressed: _format,
                    label: const Text('整理 JSON'),
                  ),
                if (_beforeFormat != null)
                  _icon('撤销整理', Icons.undo, () => _update(_beforeFormat!)),
                if (_note.format != NoteFormat.code)
                  _icon('插入图片', Icons.add_photo_alternate_outlined, _image),
                if (_note.format == NoteFormat.markdown) ...[
                  _icon('标题', Icons.title, () => _insert('## ')),
                  _icon('加粗', Icons.format_bold, () => _insert('**', '**')),
                  _icon('列表', Icons.format_list_bulleted, () => _insert('- ')),
                  _icon('代码块', Icons.code, () => _insert('```\n', '\n```')),
                ],
              ],
              _icon('复制原文', Icons.copy_outlined, () async {
                await Clipboard.setData(ClipboardData(text: _note.text));
                _tell('已复制原文');
              }),
            ],
          ),
        ),
        const SizedBox(height: 10),
        Expanded(
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: _readerScale),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (mode != _Mode.preview) Expanded(child: _editor()),
                if (mode == _Mode.compare) const VerticalDivider(width: 12),
                if (mode != _Mode.edit)
                  Expanded(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerLow,
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Focus(
                        focusNode: _previewFocus,
                        child: _renderPreview(),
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

  @override
  Widget build(BuildContext context) {
    if (!_loaded && _problem == null) {
      return widget.active
          ? const Center(child: CircularProgressIndicator())
          : const SizedBox();
    }
    return LayoutBuilder(
      builder: (context, c) {
        final narrow = c.maxWidth < 690;
        final side = _sidebar && !narrow || narrow && _showNarrow;
        void toggleList() => setState(() {
          if (narrow) {
            _showNarrow = !side;
          } else {
            _sidebar = !side;
          }
        });
        void search() {
          if (!side) toggleList();
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) _search.requestFocus();
          });
        }

        final mode = _note.format == NoteFormat.plain
            ? _Mode.edit
            : _mode ??
                  (c.maxWidth - (side ? 232 : 0) >= 560
                      ? _Mode.compare
                      : _Mode.edit);
        final colors = Theme.of(context).colorScheme;
        return CallbackShortcuts(
          bindings: {
            for (final mac in [true, false]) ...{
              for (final key in const [
                LogicalKeyboardKey.equal,
                LogicalKeyboardKey.add,
                LogicalKeyboardKey.numpadAdd,
              ])
                for (final shift in [true, false])
                  SingleActivator(
                    key,
                    meta: mac,
                    control: !mac,
                    shift: shift,
                  ): () =>
                      _zoomBy(10),
              for (final key in const [
                LogicalKeyboardKey.minus,
                LogicalKeyboardKey.numpadSubtract,
              ])
                SingleActivator(key, meta: mac, control: !mac): () =>
                    _zoomBy(-10),
              for (final key in const [
                LogicalKeyboardKey.digit0,
                LogicalKeyboardKey.numpad0,
              ])
                SingleActivator(key, meta: mac, control: !mac): () =>
                    _zoomBy(0),
              SingleActivator(
                LogicalKeyboardKey.keyF,
                meta: mac,
                control: !mac,
              ): search,
              SingleActivator(
                LogicalKeyboardKey.keyS,
                meta: mac,
                control: !mac,
              ): flush,
              SingleActivator(
                LogicalKeyboardKey.keyN,
                meta: mac,
                control: !mac,
              ): () =>
                  _open(),
            },
          },
          child: Shortcuts(
            shortcuts: _editingShortcuts,
            child: Material(
              color: colors.surface,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 4,
                    ),
                    child: Row(
                      children: [
                        _icon(
                          side ? '收起笔记列表' : '展开笔记列表',
                          Icons.view_sidebar_outlined,
                          toggleList,
                        ),
                        _icon('搜索笔记', Icons.search, search),
                        TextButton.icon(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, 34),
                          ),
                          onPressed: _loaded && !_busy ? () => _open() : null,
                          icon: const Icon(Icons.add, size: 17),
                          label: const Text('新建'),
                        ),
                        PopupMenuButton<_TxtAction>(
                          tooltip: 'TXT 导入与导出',
                          enabled: _loaded && !_busy,
                          position: PopupMenuPosition.under,
                          popUpAnimationStyle: AnimationStyle.noAnimation,
                          onSelected: _txt,
                          itemBuilder: (_) => const [
                            PopupMenuItem(
                              value: _TxtAction.open,
                              child: Text('导入 .txt 为新笔记'),
                            ),
                            PopupMenuItem(
                              value: _TxtAction.save,
                              child: Text('导出正文为 .txt'),
                            ),
                          ],
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 8,
                            ),
                            child: Row(
                              children: [
                                Text('TXT'),
                                Icon(Icons.arrow_drop_down, size: 16),
                              ],
                            ),
                          ),
                        ),
                        const Spacer(),
                        if (c.maxWidth > 650)
                          Text(
                            '${_note.text.characters.length} 字  ',
                            style: Theme.of(context).textTheme.bodySmall,
                          ),
                        if (c.maxWidth >= 510) _zoomControls(),
                        if (c.maxWidth < 360)
                          _icon(
                            '生成图片',
                            Icons.image_outlined,
                            _loaded ? _export : null,
                          )
                        else
                          FilledButton.icon(
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(0, 34),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                            ),
                            onPressed: _loaded ? _export : null,
                            icon: const Icon(Icons.image_outlined, size: 17),
                            label: const Text('生成图片'),
                          ),
                      ],
                    ),
                  ),
                  if (_problem != null)
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            _problem!,
                            style: TextStyle(color: colors.error),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        TextButton(
                          style: TextButton.styleFrom(
                            minimumSize: const Size(0, 32),
                          ),
                          onPressed: refresh,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
                  const Divider(height: 1),
                  if (_loaded)
                    Expanded(
                      child: Stack(
                        children: [
                          Positioned.fill(
                            left: side && !narrow ? 232 : 0,
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(14, 8, 12, 10),
                              child: _article(mode, compact: c.maxWidth < 510),
                            ),
                          ),
                          if (side)
                            Positioned(
                              left: 0,
                              width: 232,
                              top: 0,
                              bottom: 0,
                              child: _list(),
                            ),
                          if (_busy)
                            const Positioned.fill(
                              child: AbsorbPointer(child: SizedBox.expand()),
                            ),
                        ],
                      ),
                    )
                  else
                    const Spacer(),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  bool _showNarrow = false;
}

class _NotePreview extends StatelessWidget {
  const _NotePreview({
    super.key,
    required this.text,
    required this.format,
    required this.language,
    required this.store,
  });
  final String text;
  final NoteFormat format;
  final String language;
  final NoteStore store;
  @override
  Widget build(BuildContext context) {
    if (text.isEmpty) return const Center(child: Text('实时预览'));
    final blocks = noteBlocks(
      text,
      format: format,
      language: language,
      dark: Theme.of(context).brightness == Brightness.dark,
    );
    return SelectionArea(
      child: ListView.separated(
        padding: const EdgeInsets.all(14),
        itemCount: blocks.length,
        separatorBuilder: (_, _) => const SizedBox(height: 12),
        itemBuilder: (context, i) {
          final b = blocks[i];
          if (b.span case final span?) return Text.rich(span);
          return Image.file(
            store.image(b.image!),
            fit: BoxFit.contain,
            alignment: Alignment.centerLeft,
            cacheWidth: 1024,
            errorBuilder: (_, _, _) => const Text('图片不可用，请重新插入'),
          );
        },
      ),
    );
  }
}
