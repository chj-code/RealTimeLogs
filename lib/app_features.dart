import 'dart:io';

/// Windows supports logs and snapshot collaboration; local project tools stay macOS-only.
abstract final class AppFeatures {
  static const logsOnlyBuild = bool.fromEnvironment('LOGS_ONLY');
  static const workspaceDisabled = bool.fromEnvironment(
    'WORKSPACE_TOOLS_DISABLED',
  );
  static bool get workspaceTools =>
      !logsOnlyBuild && !workspaceDisabled && !Platform.isWindows;
  /// 设备日志串口采集：桥接脚本双后端，macOS 与 Windows 均可用。
  /// 硬件功能不属于工作区工具，不能受 WORKSPACE_TOOLS_DISABLED 影响，
  /// 否则 Windows 发布包（build.ps1 传入该标志）会丢失串口日志入口。
  static bool get deviceLog => !logsOnlyBuild;
  static bool get collaboration => !logsOnlyBuild;
  /// 网络工具只依赖系统命令与 dart:io，macOS 与 Windows 均可用。
  static bool get netTools => !logsOnlyBuild;
  static bool get logsOnly => logsOnlyBuild;
}
