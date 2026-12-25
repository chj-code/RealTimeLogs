import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/core/app_support_paths.dart';
import 'package:flutter_app_console/protocol_tools/mqtt/tools_mqtt.dart';
import 'package:flutter_app_console/protocol_tools/protocol_tools_page.dart';
import 'package:flutter_app_console/protocol_tools/socket/socket_tool.dart';
import 'package:flutter_app_console/protocol_tools/websocket/tools_ws.dart';
import 'package:flutter_app_console/shared/diagnostics/report_book.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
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
    Future<void> toggleBar(String label) async {
      await tester.tap(find.byTooltip(label));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }

    await tester.enterText(find.byType(TextField).first, 'example.test');
    await tester.enterText(find.byType(TextField).last, 'tcp draft');
    await toggleBar('收起操作栏');
    expect(find.text('example.test'), findsNothing);
    await tester.tap(find.text('收起发送面板'));
    await tester.pumpAndSettle();
    expect(find.text('tcp draft'), findsNothing);
    await tester.tap(find.text('展开发送面板'));
    await tester.pumpAndSettle();
    expect(find.text('tcp draft'), findsOneWidget);
    await toggleBar('展开操作栏');
    await tester.tap(find.text('WebSocket'));
    await tester.pumpAndSettle();
    expect(find.byType(WebSocketTool), findsOneWidget);
    await tester.enterText(find.byType(TextField).first, 'ws://localhost:8123');
    await tester.tap(find.text('握手'));
    await tester.pumpAndSettle();
    await toggleBar('收起设置栏');
    expect(find.text('请求头'), findsNothing);
    await toggleBar('收起操作栏');
    expect(find.text('ws://localhost:8123'), findsNothing);
    await toggleBar('展开操作栏');
    await toggleBar('展开设置栏');
    expect(DefaultTabController.of(tester.element(find.text('握手'))).index, 1);
    await tester.tap(find.text('收起发送面板'));
    await tester.pumpAndSettle();
    expect(find.text('展开发送面板'), findsOneWidget);
    tester.view.physicalSize = const Size(520, 400);
    await tester.pumpAndSettle();
    await toggleBar('收起设置栏');
    await toggleBar('收起操作栏');
    await toggleBar('展开操作栏');
    tester.view.physicalSize = const Size(960, 560);
    await tester.pumpAndSettle();
    await tester.tap(find.text('MQTT'));
    await tester.pumpAndSettle();
    expect(ReportScope.read(tester.element(find.byType(MqttTool))), same(book));
    await toggleBar('收起操作栏');
    expect(find.text('历史日志'), findsNothing);
    await toggleBar('展开操作栏');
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
    await tester.tap(find.byTooltip('收起操作栏'));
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
    String? copied;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copied = call.arguments['text'];
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byTooltip('多选消息'));
    await tester.pump();
    await tester.tap(find.byType(Checkbox).first);
    await tester.pump();
    for (final modifier in [
      LogicalKeyboardKey.controlLeft,
      LogicalKeyboardKey.metaLeft,
    ]) {
      copied = null;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
      expect(copied, contains('background-packet'));
      expect(copied, contains('127.0.0.1'));
    }
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.tap(find.byTooltip('展开操作栏'));
    await tester.pump();
    expect(find.text('关闭'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  testWidgets('等待自动重连时可取消，关闭开关或改模式后不会重连', (tester) async {
    tester.view.physicalSize = const Size(1100, 720);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late HttpServer server;
    var connections = 0;
    final sockets = <WebSocket>[];
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final socket = await WebSocketTransformer.upgrade(request);
        connections++;
        sockets.add(socket);
      });
    });
    addTearDown(() async {
      for (final socket in sockets) {
        await socket.close();
      }
      await server.close(force: true);
    });
    final config = AppSupportPaths.file('net_tools_ws.json');
    if (config.existsSync()) config.deleteSync();
    addTearDown(() {
      if (config.existsSync()) config.deleteSync();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ShellTheme.light(),
        home: const Scaffold(body: WebSocketTool()),
      ),
    );
    await tester.enterText(
      find.byType(TextField).first,
      'ws://127.0.0.1:${server.port}',
    );
    await tester.tap(find.text('选项'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('断线自动重连'));
    await tester.pump();
    final connect = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '连接'),
    );
    await tester.runAsync(() async {
      connect.onPressed!();
      for (var i = 0; i < 40 && connections == 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    for (
      var i = 0;
      i < 40 && find.textContaining('已连接').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.textContaining('已连接'), findsWidgets);
    await tester.runAsync(() async {
      await sockets.single.close();
    });
    for (var i = 0; i < 40 && find.text('等待自动重连').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.text('等待自动重连'), findsOneWidget);
    expect(find.text('取消重连'), findsOneWidget);
    await tester.tap(find.text('取消重连'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(connections, 1);
    expect(find.text('连接'), findsOneWidget);

    final again = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '连接'),
    );
    await tester.runAsync(() async {
      again.onPressed!();
      for (var i = 0; i < 40 && connections < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    for (
      var i = 0;
      i < 40 && find.textContaining('已连接').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.runAsync(() async {
      await sockets.last.close();
    });
    for (var i = 0; i < 40 && find.text('等待自动重连').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.tap(find.text('断线自动重连'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 6));
    expect(connections, 2);

    await tester.tap(find.text('断线自动重连'));
    await tester.pump();
    final third = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '连接'),
    );
    await tester.runAsync(() async {
      third.onPressed!();
      for (var i = 0; i < 40 && connections < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    });
    for (
      var i = 0;
      i < 40 && find.textContaining('已连接').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.runAsync(() async {
      await sockets.last.close();
    });
    for (var i = 0; i < 40 && find.text('等待自动重连').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    await tester.tap(find.text('客户端'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('本地服务端').last);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 6));
    expect(connections, 3);
    expect(find.textContaining('监听中'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
