// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'release_manifest.dart';
import 'reopen_prompt.dart';
import 'supabase_app_distribution.dart';

/// The texts of [UpdateGate]; English by default, override any of them.
class UpdateTexts {
  /// Creates the texts.
  const UpdateTexts({
    this.available = _available,
    this.requiredTitle = 'Update required',
    this.requiredBody = _requiredBody,
    this.update = 'Update',
    this.later = 'Not now',
    this.downloading = _downloading,
    this.installing = 'Installing the update…',
    this.retry = 'Try again',
    this.error = _error,
    this.reopenTitle = 'Open again after updates',
    this.reopenBody = _reopenBody,
    this.reopenAllow = 'Allow',
    this.reopenLater = 'Not now',
  });

  /// Banner title of an optional update.
  final String Function(ReleaseManifest release) available;

  /// Title of the blocking screen.
  final String requiredTitle;

  /// Text of the blocking screen.
  final String Function(ReleaseManifest release) requiredBody;

  /// Button that downloads and installs.
  final String update;

  /// Button that hides the banner until a newer release or the next start.
  final String later;

  /// Download status; `percent` is `null` when the size is unknown.
  final String Function(int? percent) downloading;

  /// Status once the APK is handed to Android.
  final String installing;

  /// Button shown after a failure.
  final String retry;

  /// Sentence for a failure, usually an [UpdateException].
  final String Function(Object error) error;

  /// Title of the [UpdateGate.askToReopen] prompt.
  final String reopenTitle;

  /// Text of the [UpdateGate.askToReopen] prompt: why the app asks.
  final String reopenBody;

  /// Button of the [UpdateGate.askToReopen] prompt that opens the setting.
  final String reopenAllow;

  /// Button of the [UpdateGate.askToReopen] prompt that declines; it is an
  /// answer too, so the prompt does not come back.
  final String reopenLater;

  static const _reopenBody =
      'Updates install by themselves, which closes the app. So that it opens '
      'again by itself afterwards, pick this app on the next screen and turn '
      'on "Display over other apps".';

  static String _size(ReleaseManifest r) => r.sizeBytes > 0
      ? ' (${(r.sizeBytes / 1024 / 1024).toStringAsFixed(1)} MB)'
      : '';

  static String _available(ReleaseManifest r) =>
      'Version ${r.semver} is available${_size(r)}';

  static String _requiredBody(ReleaseManifest r) =>
      'Version ${r.semver}${_size(r)} must be installed to keep using the app.';

  static String _downloading(int? percent) =>
      'Downloading the update…${percent == null ? '' : ' $percent%'}';

  static String _error(Object e) =>
      e is UpdateException ? e.message : 'The update failed. Try again.';
}

/// Checks for updates and shows them, with no other code in the app.
///
/// Put it in `MaterialApp.builder` so it covers every route:
///
/// ```dart
/// builder: (context, child) => UpdateGate(distribution: updates, child: child!),
/// ```
///
/// It checks when the app starts and each time it comes back to the
/// foreground. An optional update shows a banner below the app; a release
/// the installed build may no longer run ([ReleaseManifest.isRequiredFor])
/// replaces the app with a screen that cannot be dismissed.
class UpdateGate extends StatefulWidget {
  /// Creates the gate.
  const UpdateGate({
    super.key,
    required this.distribution,
    required this.child,
    this.texts = const UpdateTexts(),
    this.bannerBuilder,
    this.requiredBuilder,
    this.askToReopen = false,
  });

  /// Where the releases come from.
  final SupabaseAppDistribution distribution;

  /// The app.
  final Widget child;

  /// The texts of the built-in UI; a builder draws its own.
  final UpdateTexts texts;

  /// Draws the banner of an optional update in place of the built-in one.
  ///
  /// The gate still decides when it shows: it places it below the app, takes
  /// the app's bottom padding away meanwhile and hides it behind the keyboard.
  /// The system's bottom inset is now the banner's, so wrap its content in
  /// `SafeArea(top: false)`. To hide it, call [UpdateState.later]; an empty
  /// widget would still take the app's bottom padding away. It sits above the
  /// app's navigator, with no `Material`, `Scaffold`, `Navigator` or `Overlay`
  /// around it: no tooltips, menus, bottom sheets or text fields.
  ///
  /// It owns its semantics: announce progress and failures, for example with
  /// `Semantics(liveRegion: true)`, as the built-in UI does.
  final Widget Function(BuildContext context, UpdateState update)?
  bannerBuilder;

