import 'dart:io';

/// Feature switches for desktop shells.
///
/// Windows 始终是日志专用：不开放翻译维护 / 协作 / 打包上传（与是否设置
/// `LOGS_ONLY` 无关）。正式 Windows 发布脚本额外带上 `LOGS_ONLY=true`，
/// 便于 Release 裁剪不可达代码并排除翻译/打包资源。macOS 用 `LOGS_ONLY`
/// 可在本机模拟同一套入口。
abstract final class AppFeatures {
  static const logsOnlyBuild = bool.fromEnvironment('LOGS_ONLY');

  /// 翻译维护、协作、打包上传等「工程工具」入口。
  static bool get workspaceTools => !logsOnlyBuild && !Platform.isWindows;

  /// 当前壳是否按日志专用处理（Windows 或显式 LOGS_ONLY）。
  static bool get logsOnly => !workspaceTools;
}
