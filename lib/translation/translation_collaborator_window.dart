import 'dart:io';

import '../core/app_features.dart';

/// A second app process uses the real WebSocket invitation flow and its own drafts.
class TranslationCollaboratorWindow {
  static String? session;
  static bool get enabled => AppFeatures.workspaceTools && session != null;

  static void configure(List<String> arguments, {String? environmentSession}) {
    session = null;
    final fallback =
        environmentSession ??
        Platform.environment['BIQU_TRANSLATION_COLLABORATOR'];
    if (fallback != null && RegExp(r'^[0-9]{1,24}$').hasMatch(fallback)) {
      session = fallback;
    }
    for (final argument in arguments) {
      if (!argument.startsWith('--collaborator=')) continue;
      final value = argument.substring('--collaborator='.length);
      if (RegExp(r'^[0-9]{1,24}$').hasMatch(value)) session = value;
    }
  }

  /// The child has no IDE attached. Inherited engine switches can pause it
  /// before main() or reuse the parent's VM service port, leaving a blank window.
  static Map<String, String> launchEnvironment(
    Map<String, String> parent,
    String sessionId,
  ) => {
    for (final entry in parent.entries)
      if (entry.key.toUpperCase() != 'FLUTTER_ENGINE_SWITCHES' &&
          !entry.key.toUpperCase().startsWith('FLUTTER_ENGINE_SWITCH_'))
        entry.key: entry.value,
    'BIQU_TRANSLATION_COLLABORATOR': sessionId,
  };

  static Future<void> open() async {
    final argument = '--collaborator=${DateTime.now().microsecondsSinceEpoch}';
    final executable = Platform.resolvedExecutable;
    if (Platform.isMacOS || Platform.isWindows || Platform.isLinux) {
      // Start this exact executable once, without LaunchServices reopening a main window.
      // The environment marker also preserves the role if native entrypoint args are absent.
      await Process.start(
        executable,
        [argument],
        environment: launchEnvironment(
          Platform.environment,
          argument.substring('--collaborator='.length),
        ),
        includeParentEnvironment: false,
        mode: ProcessStartMode.detached,
      );
    } else {
      throw StateError('当前平台不支持独立协作者窗口');
    }
  }
}