  /// Draws the screen of a required update in place of the built-in one.
  ///
  /// It replaces the app's navigator, so Back leaves the app instead of
  /// entering it, and [UpdateState.later] is `null`. As with [bannerBuilder],
  /// no `Material`, `Scaffold`, `Navigator` or `Overlay` is around it, and it
  /// owns its semantics.
  final Widget Function(BuildContext context, UpdateState update)?
  requiredBuilder;

  /// Asks once per device for "Display over other apps", so the app opens
  /// again by itself after a silent update.
  ///
  /// The app must declare `SYSTEM_ALERT_WINDOW`; an app on Google Play should
  /// not. The prompt shows below the app only when it helps
  /// ([SupabaseAppDistribution.shouldAskToReopen]): updates are silent
  /// (Android 12+ with "Install unknown apps" allowed), the app cannot reopen
  /// yet, the device is not Android Go, the user was never asked ("Not now"
  /// is an answer too) and no required update blocks the app. The answer is
  /// kept outside the cache and Auto Backup: clearing the cache does not
  /// bring the prompt back, and a backup does not carry it to a new device.
  ///
  /// It shows with [bannerBuilder] too, with the texts of [texts]. To draw
  /// your own, leave this off and use
  /// [SupabaseAppDistribution.shouldAskToReopen] and
  /// [SupabaseAppDistribution.openReopenSettings].
  final bool askToReopen;

  @override
  State<UpdateGate> createState() => _UpdateGateState();
}

/// What [UpdateGate] is doing with a release.
enum UpdateStep {
  /// Waiting for the user to start the update.
  idle,

  /// Downloading the APK; see [UpdateState.percent].
  downloading,

  /// The APK was handed to Android's installer.
  installing,

  /// The download or the install failed; see [UpdateState.error].
  failed,
}

/// A release and what [UpdateGate] is doing with it, for a custom UI
/// ([UpdateGate.bannerBuilder], [UpdateGate.requiredBuilder]).
@immutable
final class UpdateState {
  /// Creates the state; [UpdateGate] does, and tests of a custom UI can.
  const UpdateState({
    required this.release,
    required this.step,
    required this.update,
    this.percent,
    this.error,
    this.later,
  });

  /// The release offered: version, size and notes.
  final ReleaseManifest release;

  /// What is happening now.
  final UpdateStep step;

  /// Download progress while [step] is [UpdateStep.downloading]; `null` when
  /// the size is unknown, and in the other steps.
  final int? percent;

  /// Why it failed, usually an [UpdateException]; set only when [step] is
  /// [UpdateStep.failed].
  final Object? error;

  /// Downloads and installs the release, or tries again after a failure.
  ///
  /// Does nothing while downloading or installing.
  final VoidCallback update;

  /// Hides the banner until a newer build or the next start; `null` for a
  /// required update and while downloading or installing.
  final VoidCallback? later;
}

class _UpdateGateState extends State<UpdateGate> {
  late final AppLifecycleListener _lifecycle;
  ReleaseManifest? _release;
  bool _required = false;
  int? _dismissedBuild;
  UpdateStep _step = UpdateStep.idle;
  int? _percent;
  Object? _error;

  // The reopen prompt waits for the first check: a required update comes first.
  bool _checked = false;

  // Checking, downloading or installing. Start-up and the first resume arrive
  // almost together, and two runs would download the APK twice.
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    // On resume rather than on a timer: people reopen apps all day long, and
    // a timer would keep fetching the same file while the app sits open.
    _lifecycle = AppLifecycleListener(onResume: _check);
    _check();
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _check() async {
    if (_busy) return;
    _busy = true;
    try {
      final d = widget.distribution;
      final release = await d.checkForUpdate();
      final required =
          release != null && release.isRequiredFor(await d.installedBuild());
      if (mounted) {
        setState(() {
          _release = release;
          _required = required;
          _step = UpdateStep.idle;
        });
      }
    } on Object catch (e) {
      // A failed automatic check is routine without signal; showing it on
      // every start teaches people to ignore warnings. The next resume
      // tries again.
      debugPrint('supabase_app_distribution: update check failed: $e');
    } finally {
      _busy = false;
      if (mounted && !_checked) setState(() => _checked = true);
    }
  }

