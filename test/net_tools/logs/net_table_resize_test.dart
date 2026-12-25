import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/logs/probe_log.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_test/flutter_test.dart';

Widget _app(Widget child) => MaterialApp(
  home: Scaffold(
    body: SelectionArea(child: SizedBox(width: 600, height: 300, child: child)),
  ),
);

double _left(WidgetTester tester, String text) =>
    tester.getTopLeft(find.text(text)).dx;

void main() {
  testWidgets('NetTable 拖动表头分隔线调整相邻两列，双击恢复', (tester) async {
    await tester.pumpWidget(
      _app(
        const NetTable(
          columns: ['甲', '乙', '丙'],
          rows: [
            ['a', 'b', 'c'],
          ],
        ),
      ),
    );
    final b0 = _left(tester, 'b'), c0 = _left(tester, 'c');
    final handle = find.byType(NetColumnHandle).first;
    expect(find.byType(NetColumnHandle), findsNWidgets(2));

    await tester.drag(handle, const Offset(80, 0));
    await tester.pumpAndSettle();
    expect(_left(tester, 'b'), closeTo(b0 + 80, 2));
    expect(_left(tester, '乙'), closeTo(_left(tester, 'b'), 0.5));
    expect(_left(tester, 'c'), closeTo(c0, 0.5));

    await tester.drag(handle, const Offset(1000, 0));
    await tester.pumpAndSettle();
    expect(_left(tester, 'c') - _left(tester, 'b'), greaterThanOrEqualTo(31));

    await tester.tap(handle);
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(handle);
    await tester.pumpAndSettle();
    expect(_left(tester, 'b'), closeTo(b0, 0.5));
    expect(tester.takeException(), isNull);
  });

  testWidgets('ProbeLogTable 拖动列右边线只改这一列', (tester) async {
    final log = ProbeLog([('序号', 80), ('结果', 120), ('耗时', 100)]);
    log.prepend([
      ProbeRow(NetState.ok, ['1', '成功', '12 ms']),
    ]);
    await tester.pumpWidget(_app(ProbeLogTable(log, title: '日志')));
    await tester.pump();
    final r0 = _left(tester, '成功'), t0 = _left(tester, '12 ms');

    await tester.drag(find.byType(NetColumnHandle).first, const Offset(60, 0));
    await tester.pumpAndSettle();
    expect(_left(tester, '成功'), closeTo(r0 + 60, 2));
    expect(_left(tester, '12 ms'), closeTo(t0 + 60, 2));

    await tester.drag(
      find.byType(NetColumnHandle).first,
      const Offset(-500, 0),
    );
    await tester.pumpAndSettle();
    expect(_left(tester, '成功') - _left(tester, '1'), closeTo(40, 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('相邻两列已窄于最小宽度时拖动不抛异常', (tester) async {
    await tester.pumpWidget(
      _app(
        const NetTable(
          columns: ['甲', '乙', '丙'],
          flex: [1, 1, 30],
          rows: [
            ['a', 'b', 'c'],
          ],
        ),
      ),
    );
    final handle = find.byType(NetColumnHandle).first;
    await tester.drag(handle, const Offset(40, 0));
    await tester.drag(handle, const Offset(-40, 0));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('NetDropdown 可空类型可以选回 null（全部）', (tester) async {
    String? picked = 'x';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => NetDropdown<String?>(
              label: '筛选',
              value: picked,
              width: 200,
              items: const {null: '全部', 'x': '项 X'},
              onChanged: (v) => setState(() => picked = v),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byType(DropdownButtonFormField<String?>));
    await tester.pumpAndSettle();
    await tester.tap(find.text('全部').last);
    await tester.pumpAndSettle();
    expect(picked, isNull);
  });
}
