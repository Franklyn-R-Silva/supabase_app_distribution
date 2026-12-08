// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// flutter run --dart-define=SUPABASE_URL=https://<project>.supabase.co \
//   --dart-define=SUPABASE_KEY=<publishable or anon key>
// Add --dart-define=STYLED=true for the styled variant.
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(
    url: const String.fromEnvironment('SUPABASE_URL'),
    publishableKey: const String.fromEnvironment('SUPABASE_KEY'),
  );
  // Reads downloads_app/<application id>/latest.json.
  final updates = SupabaseAppDistribution(Supabase.instance.client);

  runApp(
    ValueListenableBuilder(
      valueListenable: layout,
      builder: (context, value, _) => MaterialApp(
        title: 'Updater example',
        // Set once for the app; dark mode would put another in darkTheme.
        theme: ThemeData(extensions: [if (styled) brandTheme]),
        // In the builder, the gate covers every route of the app.
        builder: (context, child) => UpdateGate(
          distribution: updates,
          // Asks once for "Display over other apps" (declared in the manifest).
          askToReopen: true,
          // Over the app's theme, field by field: the layout, and a pill's
          // own shape in place of the brand's rounded top.
          theme: UpdateGateTheme(
            layout: value,
            bannerShape: value == UpdateBannerLayout.minimal
                ? const StadiumBorder()
                : null,
          ),
          bannerBuilder: customUi ? (context, u) => MyUpdateUi(u) : null,
          requiredBuilder: customUi
              ? (context, u) => MyUpdateUi(u, required: true)
              : null,
          child: child!,
        ),
        home: Scaffold(
          body: Center(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('Version 1.0.0+1'),
                const SizedBox(height: 16),
                SegmentedButton(
                  segments: [
                    for (final layout in UpdateBannerLayout.values)
                      ButtonSegment(value: layout, label: Text(layout.name)),
                  ],
                  selected: {value},
                  onSelectionChanged: (selected) =>
                      layout.value = selected.single,
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// `--dart-define=CUSTOM_UI=true` draws the update UI with [MyUpdateUi].
const customUi = bool.fromEnvironment('CUSTOM_UI');

/// `--dart-define=STYLED=true` styles the built-in UI with [brandTheme].
const styled = bool.fromEnvironment('STYLED');

/// The layout of the built-in banner, switched from the home screen.
final layout = ValueNotifier(UpdateBannerLayout.standard);

/// Brand colors, a thick rounded bar and a slide-in. The white text has a
/// contrast above 4.5:1 on both banner colors.
final brandTheme = UpdateGateTheme(
  bannerColor: const Color(0xFF0B3D2E),
  bannerFailedColor: const Color(0xFF5C1A1A),
  foregroundColor: Colors.white,
  titleStyle: const TextStyle(fontWeight: FontWeight.w600),
  bannerShape: const RoundedRectangleBorder(
    borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
  ),
  bannerElevation: 4,
  progressColor: const Color(0xFF3DDC97),
  progressTrackColor: Colors.white24,
  progressHeight: 6,
  progressBorderRadius: BorderRadius.circular(3),
  updateButtonStyle: FilledButton.styleFrom(
    backgroundColor: const Color(0xFF3DDC97),
    foregroundColor: const Color(0xFF0B3D2E),
  ),
  laterButtonStyle: TextButton.styleFrom(foregroundColor: Colors.white),
  transition: UpdateBannerTransition.slide,
  animateProgress: true,
);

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