  Future<void> _update() async {
    final release = _release;
    if (release == null || _busy || !mounted) return;
    _busy = true;
    setState(() {
      _step = UpdateStep.downloading;
      _percent = null;
    });
    try {
      final d = widget.distribution;
      final apk = await d.download(release, onProgress: _onProgress);
      if (mounted) setState(() => _step = UpdateStep.installing);
      await d.install(apk);
      // Back here: Android shows its own confirmation (a silent update ends
      // the process instead). Offer the button again in case it is cancelled.
      if (mounted) setState(() => _step = UpdateStep.idle);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _step = UpdateStep.failed;
          _error = e;
        });
      }
    } finally {
      _busy = false;
    }
  }

  void _onProgress(int received, int total) {
    final percent = total > 0 ? (received * 100 ~/ total).clamp(0, 100) : null;
    // Chunks arrive hundreds of times a second: repaint once per percent.
    if (percent == _percent || !mounted) return;
    setState(() => _percent = percent);
  }

  @override
  Widget build(BuildContext context) {
    final release = _release;
    if (release != null && _required) {
      return widget.requiredBuilder?.call(context, _state(release)) ??
          _blockingScreen(release);
    }

    final show =
        release != null &&
        _dismissedBuild != release.build &&
        // Behind the keyboard it would only steal height from the app.
        MediaQuery.viewInsetsOf(context).bottom == 0;
    // The same tree whether the banner shows or not, so the app (and its
    // navigator) is never rebuilt from scratch.
    return Column(
      children: [
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeBottom: show,
            child: widget.askToReopen
                ? ReopenPrompt(
                    distribution: widget.distribution,
                    texts: widget.texts,
                    ready: _checked,
                    child: widget.child,
                  )
                : widget.child,
          ),
        ),
        if (show)
          widget.bannerBuilder?.call(context, _state(release)) ??
              _banner(release),
      ],
    );
  }

  bool get _inProgress =>
      _step == UpdateStep.downloading || _step == UpdateStep.installing;

  void _later() {
    if (!mounted || _release == null || _inProgress) return;
    setState(() {
      _dismissedBuild = _release!.build;
      _step = UpdateStep.idle;
    });
  }

  UpdateState _state(ReleaseManifest release) => UpdateState(
    release: release,
    step: _step,
    percent: _step == UpdateStep.downloading ? _percent : null,
    error: _step == UpdateStep.failed ? _error : null,
    update: _update,
    // A required update has no "later": that is what required means. Nor does
    // a running one: install() would still run after the banner is gone.
    later: _required || _inProgress ? null : _later,
  );

  Widget _banner(ReleaseManifest release) {
    final theme = Theme.of(context);
    return Material(
      color: _step == UpdateStep.failed
          ? theme.colorScheme.errorContainer
          : theme.colorScheme.primaryContainer,
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                widget.texts.available(release),
                style: theme.textTheme.titleSmall,
              ),
              if (release.notes.isNotEmpty && _step == UpdateStep.idle)
                Text(
                  release.notes,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                ),
              const SizedBox(height: 8),
              _status(blocking: false),
            ],
          ),
        ),
      ),
    );
  }

  Widget _blockingScreen(ReleaseManifest release) {
    final theme = Theme.of(context);
    // Replaces the navigator, so back leaves the app instead of entering it.
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Icon(
                    Icons.system_update,
                    size: 64,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(height: 16),
                  Semantics(
                    header: true,
                    child: Text(
                      widget.texts.requiredTitle,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.headlineSmall,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    widget.texts.requiredBody(release),
                    textAlign: TextAlign.center,
                  ),
                  if (release.notes.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Text(release.notes),
                  ],
                  const SizedBox(height: 24),
                  _status(blocking: true),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Progress, or the failure and the buttons.
  Widget _status({required bool blocking}) {
    final texts = widget.texts;
    final theme = Theme.of(context);
    if (_step == UpdateStep.downloading || _step == UpdateStep.installing) {
      final label = _step == UpdateStep.installing
          ? texts.installing
          : texts.downloading(_percent);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(liveRegion: true, child: Text(label)),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: _step == UpdateStep.installing || _percent == null
                ? null
                : _percent! / 100,
            semanticsLabel: label,
          ),
          const SizedBox(height: 8),
        ],
      );
    }
    final failed = _step == UpdateStep.failed;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (failed)
          Semantics(
            liveRegion: true,
            child: Text(
              texts.error(_error!),
              textAlign: blocking ? TextAlign.center : TextAlign.start,
              style: TextStyle(color: theme.colorScheme.error),
            ),
          ),
        Wrap(
          alignment: blocking ? WrapAlignment.center : WrapAlignment.end,
          spacing: 8,
          children: [
            // A required update has no "later": that is what required means.
            if (!blocking)
              TextButton(onPressed: _later, child: Text(texts.later)),
            FilledButton(
              onPressed: _update,
              child: Text(failed ? texts.retry : texts.update),
            ),
          ],
        ),
      ],
    );
  }
}
