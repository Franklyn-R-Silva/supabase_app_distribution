import 'dart:async';
import 'dart:math';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

import 'release_manifest.dart';
import 'reopen_prompt.dart';
import 'supabase_app_distribution.dart';
import 'update_gate_theme.dart';

part 'update_gate_ui.dart';

/// The texts of [UpdateGate]; English by default, override any of them.
class UpdateTexts {
  /// Creates the texts.
  const UpdateTexts({
    this.available = _available,
    this.ready = _ready,
    this.requiredTitle = 'Update required',
    this.requiredBody = _requiredBody,
    this.update = 'Update',
    this.install = 'Install',
    this.later = 'Not now',
    this.downloading = _downloading,
    this.installing = 'Installing the update…',
    this.retry = 'Try again',
    this.error = _error,
    this.reopenTitle = 'Open again after updates',
    this.reopenBody = _reopenBody,
    this.reopenAllow = 'Allow',
    this.reopenLater = 'Not now',
    this.shortVersion = _shortVersion,
    this.percent = _percentText,
  });

  /// Banner title of an optional update.
  final String Function(ReleaseManifest release) available;

  /// Banner title of an optional update already downloaded
  /// ([UpdateState.downloaded]).
  final String Function(ReleaseManifest release) ready;

  /// Title of the blocking screen.
  final String requiredTitle;

  /// Text of the blocking screen.
  final String Function(ReleaseManifest release) requiredBody;

  /// Button that downloads and installs.
  final String update;

  /// [update] when the APK is already downloaded ([UpdateState.downloaded]).
  final String install;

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
      'Installing an update closes the app. So that it opens again by itself '
      'afterwards, pick this app on the next screen and turn on "Display over '
      'other apps".';

  /// Version and size on the compact banner's one line, such as
  /// `1.4.0 (31.1 MB)`; screen readers read [available] instead.
  final String Function(ReleaseManifest release) shortVersion;

  /// Download progress next to the minimal pill's ring, such as `62%`.
  final String Function(int percent) percent;

  static String _size(ReleaseManifest r) => r.sizeBytes > 0
      ? ' (${(r.sizeBytes / 1024 / 1024).toStringAsFixed(1)} MB)'
      : '';

  static String _available(ReleaseManifest r) =>
      'Version ${r.semver} is available${_size(r)}';

  static String _ready(ReleaseManifest r) =>
      'Version ${r.semver} is ready to install';

  static String _requiredBody(ReleaseManifest r) =>
      'Version ${r.semver}${_size(r)} must be installed to keep using the app.';

  static String _downloading(int? percent) =>
      'Downloading the update…${percent == null ? '' : ' $percent%'}';

  static String _shortVersion(ReleaseManifest r) => '${r.semver}${_size(r)}';

  static String _percentText(int percent) => '$percent%';

  static String _error(Object e) =>
      e is UpdateException ? e.message : 'The update failed. Try again.';
}

/// When [UpdateGate] starts an update without a tap on "Update"; see
/// [UpdateGate.autoUpdate].
enum AutoUpdate {
  /// Never: the user starts every update.
  off,

  /// On an unmetered network, such as Wi-Fi; on a metered one, such as mobile
  /// data, an optional update waits for "Update".
  unmetered,

  /// On any network.
  always,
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
/// foreground, every [checkEvery] while in the foreground if set, and soon
/// after the publisher announces a release with [listenForReleases]. An
/// optional update shows a banner below the app; a release the installed
/// build may no longer run ([ReleaseManifest.isRequiredFor]) replaces the app
/// with a screen that cannot be dismissed.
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
    this.theme,
    this.checkEvery,
    this.listenForReleases = false,
    this.autoUpdate = AutoUpdate.off,
    this.onCheckError,
    this.allowLaterWhileDownloading = false,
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
  /// again by itself after an update.
  ///
  /// The app must declare `SYSTEM_ALERT_WINDOW`; an app on Google Play should
  /// not. The prompt shows below the app only when it helps
  /// ([SupabaseAppDistribution.shouldAskToReopen]): Android 10+ with "Install
  /// unknown apps" allowed (on 12+, only when updates are silent), the app
  /// cannot reopen yet, the device is not Android Go, the user was never
  /// asked ("Not now" is an answer too) and no required update blocks the
  /// app. The answer is kept outside the cache and Auto Backup: clearing the
  /// cache does not bring the prompt back, and a backup does not carry it to
  /// a new device.
  ///
  /// It shows with [bannerBuilder] too, with the texts of [texts]. To draw
  /// your own, leave this off and use
  /// [SupabaseAppDistribution.shouldAskToReopen] and
  /// [SupabaseAppDistribution.openReopenSettings].
  final bool askToReopen;

