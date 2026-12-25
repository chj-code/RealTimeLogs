import 'package:flutter/material.dart';

import '../core/app_identity.dart';
import '../shared/peer_target.dart';

class TranslationInvitation {
  const TranslationInvitation(this.target, this.editable);
  final PeerTarget target;
  final bool editable;
}

class TranslationInviteDialog extends StatefulWidget {
  const TranslationInviteDialog({super.key, required this.initialTarget});
  final String initialTarget;
  @override
  State<TranslationInviteDialog> createState() =>
      _TranslationInviteDialogState();
}

class _TranslationInviteDialogState extends State<TranslationInviteDialog> {
  late final TextEditingController address;
  late final TextEditingController port;
  bool editable = false;
  @override
  void initState() {
    super.initState();
    final previous = PeerTarget.tryParse(widget.initialTarget);
    address = TextEditingController(
      text: previous?.host ?? widget.initialTarget,
    );
    port = TextEditingController(text: '${previous?.port ?? 8787}');
  }

  @override
  void dispose() {
    address.dispose();
    port.dispose();
    super.dispose();
  }

  PeerTarget? get target =>
      PeerTarget.tryParse('${address.text.trim()}:${port.text.trim()}');

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('邀请翻译协作者'),
    content: SizedBox(
      width: 430,
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: address,
              autofocus: true,
              decoration: InputDecoration(
                errorText: address.text.contains(':')
                    ? '请检查地址和端口（1024–65535）'
                    : null,
                labelText: '对方 IP / 主机名',
                hintText: '可粘贴 IP:端口',
              ),
              onChanged: (value) => setState(() {
                final pasted = value.contains(':')
                    ? PeerTarget.tryParse(value)
                    : null;
                if (pasted != null) {
                  address.value = TextEditingValue(
                    text: pasted.host,
                    selection: TextSelection.collapsed(
                      offset: pasted.host.length,
                    ),
                  );
                  port.text = '${pasted.port}';
                }
              }),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: port,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                errorText: PeerTarget.parsePort(port.text.trim()) == null
                    ? '请输入 1024–65535 之间的整数'
                    : null,
                labelText: '端口（1024–65535）',
                hintText: '8787',
              ),
              onChanged: (_) => setState(() {}),
            ),
            SwitchListTile(
              title: const Text('允许编辑并提交译文'),
              subtitle: const Text('关闭时仅可查看翻译及搜索引用'),
              value: editable,
              onChanged: (value) => setState(() => editable = value),
            ),
            const Text(
              '共享翻译及按 Key 查询的源码片段。请对方打开「$appDisplayName」并开启连接服务。本机协作者测试窗口会自动开启。',
            ),
          ],
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size(0, 40)),
        onPressed: target == null
            ? null
            : () => Navigator.pop(
                context,
                TranslationInvitation(target!, editable),
              ),
        child: const Text('发送邀请'),
      ),
    ],
  );
}
