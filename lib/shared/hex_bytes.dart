abstract final class HexBytes {
  /// 文本或 HEX 输入转字节。HEX 允许空格，按两个字符一个字节。
  static List<int> parse(String text) {
    final hex = text.replaceAll(RegExp(r'\s|0x|,'), '');
    if (hex.length.isOdd || !RegExp(r'^[0-9a-fA-F]*$').hasMatch(hex)) {
      throw const FormatException('HEX 需为成对的十六进制字符');
    }
    return [
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ];
  }

  static String format(List<int> bytes) => bytes
      .map((b) => b.toRadixString(16).padLeft(2, '0').toUpperCase())
      .join(' ');
}
