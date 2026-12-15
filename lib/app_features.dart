import 'dart:io';

/// Windows supports logs and snapshot collaboration; local project tools stay macOS-only.
abstract final class AppFeatures {
  static const logsOnlyBuild = bool.fromEnvironment('LOGS_ONLY');
  static const workspaceDisabled = bool.fromEnvironment(
    'WORKSPACE_TOOLS_DISABLED',
  );
  static bool get workspaceTools =>
      !logsOnlyBuild && !workspaceDisabled && !Platform.isWindows;
  static bool get collaboration => !logsOnlyBuild;
  static bool get logsOnly => logsOnlyBuild;
}
