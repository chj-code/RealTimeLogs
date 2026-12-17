import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_app_console/ui/app_help.dart';

void main() {
  testWidgets('右上角帮助按当前功能打开，可切换、搜索和关闭', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(body: AppHelpButton(section: '硬件设备串口')),
      ),
    );
    await tester.tap(find.byTooltip('使用帮助'));
    await tester.pumpAndSettle();
    expect(find.textContaining('波特率'), findsWidgets);
    await tester.enterText(find.byType(TextField), '8787');
    await tester.pumpAndSettle();
    expect(find.textContaining('8787'), findsWidgets);
    await tester.tap(find.byTooltip('关闭帮助'));
    await tester.pumpAndSettle();
    expect(find.byType(Dialog), findsNothing);
  });
}
