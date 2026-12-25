import 'package:flutter/widgets.dart';

class NoteActions extends InheritedWidget {
  const NoteActions({
    super.key,
    required super.child,
    required this.capture,
    required this.openUrl,
  });
  final Future<void> Function(BuildContext, String, String) capture;
  final Future<void> Function(String) openUrl;
  @override
  bool updateShouldNotify(NoteActions oldWidget) =>
      oldWidget.capture != capture || oldWidget.openUrl != openUrl;
}

Future<void> captureNote(
  BuildContext context,
  String source,
  String text,
) async {
  final actions = context.getInheritedWidgetOfExactType<NoteActions>();
  if (actions == null) throw StateError('记事本尚未就绪');
  await actions.capture(context, source, text);
}
