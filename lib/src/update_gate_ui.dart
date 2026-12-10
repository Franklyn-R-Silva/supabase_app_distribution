part of 'update_gate.dart';

// The built-in banner and blocking screen of UpdateGate, styled by
// UpdateGateTheme. They draw an UpdateState, as a builder would.

/// How long the built-in UI's motion lasts; `null` for none: the theme asks
/// for none, or the system's "remove animations" setting is on.
Duration? _motion(BuildContext context, UpdateGateTheme t) =>
    (t.transition ?? UpdateBannerTransition.none) ==
            UpdateBannerTransition.none ||
        MediaQuery.disableAnimationsOf(context)
    ? null
    : t.transitionDuration ?? const Duration(milliseconds: 250);

Curve _curve(UpdateGateTheme t) => t.transitionCurve ?? Curves.easeOutCubic;

/// [banner] (`null` while hidden), brought in and out as the theme asks.
Widget _showHide(
  BuildContext context,
  UpdateGateTheme t,
  Widget? banner, {
  required bool floating,
}) {
  final duration = _motion(context, t);
  if (duration == null) return banner ?? const SizedBox.shrink();
  // It slides from the edge it sits on: the bottom, or the pill's own.
  final fromTop =
      floating &&
      (t.minimalAlignment ?? AlignmentDirectional.bottomEnd)
              .resolve(Directionality.of(context))
              .y <
          0;
  return AnimatedSwitcher(
    duration: duration,
    switchInCurve: _curve(t),
    switchOutCurve: _curve(t),
    transitionBuilder: (child, animation) => switch (t.transition!) {
      UpdateBannerTransition.fade => FadeTransition(
        opacity: animation,
        child: child,
      ),
      UpdateBannerTransition.size => SizeTransition(
        sizeFactor: animation,
        child: child,
      ),
      // Unlike SizeTransition, no clip: the shadow stays. The part still
      // hidden hangs past the screen's edge, or past the pill's place.
      _ => AnimatedBuilder(
        animation: animation,
        builder: (context, child) => Align(
          alignment: fromTop ? Alignment.bottomCenter : Alignment.topCenter,
          widthFactor: 1,
          heightFactor: animation.value < 0 ? 0 : animation.value,
          child: child,
        ),
        child: child,
      ),
    },
    child: banner == null
        ? const SizedBox.shrink()
        : KeyedSubtree(key: const ValueKey(#banner), child: banner),
  );
}

/// [child], cross-fading from the previous [step]'s when the theme asks for
/// motion.
Widget _crossFade(
  BuildContext context,
  UpdateGateTheme t,
  UpdateStep step,
  Widget child,
) {
  final duration = _motion(context, t);
  if (duration == null) return child;
  return AnimatedSize(
    duration: duration,
    curve: _curve(t),
    child: AnimatedSwitcher(
      duration: duration,
      child: KeyedSubtree(key: ValueKey(step), child: child),
    ),
  );
}

/// Progress drawn by [build], gliding between values when the theme asks,
/// and still when the system removes animations.
Widget _glide(
  BuildContext context,
  UpdateGateTheme t,
  double? value,
  Widget Function(double? value) build,
) {
  final still = MediaQuery.disableAnimationsOf(context);
  // An unknown progress spins whatever the system asks: drawn full instead,
  // as after the download.
  if (value == null) return build(still ? 1 : null);
  if (t.animateProgress != true || still) return build(value);
  return TweenAnimationBuilder<double>(
    tween: Tween(end: value),
    duration: t.transitionDuration ?? const Duration(milliseconds: 250),
    curve: _curve(t),
    builder: (context, value, _) => build(value),
  );
}

Widget _bar(
  BuildContext context,
  UpdateGateTheme t,
  double? value,
  String label, {
  double? height,
  Color? color,
}) => _glide(
  context,
  t,
  value,
  (value) => LinearProgressIndicator(
    value: value,
    semanticsLabel: label,
    color: color ?? t.progressColor,
    backgroundColor: t.progressTrackColor,
    minHeight: t.progressHeight ?? height,
    borderRadius: t.progressBorderRadius,
  ),
);

/// Download progress, `null` when unknown or not downloading.
double? _value(UpdateState u) => u.percent == null ? null : u.percent! / 100;

/// Progress, or the failure and the buttons, of the standard banner and the
/// blocking screen.
Widget _status(
  BuildContext context,
  UpdateState u,
  UpdateTexts texts,
  UpdateGateTheme t, {
  required bool blocking,
  required Color errorColor,
}) {
  if (u.step == UpdateStep.downloading || u.step == UpdateStep.installing) {
    final label = u.step == UpdateStep.installing
        ? texts.installing
        : texts.downloading(u.percent);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(liveRegion: true, child: Text(label)),
        const SizedBox(height: 8),
        // The text says the same: one announcement, not two.
        ExcludeSemantics(child: _bar(context, t, _value(u), label)),
        const SizedBox(height: 8),
        // UpdateGate.allowLaterWhileDownloading: the download goes on hidden.
        if (u.later != null)
          Align(
            alignment: AlignmentDirectional.centerEnd,
            child: TextButton(
              style: t.laterButtonStyle,
              onPressed: u.later,
              child: Text(texts.later),
            ),
          ),
      ],
    );
  }
  final failed = u.step == UpdateStep.failed;
  final update = u.downloaded ? texts.install : texts.update;
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      if (failed)
        Semantics(
          liveRegion: true,
          // Cut short, so a long error (an http one with the APK's link)
          // leaves the buttons on screen at large text; read out in full.
          child: Text(
            texts.error(u.error!),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            textAlign: blocking ? TextAlign.center : TextAlign.start,
            style: TextStyle(color: errorColor).merge(t.errorStyle),
          ),
        ),
      Wrap(
        alignment: blocking ? WrapAlignment.center : WrapAlignment.end,
        spacing: 8,
        children: [
          // A required update has no "later": that is what required means.
          if (u.later != null)
            TextButton(
              style: t.laterButtonStyle,
              onPressed: u.later,
              child: Text(texts.later),
            ),
          FilledButton(
            style: t.updateButtonStyle,
            onPressed: u.update,
            child: Text(failed ? texts.retry : update),
          ),
        ],
      ),
    ],
  );
}

