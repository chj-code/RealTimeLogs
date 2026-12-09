// 开发调试用：不打开界面，只运行连接服务。
// 用法：dart run tool/dev_relay.dart [端口]
import 'dart:io';

import 'package:flutter_app_console/relay/relay_server.dart';

Future<void> main(List<String> args) async {
  final port = args.isNotEmpty ? int.parse(args[0]) : 8787;
  final server = RelayServer(
    loadViewer: () => File('assets/viewer/index.html').readAsString(),
  );
  await server.start(port: port);
  stdout.writeln('连接服务已开启：网页 http://127.0.0.1:$port/');
  stdout.writeln('手机端：ws://<本机IP>:$port/ingest');
}
