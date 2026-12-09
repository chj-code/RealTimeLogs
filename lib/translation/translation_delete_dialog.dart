import 'package:flutter/material.dart';

/// Show references before confirming; references are informational, never edited.
class TranslationDeleteDialog extends StatelessWidget {
  const TranslationDeleteDialog({
    super.key,
    required this.translationKey,
    required this.references,
  });

  final String translationKey;
  final Future<List<Map<String, dynamic>>> references;

  @override
  Widget build(BuildContext context) =>
      FutureBuilder<List<Map<String, dynamic>>>(
        future: references,
        builder: (context, snapshot) {
          final loading = snapshot.connectionState != ConnectionState.done;
          final items = snapshot.data ?? [];
          return AlertDialog(
            title: const Text('确认删除翻译'),
            content: SizedBox(
              width: 680,
              height: 380,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText(translationKey),
                  const SizedBox(height: 10),
                  const Text(
                    '仅删除翻译，以下引用代码保持原样。同步到代码后删除生效；仍引用该 Key 的页面可能显示 Key 或出现编译错误。',
                  ),
                  const SizedBox(height: 12),
                  Expanded(
                    child: loading
                        ? const Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                CircularProgressIndicator(),
                                SizedBox(height: 12),
                                Text('正在搜索代码引用…'),
                              ],
                            ),
                          )
                        : snapshot.hasError
                        ? SingleChildScrollView(
                            child: Text('引用搜索失败，暂未删除：${snapshot.error}'),
                          )
                        : items.isEmpty
                        ? const Center(child: Text('未发现静态引用；动态引用需人工核对。'))
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('发现 ${items.length} 处引用'),
                              const SizedBox(height: 8),
                              Expanded(
                                child: ListView.separated(
                                  itemCount: items.length,
                                  separatorBuilder: (_, _) => const Divider(),
                                  itemBuilder: (_, index) {
                                    final item = items[index];
                                    return Padding(
                                      padding: const EdgeInsets.symmetric(
                                        vertical: 6,
                                      ),
                                      child: Column(
                                        crossAxisAlignment:
                                            CrossAxisAlignment.start,
                                        children: [
                                          SelectableText(
                                            '${item['file']}:${item['line']}',
                                            style: TextStyle(
                                              color: Theme.of(
                                                context,
                                              ).colorScheme.primary,
                                            ),
                                          ),
                                          const SizedBox(height: 4),
                                          SelectableText(
                                            '${item['code']}',
                                            style: const TextStyle(
                                              fontFamily: 'monospace',
                                              fontSize: 12,
                                            ),
                                          ),
                                        ],
                                      ),
                                    );
                                  },
                                ),
                              ),
                            ],
                          ),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 40),
                  backgroundColor: Theme.of(context).colorScheme.error,
                ),
                onPressed: loading || snapshot.hasError
                    ? null
                    : () => Navigator.pop(context, true),
                child: const Text('确认删除翻译'),
              ),
            ],
          );
        },
      );
}
