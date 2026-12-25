import 'package:flutter/material.dart';
import 'package:flutter_app_console/device_log/firmware/flash_confirmation_dialog.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const path =
      r'C:\用户\下载\long folder\firmware\release\boards\ESP32-C3\production\build\printer-v3.2.1.bin';
  Future<void> open(
    WidgetTester tester, {
    bool dark = false,
    bool merged = true,
    bool erase = false,
    bool eraseFirst = false,
    bool skip = false,
    bool running = false,
    Size size = const Size(1440, 900),
    ValueChanged<bool?>? onResult,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: dark ? ShellTheme.dark() : ShellTheme.light(),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                final result = await showDialog<bool>(
                  context: context,
                  barrierDismissible: false,
                  builder: (_) => FlashConfirmationDialog(
                    port: '/dev/cu.wchusbserial10',
                    flashBaud: 921600,
                    deviceChip: skip ? 'ESP32-S3' : 'ESP32-C3',
                    firmwarePath: path,
                    firmware: {
                      'chip_name': 'ESP32-C3',
                      'name': 'printer-v3.2.1.bin',
                      'image_type': merged ? 'merged' : 'app',
                      if (merged) 'app_offset': '0x10000',
                      'size': 1572864,
                    },
                    address: merged ? '0x0' : '0x110000',
                    eraseOnly: erase,
                    eraseFirst: eraseFirst,
                    skipChipCheck: skip,
                    running: running,
                  ),
                );
                onResult?.call(result);
              },
              child: const Text('打开'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开'));
    await tester.pumpAndSettle();
  }

  testWidgets('长路径不撑宽弹窗，区分整包起点和包内应用，取消返回 false', (tester) async {
    bool? accepted;
    await open(tester, running: true, onResult: (v) => accepted = v);
    expect(
      tester
          .getSize(
            find
                .descendant(
                  of: find.byType(Dialog),
                  matching: find.byType(Material),
                )
                .first,
          )
          .width,
      lessThanOrEqualTo(480),
    );
    expect(find.text('printer-v3.2.1.bin'), findsOneWidget);
    expect(find.byTooltip(path), findsOneWidget);
    expect(find.text('0x0'), findsOneWidget);
    expect(find.textContaining('921600'), findsOneWidget);
    expect(find.textContaining('0x10000'), findsOneWidget);
    expect(find.textContaining('停止实时采集'), findsOneWidget);
    expect(find.textContaining('不整片擦除'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(accepted, isFalse);
  });

  testWidgets('深色小窗口可查看校验风险，确认只返回选择结果', (tester) async {
    bool? accepted;
    await open(
      tester,
      merged: false,
      skip: true,
      dark: true,
      size: const Size(390, 400),
      onResult: (v) => accepted = v,
    );
    expect(tester.takeException(), isNull);
    expect(find.text('0x110000'), findsOneWidget);
    expect(find.textContaining('ESP32-S3'), findsWidgets);
    expect(find.textContaining('ESP32-C3'), findsWidgets);
    expect(find.textContaining('跳过芯片校验'), findsWidgets);
    expect(find.textContaining('包内应用'), findsNothing);
    await tester.tap(find.text('确认烧录'));
    await tester.pumpAndSettle();
    expect(accepted, isTrue);
  });

  testWidgets('先擦后写在确认按钮上标明擦除', (tester) async {
    await open(tester, eraseFirst: true);
    expect(find.text('确认擦除并烧录'), findsOneWidget);
    expect(find.textContaining('不可恢复'), findsWidgets);
  });

  testWidgets('单独擦除不显示固件和写入地址', (tester) async {
    await open(tester, erase: true, dark: true);
    expect(find.text('确认整片擦除'), findsOneWidget);
    expect(find.text('printer-v3.2.1.bin'), findsNothing);
    expect(find.textContaining('0x0'), findsNothing);
    expect(find.textContaining('921600'), findsNothing);
    expect(find.textContaining('不可恢复'), findsWidgets);
  });
}
