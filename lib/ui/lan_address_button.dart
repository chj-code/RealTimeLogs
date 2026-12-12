import 'package:flutter/material.dart';
import '../relay/lan_address.dart';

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
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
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