class _Banner extends StatefulWidget {
  const _Banner({required this.update, required this.texts, required this.t});

  final UpdateState update;
  final UpdateTexts texts;
  final UpdateGateTheme t;

  @override
  State<_Banner> createState() => _BannerState();
}

class _BannerState extends State<_Banner> {
  // Compact layout: whether the notes are open under the line. There is no
  // Overlay or Navigator above the gate for a bottom sheet.
  bool _notes = false;

  @override
  Widget build(BuildContext context) {
    final t = widget.t;
    final theme = Theme.of(context);
    final layout = t.layout ?? UpdateBannerLayout.standard;
    final minimal = layout == UpdateBannerLayout.minimal;
    final banner = Material(
      color: widget.update.step == UpdateStep.failed
          ? t.bannerFailedColor ?? theme.colorScheme.errorContainer
          : t.bannerColor ?? theme.colorScheme.primaryContainer,
      shape: t.bannerShape ?? (minimal ? const StadiumBorder() : null),
      elevation: t.bannerElevation ?? (minimal ? 3 : 0),
      clipBehavior: Clip.antiAlias,
      textStyle: theme.textTheme.bodyMedium
          ?.copyWith(color: t.foregroundColor)
          .merge(t.bodyStyle),
      child: switch (layout) {
        UpdateBannerLayout.standard => _standard(context),
        UpdateBannerLayout.compact => _compact(context),
        UpdateBannerLayout.minimal => _minimal(context),
      },
    );
    // Nothing is painted below the app: rounded corners would show a void.
    return minimal
        ? banner
        : ColoredBox(color: theme.scaffoldBackgroundColor, child: banner);
  }

