// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// flutter run --dart-define=SUPABASE_URL=https://<project>.supabase.co \
//   --dart-define=SUPABASE_KEY=<publishable or anon key>
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(
    url: const String.fromEnvironment('SUPABASE_URL'),
    publishableKey: const String.fromEnvironment('SUPABASE_KEY'),
  );
  // Reads downloads_app/<application id>/latest.json.
  final updates = SupabaseAppDistribution(Supabase.instance.client);

  runApp(
    MaterialApp(
      title: 'Updater example',
      // In the builder, the gate covers every route of the app.
      builder: (context, child) => UpdateGate(
        distribution: updates,
        // Asks once for "Display over other apps" (declared in the manifest).
        askToReopen: true,
        bannerBuilder: customUi ? (context, u) => MyUpdateUi(u) : null,
        requiredBuilder: customUi
            ? (context, u) => MyUpdateUi(u, required: true)
            : null,
        child: child!,
      ),
      home: const Scaffold(body: Center(child: Text('Version 1.0.0+1'))),
    ),
  );
}

/// `--dart-define=CUSTOM_UI=true` draws the update UI with [MyUpdateUi].
const customUi = bool.fromEnvironment('CUSTOM_UI');

/// The banner and the blocking screen, drawn by the app.
class MyUpdateUi extends StatelessWidget {
  /// Draws [update].
  const MyUpdateUi(this.update, {this.required = false, super.key});

  /// What the gate is doing.
  final UpdateState update;

  /// Whether this is the screen of a required update, in place of the app.
  final bool required;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final u = update;
    final status = switch (u.step) {
      UpdateStep.idle => 'Version ${u.release.semver} is out.',
      UpdateStep.downloading =>
        'Downloading…${u.percent == null ? '' : ' ${u.percent}%'}',
      UpdateStep.installing => 'Installing…',
      UpdateStep.failed => switch (u.error) {
        UpdateException(:final message) => message,
        _ => 'The update failed.',
      },
    };
    final button = TextButton.styleFrom(foregroundColor: colors.inversePrimary);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (required)
          Semantics(header: true, child: const Text('Update required')),
        // The gate announces nothing for a custom UI: a live region
        // makes screen readers read each new status.
        Semantics(liveRegion: true, child: Text(status)),
        if (u.step == UpdateStep.idle || u.step == UpdateStep.failed)
          Wrap(
            alignment: WrapAlignment.end,
            children: [
              if (u.later != null)
                TextButton(
                  style: button,
                  onPressed: u.later,
                  child: const Text('Later'),
                ),
              TextButton(
                style: button,
                onPressed: u.update,
                child: Text(
                  u.step == UpdateStep.failed ? 'Try again' : 'Update',
                ),
              ),
            ],
          ),
      ],
    );
    // No Material above the gate's builders: bring one for text and buttons.
    return Material(
      color: colors.inverseSurface,
      textStyle: TextStyle(color: colors.onInverseSurface),
      child: SafeArea(
        top: required,
        // The screen that blocks the app scrolls, so large text never cuts off
        // its button.
        child: required
            ? Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: content,
                ),
              )
            : Padding(padding: const EdgeInsets.all(16), child: content),
      ),
    );
  }
}
