import 'dart:io';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'supabase_app_distribution.dart';
import 'update_gate.dart';

/// The prompt of [UpdateGate.askToReopen], below [child]; not exported.
class ReopenPrompt extends StatefulWidget {
  /// Wraps [child], the app.
  const ReopenPrompt({
    super.key,
    required this.distribution,
    required this.texts,
    required this.ready,
    required this.child,
  });

  /// Answers whether asking helps, and opens the setting.
  final SupabaseAppDistribution distribution;

  /// The prompt's texts.
  final UpdateTexts texts;

  /// `false` until the gate's first check, so a required update comes first.
  final bool ready;

  /// The app.
  final Widget child;

  @override
  State<ReopenPrompt> createState() => _ReopenPromptState();
}

class _ReopenPromptState extends State<ReopenPrompt> {
  // appInfo is private to SupabaseAppDistribution; the same channel answers.
  static const _channel = MethodChannel('supabase_app_distribution');

  // Written once the user answers; `null` while there is nothing to ask.
  File? _mark;

  @override
  void initState() {
    super.initState();
    _ask();
  }

  Future<void> _ask() async {
    try {
      final d = widget.distribution;
      // Without "Install unknown apps", Android asks through its own screens,
      // and the last one has an "Open" button.
      if (!await d.canRequestInstalls() || await d.canReopenAfterUpdate()) {
        return;
      }
      final info = await _channel.invokeMapMethod<String, Object?>('appInfo');
      if (info?['canAskToReopen'] != true) return;
      // The files, not the cache: clearing the cache must not ask again.
      final mark = File(
        '${info!['filesDir']}/supabase_app_distribution_reopen_asked',
      );
      // Sync: one tiny file, read once per start.
      if (!mark.existsSync() && mounted) setState(() => _mark = mark);
    } on Object catch (e) {
      debugPrint('supabase_app_distribution: reopen check failed: $e');
    }
  }

  Future<void> _answer({required bool allow}) async {
    final mark = _mark;
    if (mark == null) return;
    setState(() => _mark = null);
    try {
      // Before the setting opens: the app may be ended while it is open.
      mark.createSync();
    } on FileSystemException catch (e) {
      debugPrint('supabase_app_distribution: could not save the answer: $e');
    }
    if (allow) await widget.distribution.openReopenSettings();
  }

  @override
  Widget build(BuildContext context) {
    final show =
        widget.ready &&
        _mark != null &&
        MediaQuery.viewInsetsOf(context).bottom == 0;
    // The same tree whether the prompt shows or not, as in UpdateGate.
    return Column(
      children: [
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeBottom: show,
            child: widget.child,
          ),
        ),
        if (show) _prompt(),
      ],
    );
  }

  Widget _prompt() {
    final theme = Theme.of(context);
    final texts = widget.texts;
    return Material(
      color: theme.colorScheme.secondaryContainer,
      child: SafeArea(
        top: false,
        // Scrolls instead of pushing the app off a small screen with large text.
        child: ConstrainedBox(
          constraints: BoxConstraints(
            maxHeight: MediaQuery.sizeOf(context).height / 2,
          ),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // Read out as it appears: nobody asked for it.
                Semantics(
                  header: true,
                  liveRegion: true,
                  child: Text(
                    texts.reopenTitle,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                Text(texts.reopenBody),
                const SizedBox(height: 8),
                Wrap(
                  alignment: WrapAlignment.end,
                  spacing: 8,
                  children: [
                    TextButton(
                      onPressed: () => _answer(allow: false),
                      child: Text(texts.reopenLater),
                    ),
                    FilledButton(
                      onPressed: () => _answer(allow: true),
                      child: Text(texts.reopenAllow),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