  /// The look of the built-in UI, over the [UpdateGateTheme] in
  /// `ThemeData.extensions`, field by field.
  final UpdateGateTheme? theme;

  /// How long to wait after a check before checking again while the app is
  /// in the foreground; `null` (the default) checks only at start and on
  /// return from the background.
  ///
  /// For an app that stays open all day, such as a kiosk, a scanner or a
  /// dashboard, so that a required update reaches it without a restart. It
  /// costs one small GET of `latest.json` per device per interval while the
  /// app is in the foreground. The interval counts from the end of the last
  /// check, whatever started it, and a failed check waits for the next one.
  /// Nothing runs in the background: the return checks at once.
  final Duration? checkEvery;

  /// Checks soon after the publisher announces a release over Supabase
  /// Realtime ([SupabaseAppDistribution.releaseNotices]), while the app is in
  /// the foreground; off by default.
  ///
  /// The gate holds a Realtime connection only while the app is in the
  /// foreground, and the plan caps concurrent connections (200 on Free), so
  /// for a large fleet prefer [checkEvery]. After a notice it waits 60 s, the
  /// time the CDN may serve the previous `latest.json`, plus up to 30 s at
  /// random, so the fleet does not check in the same second; several notices
  /// meanwhile start one check. It checks the same way after rejoining the
  /// channel following a disconnect, since a notice may have been missed.
  /// The notice carries nothing: a fake one only costs one more read of
  /// `latest.json`.
  final bool listenForReleases;

  /// Whether the gate starts an update by itself after a check, instead of
  /// waiting for "Update"; [AutoUpdate.off] (the default) always waits.
  ///
  /// With [AutoUpdate.unmetered], an optional update starts on an unmetered
  /// network, such as Wi-Fi, and waits for "Update" on a metered one, such as
  /// mobile data; with [AutoUpdate.always], on any network. A required update
  /// starts on any network with either.
  ///
  /// It installs by itself only when Android will not ask to confirm (silent
  /// updates: Android 12+ with "Install unknown apps" allowed), since a
  /// confirmation nobody asked for looks like a scam. Otherwise it only
  /// downloads, and the banner or the required screen says the update is
  /// ready and waits for "Install"; when Android asks after all, the gate
  /// drops that install and waits the same way. The banner shows the
  /// progress either way.
  ///
  /// A network failure stays quiet, as a failed check does, and the next check
  /// tries again. Any other failure of an automatic update, or an install that
  /// comes back, is shown and not started again by itself for that build until
  /// the app restarts; nor is an update hidden with "Not now".
  final AutoUpdate autoUpdate;

  /// Called with the error of each automatic check that fails, for the app's
  /// own logs or telemetry; `null` (the default) only prints it in debug.
  ///
  /// The gate stays quiet either way and the next check tries again. The
  /// error is usually an [UpdateException]: [UpdateFailure.network] is
  /// routine without signal, while [UpdateFailure.invalidManifest] means a
  /// `latest.json` the whole fleet cannot read, such as one broken by a hand
  /// edit.
  final void Function(Object error)? onCheckError;

  /// Whether "Not now" also hides the banner of an optional update while it
  /// downloads; `false` (the default) offers it only before and after.
  ///
  /// The download goes on behind the hidden banner, which comes back once
  /// the APK is ready, saying so, and waits for "Install": an update hidden
  /// with "Not now" never installs by itself, so no system confirmation
  /// opens over the app unasked, and a silent update ([autoUpdate]) does not
  /// close it.
  ///
  /// With it on, an update the app starts outside the gate through
  /// [SupabaseAppDistribution.download] or [SupabaseAppDistribution.install]
  /// on the same [distribution], say from a settings screen, brings back a
  /// banner hidden with "Not now".
  final bool allowLaterWhileDownloading;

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
    this.downloaded = false,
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
  /// Does nothing while downloading or installing. During a check it waits
  /// for the check, then updates to the release it found, if any.
  final VoidCallback update;

