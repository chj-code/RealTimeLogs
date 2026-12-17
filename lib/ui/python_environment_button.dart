import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import '../translation/translation_python.dart';

class PythonEnvironmentButton extends StatelessWidget {
  const PythonEnvironmentButton({super.key, required this.environment});
  final PythonEnvironment environment;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: environment,
    builder: (context, _) {
      final valid = environment.version.isNotEmpty;
      return Tooltip(
        message: valid ? environment.path : '选择所有工具共用的 Python 3.12+',
        child: TextButton.icon(
          onPressed: () => showDialog<void>(
            context: context,
            builder: (_) => _PythonDialog(environment),
          ),
          icon: Icon(
            valid ? Icons.terminal : Icons.settings_outlined,
            size: 16,
          ),
          label: Text(
            valid ? 'Python ${environment.version}' : '配置 Python 环境',
            style: const TextStyle(fontSize: 12),
          ),
        ),
      );
    },
  );
}

class _PythonDialog extends StatefulWidget {
  const _PythonDialog(this.environment);
  final PythonEnvironment environment;
  @override
  State<_PythonDialog> createState() => _PythonDialogState();
}

class _PythonDialogState extends State<_PythonDialog> {
  late final input = TextEditingController(text: widget.environment.path);
  late String error = widget.environment.error;
  bool busy = false;

  @override
  void dispose() {
    input.dispose();
    super.dispose();
  }

  Future<void> run(Future<void> Function() action) async {
    setState(() {
      busy = true;
      error = '';
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('配置 Python 环境'),
    content: SizedBox(
      width: 520,
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('所有工具共用此解释器。请选择 Python 3.12 或更高版本，支持虚拟环境。'),
            const SizedBox(height: 20),
            TextField(
              controller: input,
              enabled: !busy,
              autofocus: true,
              decoration: InputDecoration(
                border: const OutlineInputBorder(),
                labelText: 'Python 可执行文件',
                hintText: Platform.isWindows
                    ? r'C:\Python312\python.exe'
                    : '/opt/homebrew/bin/python3',
                suffixIcon: IconButton(
                  tooltip: '浏览文件',
                  icon: const Icon(Icons.folder_open),
                  onPressed: busy
                      ? null
                      : () => run(() async {
                          final files = await FilePicker.pickFiles(
                            dialogTitle: '选择 Python 可执行文件',
                          );
                          if (mounted &&
                              files.isNotEmpty &&
                              files.first.path != null) {
                            input.text = files.first.path!;
                          }
                        }),
                ),
              ),
            ),
            TextButton(
              onPressed: busy
                  ? null
                  : () => run(() async {
                      final result = await TranslationPython.probe('python3');
                      if (mounted) input.text = result.path;
                    }),
              child: const Text('自动查找'),
            ),
            if (busy) const LinearProgressIndicator(),
            if (error.isNotEmpty)
              SelectableText(
                error,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: busy ? null : () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: busy
            ? null
            : () => run(() async {
                await widget.environment.save(input.text);
                if (context.mounted) Navigator.pop(context);
              }),
        child: const Text('验证并保存'),
      ),
    ],
  );
}