  Widget _standard(BuildContext context) {
    final u = widget.update;
    final t = widget.t;
    final theme = Theme.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: t.bannerPadding ?? const EdgeInsets.fromLTRB(16, 12, 16, 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              (u.downloaded ? widget.texts.ready : widget.texts.available)(
                u.release,
              ),
              style: theme.textTheme.titleSmall
                  ?.copyWith(color: t.foregroundColor)
                  .merge(t.titleStyle),
            ),
            _crossFade(
              context,
              t,
              u.step,
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (u.release.notes.isNotEmpty && u.step == UpdateStep.idle)
                    Text(
                      u.release.notes,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                    ),
                  const SizedBox(height: 8),
                  _status(
                    context,
                    u,
                    widget.texts,
                    t,
                    blocking: false,
                    errorColor: t.foregroundColor ?? theme.colorScheme.error,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _compact(BuildContext context) {
    final u = widget.update;
    final t = widget.t;
    final texts = widget.texts;
    final release = u.release;
    final fg = t.foregroundColor;
    final errorColor = fg ?? Theme.of(context).colorScheme.error;
    final failed = u.step == UpdateStep.failed;
    final label = u.step == UpdateStep.installing
        ? texts.installing
        : texts.downloading(u.percent);
    final close = u.later == null
        ? null
        : IconButton(
            style: t.laterButtonStyle,
            color: fg,
            onPressed: u.later,
            icon: Icon(Icons.close, semanticLabel: texts.later),
          );
    final version = Text(
      texts.shortVersion(release),
      semanticsLabel: (u.downloaded ? texts.ready : texts.available)(release),
    );
    final (Widget lead, List<Widget> actions) = switch (u.step) {
      UpdateStep.idle => (
        release.notes.isEmpty
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.upgrade, color: fg),
                  const SizedBox(width: 8),
                  Flexible(child: version),
                ],
              )
            : TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: fg),
                onPressed: () => setState(() => _notes = !_notes),
                icon: const Icon(Icons.upgrade),
                // Inside the button, so its node says open or closed.
                label: Semantics(expanded: _notes, child: version),
              ),
        [
          FilledButton(
            style: t.updateButtonStyle,
            onPressed: u.update,
            child: Text(u.downloaded ? texts.install : texts.update),
          ),
          ?close,
        ],
      ),
      UpdateStep.failed => (
        Semantics(
          liveRegion: true,
          // Cut short, as on the standard banner.
          child: Text(
            texts.error(u.error!),
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: errorColor).merge(t.errorStyle),
          ),
        ),
        [
          IconButton(
            style: t.updateButtonStyle,
            color: fg,
            onPressed: u.update,
            icon: Icon(Icons.refresh, semanticLabel: texts.retry),
          ),
          ?close,
        ],
      ),
      _ => (Semantics(liveRegion: true, child: Text(label)), [?close]),
    };
    return Stack(
      children: [
        SafeArea(
          top: false,
          child: Padding(
            padding:
                t.bannerPadding ??
                const EdgeInsetsDirectional.only(start: 16, end: 4),
            child: _crossFade(
              context,
              t,
              u.step,
              Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // One line, which wraps with large text instead of
                  // cutting the buttons off.
                  ConstrainedBox(
                    constraints: const BoxConstraints(
                      minHeight: kMinInteractiveDimension,
                    ),
                    child: Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      runAlignment: WrapAlignment.center,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        lead,
                        if (actions.isNotEmpty)
                          Row(
                            mainAxisSize: MainAxisSize.min,
                            children: actions,
                          ),
                      ],
                    ),
                  ),
                  if (_notes && u.step == UpdateStep.idle)
                    // Long notes scroll instead of pushing the app away.
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: MediaQuery.sizeOf(context).height / 3,
                      ),
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Text(release.notes),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
        // The progress, or a red line after a failure, along the top edge.
        if (u.step != UpdateStep.idle)
          Positioned(
            top: 0,
            left: 0,
            right: 0,
            // The text says the same: one announcement, not two.
            child: ExcludeSemantics(
              child: _bar(
                context,
                t,
                failed ? 1 : _value(u),
                label,
                height: 3,
                color: failed ? errorColor : null,
              ),
            ),
          ),
      ],
    );
  }

  Widget _minimal(BuildContext context) {
    final u = widget.update;
    final t = widget.t;
    final texts = widget.texts;
    final scheme = Theme.of(context).colorScheme;
    final failed = u.step == UpdateStep.failed;
    final fg =
        t.foregroundColor ??
        (failed ? scheme.onErrorContainer : scheme.onPrimaryContainer);
    final style = TextButton.styleFrom(foregroundColor: fg);
    final close = u.later == null
        ? null
        : IconButton(
            style: t.laterButtonStyle,
            color: fg,
            onPressed: u.later,
            icon: Icon(Icons.close, semanticLabel: texts.later),
          );
    final label = u.step == UpdateStep.installing
        ? texts.installing
        : texts.downloading(u.percent);
    final title = u.downloaded ? texts.ready : texts.available;
    final update = u.downloaded ? texts.install : texts.update;
    final children = switch (u.step) {
      UpdateStep.idle => [
        Flexible(
          child: TextButton.icon(
            style: style,
            onPressed: u.update,
            onLongPress: u.later,
            icon: const Icon(Icons.upgrade),
            label: Text(update, semanticsLabel: '${title(u.release)}\n$update'),
          ),
        ),
        ?close,
      ],
      UpdateStep.failed => [
        Flexible(
          child: TextButton.icon(
            style: style,
            onPressed: u.update,
            onLongPress: u.later,
            icon: const Icon(Icons.refresh),
            // Inside the button, so its node is the live region.
            label: Semantics(
              liveRegion: true,
              child: Text(
                texts.retry,
                semanticsLabel: '${texts.error(u.error!)}\n${texts.retry}',
              ),
            ),
          ),
        ),
        ?close,
      ],
      _ => [
        Semantics(
          liveRegion: true,
          label: label,
          excludeSemantics: true,
          child: Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox.square(
                  dimension: 20,
                  child: _glide(
                    context,
                    t,
                    _value(u),
                    (value) => CircularProgressIndicator(
                      value: value,
                      color: t.progressColor,
                      backgroundColor: t.progressTrackColor,
                      strokeWidth: 3,
                    ),
                  ),
                ),
                if (u.percent != null) ...[
                  const SizedBox(width: 8),
                  Text(texts.percent(u.percent!), style: TextStyle(color: fg)),
                ],
              ],
            ),
          ),
        ),
        ?close,
      ],
    };
    return Padding(
      padding: t.bannerPadding ?? const EdgeInsets.symmetric(horizontal: 4),
      child: _crossFade(
        context,
        t,
        u.step,
        Row(mainAxisSize: MainAxisSize.min, children: children),
      ),
    );
  }
}