  /// Hides the banner until a newer build or the next start; `null` for a
  /// required update, while installing, and while downloading unless
  /// [UpdateGate.allowLaterWhileDownloading] (the banner then comes back once
  /// the download ends).
  final VoidCallback? later;

  /// Whether the APK of [release] is already downloaded, for example by a
  /// background job: [update] then installs it without downloading it again.
  final bool downloaded;
}

class _UpdateGateState extends State<UpdateGate> {
  late final AppLifecycleListener _lifecycle;
  ReleaseManifest? _release;
  bool _required = false;
  bool _downloaded = false;
  int? _dismissedBuild;
  UpdateStep _step = UpdateStep.idle;
  int? _percent;
  Object? _error;

  // The reopen prompt waits for the first check: a required update comes first.
  bool _checked = false;

  // The check running, if any: a second one joins it, and Update waits for it.
  Future<void>? _checking;

  // The next check of checkEvery, if any.
  Timer? _timer;

  // The build autoUpdate already started: not again by itself until a restart.
  int? _autoStarted;

  // The release notices listened to, and the check a notice is waiting for.
  StreamSubscription<void>? _notices;
  Timer? _noticeCheck;

  // Updates started outside the gate, which bring back a hidden banner.
  late final StreamSubscription<SupabaseAppDistribution> _starts;

  @override
  void initState() {
    super.initState();
    _starts = updateStarts.stream.listen((d) {
      if (mounted &&
          widget.allowLaterWhileDownloading &&
          identical(d, widget.distribution) &&
          _dismissedBuild != null) {
        setState(() => _dismissedBuild = null);
      }
    });
    // On return from the background, and on a timer only when the app asks
    // (checkEvery): people reopen apps all day long, and a timer would keep
    // fetching the same file while the app sits open. onShow, not onResume:
    // a resume also follows the notification shade or a system dialog, which
    // never hide the app. Hidden, the timer stops: onShow checks on return.
    _lifecycle = AppLifecycleListener(
      onShow: () {
        _check();
        _listen();
      },
      onHide: () {
        _timer?.cancel();
        _unlisten();
      },
    );
    _check();
    _listen();
  }

