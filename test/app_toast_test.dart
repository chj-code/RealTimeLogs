import 'package:flutter/material.dart';
import 'package:flutter_app_console/ui/app_toast.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('全局提示居中显示，新消息替换旧消息，计时独立且不拦截点击', (tester) async {
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        builder: AppToast.builder,
        home: Scaffold(
          body: Center(
            child: Builder(
              builder: (context) {
                return TextButton(
                  onPressed: () => AppToast.show(
                    context,
                    ++taps == 1 ? '扫描完成，发现 1 个串口' : '已复制',
                  ),
                  child: const Text('触发'),
                );
              },
            ),
          ),
        ),
      ),
    );
    final button = find.text('触发');
    final first = find.text('扫描完成，发现 1 个串口');
    await tester.tap(button);
    await tester.pump();
    expect(tester.getCenter(first), tester.getCenter(button));
    await tester.pump(const Duration(seconds: 2));
    await tester.tap(button);
    await tester.pump();
    expect(first, findsNothing);
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('已复制'), findsOneWidget);
    await tester.pump(const Duration(seconds: 2));
    expect(find.text('已复制'), findsNothing);
    expect(taps, 2);
  });

  testWidgets('弹窗上方的长路径提示可自动消失，关闭弹窗不重放', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        builder: AppToast.builder,
        home: const Scaffold(body: Text('主页')),
      ),
    );
    final context = tester.element(find.text('主页'));
    showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(title: Text('本地日志')),
    );
    await tester.pumpAndSettle();
    final message = '已保存到 /${'很长的路径/' * 80}test.log';
    AppToast.show(context, message);
    await tester.pump();
    expect(find.text(message), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 6));
    expect(find.text(message), findsNothing);
    Navigator.of(context).pop();
    await tester.pumpAndSettle();
    expect(find.text(message), findsNothing);
    AppToast.show(context, '即将关闭');
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 6));
    expect(tester.takeException(), isNull);
  });
}