class _RequiredScreen extends StatelessWidget {
  const _RequiredScreen({
    required this.update,
    required this.texts,
    required this.t,
  });

  final UpdateState update;
  final UpdateTexts texts;
  final UpdateGateTheme t;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final release = update.release;
    // Replaces the navigator, so back leaves the app instead of entering it.
    return Scaffold(
      backgroundColor: t.requiredBackgroundColor,
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 480),
              child: DefaultTextStyle.merge(
                style: t.requiredBodyStyle,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Icon(
                      t.requiredIcon ?? Icons.system_update,
                      size: t.requiredIconSize ?? 64,
                      color: t.requiredIconColor ?? theme.colorScheme.primary,
                    ),
                    const SizedBox(height: 16),
                    Semantics(
                      header: true,
                      child: Text(
                        texts.requiredTitle,
                        textAlign: TextAlign.center,
                        style: theme.textTheme.headlineSmall?.merge(
                          t.requiredTitleStyle,
                        ),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      texts.requiredBody(release),
                      textAlign: TextAlign.center,
                    ),
                    if (release.notes.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Text(release.notes),
                    ],
                    const SizedBox(height: 24),
                    _crossFade(
                      context,
                      t,
                      update.step,
                      _status(
                        context,
                        update,
                        texts,
                        t,
                        blocking: true,
                        errorColor: theme.colorScheme.error,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
