import 'package:flutter/material.dart';

import '../../shared/lan_address.dart';

/// Multiple interfaces open a menu; selecting any endpoint copies it.
class LanAddressButton extends StatelessWidget {
  const LanAddressButton({
    super.key,
    required this.addresses,
    required this.port,
    required this.onCopy,
  });

  final List<LanAddress> addresses;
  final int? port;
  final ValueChanged<String> onCopy;

  @override
  Widget build(BuildContext context) {
    if (addresses.isEmpty) return const Text('未检测到 IP');
    final multiple = addresses.length > 1;
    final endpoint = addresses.first.endpoint(port);
    final label = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 3, vertical: 4),
      child: FittedBox(
        alignment: Alignment.centerLeft,
        fit: BoxFit.scaleDown,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              endpoint,
              style: Theme.of(context).textTheme.labelMedium?.copyWith(
                fontWeight: FontWeight.w600,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(width: 4),
            Icon(multiple ? Icons.expand_more : Icons.copy_rounded, size: 15),
          ],
        ),
      ),
    );
    if (!multiple) {
      return Tooltip(
        message: '点击复制 $endpoint · ${addresses.first.interfaceName}',
        child: InkWell(onTap: () => onCopy(endpoint), child: label),
      );
    }
    return PopupMenuButton<String>(
      tooltip: '查看全部 ${addresses.length} 个地址，点击一项复制',
      onSelected: onCopy,
      itemBuilder: (_) => [
        for (final item in addresses)
          PopupMenuItem(
            value: item.endpoint(port),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(item.endpoint(port)),
                      Text(
                        item.interfaceName,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                const Icon(Icons.copy_rounded, size: 16),
              ],
            ),
          ),
      ],
      child: label,
    );
  }
}

/// 顶栏与收起后的侧栏共用同一份服务地址。刷新时保留菜单，复制后关闭。
class LanAddressMenu extends StatelessWidget {
  const LanAddressMenu({
    super.key,
    required this.child,
    required this.addresses,
    required this.hostname,
    required this.port,
    required this.onCopy,
    required this.onRefresh,
  });

  final Widget child;
  final List<LanAddress> addresses;
  final String hostname;
  final int? port;
  final ValueChanged<String> onCopy;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    Widget item(String address, String label, IconData icon) {
      final endpoint = port == null ? address : '$address:$port';
      return MenuItemButton(
        leadingIcon: Icon(icon, size: 18),
        trailingIcon: const Icon(Icons.copy_rounded, size: 16),
        onPressed: () => onCopy(endpoint),
        child: SizedBox(
          width: 210,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                endpoint,
                style: theme.textTheme.bodyMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return MenuAnchor(
      alignmentOffset: const Offset(0, 5),
      consumeOutsideTap: true,
      menuChildren: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text(
                port == null ? '端口无效' : '端口 $port',
                style: theme.textTheme.titleSmall,
              ),
              TextButton.icon(
                style: TextButton.styleFrom(minimumSize: const Size(0, 32)),
                icon: const Icon(Icons.refresh_rounded, size: 16),
                label: const Text('刷新'),
                onPressed: onRefresh,
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        if (addresses.isEmpty)
          const Padding(padding: EdgeInsets.all(12), child: Text('未检测到局域网 IP')),
        for (final address in addresses)
          item(address.address, address.interfaceName, Icons.lan_outlined),
        if (hostname.isNotEmpty && !addresses.any((a) => a.address == hostname))
          item(hostname, '本机主机名 · 需局域网支持解析', Icons.computer_outlined),
      ],
      builder: (context, controller, child) => Tooltip(
        message: '查看连接地址和端口',
        child: InkWell(
          borderRadius: BorderRadius.circular(20),
          onTap: () =>
              controller.isOpen ? controller.close() : controller.open(),
          child: child,
        ),
      ),
      child: child,
    );
  }
}
