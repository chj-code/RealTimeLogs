import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'note_format.dart';
import 'note_store.dart';
import 'note_txt.dart';

Future<ui.Image> decodeNoteImage(Uint8List bytes, int width) async {
  final codec = await ui.instantiateImageCodec(
    bytes,
    targetWidth: width,
    allowUpscaling: false,
  );
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

/// 保存矢量绘图指令，预览和导出使用完全相同的宽度、字体和换行。
class NotePicture {
  NotePicture._(this.picture, this.width, this.height);
  final ui.Picture picture;
  final int width, height;

  static Future<NotePicture> build(
    Note note,
    NoteStore store,
    int width, {
    required bool dark,
  }) async {
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    final images = <ui.Image>[];
    const padding = 24.0;
    final inner = width - 2 * padding;
    var y = padding;
    void paragraph(TextSpan span) {
      final painter = TextPainter(text: span, textDirection: TextDirection.ltr);
      try {
        painter.layout(maxWidth: inner);
        painter.paint(canvas, Offset(padding, y));
        y += painter.height.ceil() + 12;
      } finally {
        painter.dispose();
      }
    }

    try {
      canvas.drawColor(
        dark ? const Color(0xff171b24) : Colors.white,
        BlendMode.src,
      );
      if (note.title.trim().isNotEmpty) {
        paragraph(
          TextSpan(
            text: note.title,
            style: noteStyle.copyWith(
              fontSize: 22,
              fontWeight: FontWeight.bold,
              color: dark ? Colors.white : const Color(0xff142139),
            ),
          ),
        );
      }
      for (final block in noteBlocks(
        note.text,
        format: note.format,
        language: note.language,
        dark: dark,
      )) {
        if (block.span case final span?) {
          paragraph(span);
        } else {
          final file = store.image(block.image!);
          if (!await file.exists()) {
            throw const FormatException('有图片缺失，请重新插入后导出');
          }
          final image = await decodeNoteImage(
            await file.readAsBytes(),
            inner.floor(),
          );
          images.add(image);
          canvas.drawImage(image, Offset(padding, y), Paint());
          y += image.height + 12;
        }
      }
      final height = (y + padding - 12).ceil();
      if (height > 200000 || width * height > 100000000) {
        throw const FormatException('图片超过 1 亿像素或 20 万像素高，请缩小宽度或分篇导出');
      }
      return NotePicture._(recorder.endRecording(), width, height);
    } finally {
      if (recorder.isRecording) recorder.endRecording().dispose();
      for (final image in images) {
        image.dispose();
      }
    }
  }

  /// 每次只栅格化一小段。各段送入同一 zlib 流，避免长图超过 GPU 单张纹理上限。
  Future<Uint8List> png({void Function(double)? progress}) async {
    final header = ByteData(13)
      ..setUint32(0, width)
      ..setUint32(4, height)
      ..setUint8(8, 8)
      ..setUint8(9, 6);
    final bytes = BytesBuilder(copy: false)
      ..add([137, 80, 78, 71, 13, 10, 26, 10]);
    void chunk(String type, List<int> data) {
      final name = ascii.encode(type);
      var crc = 0xffffffff;
      for (final part in [name, data]) {
        for (final v in part) {
          crc = _crcTable[(crc ^ v) & 255] ^ (crc >>> 8);
        }
      }
      bytes
        ..add((ByteData(4)..setUint32(0, data.length)).buffer.asUint8List())
        ..add(name)
        ..add(data)
        ..add(
          (ByteData(4)..setUint32(0, crc ^ 0xffffffff)).buffer.asUint8List(),
        );
    }

    chunk('IHDR', header.buffer.asUint8List());
    final compressor = ZLibEncoder().startChunkedConversion(
      ByteConversionSink.withCallback((data) => chunk('IDAT', data)),
    );
    for (int y = 0; y < height; y += 512) {
      final h = min(512, height - y);
      final recorder = ui.PictureRecorder();
      Canvas(recorder)
        ..translate(0, -y.toDouble())
        ..drawPicture(picture);
      final slice = recorder.endRecording();
      try {
        final image = await slice.toImage(width, h);
        try {
          final pixels = (await image.toByteData(
            format: ui.ImageByteFormat.rawRgba,
          ))!.buffer.asUint8List();
          final stride = width * 4;
          final scanlines = Uint8List(h * (stride + 1));
          for (var i = 0; i < h; i++) {
            final start = i * (stride + 1) + 1;
            scanlines.setRange(start, start + stride, pixels, i * stride);
          }
          compressor.add(scanlines);
        } finally {
          image.dispose();
        }
      } finally {
        slice.dispose();
      }
      progress?.call((y + h) / height);
    }
    compressor.close();
    chunk('IEND', const []);
    return bytes.takeBytes();
  }

  static final _crcTable = List.generate(256, (value) {
    for (var i = 0; i < 8; i++) {
      value = value.isOdd ? (value >>> 1) ^ 0xedb88320 : value >>> 1;
    }
    return value;
  });
}

class NoteExportDialog extends StatefulWidget {
  const NoteExportDialog(this.note, this.store, {super.key, this.selectedText});
  final String? selectedText;
  final Note note;
  final NoteStore store;
  @override
  State<NoteExportDialog> createState() => _NoteExportDialogState();
}

class _NoteExportDialogState extends State<NoteExportDialog> {
  int _width = 960, _render = 0;
  bool _dark = false, _includeTitle = true, _onlySelection = false;
  NotePicture? _page;
  String? _error;
  double? _progress;

  @override
  void initState() {
    super.initState();
    _layout();
  }

  @override
  void dispose() {
    _page?.picture.dispose();
    super.dispose();
  }

  Future<void> _layout() async {
    final version = ++_render;
    setState(() {
      _error = null;
      _page?.picture.dispose();
      _page = null;
    });
    try {
      final page = await NotePicture.build(
        widget.note.change(
          title: _includeTitle ? widget.note.title : '',
          text: _onlySelection ? widget.selectedText : widget.note.text,
        ),
        widget.store,
        _width,
        dark: _dark,
      );
      if (!mounted || _render != version) {
        page.picture.dispose();
        return;
      }
      setState(() => _page = page);
    } catch (e) {
      if (mounted && version == _render) setState(() => _error = e.toString());
    }
  }

  Future<void> _save() async {
    setState(() {
      _progress = 0;
      _error = null;
    });
    try {
      final bytes = await _page!.png(
        progress: (v) {
          if (mounted) setState(() => _progress = v);
        },
      );
      if (!mounted) return;
      final saved = await FilePicker.saveFile(
        dialogTitle: '保存笔记长图',
        fileName: noteFileName(widget.note, 'png'),
        mimeType: 'image/png',
        bytes: bytes,
      );
      if (mounted && saved != null) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) setState(() => _error = '生成失败 · $e');
    } finally {
      if (mounted) setState(() => _progress = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final busy = _progress != null, page = _page;
    return PopScope(
      canPop: !busy,
      child: Dialog(
        insetPadding: const EdgeInsets.all(18),
        child: SizedBox(
          width: 920,
          height: 760,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '生成长图',
                        style: Theme.of(context).textTheme.titleMedium,
                      ),
                    ),
                    const Text('深色'),
                    Switch(
                      value: _dark,
                      onChanged: busy
                          ? null
                          : (v) {
                              _dark = v;
                              _layout();
                            },
                    ),
                    IconButton(
                      tooltip: '关闭',
                      onPressed: busy ? null : () => Navigator.pop(context),
                      icon: const Icon(Icons.close),
                    ),
                  ],
                ),
                Row(
                  children: [
                    PopupMenuButton<int>(
                      tooltip: '常用宽度',
                      enabled: !busy,
                      onSelected: (width) {
                        _width = width;
                        _layout();
                      },
                      itemBuilder: (_) => [
                        for (final w in [480, 720, 960, 1080, 1280, 1440, 1920])
                          CheckedPopupMenuItem(
                            value: w,
                            checked: _width == w,
                            child: Text('$w px'),
                          ),
                      ],
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('宽度 $_width px'),
                          const Icon(Icons.arrow_drop_down, size: 16),
                        ],
                      ),
                    ),
                    Expanded(
                      child: Slider(
                        min: 320,
                        max: 1920,
                        divisions: 40,
                        value: _width.toDouble(),
                        onChanged: busy
                            ? null
                            : (v) => setState(() => _width = v.round()),
                        onChangeEnd: busy ? null : (_) => _layout(),
                      ),
                    ),
                  ],
                ),
                if (widget.note.title.trim().isNotEmpty ||
                    widget.selectedText != null)
                  Row(
                    children: [
                      if (widget.note.title.trim().isNotEmpty) ...[
                        Checkbox(
                          value: _includeTitle,
                          visualDensity: VisualDensity.compact,
                          onChanged: busy
                              ? null
                              : (v) {
                                  _includeTitle = v!;
                                  _layout();
                                },
                        ),
                        const Text('包含标题'),
                      ],
                      if (widget.selectedText != null) ...[
                        Checkbox(
                          value: _onlySelection,
                          visualDensity: VisualDensity.compact,
                          onChanged: busy
                              ? null
                              : (v) {
                                  _onlySelection = v!;
                                  _layout();
                                },
                        ),
                        const Text('仅选中内容'),
                      ],
                    ],
                  ),
                Expanded(
                  child: ColoredBox(
                    color: Theme.of(
                      context,
                    ).colorScheme.surfaceContainerHighest,
                    child: page == null
                        ? Center(
                            child: _error == null
                                ? const CircularProgressIndicator()
                                : const Icon(Icons.broken_image_outlined),
                          )
                        : LayoutBuilder(
                            builder: (context, c) {
                              final scale = min(1.0, c.maxWidth / page.width);
                              return ListView.builder(
                                key: ValueKey(page),
                                itemCount: (page.height / 512).ceil(),
                                itemBuilder: (_, i) => Center(
                                  child: CustomPaint(
                                    size: Size(
                                      page.width * scale,
                                      min(512, page.height - i * 512) * scale,
                                    ),
                                    painter: _PreviewTile(page, i * 512, scale),
                                  ),
                                ),
                              );
                            },
                          ),
                  ),
                ),
                if (_error != null)
                  Text(
                    _error!,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                if (busy) LinearProgressIndicator(value: _progress),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        page == null ? '' : '${page.width} × ${page.height} px',
                      ),
                    ),
                    FilledButton.icon(
                      style: FilledButton.styleFrom(
                        minimumSize: const Size(0, 38),
                      ),
                      onPressed: busy || page == null || _width != page.width
                          ? null
                          : _save,
                      icon: const Icon(Icons.download, size: 17),
                      label: const Text('保存 PNG'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PreviewTile extends CustomPainter {
  _PreviewTile(this.page, this.top, this.scale);
  final NotePicture page;
  final int top;
  final double scale;
  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..save()
      ..clipRect(Offset.zero & size)
      ..scale(scale)
      ..translate(0, -top.toDouble())
      ..drawPicture(page.picture)
      ..restore();
  }

  @override
  bool shouldRepaint(_PreviewTile old) =>
      old.page != page || old.top != top || old.scale != scale;
}
