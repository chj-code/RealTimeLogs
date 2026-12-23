import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_app_console/net_tools/diagnostic_report.dart';
import 'package:flutter_app_console/net_tools/net_ui.dart';
import 'package:flutter_app_console/net_tools/protocol_tools_page.dart';
import 'package:flutter_app_console/net_tools/tools_debug.dart';
import 'package:flutter_app_console/net_tools/tools_mqtt.dart';
import 'package:flutter_app_console/net_tools/tools_ws.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('深色窄窗口切换三种协议，保留草稿并共用诊断报告', (tester) async {
    tester.view.physicalSize = const Size(960, 560);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final book = ReportBook();
    addTearDown(book.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: ShellTheme.dark(),
        home: Scaffold(body: ProtocolToolsPage(book: book)),
      ),
    );
    expect(find.byType(SocketTool), findsOneWidget);
    expect(tester.getCenter(find.text('TCP/UDP').first).dx, lessThan(50));
    expect(
      tester.getCenter(find.text('MQTT')).dy,
      greaterThan(tester.getCenter(find.text('WebSocket')).dy),
    );
    expect(
      tester.getTopRight(find.widgetWithText(NetButton, '连接')).dx,
      closeTo(940, 1),
    );
    expect(find.byType(MqttTool, skipOffstage: false), findsNothing);
    await tester.enterText(find.byType(TextField).first, 'example.test');
    await tester.tap(find.text('WebSocket'));
    await tester.pumpAndSettle();
    expect(find.byType(WebSocketTool), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'ws://localhost:8123');
    await tester.tap(find.text('MQTT'));
    await tester.pumpAndSettle();
    expect(ReportScope.read(tester.element(find.byType(MqttTool))), same(book));
    await tester.tap(find.text('WebSocket'));
    await tester.pumpAndSettle();
    expect(find.text('ws://localhost:8123'), findsOneWidget);
    await tester.tap(find.text('TCP/UDP'));
    await tester.pumpAndSettle();
    expect(find.text('example.test'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('切到其他协议和顶栏页面后，已连接的本机 TCP 仍接收消息', (tester) async {
    final book = ReportBook();
    addTearDown(book.dispose);
    late ServerSocket server;
    late Socket peer;
    late Completer<void> connected;
    await tester.runAsync(() async {
      connected = Completer<void>();
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((socket) {
        peer = socket;
        connected.complete();
      });
    });
    addTearDown(() async {
      if (connected.isCompleted) peer.destroy();
      await server.close();
    });
    Widget host(int index) => MaterialApp(
      theme: ShellTheme.light(),
      home: Scaffold(
        body: IndexedStack(
          index: index,
          children: [
            ProtocolToolsPage(book: book),
            const Text('其他页面'),
          ],
        ),
      ),
    );
    await tester.pumpWidget(host(0));
    await tester.enterText(find.byType(TextField).first, '127.0.0.1');
    await tester.enterText(
      find.byType(TextField).at(1),
      server.port.toString(),
    );
    final connect = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '连接'),
    );
    await tester.runAsync(() async {
      // 服务端 accept 可能早于客户端完成连接。两侧都就绪再切换页面，
      // 避免在真实 socket 仍等待回调时用模拟时钟等待无限进度动画结束。
      final start = connect.onPressed! as Future<void> Function();
      await Future.wait([
        start(),
        connected.future,
      ]).timeout(const Duration(seconds: 4));
    });
    await tester.pump();
    await tester.tap(find.text('WebSocket'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(host(1));
    expect(find.text('其他页面'), findsOneWidget);
    await tester.runAsync(() async {
      peer.write('background-packet');
      await peer.flush();
    });
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump();
      if (find
          .textContaining('接收 17 B', skipOffstage: false)
          .evaluate()
          .isNotEmpty) {
        break;
      }
    }
    await tester.pumpWidget(host(0));
    expect(find.byType(WebSocketTool), findsOneWidget);
    await tester.tap(find.text('TCP/UDP'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('background-packet', findRichText: true),
      findsOneWidget,
    );
    expect(find.text('关闭'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });
}
