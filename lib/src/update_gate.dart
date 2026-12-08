// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'release_manifest.dart';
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
  });

  /// Where the releases come from.
  final SupabaseAppDistribution distribution;

  /// The app.
  final Widget child;

  /// The texts shown.
  final UpdateTexts texts;

  @override
  State<UpdateGate> createState() => _UpdateGateState();
}

enum _Step { idle, downloading, installing, failed }

class _UpdateGateState extends State<UpdateGate> {
  late final AppLifecycleListener _lifecycle;
  ReleaseManifest? _release;
  bool _required = false;
  int? _dismissedBuild;
  _Step _step = _Step.idle;
  int? _percent;
  Object? _error;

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
          _step = _Step.idle;
        });
      }
    } on Object catch (e) {
      // A failed automatic check is routine without signal; showing it on
      // every start teaches people to ignore warnings. The next resume
      // tries again.
      debugPrint('supabase_app_distribution: update check failed: $e');
    } finally {
      _busy = false;
    }
  }

  Future<void> _update() async {
    final release = _release;
    if (release == null || _busy) return;
    _busy = true;
    setState(() {
      _step = _Step.downloading;
      _percent = null;
    });
    try {
      final d = widget.distribution;
      final apk = await d.download(release, onProgress: _onProgress);
      if (mounted) setState(() => _step = _Step.installing);
      await d.install(apk);
      // Back here: Android shows its own confirmation (a silent update ends
      // the process instead). Offer the button again in case it is cancelled.
      if (mounted) setState(() => _step = _Step.idle);
    } on Object catch (e) {
      if (mounted) {
        setState(() {
          _step = _Step.failed;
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
    if (release != null && _required) return _blockingScreen(release);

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
            child: widget.child,
          ),
        ),
        if (show) _banner(release),
      ],
    );
  }

  Widget _banner(ReleaseManifest release) {
    final theme = Theme.of(context);
    return Material(
      color: _step == _Step.failed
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
              if (release.notes.isNotEmpty && _step == _Step.idle)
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
    if (_step == _Step.downloading || _step == _Step.installing) {
      final label = _step == _Step.installing
          ? texts.installing
          : texts.downloading(_percent);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(liveRegion: true, child: Text(label)),
          const SizedBox(height: 8),
          LinearProgressIndicator(
            value: _step == _Step.installing || _percent == null
                ? null
                : _percent! / 100,
            semanticsLabel: label,
          ),
          const SizedBox(height: 8),
        ],
      );
    }
    final failed = _step == _Step.failed;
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
              TextButton(
                onPressed: () => setState(() {
                  _dismissedBuild = _release!.build;
                  _step = _Step.idle;
                }),
                child: Text(texts.later),
              ),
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
