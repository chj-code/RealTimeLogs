import 'dart:math';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

/// 用 Flutter 自己的光标接收输入法和剪贴板事件，提交后将同一次编辑应用到其它位置。
class NoteCursors extends ChangeNotifier implements TextInputFormatter {
  NoteCursors(this.controller);
  final TextEditingController controller;
  List<TextSelection> _ranges = const [];
  TextEditingValue? _composition;
  List<TextSelection> get ranges => _ranges;
  bool get multiple => _ranges.length > 1;

  void clear() {
    _composition = null;
    if (_ranges.isEmpty) return;
    _ranges = const [];
    notifyListeners();
  }

  void select(Iterable<TextSelection> selections) {
    final sorted = {
      for (final r in selections) (r.start, r.end): r,
    }.values.toList()..sort((a, b) => a.start.compareTo(b.start));
    if (sorted.isEmpty ||
        sorted.any((r) => !r.isValid || r.end > controller.text.length)) {
      return;
    }
    for (var i = 1; i < sorted.length; i++) {
      if (sorted[i - 1].end > sorted[i].start) return;
    }
    _composition = null;
    _ranges = sorted.length > 1 ? sorted : const [];
    controller.selection = sorted.first;
    notifyListeners();
  }

  void toggle(int offset) {
    final at = TextSelection.collapsed(offset: offset);
    final list = multiple
        ? [..._ranges]
        : [if (controller.selection.isValid) controller.selection];
    final i = list.indexWhere((r) => r.start <= offset && r.end >= offset);
    if (i < 0) {
      list.add(at);
    } else if (list.length > 1) {
      list.removeAt(i);
    }
    select(list);
  }

  // 按逻辑行和字符簇计列，短行停在行末，不拆分 emoji 或 CRLF。
  void rectangle(int from, int to) {
    final text = controller.text;
    int start(int pos) => pos == 0 ? 0 : text.lastIndexOf('\n', pos - 1) + 1;
    final a = start(from), b = start(to);
    final left = text.substring(a, from).characters.length;
    final right = text.substring(b, to).characters.length;
    final result = <TextSelection>[];
    var row = min(a, b);
    while (row <= max(a, b)) {
      final eol = text.indexOf('\n', row);
      final line = text
          .substring(row, eol < 0 ? text.length : eol)
          .replaceFirst(RegExp(r'\r$'), '');
      int column(int n) => row + line.characters.take(n).string.length;
      result.add(
        TextSelection(baseOffset: column(left), extentOffset: column(right)),
      );
      if (eol < 0) break;
      row = eol + 1;
    }
    select(result);
  }

  void addLine(bool down) {
    if (!controller.selection.isValid) return;
    final all = multiple ? [..._ranges] : [controller.selection];
    final pos = (down ? all.last : all.first).extentOffset;
    final text = controller.text;
    final start = pos == 0 ? 0 : text.lastIndexOf('\n', pos - 1) + 1;
    final col = text.substring(start, pos).characters.length;
    final next = text.indexOf('\n', pos);
    if (down ? next == -1 : start == 0) return;
    final target = down
        ? next + 1
        : start < 2
        ? 0
        : text.lastIndexOf('\n', start - 2) + 1;
    final end = text.indexOf('\n', target);
    final line = text
        .substring(target, end < 0 ? text.length : end)
        .replaceFirst(RegExp(r'\r$'), '');
    final offset = target + line.characters.take(col).string.length;
    select([...all, TextSelection.collapsed(offset: offset)]);
  }

