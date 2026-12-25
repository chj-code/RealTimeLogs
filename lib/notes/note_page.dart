import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'note_markdown.dart';
import 'note_capture.dart' show capturedNote;
import 'note_find.dart';
import 'dart:ui' show AppExitResponse;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ui/app_toast.dart';
import 'note_store.dart';
import 'note_backup.dart';
import 'note_search.dart';
import 'note_sidebar.dart';
import 'note_history.dart';
import 'note_trash.dart';
import 'note_txt.dart';
import 'note_format.dart';
import 'note_code.dart';
import 'note_cursors.dart';
import 'note_picture.dart';

part 'note_shelf.dart';
part 'note_edit.dart';
part 'note_work.dart';
part 'note_archive_ui.dart';

enum _Mode { edit, compare, preview }

enum _FileAction {
  library,
  attachments,
  open,
  save,
  document,
  export,
  backup,
  restore,
}

class NotePage extends StatefulWidget {
  const NotePage({
    super.key,
    required this.active,
    this.store,
    this.initialId,
    this.parentPane,
    this.onSend,
  });
  final NotePageState? parentPane;
  final String? initialId;
  final void Function(String, String)? onSend;
  final bool active;
  final NoteStore? store;

  @override
  State<NotePage> createState() => NotePageState();
}

class NotePageState extends State<NotePage> {
  late final _store = widget.store ?? NoteStore();
  final _shelf = _Shelf();
  GlobalKey<NotePageState> _peer = GlobalKey<NotePageState>();
  Axis? _split;
  double _share = .5;
  String? _second;
  bool get _keepLayout =>
      widget.store == null || widget.store.runtimeType == NoteStore;
  Future<void>? _layoutPending;
  void _redraw(VoidCallback fn) => setState(fn);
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
  final _scroll = ScrollController(), _mdScroll = ScrollController();
  double _lineSpacing = 1.55;
  String _font = 'Menlo';
  bool _syncScroll = true, _syncing = false;
  String _unit = '  ';
  final _lines = NoteLines();
  bool _showNumbers = true, _focusMode = false;
  final _positions =
      <String, ({int revision, TextSelection selection, double scroll})>{};
  final _items = <Note>[];
  Note _note = Note.blank();
  _Mode? _mode;
  int _zoom = 100;
  double _editorShare = .5;
  static const _defaultSidebar = 232.0;
  double _sidebarWidth = _defaultSidebar;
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
      _sidebar = true;
  bool get _frozen => _busy || _locked;
  String? _problem;
  int _match = -1;
  List<int> _hits = const [];
  NoteSearch _finder = NoteSearch('');
  final _replacement = TextEditingController();
  bool _replaceVisible = false, _caseSensitive = false;
  bool _byTitle = false;
  NoteFormat? _filter;
  String _undoLabel = '撤销整理';
  Timer? _saveTimer, _previewTimer, _backupTimer;
  void _onCapture() {
    if (mounted && widget.active && !_pickingFile) unawaited(refresh());
  }

  Future<bool>? _writing;
  TextEditingValue? _beforeChange;
  late final AppLifecycleListener _life;
  int _edit = 0;
  bool _pickingFile = false;
  _NotePreview? _preview;
  String _previewText = '';
  String? _counted;
  String _stats = '';
  String get _statistics {
    // 使用防抖后的正文，避免每次按键和选区变化都重新遍历整篇。
    if (_counted != _previewText) {
      _counted = _previewText;
      final lines = '\n'.allMatches(_previewText).length + 1;
      _stats = '$lines 行 · ${_previewText.characters.length} 字';
    }
    return _stats;
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(() => _sync(_scroll, _mdScroll));
    _mdScroll.addListener(() => _sync(_mdScroll, _scroll));
    if (widget.parentPane != null) _sidebar = false;
    if (_keepLayout) capturedNote.addListener(_onCapture);
    if (_keepLayout && widget.parentPane == null) {
      _backupTimer = Timer.periodic(const Duration(hours: 1), (_) {
        if (widget.active && _loaded) unawaited(_autoBackup());
      });
    }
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
    _backupTimer?.cancel();
    capturedNote.removeListener(_onCapture);
    _life.dispose();
    _saveTimer?.cancel();
    _previewTimer?.cancel();
    // 关窗保存之后到销毁之前仍可能有输入；销毁时再落盘一次。
    unawaited(flush());
    _cursors.dispose();
    _body.dispose();
    _title.dispose();
    _query.dispose();
    _replacement.dispose();
    _search.dispose();
    _focus.dispose();
    _previewFocus.dispose();
    _mdScroll.dispose();
    _scroll.dispose();
    super.dispose();
  }

  void _tell(String text) {
    if (mounted) AppToast.show(context, text);
  }