  @override
  void didUpdateWidget(UpdateGate oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.checkEvery != oldWidget.checkEvery) _schedule();
    if (widget.listenForReleases != oldWidget.listenForReleases) {
      _noticeCheck?.cancel();
      _noticeCheck = null;
      _unlisten();
      _listen();
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    _noticeCheck?.cancel();
    _unlisten();
    _starts.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  Future<void> _check() => _checking ??= _run().whenComplete(() {
    _checking = null;
    _schedule();
    // Not awaited: the check ends here, not with the update.
    unawaited(_auto());
  });

  // autoUpdate, after each check.
  Future<void> _auto() async {
    final release = _release;
    if (!mounted ||
        widget.autoUpdate == AutoUpdate.off ||
        release == null ||
        _inProgress ||
        _autoStarted == release.build) {
      return;
    }
    if (!_required &&
        widget.autoUpdate == AutoUpdate.unmetered &&
        await isNetworkMetered()) {
      return;
    }
    final silent = await canUpdateSilently();
    // Not silent, it waits for "Install", which a ready APK already does.
    if ((!silent && _downloaded) || !mounted) return;
    await _update(auto: true, install: silent);
  }

  // After every check, so the interval counts from the end of the last one.
  void _schedule() {
    _timer?.cancel();
    final every = mounted ? widget.checkEvery : null;
    // A check that ends in the background must not start the timer there.
    _timer = every == null || _hidden ? null : Timer(every, _check);
  }

  bool get _hidden {
    final state = WidgetsBinding.instance.lifecycleState;
    return state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused;
  }

  // Only in the foreground: a hidden app holds no Realtime connection, so the
  // plan's quota counts only the devices in use. Hidden also covers a gate
  // built by the warm-up frame of an app sent to the background meanwhile.
  void _listen() {
    if (!widget.listenForReleases || _notices != null || _hidden) return;
    _notices = widget.distribution.releaseNotices().listen(
      // 60 s for the CDN to serve the new latest.json, then up to 30 s at
      // random; a notice during the wait joins it. The wait outlives a trip
      // to the background: a return within it may still read the old file.
      (_) => _noticeCheck ??= Timer(
        Duration(milliseconds: 60000 + Random().nextInt(30001)),
        () {
          _noticeCheck = null;
          // In the background, the return checks, past the CDN's 60 s.
          if (!_hidden) _check();
        },
      ),
      // The start, the return and checkEvery still check.
      onError: (Object e) =>
          debugPrint('supabase_app_distribution: release notices failed: $e'),
    );
  }

  void _unlisten() {
    _notices?.cancel();
    _notices = null;
  }

  Future<void> _run() async {
    // Its result would reset the step of the update under way.
    if (_inProgress) return;
    try {
      final d = widget.distribution;
      final release = await d.checkForUpdate();
      final required =
          release != null && release.isRequiredFor(await d.installedBuild());
      var downloaded = false;
      // Only a label: a fake or mock without it must not hide the update.
      try {
        downloaded = release != null && await d.isDownloaded(release);
      } on Object {
        downloaded = false;
      }
      if (mounted) {
        setState(() {
          _release = release;
          _required = required;
          _downloaded = downloaded;
          _step = UpdateStep.idle;
        });
      }
    } on Object catch (e) {
      // A failed automatic check is routine without signal; showing it on
      // every start teaches people to ignore warnings. The next resume
      // tries again.
      debugPrint('supabase_app_distribution: update check failed: $e');
      if (mounted) widget.onCheckError?.call(e);
    } finally {
      if (mounted && !_checked) setState(() => _checked = true);
    }
  }

  // [auto]: started by autoUpdate; without [install], it stops once the APK
  // is downloaded and waits for "Install".
  Future<void> _update({bool auto = false, bool install = true}) async {
    // The ready APK may have been replaced since, say by a background job with
    // a newer release's: check again rather than download the old one in full.
    final shown = _release;
    try {
      if (_downloaded &&
          shown != null &&
          !await widget.distribution.isDownloaded(shown)) {
        await _check();
      }
    } on Object {
      // Only a label, as in _run: go on with the release shown.
    }
    // A tap during a check (say, back from a cancelled installer) waits for
    // it, then updates to what it found. Without one it starts at once.
    if (_checking != null) await _checking;
    final release = _release;
    // A banner hidden with "Not now" stays tappable while it animates away.
    if (release == null ||
        _inProgress ||
        !mounted ||
        (!_required && _dismissedBuild == release.build)) {
      return;
    }
    if (auto) _autoStarted = release.build;
    setState(() {
      // download() then only verifies the APK it already has.
      _step = _downloaded ? UpdateStep.installing : UpdateStep.downloading;
      _percent = null;
    });
    try {
      final d = widget.distribution;
      final apk = await d.download(release, onProgress: _onProgress);
      // Hidden with "Not now" meanwhile (allowLaterWhileDownloading): back,
      // ready, and waiting for "Install" rather than installing unasked.
      final hidden = !_required && _dismissedBuild == release.build;
      if (!install || hidden) {
        if (mounted) {
          setState(() {
            _step = UpdateStep.idle;
            _downloaded = true;
            if (hidden) _dismissedBuild = null;
          });
        }
        return;
      }
      if (mounted) setState(() => _step = UpdateStep.installing);
      await (auto ? installSilently(d, apk) : d.install(apk));
      // Back here: Android shows its own confirmation (a silent update ends
      // the process instead). Offer the button again in case it is cancelled.
      if (mounted) setState(() => _step = UpdateStep.idle);
    } on NeedsConfirmation {
      // Android would have asked after all: its confirmation waits for a tap.
      if (mounted) {
        setState(() {
          _step = UpdateStep.idle;
          _downloaded = true;
        });
      }
    } on Object catch (e) {
      // Without signal, as a failed check: quiet, and tried again on the next
      // one. Nothing else fixes itself, and a loop of failures (a download
      // in full each time, for a wrong SHA-256) teaches people to ignore them.
      if (auto && e is UpdateException && e.failure == UpdateFailure.network) {
        _autoStarted = null;
        if (mounted) setState(() => _step = UpdateStep.idle);
        return;
      }
      reportFailure(widget.distribution, release, e);
      if (mounted) {
        setState(() {
          _step = UpdateStep.failed;
          _error = e;
        });
      }
    }
  }

  void _onProgress(int received, int total) {
    final percent = total > 0 ? (received * 100 ~/ total).clamp(0, 100) : null;
    // Chunks arrive hundreds of times a second: repaint once per percent.
    if ((percent == _percent && _step == UpdateStep.downloading) || !mounted) {
      return;
    }
    // Progress means a real download, even when the APK looked ready.
    setState(() {
      _step = UpdateStep.downloading;
      _downloaded = false;
      _percent = percent;
    });
  }

  @override
  Widget build(BuildContext context) {
    final release = _release;
    final theme =
        Theme.of(context).extension<UpdateGateTheme>()?.merge(widget.theme) ??
        widget.theme ??
        const UpdateGateTheme();
    if (release != null && _required) {
      return widget.requiredBuilder?.call(context, _state(release)) ??
          _RequiredScreen(
            update: _state(release),
            texts: widget.texts,
            t: theme,
          );
    }

    final show =
        release != null &&
        _dismissedBuild != release.build &&
        // Behind the keyboard it would only steal height from the app.
        MediaQuery.viewInsetsOf(context).bottom == 0;
    // The built-in minimal pill floats over the app, in no layout space.
    final floating =
        widget.bannerBuilder == null &&
        theme.layout == UpdateBannerLayout.minimal;
    final banner = _showHide(
      context,
      // The theme styles only the built-in UI: a builder's banner shows at once.
      widget.bannerBuilder == null ? theme : const UpdateGateTheme(),
      show
          ? widget.bannerBuilder?.call(context, _state(release)) ??
                _Banner(update: _state(release), texts: widget.texts, t: theme)
          : null,
      floating: floating,
    );
    // The pill floats over the app, in no layout space, and above the reopen
    // prompt, which would otherwise sit under it.
    final app = Stack(
      fit: StackFit.expand,
      children: [
        widget.child,
        if (floating)
          SafeArea(
            child: Padding(
              padding: theme.minimalMargin ?? const EdgeInsets.all(16),
              child: Align(
                alignment:
                    theme.minimalAlignment ?? AlignmentDirectional.bottomEnd,
                child: banner,
              ),
            ),
          ),
      ],
    );
    // The same tree whether the banner shows or not, and in every layout, so
    // the app (and its navigator) is never rebuilt from scratch.
    return Column(
      children: [
        Expanded(
          child: MediaQuery.removePadding(
            context: context,
            removeBottom: show && !floating,
            child: widget.askToReopen
                ? ReopenPrompt(
                    distribution: widget.distribution,
                    texts: widget.texts,
                    ready: _checked,
                    child: app,
                  )
                : app,
          ),
        ),
        if (!floating) banner,
      ],
    );
  }

  bool get _inProgress =>
      _step == UpdateStep.downloading || _step == UpdateStep.installing;

  bool get _laterWhileDownloading =>
      widget.allowLaterWhileDownloading && _step == UpdateStep.downloading;

  void _later() {
    final downloading = _laterWhileDownloading;
    if (!mounted || _release == null || (_inProgress && !downloading)) return;
    setState(() {
      _dismissedBuild = _release!.build;
      // The download goes on behind the hidden banner.
      if (!downloading) _step = UpdateStep.idle;
    });
  }

  UpdateState _state(ReleaseManifest release) => UpdateState(
    release: release,
    step: _step,
    percent: _step == UpdateStep.downloading ? _percent : null,
    error: _step == UpdateStep.failed ? _error : null,
    update: _update,
    // A required update has no "later": that is what required means. Nor does
    // a running one: install() would still run after the banner is gone,
    // unless the app lets a download go on hidden, which then skips it.
    later: _required || (_inProgress && !_laterWhileDownloading)
        ? null
        : _later,
    downloaded: _downloaded,
  );
}