  TextEditingValue _apply(String text, String insert, {int deletion = 0}) {
    final lines = insert.split(RegExp(r'\r?\n'));
    final distribute =
        lines.length == _ranges.length && lines.any((e) => e.isNotEmpty);
    final buffer = StringBuffer();
    final next = <TextSelection>[];
    int last = 0;
    for (final (i, r) in _ranges.indexed) {
      var start = r.start, end = r.end;
      if (r.isCollapsed &&
          deletion < 0 &&
          start > 0 &&
          text[start - 1] != '\n') {
        final previous = CharacterRange.at(text, start)..moveBack();
        start -= previous.current.length;
      } else if (r.isCollapsed &&
          deletion > 0 &&
          end < text.length &&
          text[end] != '\r' &&
          text[end] != '\n') {
        final nextChar = CharacterRange.at(text, end)..moveNext();
        end += nextChar.current.length;
      }
      start = max(start, last);
      buffer.write(text.substring(last, start));
      buffer.write(distribute ? lines[i] : insert);
      final caret = TextSelection.collapsed(offset: buffer.length);
      if (next.isEmpty || next.last != caret) next.add(caret);
      last = max(last, end);
    }
    buffer.write(text.substring(last));
    _ranges = next.length > 1 ? next : const [];
    notifyListeners();
    return TextEditingValue(text: buffer.toString(), selection: next.first);
  }

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) {
    if (!multiple) return newValue;
    final before = _composition ?? oldValue;
    if (before.selection != _ranges.first ||
        _ranges.last.end > before.text.length) {
      clear();
      return newValue;
    }
    if (!newValue.composing.isCollapsed) {
      _composition = before;
      return newValue;
    }
    final cancelled = _composition != null && before.text == newValue.text;
    _composition = null;
    if (cancelled) return before;
    final primary = _ranges.first;
    final left = before.text.substring(0, primary.start);
    final right = before.text.substring(primary.end);
    final incoming = newValue.text;
    if (incoming.length >= left.length + right.length &&
        incoming.startsWith(left) &&
        incoming.endsWith(right)) {
      return _apply(
        before.text,
        incoming.substring(left.length, incoming.length - right.length),
      );
    }
    if (primary.isCollapsed && incoming.length < before.text.length) {
      final removed = before.text.length - incoming.length;
      if (left.isNotEmpty &&
          removed == left.characters.last.length &&
          incoming == left.substring(0, left.length - removed) + right) {
        return _apply(before.text, '', deletion: -1);
      }
      if (right.isNotEmpty &&
          removed == right.characters.first.length &&
          incoming == left + right.substring(removed)) {
        return _apply(before.text, '', deletion: 1);
      }
    }
    // 撤销、重做或输入法整体改写：尊重系统提供的完整文本。
    clear();
    return newValue;
  }

  KeyEventResult key(KeyEvent event, ValueChanged<TextEditingValue> update) {
    if (event is KeyUpEvent || !controller.value.composing.isCollapsed) {
      return KeyEventResult.ignored;
    }
    final keys = HardwareKeyboard.instance, key = event.logicalKey;
    final command = keys.isMetaPressed || keys.isControlPressed;
    if (command &&
        keys.isAltPressed &&
        (key == LogicalKeyboardKey.arrowDown ||
            key == LogicalKeyboardKey.arrowUp)) {
      addLine(key == LogicalKeyboardKey.arrowDown);
      return KeyEventResult.handled;
    }
    if (!multiple) return KeyEventResult.ignored;
    if (controller.selection != _ranges.first ||
        _ranges.last.end > controller.text.length) {
      clear();
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.escape) {
      clear();
      return KeyEventResult.handled;
    }
    if (!command &&
        !keys.isAltPressed &&
        (key == LogicalKeyboardKey.backspace ||
            key == LogicalKeyboardKey.delete)) {
      update(
        _apply(
          controller.text,
          '',
          deletion: key == LogicalKeyboardKey.backspace ? -1 : 1,
        ),
      );
      return KeyEventResult.handled;
    }
    if (command &&
        (key == LogicalKeyboardKey.keyC || key == LogicalKeyboardKey.keyX)) {
      if (_ranges.any((r) => !r.isCollapsed)) {
        Clipboard.setData(
          ClipboardData(
            text: _ranges.map((r) => r.textInside(controller.text)).join('\n'),
          ),
        );
        if (key == LogicalKeyboardKey.keyX) update(_apply(controller.text, ''));
      }
      return KeyEventResult.handled;
    }
    if ((command &&
            (key == LogicalKeyboardKey.keyZ ||
                key == LogicalKeyboardKey.keyY ||
                key == LogicalKeyboardKey.keyA)) ||
        const [
          LogicalKeyboardKey.arrowLeft,
          LogicalKeyboardKey.arrowRight,
          LogicalKeyboardKey.arrowUp,
          LogicalKeyboardKey.arrowDown,
          LogicalKeyboardKey.home,
          LogicalKeyboardKey.end,
        ].contains(key)) {
      clear();
    }
    return KeyEventResult.ignored;
  }
}

/// 只在正文变化时重建逻辑行索引。软换行不会增加行号。
class NoteLines {
  String? _text;
  final starts = <int>[0];

  void update(String text) {
    if (_text == text) return;
    _text = text;
    starts.length = 1;
    for (var i = text.indexOf('\n'); i >= 0; i = text.indexOf('\n', i + 1)) {
      starts.add(i + 1);
    }
  }

  int indexAt(int offset) {
    var low = 0, high = starts.length;
    while (low + 1 < high) {
      final mid = (low + high) ~/ 2;
      if (starts[mid] <= offset) {
        low = mid;
      } else {
        high = mid;
      }
    }
    return low;
  }
}

/// 仅 Option/Alt 手势由外层接管，普通点击、双击、选区拖动仍走 TextField。
class NoteCursorLayer extends SingleChildRenderObjectWidget {
  const NoteCursorLayer({
    super.key,
    required this.cursors,
    required this.focus,
    required this.scroll,
    this.lines,
    required super.child,
  });
  final NoteCursors cursors;
  final FocusNode focus;
  final ScrollController scroll;
  final NoteLines? lines;
  @override
  RenderObject createRenderObject(BuildContext context) => _CursorLayer(
    cursors,
    focus,
    scroll,
    lines,
    Theme.of(context).colorScheme.primary,
    Theme.of(context).colorScheme.onSurfaceVariant,
  );
  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    final color = Theme.of(context).colorScheme.primary;
    final muted = Theme.of(context).colorScheme.onSurfaceVariant;
    if (renderObject is _CursorLayer) {
      renderObject.color = color;
      renderObject.muted = muted;
      renderObject.lines = lines;
      renderObject.markNeedsPaint();
    }
  }
}