  void _changed({bool body = false}) {
    if (_frozen) return;
    _edit++;
    if (body) {
      _beforeChange = null;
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
    final peer = _peer.currentState;
    final own = _flushOne();
    if (peer == null) return own;
    return Future.wait([
      own,
      peer._flushOne(),
    ]).then((v) => v.every((ok) => ok));
  }

  Future<bool> _flushOne() {
    _saveTimer?.cancel();
    if (_writing != null) return _writing!;
    if (!_dirty) return Future.value(true);
    return _writing = _write().whenComplete(() => _writing = null);
  }

  /// 关窗流程保存成功后锁住编辑，避免销毁前的新输入来不及落盘。
  Future<bool> flushAndLock() async {
    _locked = true;
    if (mounted) setState(() {});
    final ok =
        await flush() && await _peer.currentState?.flushAndLock() != false;
    if (ok && mounted) {
      _remember();
      _layout();
      await _layoutPending;
    }
    if (!ok) unlock();
    return ok;
  }

  void unlock() {
    _peer.currentState?.unlock();
    if (!_locked) return;
    _locked = false;
    if (mounted) setState(() {});
  }

  NotePageState? get _otherPane => widget.parentPane ?? _peer.currentState;

  void _recordSaved(Note saved) {
    void update(NotePageState pane) {
      pane._items.removeWhere((n) => n.id == saved.id);
      pane._items.insert(0, saved);
      if (saved.deleted) {
        pane._shelf.tabs.remove(saved.id);
        pane._shelf.fixed.remove(saved.id);
        pane._shelf.batch.remove(saved.id);
        pane._layout();
      }
    }

    update(this);
    final other = _otherPane;
    if (other != null && other.mounted && other._note.id != saved.id) {
      other.setState(() => update(other));
    }
  }

  Future<bool> _write() async {
    try {
      while (_dirty) {
        final version = _edit, pending = _note;
        final saved = await _store.save(pending);
        final conflict = saved.id != pending.id;
        if (conflict && mounted) {
          _tell('另一窗口已修改原笔记，当前内容已另存为冲突副本');
          await _reloadOriginal(pending.id);
        }
        final newer = _edit != version;
        if (mounted) {
          _recordSaved(saved);
          if (conflict) {
            _shelf.tabs.remove(pending.id);
            _shelf.fixed.remove(pending.id);
          }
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
        if (mounted && conflict) _visit(_note);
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

  void _remember() {
    if (_body.selection.isValid && _loaded && !_note.deleted) {
      _positions[_note.id] = (
        revision: _note.revision,
        selection: _body.selection,
        scroll: _scroll.hasClients ? _scroll.offset : 0.0,
      );
    }
  }

  void _select(Note n) {
    _remember();
    _shelf.tabs.removeWhere(
      (id) => id != n.id && !_items.any((e) => e.id == id && !e.deleted),
    );
    _note = n;
    _visit(n);
    _cursors.clear();
    _previewTimer?.cancel();
    _beforeChange = null;
    _preview = null;
    _title.text = n.title;
    _body.configure(n);
    final previous = _positions[n.id];
    final resume =
        previous != null &&
        previous.revision == n.revision &&
        previous.selection.end <= n.text.length;
    _body.value = TextEditingValue(
      text: n.text,
      selection: resume
          ? previous.selection
          : const TextSelection.collapsed(offset: 0),
    );
    _previewText = n.text;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || n.id != _note.id || !_scroll.hasClients) return;
      final offset = resume ? previous.scroll : 0.0;
      _scroll.jumpTo(offset.clamp(0.0, _scroll.position.maxScrollExtent));
    });
    _find();
  }

  Future<void> refresh() async {
    if (_frozen || _refreshing) return;
    // 窗口恢复时保持输入连接，避免切换只读状态中断输入法。
    _refreshing = true;
    final edit = _edit;
    final id = _note.id;
    try {
      if (!await flush() || !mounted || _locked) return;
      final data = _keepLayout && _query.text.isEmpty
          ? await _store.catalog(_note.id)
          : await _store.load();
      if (!_loaded && _keepLayout) {
        try {
          final raw = await _store.settings();
          if (!mounted) return;
          _shelf.restore(raw);
          _sidebarWidth = (raw['width'] as num?)?.toDouble() ?? _sidebarWidth;
          if (raw['positions'] is Map) {
            for (final e in (raw['positions'] as Map).entries) {
              final p = e.value;
              if (p is List && p.length == 4) {
                _positions[e.key] = (
                  revision: p[0] as int,
                  selection: TextSelection(
                    baseOffset: p[1],
                    extentOffset: p[2],
                  ),
                  scroll: (p[3] as num).toDouble(),
                );
              }
            }
          }
        } catch (e) {
          _tell('工作区设置未能恢复 · $e');
        }
      }
      if (!mounted || _frozen || _dirty || _edit != edit || _note.id != id) {
        return;
      }
      _items
        ..clear()
        ..addAll(data.notes);
      final available = _items.where(
        (n) => !n.deleted && n.id != _otherPane?._note.id,
      );
      final current = available
          .where(
            (n) =>
                n.id ==
                (_loaded
                    ? _note.id
                    : (widget.initialId ?? _shelf.data['active'])),
          )
          .firstOrNull;
      if (!_loaded ||
          current == null && _note.revision != 0 ||
          current != null && current.revision != _note.revision) {
        final initial = current ?? available.firstOrNull ?? Note.blank();
        final full = initial.excerpt ? await _store.complete(initial) : initial;
        if (!mounted || _frozen || _dirty || _edit != edit || _note.id != id) {
          return;
        }
        _select(full);
      }
      if (!_loaded && widget.active) _focusArticle();
      if (!_loaded) unawaited(_autoBackup());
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
      (!_focusMode && _mode == _Mode.preview && _note.format != NoteFormat.plain
              ? _previewFocus
              : _focus)
          .requestFocus();
    });
  }

  Future<void> _open({Note? target, Note? imported}) async {
    if (_frozen || !_loaded) return;
    final other = _otherPane;
    if (target != null && other?._note.id == target.id) {
      other?._focusArticle();
      return;
    }
    setState(() => _busy = true);
    try {
      if (!await flush() || !mounted || _locked) return;
      if (target == null) {
        _query.clear();
        _filter = null;
        final created = imported ?? Note.blank();
        if (_shelf.view.startsWith('/')) {
          _meta([created.id], {'folder': _shelf.view.substring(1)});
        } else {
          _shelf.view = '全部';
        }
        _select(created);
        _mode = _mode == _Mode.preview ? _Mode.edit : _mode;
        _dirty = true;
        unawaited(flush());
      } else if (target.id != _note.id) {
        final latest = _items
            .where((n) => n.id == target.id && !n.deleted)
            .firstOrNull;
        if (latest == null) return;
        final full = latest.excerpt ? await _store.complete(latest) : latest;
        if (!mounted || _locked) return;
        _select(full);
      }
      _showNarrow = false;
      _focusArticle();
    } catch (e) {
      _tell('打开失败 · $e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _move(Note target) async {
    if (_frozen) return;
    if (target.id == _otherPane?._note.id) {
      _tell('请在正在编辑这篇笔记的分屏中移入回收站');
      return;
    }
    setState(() => _busy = true);
    try {
      if (!await flush() || !mounted || _locked) return;
      final current = _items.where((e) => e.id == target.id).firstOrNull;
      if (current == null) return;
      final saved = await _store.move(
        current.excerpt ? await _store.complete(current) : current,
      );
      if (!mounted) return;
      _recordSaved(saved);
      if (!saved.deleted) {
        _query.clear();
        _filter = null;
        _select(saved);
        _showNarrow = false;
      } else if (saved.id == _note.id) {
        final next =
            _items
                .where((n) => !n.deleted && n.id != _otherPane?._note.id)
                .firstOrNull ??
            Note.blank();
        if (next.excerpt) {
          _select(Note.blank());
          final full = await _store.complete(next);
          if (mounted && !_locked) _select(full);
        } else {
          _select(next);
        }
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

  bool _fullSearch = false;
  Future<void> _loadForSearch() async {
    if (_fullSearch || !_items.any((n) => n.excerpt)) return;
    _fullSearch = true;
    try {
      final notes = (await _store.load()).notes;
      if (!mounted) return;
      final lookup = {for (final n in notes) n.id: n};
      setState(() {
        for (final (i, n) in _items.indexed) {
          final full = lookup[n.id];
          if (n.excerpt && full != null && n.revision == full.revision) {
            _items[i] = full;
          }
        }
      });
    } catch (e) {
      _tell('全文查找未完成 · $e');
    } finally {
      _fullSearch = false;
    }
  }

  void _find() {
    if (_query.text.isNotEmpty) unawaited(_loadForSearch());
    if (_query.text != _finder.query ||
        _caseSensitive != _finder.caseSensitive) {
      _finder = NoteSearch(_query.text, caseSensitive: _caseSensitive);
    }
    _hits = _finder.offsets(_note.text);
    _body.markMatches(_hits, _finder.query.length);
    _match = -1;
  }

  void _jump(bool previous) {
    if (_hits.isEmpty) return;
    _selectMatch(
      _match < 0
          ? (previous ? _hits.length - 1 : 0)
          : (_match + (previous ? -1 : 1)) % _hits.length,
    );
  }

  void _selectMatch(int index) {
    _cursors.clear();
    setState(() {
      _showNarrow = false;
      _match = index;
      if (_mode == _Mode.preview) _mode = _Mode.edit;
    });
    final start = _hits[index];
    final selection = TextSelection(
      baseOffset: start,
      extentOffset: start + _finder.query.length,
    );
    _body.selection = selection;
    _revealSelection(selection);
  }

  void _revealSelection(TextSelection selection) {
    _focusArticle();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _body.selection != selection) return;
      _focus.context
          ?.findAncestorStateOfType<EditableTextState>()
          ?.bringIntoView(selection.base);
    });
  }

  void _replace({required bool all}) {
    if (_frozen || _hits.isEmpty) return;
    final old = _body.value;
    if (old.composing.isValid && !old.composing.isCollapsed) return;
    final added =
        (_replacement.text.length - _finder.query.length) * _hits.length;
    if (all && added > 16 * 1024 * 1024) {
      _tell('本次替换将新增超过 1600 万个字符，请缩小匹配范围或逐项替换');
      return;
    }
    final index = _match < 0 ? 0 : _match;
    final next = _finder.replace(
      old.text,
      _hits,
      _replacement.text,
      index: all ? null : index,
    );
    if (next.text == old.text) {
      if (!all) _jump(false);
      return;
    }
    _cursors.clear();
    _showNarrow = false;
    if (_mode == _Mode.preview) _mode = _Mode.edit;
    _update(next);
    _undoLabel = '撤销替换';
    _beforeChange = old;
    if (!all && _hits.isNotEmpty) {
      final following = _hits.indexWhere(
        (start) => start >= next.selection.end,
      );
      _selectMatch(following < 0 ? 0 : following);
    }
  }

  void _undoChange() {
    if (_frozen || _beforeChange == null) return;
    _cursors.clear();
    if (_mode == _Mode.preview) _mode = _Mode.edit;
    _update(_beforeChange!);
  }

  void _update(TextEditingValue value) {
    if (_frozen) return;
    _body.value = value;
    _note = _note.change(text: value.text);
    _changed(body: true);
    _previewText = value.text;
    _focus.requestFocus();
  }

  void _format({bool compact = false}) {
    if (_frozen) return;
    _cursors.clear();
    final old = _body.value;
    if (old.composing.isValid && !old.composing.isCollapsed) return;
    final selected =
        _mode != _Mode.preview &&
        old.selection.isValid &&
        !old.selection.isCollapsed;
    final range = selected
        ? old.selection
        : TextSelection(baseOffset: 0, extentOffset: old.text.length);
    final formatted = formatNote(range.textInside(old.text), compact: compact);
    final next = old.text.replaceRange(range.start, range.end, formatted);
    if (old.text == next) {
      _tell(selected ? '选区内没有需要处理的完整 JSON' : '没有需要处理的完整 JSON');
      return;
    }
    _update(
      TextEditingValue(
        text: next,
        selection: selected
            ? TextSelection(
                baseOffset: range.start,
                extentOffset: range.start + formatted.length,
              )
            : TextSelection.collapsed(
                offset: old.selection.extentOffset.clamp(0, next.length),
              ),
      ),
    );
    _beforeChange = old;
    _undoLabel = compact ? '撤销压缩' : '撤销整理';
  }

  void _insert(String prefix, [String suffix = '']) {
    if (_frozen) return;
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
    if (_pickingFile || _frozen) return;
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
      if (!mounted || id != _note.id || _frozen) {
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

  Future<void> _backup(Note snapshot) async {
    final bytes = await exportNoteBackup(snapshot, _store);
    if (!mounted || _locked) return;
    final saved = await FilePicker.saveFile(
      dialogTitle: '保存笔记备份',
      fileName: noteFileName(snapshot, 'note.json'),
      mimeType: 'application/json',
      bytes: bytes,
    );
    if (saved != null) _tell('已备份笔记和引用的图片');
  }

  Future<void> _fileAction(_FileAction action) async {
    if (_frozen || _pickingFile) return;
    _pickingFile = true;
    try {
      if (action == _FileAction.library) {
        await _library();
        return;
      }
      if (action == _FileAction.attachments) {
        await _attachments();
        return;
      }
      if (action == _FileAction.backup) {
        await _backup(_note);
        return;
      }
      if (action == _FileAction.open ||
          action == _FileAction.document ||
          action == _FileAction.restore) {
        final selected = await FilePicker.pickFiles(
          dialogTitle: '导入为新笔记',
          type: FileType.custom,
          allowedExtensions: switch (action) {
            _FileAction.open => const ['txt'],
            _FileAction.restore => const ['json'],
            _ => noteDocumentTypes,
          },
        );
        if (selected.isEmpty || !mounted) return;
        final file = selected.first;
        final bytes = await file.readAsBytes();
        if (!mounted) return;
        final imported =
            action == _FileAction.restore ||
                file.name.toLowerCase().endsWith('.note.json')
            ? await importNoteBackup(bytes, _store)
            : importDocument(file.name, bytes);
        if (mounted) await _open(imported: imported);
      } else {
        final extension = action == _FileAction.save
            ? 'txt'
            : documentExtension(_note);
        final saved = await FilePicker.saveFile(
          dialogTitle: '导出正文为 .$extension',
          fileName: noteFileName(_note, extension),
          mimeType: switch (extension) {
            'md' => 'text/markdown',
            'json' => 'application/json',
            _ => 'text/plain',
          },
          bytes: utf8.encode(_note.text),
        );
        if (saved != null) _tell('已导出 UTF-8 文件（.$extension）');
      }
    } catch (e) {
      _tell('文件操作失败 · $e');
    } finally {
      _pickingFile = false;
    }
  }

  Future<void> _openTrash() async {
    if (_frozen || !_loaded) return;
    await refresh();
    if (!mounted || _frozen || _problem != null) return;
    final restored = await showDialog<Note>(
      context: context,
      builder: (_) => NoteTrashDialog(_store, _items),
    );
    if (!mounted) return;
    await refresh();
    if (!mounted || restored == null || _problem != null) return;
    final current = _items.where((n) => n.id == restored.id).firstOrNull;
    if (current == null ||
        !current.deleted ||
        current.revision != restored.revision) {
      _tell('回收站已变更，请重新选择笔记');
      return;
    }
    await _move(current);
  }

  Future<void> _history() async {
    if (_frozen || !await flush() || !mounted) return;
    final note = _note;
    try {
      final versions = await _store.history(note);
      if (!mounted || _frozen || note.id != _note.id) return;
      if (versions.isEmpty) {
        _tell('这篇笔记还没有历史版本');
        return;
      }
      final selected = await showDialog<NoteVersionAction>(
        context: context,
        builder: (_) => NoteHistoryDialog(
          versions,
          note,
          exportVersion: (version) async {
            if (_frozen || _pickingFile) return;
            _pickingFile = true;
            try {
              await _backup(version);
            } catch (error) {
              _tell('备份失败 · $error');
            } finally {
              _pickingFile = false;
            }
          },
        ),
      );
      if (!mounted || selected == null || _frozen) return;
      if (!selected.restore) {
        await _open(imported: selected.version.duplicate('恢复'));
        return;
      }
      if (_note.id != note.id || _note.revision != note.revision || _dirty) {
        _tell('现稿已变更，请重新选择历史版本');
        return;
      }
      setState(() => _busy = true);
      try {
        final saved = await _store.restoreVersion(note, selected.version);
        if (!mounted) return;
        _recordSaved(saved);
        _select(saved);
        _focusArticle();
        _tell('已恢复第 ${selected.version.revision} 版，原稿已存入历史');
      } catch (e) {
        _tell('恢复失败 · $e');
      } finally {
        if (mounted) setState(() => _busy = false);
      }
    } catch (e) {
      _tell('读取历史版本失败 · $e');
    }
  }

  Future<void> _export() async {
    final snapshot = _note;
    final selection = _body.selection;
    final selectedText =
        _mode != _Mode.preview && selection.isValid && !selection.isCollapsed
        ? selection.textInside(snapshot.text)
        : null;
    final result = await showDialog<bool>(
      context: context,
      builder: (_) =>
          NoteExportDialog(snapshot, _store, selectedText: selectedText),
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
    final search = _finder.query;
    final notes =
        [
              for (final note in _items)
                if (!note.deleted) note.id == _note.id ? _note : note,
            ]
            .where(
              (n) =>
                  (_filter == null || n.format == _filter) &&
                  _shelf.show(n) &&
                  _finder.matches(n),
            )
            .toList()
          ..sort((a, b) {
            if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
            final custom = _shelf.compare(a, b);
            if (custom != 0) return custom;
            if (_byTitle) {
              final order = a.label.toLowerCase().compareTo(
                b.label.toLowerCase(),
              );
              if (order != 0) return order;
            }
            return b.modified.compareTo(a.modified);
          });
    final canReplace = !_frozen && _hits.isNotEmpty;
    return ColoredBox(
      color: colors.surfaceContainerLow,
      child: LayoutBuilder(
        builder: (context, constraints) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '${_filter?.label ?? "全部笔记"} · ${notes.length}',
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  NoteListMenu(
                    filter: _filter,
                    byTitle: _byTitle,
                    onChanged: (format, byTitle) {
                      setState(() {
                        _filter = format;
                        _shelf.sort = '修改';
                        _byTitle = byTitle;
                        _layout();
                      });
                    },
                  ),
                  _icon('刷新笔记', Icons.refresh, refresh),
                ],
              ),
            ),
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: (constraints.maxHeight - 75).clamp(0, 250),
              ),
              child: SingleChildScrollView(
                primary: false,
                child: Column(
                  children: [
                    _shelfBar(notes),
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
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Expanded(
                          child: Padding(
                            padding: const EdgeInsets.only(left: 10),
                            child: Text(
                              search.isEmpty
                                  ? '本篇查找'
                                  : '本篇 ${_match + 1}/${_hits.length}',
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                        ),
                        _icon('区分大小写', Icons.text_fields, () {
                          setState(() {
                            _caseSensitive = !_caseSensitive;
                            _find();
                          });
                        }, selected: _caseSensitive),
                        _icon(
                          '查找与替换',
                          Icons.find_replace,
                          () => setState(
                            () => _replaceVisible = !_replaceVisible,
                          ),
                          selected: _replaceVisible,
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
                    if (_replaceVisible) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: TextField(
                          controller: _replacement,
                          decoration: const InputDecoration(
                            hintText: '替换为（留空即删除）',
                            isDense: true,
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 10,
                            ),
                          ),
                          onSubmitted: (_) => _replace(all: false),
                        ),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          TextButton(
                            onPressed: canReplace
                                ? () => _replace(all: false)
                                : null,
                            child: const Text('替换'),
                          ),
                          TextButton(
                            onPressed: canReplace
                                ? () => _replace(all: true)
                                : null,
                            child: const Text('本篇全部替换'),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 6),
            Expanded(
              child: notes.isEmpty
                  ? Center(
                      child: Text(
                        search.isEmpty && _filter == null
                            ? '输入正文后自动保存'
                            : '没有匹配的笔记',
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    )
                  : ListView.builder(
                      itemCount: notes.length,
                      itemBuilder: (_, i) {
                        final n = notes[i];
                        return _tile(n, notes);
                      },
                    ),
            ),
          ],
        ),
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

  Future<void> _goToLine() async {
    if (_frozen || !_loaded) return;
    final id = _note.id;
    _lines.update(_body.text);
    final count = _lines.starts.length;
    int? line;
    final target = await showDialog<int>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, update) {
          final valid = line != null && line! >= 1 && line! <= count;
          void submit() {
            if (valid) Navigator.pop(context, line);
          }

          return AlertDialog(
            title: const Text('跳转到行'),
            content: SizedBox(
              width: 240,
              child: TextField(
                autofocus: true,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: InputDecoration(
                  hintText: '输入行号（1–$count）',
                  errorText: !valid && line != null ? '行号范围为 1–$count' : null,
                ),
                onChanged: (v) => update(() => line = int.tryParse(v)),
                onSubmitted: (_) => submit(),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: valid ? submit : null,
                child: const Text('跳转'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || _note.id != id || target == null || _frozen) return;
    _lines.update(_body.text);
    if (target > _lines.starts.length) return;
    _cursors.clear();
    setState(() {
      _showNarrow = false;
      if (_mode == _Mode.preview) _mode = _Mode.edit;
    });
    final selection = TextSelection.collapsed(
      offset: _lines.starts[target - 1],
    );
    _body.selection = selection;
    _revealSelection(selection);
  }

  void _toggleFocusMode() {
    setState(() {
      _focusMode = !_focusMode;
      _showNarrow = false;
    });
    _focusArticle();
  }

  Widget _editorStatus(_Mode mode) {
    final style = Theme.of(context).textTheme.bodySmall;
    return SizedBox(
      height: 32,
      child: Row(
        children: [
          if (mode != _Mode.preview) ...[
            _icon(
              _showNumbers ? '隐藏行号' : '显示行号',
              Icons.format_list_numbered,
              () => setState(() => _showNumbers = !_showNumbers),
              selected: _showNumbers,
            ),
            Expanded(
              child: ValueListenableBuilder<TextEditingValue>(
                valueListenable: _body,
                builder: (context, value, _) {
                  _lines.update(value.text);
                  final sel = value.selection;
                  final offset = sel.isValid ? sel.extentOffset : 0;
                  final row = _lines.indexAt(offset);
                  final column = offset - _lines.starts[row] + 1;
                  final selected = sel.isCollapsed
                      ? ''
                      : ' · 选中 ${sel.end - sel.start}';
                  return Tooltip(
                    message: '跳转到行（⌘L / Ctrl+L）',
                    child: InkWell(
                      onTap: _goToLine,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: Text(
                          '行 ${row + 1}，列 $column$selected',
                          style: style,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
          Flexible(
            child: Align(
              alignment: Alignment.centerRight,
              child: Text(
                _statistics,
                style: style,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
          _icon(
            _focusMode ? '退出专注' : '专注模式',
            _focusMode ? Icons.fullscreen_exit : Icons.fullscreen,
            _toggleFocusMode,
          ),
        ],
      ),
    );
  }

  Widget _editor() => CallbackShortcuts(
    bindings: {
      if (_note.format != NoteFormat.plain && !_cursors.multiple && !_frozen)
        for (final mac in [false, true])
          SingleActivator(
            LogicalKeyboardKey.keyV,
            meta: mac,
            control: !mac,
          ): () async {
            final current = _body.value, id = _note.id;
            final data = await Clipboard.getData(Clipboard.kTextPlain);
            if (!mounted ||
                !_focus.hasFocus ||
                _frozen ||
                current != _body.value ||
                id != _note.id) {
              return;
            }
            if (data?.text?.isNotEmpty != true) {
              await _clipboardImage();
              return;
            }
            final state = _focus.context
                ?.findAncestorStateOfType<EditableTextState>();
            if (state != null) {
              await state.pasteText(SelectionChangedCause.keyboard);
              return;
            }
            final range = current.selection;
            if (!range.isValid) return;
            final insert = data!.text!;
            _update(
              TextEditingValue(
                text: current.text.replaceRange(range.start, range.end, insert),
                selection: TextSelection.collapsed(
                  offset: range.start + insert.length,
                ),
              ),
            );
          },
      if (_note.format == NoteFormat.code && !_cursors.multiple) ...{
        const SingleActivator(LogicalKeyboardKey.tab): () => _linesEdit('缩进'),
        const SingleActivator(LogicalKeyboardKey.tab, shift: true): () =>
            _linesEdit('反缩进'),
      },
    },
    child: Focus(
      canRequestFocus: false,
      skipTraversal: true,
      onKeyEvent: (_, event) =>
          _frozen ? KeyEventResult.ignored : _cursors.key(event, _update),
      child: TextFieldTapRegion(
        child: NoteCursorLayer(
          cursors: _cursors,
          focus: _focus,
          scroll: _scroll,
          lines: _showNumbers ? _lines : null,
          child: Padding(
            padding: EdgeInsets.only(left: _showNumbers ? 42 : 0),
            child: TextField(
              inputFormatters: [
                _cursors,
                if (_note.format == NoteFormat.code && !_cursors.multiple)
                  _CodeIndent(_unit),
              ],
              key: ValueKey(_note.id),
              controller: _body,
              focusNode: _focus,
              scrollController: _scroll,
              style: noteStyle.copyWith(
                fontFamily: _font,
                height: _lineSpacing,
              ),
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
      onTask: _checkTask,
      scroll: _mdScroll,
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
      if (_frozen || _note.format == format) return;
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
        if (!_focusMode &&
            _shelf.tabs.length > 1 &&
            MediaQuery.sizeOf(context).height > 380)
          _tabBar(),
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
              _frozen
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
            PopupMenuButton<String>(
              tooltip: '笔记操作',
              enabled: !_frozen,
              position: PopupMenuPosition.under,
              popUpAnimationStyle: AnimationStyle.noAnimation,
              icon: const Icon(Icons.more_horiz, size: 20),
              onSelected: (action) {
                if (action == 'newTemplate') _template(false);
                if (action == 'saveTemplate') _template(true);
                if (action == 'horizontal' || action == 'vertical') {
                  _splitWith(
                    action == 'horizontal' ? Axis.horizontal : Axis.vertical,
                  );
                }
                if (action == 'closeSplit') {
                  (widget.parentPane ?? this)._splitWith(null);
                }
                if (action == 'copy') _open(imported: _note.duplicate('副本'));
                if (action == 'history') _history();
              },
              itemBuilder: (_) => [
                const PopupMenuItem(value: 'newTemplate', child: Text('从模板新建')),
                const PopupMenuItem(
                  value: 'saveTemplate',
                  child: Text('保存为模板'),
                ),
                if (widget.parentPane == null) ...[
                  const PopupMenuItem(value: 'horizontal', child: Text('左右分屏')),
                  const PopupMenuItem(value: 'vertical', child: Text('上下分屏')),
                ],
                if (_split != null || widget.parentPane != null)
                  const PopupMenuItem(value: 'closeSplit', child: Text('结束分屏')),
                const PopupMenuItem(value: 'copy', child: Text('创建副本')),
                PopupMenuItem(value: 'history', child: Text('历史版本')),
              ],
            ),
          ],
        ),
        SizedBox(height: _focusMode ? 0 : 6),
        Offstage(
          offstage: _focusMode,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            primary: false,
            child: Row(
              children: [
                if (_beforeChange != null)
                  _icon(_undoLabel, Icons.undo, _undoChange),
                _formatPicker(),
                _editMenu(),
                if (widget.onSend != null) _sendMenu(),
                if (_note.format == NoteFormat.markdown) _mdMenu(),
                if (_note.format == NoteFormat.code)
                  PopupMenuButton<String>(
                    tooltip: '代码语言',
                    position: PopupMenuPosition.under,
                    popUpAnimationStyle: AnimationStyle.noAnimation,
                    onSelected: (language) {
                      if (_frozen) return;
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
                  if (_note.format != NoteFormat.code ||
                      _note.language == 'json' ||
                      _note.language == 'auto' &&
                          detectCode(_previewText) == 'json') ...[
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        minimumSize: const Size(0, 32),
                      ),
                      icon: const Icon(Icons.data_object, size: 17),
                      onPressed: _format,
                      label: const Text('整理 JSON'),
                    ),
                    _icon(
                      '压缩 JSON',
                      Icons.compress,
                      () => _format(compact: true),
                    ),
                  ],

                  if (_note.format != NoteFormat.code)
                    _icon('插入图片', Icons.add_photo_alternate_outlined, _image),
                  if (_note.format == NoteFormat.markdown) ...[
                    _icon('标题', Icons.title, () => _insert('## ')),
                    _icon('加粗', Icons.format_bold, () => _insert('**', '**')),
                    _icon(
                      '列表',
                      Icons.format_list_bulleted,
                      () => _insert('- '),
                    ),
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
        ),
        const SizedBox(height: 6),
        Expanded(
          child: MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: _readerScale),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final space = constraints.maxWidth - 14;
                final minimum = space > 0 ? (150 / space).clamp(.22, .5) : .5;
                final share = _editorShare.clamp(minimum, 1 - minimum);
                final flex = (share * 1000).round();
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (mode != _Mode.preview)
                      Expanded(flex: flex, child: _editor()),
                    if (mode == _Mode.compare)
                      MouseRegion(
                        cursor: SystemMouseCursors.resizeColumn,
                        child: GestureDetector(
                          key: const ValueKey('note-divider'),
                          behavior: HitTestBehavior.opaque,
                          onDoubleTap: () => setState(() => _editorShare = .5),
                          onHorizontalDragUpdate: (d) {
                            if (space <= 0) return;
                            setState(() {
                              final current = _editorShare.clamp(
                                minimum,
                                1 - minimum,
                              );
                              _editorShare = (current + d.delta.dx / space)
                                  .clamp(minimum, 1 - minimum);
                            });
                          },
                          child: Stack(
                            alignment: Alignment.center,
                            children: [
                              const VerticalDivider(width: 14),
                              Icon(
                                Icons.drag_indicator,
                                size: 14,
                                color: colors.outline,
                              ),
                            ],
                          ),
                        ),
                      ),
                    if (mode != _Mode.edit)
                      Expanded(
                        flex: 1000 - flex,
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
                );
              },
            ),
          ),
        ),
        if (!_focusMode) _slashBar(),
        _editorStatus(mode),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: _panes);
  Widget _pane(BuildContext context) {
    if (!_loaded && _problem == null) {
      return widget.active
          ? const Center(child: CircularProgressIndicator())
          : const SizedBox();
    }
    return LayoutBuilder(
      builder: (context, c) {
        final narrow = c.maxWidth < 690;
        final maxSidebar = (c.maxWidth - 390).clamp(_defaultSidebar, 560.0);
        final width = _sidebarWidth.clamp(220.0, maxSidebar);
        final listWidth = narrow
            ? width.clamp(0.0, (c.maxWidth - 38).clamp(0.0, 560.0))
            : width;
        const divider = 12.0;
        final side =
            !_focusMode && (_sidebar && !narrow || narrow && _showNarrow);
        void toggleList() => setState(() {
          _focusMode = false;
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

        final mode = _focusMode || _note.format == NoteFormat.plain
            ? _Mode.edit
            : _mode ??
                  (c.maxWidth - (side && !narrow ? width + divider : 0) >= 560
                      ? _Mode.compare
                      : _Mode.edit);
        final colors = Theme.of(context).colorScheme;
        return CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.f11): _toggleFocusMode,
            const SingleActivator(LogicalKeyboardKey.f3): () => _jump(false),
            const SingleActivator(LogicalKeyboardKey.f3, shift: true): () =>
                _jump(true),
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
                LogicalKeyboardKey.keyL,
                meta: mac,
                control: !mac,
              ): _goToLine,
              SingleActivator(
                LogicalKeyboardKey.keyF,
                meta: mac,
                control: !mac,
              ): search,
              SingleActivator(
                LogicalKeyboardKey.keyF,
                meta: mac,
                control: !mac,
                alt: true,
              ): () {
                setState(() => _replaceVisible = true);
                search();
              },
              SingleActivator(
                LogicalKeyboardKey.keyG,
                meta: mac,
                control: !mac,
              ): () =>
                  _jump(false),
              SingleActivator(
                LogicalKeyboardKey.keyG,
                meta: mac,
                control: !mac,
                shift: true,
              ): () =>
                  _jump(true),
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
                        if (c.maxWidth >= 305)
                          _icon('搜索笔记', Icons.search, search),
                        if (c.maxWidth < 410)
                          _icon(
                            '新建',
                            Icons.add,
                            _loaded && !_frozen ? () => _open() : null,
                          )
                        else
                          TextButton.icon(
                            style: TextButton.styleFrom(
                              minimumSize: const Size(0, 34),
                            ),
                            onPressed: _loaded && !_frozen
                                ? () => _open()
                                : null,
                            icon: const Icon(Icons.add, size: 17),
                            label: const Text('新建'),
                          ),
                        PopupMenuButton<_FileAction>(
                          tooltip: '文件导入、导出与备份',
                          enabled: _loaded && !_frozen,
                          position: PopupMenuPosition.under,
                          popUpAnimationStyle: AnimationStyle.noAnimation,
                          onSelected: _fileAction,
                          itemBuilder: (_) => [
                            const PopupMenuItem(
                              value: _FileAction.open,
                              child: Text('导入 .txt 为新笔记'),
                            ),
                            const PopupMenuItem(
                              value: _FileAction.document,
                              child: Text('导入 Markdown、代码或日志'),
                            ),
                            const PopupMenuDivider(),
                            const PopupMenuItem(
                              value: _FileAction.save,
                              child: Text('导出正文为 .txt'),
                            ),
                            if (documentExtension(_note) != 'txt')
                              PopupMenuItem(
                                value: _FileAction.export,
                                child: Text(
                                  '导出正文为 .${documentExtension(_note)}',
                                ),
                              ),
                            const PopupMenuDivider(),
                            const PopupMenuItem(
                              value: _FileAction.backup,
                              child: Text('备份本篇（含图片）'),
                            ),
                            const PopupMenuItem(
                              value: _FileAction.restore,
                              child: Text('从备份导入新笔记'),
                            ),
                            const PopupMenuItem(
                              value: _FileAction.attachments,
                              child: Text('本篇附件'),
                            ),
                            const PopupMenuItem(
                              value: _FileAction.library,
                              child: Text('备份与存储'),
                            ),
                          ],
                          child: const Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: 5,
                              vertical: 8,
                            ),
                            child: Row(
                              children: [
                                Text('文件'),
                                Icon(Icons.arrow_drop_down, size: 16),
                              ],
                            ),
                          ),
                        ),
                        if (c.maxWidth >= 600)
                          Tooltip(
                            message: '回收站',
                            child: TextButton.icon(
                              onPressed: _loaded && !_frozen
                                  ? _openTrash
                                  : null,
                              icon: const Icon(Icons.delete_outline, size: 18),
                              label: Text(
                                '回收站 (${_items.where((n) => n.deleted).length})',
                              ),
                            ),
                          )
                        else
                          _icon(
                            '回收站',
                            Icons.delete_outline,
                            _loaded && !_frozen ? _openTrash : null,
                          ),
                        if (c.maxWidth >= 465)
                          _icon(
                            '查看历史版本',
                            Icons.history,
                            _loaded && !_frozen ? _history : null,
                          ),
                        const Spacer(),
                        if (c.maxWidth >= 710) _zoomControls(),
                        if (c.maxWidth < 370)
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
                            left: side && !narrow ? width + divider : 0,
                            child: Padding(
                              padding: const EdgeInsets.fromLTRB(10, 6, 10, 0),
                              child: _article(mode, compact: c.maxWidth < 710),
                            ),
                          ),
                          if (side)
                            Positioned(
                              left: 0,
                              width: listWidth,
                              top: 0,
                              bottom: 0,
                              child: _list(),
                            ),
                          if (side && !narrow)
                            Positioned(
                              left: width,
                              top: 0,
                              bottom: 0,
                              width: divider,
                              child: MouseRegion(
                                cursor: SystemMouseCursors.resizeColumn,
                                child: GestureDetector(
                                  key: const ValueKey('note-sidebar-divider'),
                                  behavior: HitTestBehavior.opaque,
                                  onDoubleTap: () => setState(
                                    () => _sidebarWidth = _defaultSidebar,
                                  ),
                                  onHorizontalDragUpdate: (event) =>
                                      setState(() {
                                        _sidebarWidth =
                                            (_sidebarWidth.clamp(
                                                      220.0,
                                                      maxSidebar,
                                                    ) +
                                                    event.delta.dx)
                                                .clamp(220.0, maxSidebar);
                                      }),
                                  child: Stack(
                                    alignment: Alignment.center,
                                    children: [
                                      const VerticalDivider(width: divider),
                                      Icon(
                                        Icons.drag_indicator,
                                        size: 12,
                                        color: colors.outline,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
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

class _NotePreview extends StatefulWidget {
  const _NotePreview({
    super.key,
    required this.text,
    required this.format,
    required this.language,
    required this.store,
    required this.scroll,
    required this.onTask,
  });
  final void Function(String, int) onTask;
  final ScrollController scroll;
  final String text;
  final NoteFormat format;
  final String language;
  final NoteStore store;
  @override
  State<_NotePreview> createState() => _NotePreviewState();
}

class _NotePreviewState extends State<_NotePreview> {
  int _level = 0;

  @override
  Widget build(BuildContext context) {
    final text = widget.text;
    if (text.isEmpty) return const Center(child: Text('实时预览'));
    final ranges =
        widget.format == NoteFormat.smart ||
            widget.format == NoteFormat.markdown
        ? noteJsonRanges(text).toList()
        : const <TextRange>[];
    final blocks = widget.format == NoteFormat.markdown
        ? const <NoteBlock>[]
        : noteBlocks(
            text,
            format: widget.format,
            language: widget.language,
            ranges: ranges,
            foldDepth: _level == 0 ? null : _level,
            dark: Theme.of(context).brightness == Brightness.dark,
          );
    return Column(
      children: [
        if (ranges.isNotEmpty)
          SingleChildScrollView(
            primary: false,
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                const Text('JSON', style: TextStyle(fontSize: 12)),
                for (var level = 0; level <= 4; level++)
                  TextButton(
                    key: ValueKey('note-json-$level'),
                    style: TextButton.styleFrom(
                      minimumSize: const Size(32, 28),
                      padding: const EdgeInsets.symmetric(horizontal: 7),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      backgroundColor: _level == level
                          ? Theme.of(context).colorScheme.primaryContainer
                          : null,
                    ),
                    onPressed: () => setState(() => _level = level),
                    child: Text(
                      level == 0 ? '展开' : '$level 级',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
              ],
            ),
          ),
        Expanded(
          child: widget.format == NoteFormat.markdown
              ? GithubPreview(
                  text: text,
                  store: widget.store,
                  depth: _level,
                  scroll: widget.scroll,
                  onTask: widget.onTask,
                )
              : SelectionArea(
                  key: ValueKey(_level),
                  child: ListView.separated(
                    padding: const EdgeInsets.all(14),
                    itemCount: blocks.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 12),
                    itemBuilder: (context, i) {
                      final b = blocks[i];
                      if (b.span case final span?) return Text.rich(span);
                      return Image.file(
                        widget.store.image(b.image!),
                        fit: BoxFit.contain,
                        alignment: Alignment.centerLeft,
                        cacheWidth: 1024,
                        errorBuilder: (_, _, _) => const Text('图片不可用，请重新插入'),
                      );
                    },
                  ),
                ),
        ),
      ],
    );
  }
}
