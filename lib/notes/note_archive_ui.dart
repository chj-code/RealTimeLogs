part of 'note_page.dart';

extension _LibraryUi on NotePageState {
  Future<void> _autoBackup() async {
    if (!_keepLayout || widget.parentPane != null || !mounted) return;
    final days = _shelf.data['backupDays'];
    if (days != 1 && days != 7) return;
    try {
      await _store.snapshotLibrary(intervalDays: days);
    } catch (e) {
      _tell('自动备份未完成 · $e');
    }
  }

  Future<void> _attachments() async {
    final matches = noteAssetPattern.allMatches(_note.text).toList();
    final id = _note.id;
    final choice = await showDialog<int>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text('本篇附件 · ${matches.length}'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c, -1),
            child: const Text('添加附件（最多 24 MB）'),
          ),
          for (final (i, m) in matches.indexed)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, i),
              child: Text(
                '另存 · ${m[0]!.split('](').first}]',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
      ),
    );
    if (!mounted || choice == null || id != _note.id) return;
    if (choice < 0) {
      final file = (await FilePicker.pickFiles()).firstOrNull;
      if (file == null) return;
      if ((await file.length() ?? 0) > 24 * 1024 * 1024) {
        throw const FormatException('附件超过 24 MB');
      }
      final bytes = await file.readAsBytes();
      if (bytes.length > 24 * 1024 * 1024) {
        throw const FormatException('附件超过 24 MB');
      }
      final key = await _store.addImage(bytes);
      final name = file.name.replaceAll(RegExp(r'[\[\]\r\n]'), '_');
      if (mounted && id == _note.id && !_frozen) {
        _insert('\n[附件 · $name](attachment:$key)\n');
      }
    } else {
      final match = matches[choice];
      final bytes = await _store.image(match[1]!).readAsBytes();
      final name = match[0]!
          .split('](')
          .first
          .replaceFirst(RegExp(r'^!?\[(?:附件 · )?'), '')
          .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
      await FilePicker.saveFile(
        fileName: name.isEmpty ? 'attachment.bin' : name,
        bytes: bytes,
      );
    }
  }

  Future<void> _library() async {
    if (!await flush() || !mounted) return;
    final usage = await _store.usage(), files = await _store.restorePoints();
    if (!mounted) return;
    String size(int b) => b < 1024 * 1024
        ? '${(b / 1024).toStringAsFixed(1)} KB'
        : '${(b / 1048576).toStringAsFixed(1)} MB';
    final picked = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('备份与存储'),
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Text(
              '笔记 ${size(usage.notes)}  ·  历史 ${size(usage.history)}\n附件 ${usage.count} 个 · ${size(usage.assets)}  ·  本机备份 ${size(usage.backups)}\n\n包含所有笔记、回收站、历史和附件。备份未加密，迁移请复制整个备份文件夹。',
            ),
          ),
          for (final label in ['创建全量备份', '从 .notes 清单恢复副本', '立即增量备份'])
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, label),
              child: Text(label),
            ),
          const Divider(),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 24),
            child: Text('自动增量备份（使用记事本时执行）'),
          ),
          Wrap(
            alignment: WrapAlignment.center,
            children: [
              for (final (days, name) in [(0, '关闭'), (1, '每天'), (7, '每周')])
                ChoiceChip(
                  label: Text(name),
                  selected: (_shelf.data['backupDays'] ?? 0) == days,
                  onSelected: (_) => Navigator.pop(c, 'backupDays:$days'),
                ),
            ],
          ),
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 24),
            child: Text('每篇历史快照上限'),
          ),
          Wrap(
            alignment: WrapAlignment.center,
            children: [
              for (final count in [10, 30, 50, 100])
                ChoiceChip(
                  label: Text('$count 份'),
                  selected: (_shelf.data['historyLimit'] ?? 10) == count,
                  onSelected: (_) => Navigator.pop(c, 'historyLimit:$count'),
                ),
            ],
          ),
          if (files.isNotEmpty) const Divider(),
          for (final path in files)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, path),
              child: Text(
                '恢复副本 · ${File(path).lastModifiedSync().toString().substring(0, 19)}',
              ),
            ),
        ],
      ),
    );
    if (picked == null || !mounted) return;
    if (picked.startsWith('backupDays:') ||
        picked.startsWith('historyLimit:')) {
      final parts = picked.split(':'),
          patch = {parts.first: int.parse(parts.last)};
      await _store.patchSettings(patch);
      _shelf.data.addAll(patch);
      if (parts.first == 'backupDays') await _autoBackup();
      return;
    }
    if (picked == '创建全量备份' || picked == '立即增量备份') {
      final full = picked == '创建全量备份';
      final folder = full ? await FilePicker.pickDirectory() : null;
      if (full && folder == null) return;
      final result = await _store.snapshotLibrary(
        destination: folder == null ? null : Directory.fromUri(folder),
      );
      _tell('已备份 · $result');
      return;
    }
    final path = files.contains(picked)
        ? picked
        : (await FilePicker.pickFiles(
            type: FileType.custom,
            allowedExtensions: ['notes'],
          )).firstOrNull?.path;
    if (path == null || !mounted) return;
    final agreed = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('恢复为独立副本？'),
        content: const Text('备份中的笔记和回收站记录将以新编号导入，已有内容保持不变。重复导入会产生重复笔记。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            child: const Text('导入副本'),
          ),
        ],
      ),
    );
    if (agreed != true || !mounted) return;
    final total = await _store.restoreLibrary(File(path));
    _shelf.data.addAll(await _store.settings());
    if (!mounted) return;
    await refresh();
    _tell('已恢复 $total 篇笔记（含回收站）');
  }
}