class _CursorLayer extends RenderProxyBox {
  _CursorLayer(
    this.cursors,
    this.focus,
    this.scroll,
    this.lines,
    this.color,
    this.muted,
  );
  NoteLines? lines;
  Color muted;
  final NoteCursors cursors;
  final FocusNode focus;
  final ScrollController scroll;
  Color color;
  int? _anchor;
  Offset? _origin;
  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    cursors.addListener(markNeedsPaint);
    cursors.controller.addListener(markNeedsPaint);
    scroll.addListener(markNeedsPaint);
    focus.addListener(markNeedsPaint);
  }

  @override
  void detach() {
    cursors.removeListener(markNeedsPaint);
    cursors.controller.removeListener(markNeedsPaint);
    scroll.removeListener(markNeedsPaint);
    focus.removeListener(markNeedsPaint);
    super.detach();
  }

  RenderEditable? _editor() {
    RenderEditable? found;
    void visit(RenderObject obj) {
      if (obj is RenderEditable) {
        found = obj;
      } else if (found == null) {
        obj.visitChildren(visit);
      }
    }

    if (child != null) visit(child!);
    return found;
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      !HardwareKeyboard.instance.isAltPressed &&
      super.hitTestChildren(result, position: position);
  @override
  bool hitTestSelf(Offset position) => HardwareKeyboard.instance.isAltPressed;
  @override
  void handleEvent(PointerEvent event, BoxHitTestEntry entry) {
    if (event is PointerDownEvent) {
      _anchor = null;
      if (!HardwareKeyboard.instance.isAltPressed ||
          event.buttons != kPrimaryMouseButton) {
        cursors.clear();
        return;
      }
      final editor = _editor();
      if (editor == null) return;
      focus.requestFocus();
      _origin = event.position;
      _anchor = editor.getPositionForPoint(event.position).offset;
    } else if (_anchor != null &&
        (event is PointerMoveEvent || event is PointerUpEvent)) {
      final origin = _origin!;
      if ((event.position - origin).distance > 3) {
        final editor = _editor();
        if (editor != null) {
          cursors.rectangle(
            _anchor!,
            editor.getPositionForPoint(event.position).offset,
          );
        }
      } else if (event is PointerUpEvent) {
        cursors.toggle(_anchor!);
      }
      if (event is PointerUpEvent) _anchor = null;
    } else if (event is PointerCancelEvent) {
      _anchor = null;
    }
  }

  void _paintNumbers(
    Canvas canvas,
    Offset offset,
    RenderEditable editor,
    NoteLines index,
  ) {
    final text = cursors.controller.text;
    index.update(text);
    final top = editor.localToGlobal(Offset.zero, ancestor: this);
    final start = editor.getPositionForPoint(editor.localToGlobal(Offset.zero));
    final current = index.indexAt(cursors.controller.selection.extentOffset);
    canvas.save();
    canvas.translate(offset.dx, offset.dy + top.dy);
    canvas.clipRect(Rect.fromLTWH(0, 0, top.dx, editor.size.height));
    final label = TextPainter(textDirection: TextDirection.ltr);
    for (int i = index.indexAt(start.offset); i < index.starts.length; i++) {
      final caret = editor.getLocalRectForCaret(
        TextPosition(offset: index.starts[i]),
      );
      if (caret.top >= editor.size.height) break;
      if (caret.bottom <= 0) continue;
      final active = focus.hasFocus && i == current;
      label.text = TextSpan(
        text: '${i + 1}',
        style: TextStyle(
          fontSize: 11,
          color: active ? color : muted.withValues(alpha: .75),
          fontWeight: active ? FontWeight.bold : FontWeight.normal,
        ),
      );
      label.layout();
      label.paint(
        canvas,
        Offset(top.dx - 20 - label.width, caret.center.dy - label.height / 2),
      );
    }
    label.dispose();
    canvas.restore();
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    if (lines case final index?) {
      final editable = _editor();
      if (editable != null && editable.hasSize) {
        _paintNumbers(context.canvas, offset, editable, index);
      }
    }
    if (!focus.hasFocus ||
        !cursors.multiple ||
        !cursors.controller.value.composing.isCollapsed) {
      return;
    }
    final editor = _editor();
    if (editor == null) return;
    final origin = editor.localToGlobal(Offset.zero, ancestor: this) + offset;
    final canvas = context.canvas;
    canvas.save();
    canvas.translate(origin.dx, origin.dy);
    canvas.clipRect(Offset.zero & editor.size);
    for (final r in cursors.ranges.skip(1)) {
      if (r.end > cursors.controller.text.length) continue;
      if (!r.isCollapsed) {
        for (final box in editor.getBoxesForSelection(r)) {
          canvas.drawRect(
            box.toRect(),
            Paint()..color = color.withValues(alpha: 0.24),
          );
        }
      }
      final rect = editor.getLocalRectForCaret(r.extent);
      canvas.drawRect(
        Rect.fromLTWH(rect.left, rect.top, 2, rect.height),
        Paint()..color = color,
      );
    }
    canvas.restore();
  }
}
