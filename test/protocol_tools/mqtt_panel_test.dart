import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_app_console/protocol_tools/mqtt/mqtt_archive.dart';
import 'package:flutter_app_console/protocol_tools/mqtt/mqtt_topics.dart';
import 'package:flutter_app_console/protocol_tools/mqtt/tools_mqtt.dart';
import 'package:flutter_app_console/shared/diagnostics/ui/net_ui.dart';
import 'package:flutter_app_console/ui/app_toast.dart';
import 'package:flutter_app_console/ui/shell_theme.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('设备默认频道、分隔符、去重和通配符校验', () {
    expect(deviceChannels(sampleDeviceCode), [
      for (final suffix in [
        'up/telemetry',
        'up/ack',
        'up/event',
        'up/state',
        'down/cmd',
        'down/config',
        'down/reply',
      ])
        'device/V28841FE8EA00F4/$suffix',
    ]);
    expect(splitMqttChannels('a b\nc，d,e、f;g；a\tb\r\n'), [
      'a',
      'b',
      'c',
      'd',
      'e',
      'f',
      'g',
    ]);
    expect(channelError('device/+/up/#'), isNull);
    for (final name in ['bad+', 'bad/#/x', '', 'a\u0000b']) {
      expect(channelError(name), isNotNull);
    }
  });

  test('跨连接保留最近 20 轮，重启后可读，已淘汰的旧连接不能重新创建文件', () async {
    final dir = await Directory.systemTemp.createTemp('fac-mqtt');
    addTearDown(() => dir.delete(recursive: true));
    final archive = MqttArchive(dir);
    final oldest = archive.start('first');
    for (var i = 1; i <= 21; i++) {
      archive.add(archive.start('r$i'), MqttLogEntry.note('已连接'));
    }
    await archive.flush();
    archive.add(oldest, MqttLogEntry.note('late'));
    await archive.flush();
    final runs = await MqttArchive(dir).list();
    expect(runs.length, 20);
    expect(runs.first.name, 'r21');
    expect(runs.last.name, 'r2');
    expect(await oldest.file.exists(), isFalse);
    expect(dir.listSync().length, 20);
    expect(archive.error, isNull);
  });

  test('分页跨过多字节、二进制和长消息，保留所有原始数据与顺序', () async {
    final dir = await Directory.systemTemp.createTemp('fac-mqtt');
    addTearDown(() => dir.delete(recursive: true));
    final archive = MqttArchive(dir);
    final run = archive.start('测试');
    archive.add(run, MqttLogEntry.note('已连接'));
    archive.add(
      run,
      MqttLogEntry(
        '频道',
        List.filled(70000, 255),
        qos: 2,
        outgoing: true,
        retained: true,
      ),
    );
    archive.add(run, MqttLogEntry('a', utf8.encode('文本')));
    await archive.flush();
    final last = await run.read(count: 2);
    expect(last.rows.map((e) => e.topic), ['频道', 'a']);
    expect(last.rows.first.payload.length, 70000);
    expect(last.rows.first.outgoing, isTrue);
    expect(last.rows.first.retained, isTrue);
    expect(last.rows.first.qos, 2);
    expect(utf8.decode(last.rows.last.payload), '文本');
    final prev = await run.read(before: last.before, count: 2);
    expect(prev.rows.single.note, '已连接');
    expect(prev.before, 0);
  });

  testWidgets('密码独立切换明文，换配置恢复隐藏', (tester) async {
    final first = TextEditingController(text: 'test-one');
    final second = TextEditingController(text: 'test-two');
    addTearDown(first.dispose);
    addTearDown(second.dispose);
    Widget field(TextEditingController ctrl) => MaterialApp(
      home: Scaffold(
        body: NetField(label: '密码', controller: ctrl, obscure: true),
      ),
    );
    await tester.pumpWidget(field(first));
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isTrue,
    );
    await tester.tap(find.byTooltip('显示明文'));
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isFalse,
    );
    await tester.pumpWidget(field(second));
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isTrue,
    );
  });

  testWidgets('连接与频道可分别收起，消息区扩展并保留搜索和发布草稿', (tester) async {
    await _mount(tester);
    Future<void> toggle(String tooltip) async {
      await tester.tap(find.byTooltip(tooltip));
      await tester.pumpAndSettle();
    }

    double messageLeft() => tester.getTopLeft(find.text('展开发布面板')).dx;
    final left = messageLeft();
    await tester.enterText(find.byType(TextField).first, '温度');
    await toggle('收起连接栏');
    final topicsOnly = messageLeft();
    expect(topicsOnly, lessThan(left - 80));
    expect(find.byTooltip('添加订阅'), findsOneWidget);
    expect(find.byTooltip('新建连接'), findsNothing);
    await toggle('收起频道栏');
    expect(messageLeft(), lessThan(topicsOnly - 120));
    expect(find.byTooltip('添加订阅'), findsNothing);
    await toggle('展开连接栏');
    expect(find.byTooltip('新建连接'), findsOneWidget);
    expect(find.byTooltip('添加订阅'), findsNothing);
    await toggle('展开频道栏');
    expect(messageLeft(), closeTo(left, 1));
    expect(find.text('温度'), findsOneWidget);
    await tester.tap(find.text('展开发布面板'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.widgetWithText(TextField, '发布主题'),
      'device/demo/up',
    );
    await toggle('收起侧栏');
    expect(find.byTooltip('展开连接栏'), findsOneWidget);
    expect(find.byTooltip('展开频道栏'), findsOneWidget);
    await toggle('展开侧栏');
    expect(find.text('device/demo/up'), findsOneWidget);
    expect(find.text('温度'), findsOneWidget);
    await toggle('新建连接');
    await tester.enterText(find.widgetWithText(TextField, '名称'), '新设备');
    await toggle('收起连接栏');
    expect(find.text('新设备'), findsOneWidget);
    await toggle('展开连接栏');
    expect(find.text('新设备'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('旧频道补默认别名，快速订阅更新别名和清空别名后不重复添加', (tester) async {
    final fixture = await _mount(tester);
    final config = jsonDecode(fixture.file.readAsStringSync());
    final topics = deviceChannels(sampleDeviceCode);
    config['connections'].single['subs'] = [
      {'topic': topics[0], 'alias': ''},
      {'topic': topics[1], 'alias': '旧名称'},
    ];
    fixture.file.writeAsStringSync(jsonEncode(config));
    Future<void> reload() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(fixture.root);
      await tester.pumpAndSettle();
    }

    await reload();
    expect(find.text('遥测数据'), findsOneWidget);
    expect(find.text('旧名称'), findsOneWidget);
    await tester.tap(find.text('快速订阅设备'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(const ValueKey('alias:0')), '');
    await tester.enterText(find.byKey(const ValueKey('alias:1')), '新名称');
    await tester.tap(find.text('订阅（7）'));
    await tester.pumpAndSettle();
    await reload();
    expect(find.text(topics[0]), findsOneWidget);
    expect(find.text('新名称'), findsOneWidget);
    expect(
      jsonDecode(fixture.file.readAsStringSync())['connections'].single['subs'],
      hasLength(7),
    );
  });

  testWidgets('窄屏快速订阅设备默认全选，可改设备码、编辑预设、增减频道，重启保留历史', (tester) async {
    final fixture = await _mount(tester);
    expect(
      tester.getTopRight(find.widgetWithText(NetButton, '连接')).dx,
      closeTo(784, 1),
    );
    expect(
      tester.getCenter(find.byTooltip('新建连接')).dx,
      lessThan(tester.getCenter(find.text('快速订阅设备')).dx),
    );
    expect(
      tester.getCenter(find.text('快速订阅设备')).dx,
      lessThan(tester.getCenter(find.byTooltip('显示格式')).dx),
    );
    expect(find.text('展开发布面板'), findsOneWidget);
    await tester.tap(find.text('展开发布面板'));
    await tester.pumpAndSettle();
    expect(find.text('发布主题'), findsOneWidget);
    await tester.tap(find.text('收起发布面板'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('快速订阅设备'));
    await tester.pumpAndSettle();
    expect(find.text('订阅（7）'), findsOneWidget);
    final fields = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    await tester.enterText(fields.first, 'NEW');
    await tester.pump();
    expect(find.text('device/NEW/up/ack'), findsOneWidget);
    expect(find.text('指令确认'), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('alias:1')), '设备确认');
    await tester.enterText(
      find.byKey(const ValueKey('topic:2')),
      'device/NEW/up/edited',
    );
    await tester.tap(
      find
          .descendant(
            of: find.byType(AlertDialog),
            matching: find.byType(Checkbox),
          )
          .first,
    );
    await tester.pump();
    final extras = find.widgetWithText(TextField, '额外频道（可选）');
    await tester.ensureVisible(extras);
    await tester.enterText(extras, 'one,two\nthree four one');
    await tester.pump();
    await tester.tap(find.text('订阅（10）'));
    await tester.pumpAndSettle();
    expect(find.text('已订阅频道：0 个'), findsOneWidget);
    final data = jsonDecode(fixture.file.readAsStringSync());
    expect(data['deviceCode'], 'NEW');
    final savedTopics = (data['connections'].single['subs'] as List).map(
      (s) => s['topic'],
    );
    expect(
      savedTopics,
      containsAll([
        'one',
        'two',
        'three',
        'four',
        'device/NEW/up/ack',
        'device/NEW/up/edited',
      ]),
    );
    expect(savedTopics, isNot(contains('device/NEW/up/telemetry')));
    expect(savedTopics, hasLength(10));
    expect(data.containsKey('channels'), isFalse);
    expect(find.text('设备确认'), findsOneWidget);
    await tester.tap(find.byTooltip('显示完整频道'));
    await tester.pump();
    expect(find.text('设备确认'), findsNothing);
    await tester.tap(find.text('device/NEW/up/ack').first);
    await tester.pump();
    expect(find.text('SN NEW'), findsOneWidget);
    expect(find.text('共 1 台'), findsOneWidget);
    expect(find.textContaining(' · 0 条'), findsNothing);
    await tester.tap(find.byTooltip('收起侧栏'));
    await tester.pumpAndSettle();
    expect(find.textContaining('显示全部'), findsNothing);
    expect(find.text('SN NEW'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(fixture.root);
    await tester.pumpAndSettle();
    expect(find.byTooltip('优先显示别名'), findsOneWidget);
    await tester.tap(find.byTooltip('优先显示别名'));
    await tester.pump();
    expect(find.text('设备确认'), findsOneWidget);
    await tester.tap(find.byTooltip('添加订阅'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已用频道'), findsNothing);
    await tester.enterText(fields.first, 'device/B/up/status');
    await tester.tap(find.text('自定义'));
    await tester.pump();
    await tester.enterText(fields.last, '#AB31CD');
    await tester.tap(find.text('订阅（1）'));
    await tester.pumpAndSettle();
    final config = jsonDecode(fixture.file.readAsStringSync());
    expect(config['connections'].single['subs'].last['color'], 0xffab31cd);
    await tester.tap(find.text('多选频道'));
    await tester.pump();
    await tester.tap(find.text('全选'));
    await tester.pump();
    expect(find.text('SN B、NEW'), findsOneWidget);
    expect(find.text('共 2 台'), findsOneWidget);
    await tester.tap(find.text('单选'));
    await tester.pump();
    await tester.tap(find.byTooltip('按设备筛选'));
    await tester.pump();
    await tester.tap(find.text('B').last);
    await tester.pumpAndSettle();
    expect(find.text('device/B/up/status'), findsOneWidget);
    expect(find.text('设备确认'), findsNothing);
    expect(find.text('SN B'), findsOneWidget);
    expect(find.text('共 1 台'), findsOneWidget);
    await tester.tap(find.byTooltip('频道操作'));
    await tester.pump();
    await tester.tap(find.text('暂停订阅'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已暂停'), findsOneWidget);
    await tester.tap(find.byTooltip('编辑连接'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('显示明文'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('显示明文'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('隐藏明文'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });

  testWidgets('多设备按 SN 分组，整组选择、排除、折叠和设备筛选互不干扰', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(880, 850);
    addTearDown(tester.view.reset);
    const a = 'V28841FE8EA00F4', b = 'V28841FE8EA00F5';
    const topics = [
      'device/$b/up/ack',
      'general',
      'device/$a/up/ack',
      'device/+/up/event',
      'device/$b/up/state',
      'device/$a/up/state',
    ];
    await _mount(tester, topics: topics);
    Finder channel(String topic) => find.byKey(ValueKey('count:$topic'));
    Future<void> tap(Finder target) async {
      await tester.tap(target);
      await tester.pumpAndSettle();
    }

    final ordered = [
      find.text(a),
      channel(topics[2]),
      channel(topics[5]),
      find.text(b),
      channel(topics[0]),
      channel(topics[4]),
      find.text('其他频道'),
      channel(topics[1]),
      channel(topics[3]),
    ].map((finder) => tester.getCenter(finder).dy).toList();
    expect(ordered, ordered.toList()..sort());
    expect(find.text('指令确认'), findsNWidgets(2));
    await tap(find.text('多选频道'));
    final messenger = tester.binding.defaultBinaryMessenger;
    String? selected;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        selected = call.arguments['text'] as String;
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    final label = tester.getRect(find.text('指令确认').first);
    final drag = await tester.startGesture(
      label.centerLeft + const Offset(1, 0),
      kind: PointerDeviceKind.mouse,
    );
    await drag.moveTo(label.center);
    await tester.pump();
    await drag.moveTo(label.centerRight);
    await drag.up();
    await tester.pumpAndSettle();
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(selected, contains('指令确认'));
    expect(find.text('1/2'), findsNothing);
    await tap(channel(topics[2]));
    expect(find.text('1/2'), findsOneWidget);
    await tap(find.byTooltip('选择 $a 的所有频道'));
    expect(find.text('2/2'), findsOneWidget);
    expect(find.text('SN $a'), findsOneWidget);
    await tap(find.text(a));
    expect(channel(topics[2]), findsNothing);
    expect(find.text('指令确认'), findsOneWidget);
    await tap(find.byTooltip('选择 $b 的所有频道'));
    expect(find.text('SN $a、$b'), findsOneWidget);
    await tap(find.byTooltip('取消选择 $a 的所有频道'));
    expect(find.text('SN $b'), findsOneWidget);
    await tap(find.text('排除频道'));
    expect(find.text('SN $a'), findsOneWidget);
    await tap(find.byTooltip('排除 $a 的所有频道'));
    expect(find.textContaining('SN '), findsNothing);
    await tap(find.byTooltip('取消排除 $b 的所有频道'));
    expect(find.text('SN $b'), findsOneWidget);
    await tap(find.text('单选'));
    await tap(find.byTooltip('只看 $b'));
    expect(find.text('SN $b'), findsOneWidget);
    expect(find.text('其他频道'), findsNothing);
    expect(channel(topics[4]), findsOneWidget);
    await tap(find.byTooltip('按设备筛选'));
    await tap(find.text('全部设备').last);
    expect(find.byTooltip('展开 $a'), findsOneWidget);
    await tap(find.text(a));
    expect(find.text('指令确认'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('本机 MQTT 订阅和接收，JSON 分色、普通文本回退和多选复制', (tester) async {
    late ServerSocket server;
    late Socket peer;
    late Completer<String> subscription;
    final subscribed = <String>[];
    await tester.runAsync(() async {
      subscription = Completer<String>();
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((socket) {
        peer = socket;
        final buf = <int>[];
        socket.listen((data) {
          buf.addAll(data);
          while (buf.length >= 2 && buf.length >= buf[1] + 2) {
            final packet = buf.sublist(0, buf[1] + 2);
            buf.removeRange(0, packet.length);
            if (packet.first == 16) socket.add([32, 2, 0, 0]);
            if (packet.first == 130) {
              socket.add([144, 3, packet[2], packet[3], 0]);
              final channel = utf8.decode(packet.sublist(6, packet.length - 1));
              subscribed.add(channel);
              if (!subscription.isCompleted) subscription.complete(channel);
            }
          }
        });
      });
    });
    addTearDown(() async {
      if (subscription.isCompleted) peer.destroy();
      await server.close();
    });
    final fixture = await _mount(tester, port: server.port);
    final connect = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '连接'),
    );
    const json = '{"temp":21,"ok":true,"name":"设备","id":123456789012345678901}';
    await tester.runAsync(() async {
      connect.onPressed!();
      expect(
        await subscription.future.timeout(const Duration(seconds: 4)),
        'a',
      );
      for (final body in [json, 'hello']) {
        final bytes = utf8.encode(body);
        peer.add([48, 3 + bytes.length, 0, 1, 97, ...bytes]);
      }
      await peer.flush();
    });
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
      if (find.text('hello').evaluate().isNotEmpty) {
        break;
      }
    }
    expect(find.text('hello'), findsOneWidget);
    final follow = find.byKey(const ValueKey('mqtt-follow'));
    expect(tester.widget<Checkbox>(follow).value, isTrue);
    final latest = find.byKey(const ValueKey('mqtt-latest'));
    expect(
      find.descendant(of: latest, matching: find.text('hello')),
      findsOneWidget,
    );
    expect(
      tester.widget<TweenAnimationBuilder<double>>(latest).duration,
      const Duration(milliseconds: 240),
    );
    await tester.pump(const Duration(milliseconds: 270));
    expect(find.text('最新'), findsOneWidget);
    expect(
      tester.getTopRight(find.widgetWithText(NetButton, '断开')).dx,
      closeTo(784, 1),
    );
    final span = tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .map((w) => w.textSpan)
        .whereType<TextSpan>()
        .first;
    expect(span.toPlainText(), contains('123456789012345678901'));
    expect(
      span.children!.map((s) => s.style?.color).toSet().length,
      greaterThan(3),
    );
    expect(find.text('已订阅频道：1 个'), findsOneWidget);
    expect(
      find
          .text('2')
          .evaluate()
          .any((e) => e.widget.key == const ValueKey('count:a')),
      isTrue,
    );
    await tester.tap(find.text('折叠 JSON'));
    await tester.pump();
    expect(find.text('展开 JSON'), findsOneWidget);
    await tester.tap(find.text('展开 JSON'));
    await tester.pump();
    await tester.tap(find.byTooltip('折叠全部 JSON'));
    await tester.pump();
    expect(find.text('展开 JSON'), findsOneWidget);
    expect(find.text('hello'), findsOneWidget);
    String? copied;
    var clipboardBusy = true;
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        if (clipboardBusy) throw PlatformException(code: 'clipboard_busy');
        copied = call.arguments['text'];
      }
      return null;
    });
    addTearDown(
      () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
    );
    await tester.tap(find.byTooltip('复制消息').first);
    await tester.pump();
    expect(copied, isNull);
    expect(find.text('复制失败，请稍后重试'), findsOneWidget);
    clipboardBusy = false;
    await tester.tap(find.byTooltip('复制消息').first);
    await tester.pump();
    expect(copied, 'hello');
    await tester.tap(find.text('多选'));
    await tester.pump();
    await tester.tap(find.byType(Checkbox).at(1));
    await tester.pump();
    await tester.tap(find.byTooltip('收起频道栏'));
    await tester.pump();
    expect(find.text('断开'), findsOneWidget);
    await tester.tap(find.byTooltip('展开频道栏'));
    await tester.pump();
    expect(find.text('已订阅频道：1 个'), findsOneWidget);
    await tester.tap(find.text('复制所选'));
    await tester.pump();
    expect(copied, contains('接收 a\nhello'));
    expect(copied, isNot(contains(json)));
    await tester.tap(find.byType(Checkbox).first);
    await tester.pump();
    Future<void> copyKeys(LogicalKeyboardKey modifier) async {
      copied = null;
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
    }

    await copyKeys(LogicalKeyboardKey.metaLeft);
    expect(copied, contains(json));
    final selectedText = copied;
    await copyKeys(LogicalKeyboardKey.controlLeft);
    expect(copied, selectedText);
    await tester.tap(find.text('复制所选'));
    await tester.pumpAndSettle();
    expect(copied, selectedText);
    expect(copied!.indexOf(json), lessThan(copied!.indexOf('hello')));
    await tester.tap(find.text('取消'));
    await tester.pump();
    await tester.tap(find.text('快速订阅设备'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('订阅（7）'));
    await tester.pumpAndSettle();
    for (var i = 0; i < 40 && subscribed.length < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(subscribed, ['a', ...deviceChannels(sampleDeviceCode)]);
    for (var i = 0; i < 40 && find.text('已订阅频道：8 个').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.text('已订阅频道：8 个'), findsOneWidget);
    expect(find.textContaining('已订阅设备'), findsNothing);
    final ack = 'device/$sampleDeviceCode/up/ack';
    await tester.tap(follow);
    await tester.pumpAndSettle();
    expect(find.text('最新'), findsNothing);
    final lastCount = find.byKey(ValueKey('count:$ack'));
    final viewport = find.byWidgetPredicate(
      (w) => w is CustomScrollView && w.center != null,
    );
    final readingRow = tester
        .widget<KeyedSubtree>(
          find
              .descendant(
                of: viewport,
                matching: find.byWidgetPredicate(
                  (w) => w is KeyedSubtree && w.key is ObjectKey,
                ),
              )
              .first,
        )
        .key!;
    final readingPosition = tester.getTopLeft(find.byKey(readingRow));
    await tester.runAsync(() async {
      for (final message in {ack: 'confirmed', 'a': 'other'}.entries) {
        final topic = utf8.encode(message.key);
        final bytes = utf8.encode(message.value);
        peer.add([
          48,
          2 + topic.length + bytes.length,
          0,
          topic.length,
          ...topic,
          ...bytes,
        ]);
      }
      await peer.flush();
    });
    for (var i = 0; i < 40 && tester.widget<Text>(lastCount).data != '1'; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(tester.widget<Text>(lastCount).data, '1');
    expect(tester.getTopLeft(find.byKey(readingRow)), readingPosition);
    expect(latest, findsNothing);
    await tester.tap(find.text('跟随最新'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: latest, matching: find.text('other')),
      findsOneWidget,
    );
    await tester.drag(find.text('other'), const Offset(0, 175));
    await tester.pumpAndSettle();
    expect(tester.widget<Checkbox>(follow).value, isFalse);
    await tester.tap(follow);
    await tester.pumpAndSettle();
    expect(find.text('other'), findsOneWidget);
    await tester.tap(find.byTooltip('按设备筛选'));
    await tester.pump();
    await tester.tap(find.text(sampleDeviceCode).last);
    await tester.pumpAndSettle();
    expect(find.text('other'), findsNothing);
    expect(find.text('confirmed'), findsOneWidget);
    expect(find.text('指令确认'), findsWidgets);
    expect(find.text('SN $sampleDeviceCode'), findsOneWidget);
    expect(
      find.descendant(of: latest, matching: find.text('confirmed')),
      findsOneWidget,
    );
    expect(find.textContaining('显示全部'), findsNothing);
    Future<void> resetDevice() async {
      await tester.tap(find.byTooltip('按设备筛选'));
      await tester.pump();
      await tester.tap(find.text('全部设备').last);
      await tester.pumpAndSettle();
    }

    await resetDevice();
    expect(find.text('SN $sampleDeviceCode'), findsNothing);
    expect(find.text('other'), findsOneWidget);

    Future<void> selectChannel(String label) async {
      await tester.tap(find.text(label).first);
      await tester.pump();
    }

    await selectChannel('多选频道');
    await selectChannel('指令确认');
    expect(find.text('confirmed'), findsOneWidget);
    expect(find.text('other'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('count:a')));
    await tester.pump();
    expect(find.text('confirmed'), findsOneWidget);
    expect(find.text('other'), findsOneWidget);
    expect(find.text('SN $sampleDeviceCode'), findsOneWidget);
    expect(find.text('共 1 台'), findsOneWidget);
    await selectChannel('排除频道');
    expect(find.text('SN $sampleDeviceCode'), findsOneWidget);
    expect(find.text('共 1 台'), findsOneWidget);
    expect(find.text('other'), findsNothing);
    expect(find.text('confirmed'), findsNothing);
    await selectChannel('反选');
    expect(find.text('SN $sampleDeviceCode'), findsOneWidget);
    expect(find.text('共 1 台'), findsOneWidget);
    expect(find.text('other'), findsOneWidget);
    expect(find.text('confirmed'), findsOneWidget);
    await selectChannel('全选');
    expect(find.text('SN $sampleDeviceCode'), findsNothing);
    expect(find.text('共 1 台'), findsNothing);
    expect(find.text('other'), findsNothing);
    await selectChannel('清空');
    expect(find.text('other'), findsOneWidget);
    await selectChannel('多选频道');
    await tester.tap(find.byTooltip('按设备筛选'));
    await tester.pump();
    await tester.tap(find.text(sampleDeviceCode).last);
    await tester.pumpAndSettle();
    await selectChannel('全选');
    expect(find.text('SN $sampleDeviceCode'), findsOneWidget);
    expect(find.text('共 1 台'), findsOneWidget);
    expect(find.text('confirmed'), findsOneWidget);
    expect(find.text('other'), findsNothing);
    await selectChannel('清空');
    expect(find.text('other'), findsNothing);
    await resetDevice();
    await selectChannel('单选');
    expect(find.text('已订阅频道：8 个'), findsOneWidget);
    expect(subscribed, ['a', ...deviceChannels(sampleDeviceCode)]);
    final disconnect = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '断开'),
    );
    await tester.runAsync(() async {
      disconnect.onPressed!();
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await _flushHistory(tester, fixture.archive);
    await tester.runAsync(() async {
      final run = (await fixture.archive.list().timeout(
        const Duration(seconds: 5),
      )).single;
      final page = await run.read();
      expect(page.rows.where((r) => r.topic == 'a').length, 3);
      expect(page.rows.last.note, '已断开');
    });
    await tester.pump();
    await tester.tap(find.byTooltip('清空显示，保留历史'));
    await tester.pumpAndSettle();
    expect(find.text('other'), findsNothing);
    expect(tester.widget<Text>(find.byKey(ValueKey('count:$ack'))).data, '0');
    final history = tester.widget<TextButton>(
      find.widgetWithText(TextButton, '历史日志'),
    );
    await tester.runAsync(() async {
      history.onPressed!();
      await Future<void>.delayed(const Duration(milliseconds: 60));
    });
    await tester.pump();
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 15)),
      );
      await tester.pump(const Duration(milliseconds: 100));
      if (find.textContaining('已加载 15 条').evaluate().isNotEmpty) {
        break;
      }
    }
    expect(find.byTooltip('关闭历史'), findsOneWidget);
    expect(find.textContaining('已加载 15 条'), findsOneWidget);
    copied = null;
    await tester.tap(find.text('多选').last);
    await tester.pump();
    await tester.tap(
      find
          .descendant(of: find.byType(Dialog), matching: find.byType(Checkbox))
          .first,
    );
    await tester.pump();
    await copyKeys(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    expect(copied, contains(json));
    expect(copied, contains('接收 a\nhello'));
    expect(copied, endsWith('已断开'));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });
  testWidgets('通配别名用于消息和搜索，历史翻页不重复，锚点淘汰不跳回最新', (tester) async {
    late ServerSocket server;
    late Socket peer;
    final subscribed = <String>[];
    await tester.runAsync(() async {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((socket) {
        peer = socket;
        final buf = <int>[];
        socket.listen((data) {
          buf.addAll(data);
          while (buf.length >= 2 && buf.length >= buf[1] + 2) {
            final packet = buf.sublist(0, buf[1] + 2);
            buf.removeRange(0, packet.length);
            if (packet.first == 16) socket.add([32, 2, 0, 0]);
            if (packet.first == 130) {
              socket.add([144, 3, packet[2], packet[3], 0]);
              subscribed.add(utf8.decode(packet.sublist(6, packet.length - 1)));
            }
          }
        });
      });
    });
    addTearDown(() async {
      peer.destroy();
      await server.close();
    });
    final fixture = await _mount(
      tester,
      port: server.port,
      topics: const ['device/+/up/ack'],
    );
    final config = jsonDecode(fixture.file.readAsStringSync());
    config['connections'].single['subs'] = [
      {'topic': 'device/+/up/ack', 'alias': '确认别名'},
    ];
    fixture.file.writeAsStringSync(jsonEncode(config));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(fixture.root);
    await tester.pumpAndSettle();
    final connect = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '连接'),
    );
    await tester.runAsync(() async {
      connect.onPressed!();
      for (var i = 0; i < 40 && subscribed.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final topic = utf8.encode('device/SN1/up/ack');
      final body = utf8.encode('ack-body');
      peer.add([
        48,
        2 + topic.length + body.length,
        0,
        topic.length,
        ...topic,
        ...body,
      ]);
      await peer.flush();
    });
    for (var i = 0; i < 40 && find.text('ack-body').evaluate().isEmpty; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.text('确认别名'), findsWidgets);
    expect(find.text('device/SN1/up/ack'), findsNothing);
    await tester.enterText(
      find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.hintText == '搜索频道或内容',
      ),
      '确认别名',
    );
    await tester.pump();
    expect(find.text('ack-body'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('mqtt-follow')));
    await tester.pump();
    expect(
      tester.widget<Checkbox>(find.byKey(const ValueKey('mqtt-follow'))).value,
      isFalse,
    );
    for (var start = 0; start < 5000; start += 100) {
      await tester.runAsync(() async {
        final topic = utf8.encode('device/SN1/up/ack');
        for (var i = start; i < start + 100; i++) {
          final body = utf8.encode('flood-$i');
          peer.add([
            48,
            2 + topic.length + body.length,
            0,
            topic.length,
            ...topic,
            ...body,
          ]);
        }
        await peer.flush();
      });
      await tester.pump();
    }
    for (
      var i = 0;
      i < 80 && find.text('ack-body').evaluate().isNotEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.text('ack-body'), findsNothing);
    expect(
      tester.widget<Checkbox>(find.byKey(const ValueKey('mqtt-follow'))).value,
      isFalse,
    );
    expect(find.text('最新'), findsNothing);
    expect(find.text('flood-4999'), findsNothing);
    await tester.pumpWidget(const SizedBox());
    expect(tester.takeException(), isNull);
  });

  testWidgets('历史日志连续翻页不会重复插入同一页', (tester) async {
    final fixture = await _mount(tester);
    final run = fixture.archive.start('翻页');
    for (var i = 0; i < 260; i++) {
      fixture.archive.add(run, MqttLogEntry.note('hist-$i'));
    }
    await _flushHistory(tester, fixture.archive);
    await tester.tap(find.widgetWithText(TextButton, '历史日志'));
    for (
      var i = 0;
      i < 40 && find.textContaining('已加载 250 条').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.textContaining('已加载 250 条'), findsOneWidget);
    final more = find.text('加载更早记录');
    await tester.tap(more);
    await tester.tap(more);
    for (
      var i = 0;
      i < 40 && find.textContaining('已加载 260 条').evaluate().isEmpty;
      i++
    ) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump();
    }
    expect(find.textContaining('已加载 260 条'), findsOneWidget);
    expect(find.textContaining('已加载 270 条'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('跨批次订阅、自动重连恢复、暂停频道、取消重连与同轮历史', (tester) async {
    late ServerSocket server;
    final peers = <Socket>[];
    final topics = <List<String>>[];
    final removed = <String>[];
    Future<void> waitRound(int n) async {
      final watch = Stopwatch()..start();
      while (topics.length < n || topics[n - 1].length < 18) {
        if (watch.elapsed > const Duration(seconds: 9)) {
          throw TimeoutException('等待 MQTT 报文超时 $topics $removed');
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await Future<void>.delayed(const Duration(milliseconds: 120));
    }

    await tester.runAsync(() async {
      server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((peer) {
        final round = peers.length;
        peers.add(peer);
        final seen = <String>[];
        topics.add(seen);
        final buf = <int>[];
        peer.listen((data) {
          buf.addAll(data);
          while (buf.length >= 2 && buf.length >= buf[1] + 2) {
            final packet = buf.sublist(0, buf[1] + 2);
            buf.removeRange(0, packet.length);
            switch (packet.first) {
              case 16:
                peer.add([32, 2, 1, 0]);
              case 130:
                final topic = utf8.decode(packet.sublist(6, packet.length - 1));
                seen.add(topic);
                peer.add([
                  144,
                  3,
                  packet[2],
                  packet[3],
                  round == 0 && topic == 'b' ? 128 : 0,
                ]);
              case 162:
                removed.add(utf8.decode(packet.sublist(6)));
                peer.add([176, 2, packet[2], packet[3]]);
            }
          }
        }, onError: (Object _) {});
      });
    });
    addTearDown(() async {
      for (final peer in peers) {
        peer.destroy();
      }
      await server.close();
    });
    final fixture = await _mount(tester, port: server.port, reconnect: true);
    final connect = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '连接'),
    );
    await tester.runAsync(() async {
      connect.onPressed!();
      await waitRound(1);
      peers.first.destroy();
      await waitRound(2);
      peers[1].add([48, 6, 0, 1, 98, 65, 0, 66]);
      await peers[1].flush();
      await Future<void>.delayed(const Duration(milliseconds: 120));
    });
    await tester.pump();
    final expected = ['a', 'b', for (var i = 0; i < 16; i++) 'extra$i'];
    expect(topics, [expected, expected]);
    expect(removed, ['old', 'pause', 'pause']);
    final saved = jsonDecode(fixture.file.readAsStringSync());
    expect(saved['connections'].single['removed'], isNull);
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
    await tester.tap(find.byTooltip('复制消息').first);
    await tester.pump();
    expect(copied, 'HEX: 41 00 42');
    await tester.runAsync(() async {
      peers[1].destroy();
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pump();
    final cancel = tester.widget<NetButton>(
      find.widgetWithText(NetButton, '取消重连'),
    );
    await tester.runAsync(() async {
      cancel.onPressed!();
      await Future<void>.delayed(const Duration(milliseconds: 5200));
      expect(peers, hasLength(2));
    });
    await _flushHistory(tester, fixture.archive);
    await tester.runAsync(() async {
      final run = (await fixture.archive.list().timeout(
        const Duration(seconds: 5),
      )).single;
      final rows = (await run.read()).rows;
      final notes = rows.map((e) => e.note);
      expect(
        notes,
        containsAll(['订阅被拒绝：b', '正在自动重连…', '已订阅 b（QoS 0）', '已取消自动重连']),
      );
      expect(rows.singleWhere((e) => e.topic == 'b').payload, [65, 0, 66]);
    });
    await tester.pump();
    expect(find.widgetWithText(NetButton, '连接'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 4));
    expect(tester.takeException(), isNull);
  });
}

// 订阅在 Widget 测试时钟中触发，Socket 和文件写入则使用真实时钟。
// 等待归档队列时继续推进两个时钟，避免在 runAsync 内一直等上一批写入。
Future<void> _flushHistory(WidgetTester tester, MqttArchive archive) async {
  var done = false;
  final pending = archive.flush().whenComplete(() => done = true);
  for (var i = 0; i < 200 && !done; i++) {
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
  }
  expect(done, isTrue, reason: 'MQTT 历史写入未完成');
  await pending;
}

Future<({Widget root, File file, MqttArchive archive})> _mount(
  WidgetTester tester, {
  int? port,
  bool reconnect = false,
  List<String> topics = const [],
}) async {
  late Directory dir;
  late File file;
  late MqttArchive archive;
  await tester.runAsync(() async {
    dir = await Directory.systemTemp.createTemp('fac-mqtt-panel');
    archive = MqttArchive(Directory('${dir.path}/history'));
    file = File('${dir.path}/config.json');
    await file.writeAsString(
      jsonEncode({
        'connections': [
          {
            'id': 'test',
            'name': 'test',
            'host': '127.0.0.1',
            'port': port ?? 1883,
            'clientId': 'test',
            'keepAlive': 0,
            'autoReconnect': reconnect,
            'cleanSession': !reconnect,
            if (reconnect) 'removed': ['old'],
            'subs': [
              if (port != null) {'topic': 'a'},
              for (final topic in topics) {'topic': topic},
              if (reconnect) ...[
                {'topic': 'b'},
                {'topic': 'pause', 'enabled': false},
                for (var i = 0; i < 16; i++) {'topic': 'extra$i'},
              ],
            ],
          },
        ],
      }),
    );
  });
  addTearDown(() => dir.delete(recursive: true));
  final root = MaterialApp(
    builder: AppToast.builder,
    theme: port == null ? ShellTheme.dark() : ShellTheme.light(),
    home: Scaffold(
      body: MqttTool(store: file, archive: archive),
    ),
  );
  await tester.pumpWidget(root);
  await tester.pumpAndSettle();
  return (root: root, file: file, archive: archive);
}
