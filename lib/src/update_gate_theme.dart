import 'dart:ui' show lerpDouble;

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';

/// How the built-in banner of `UpdateGate` is laid out.
enum UpdateBannerLayout {
  /// Below the app: the version, the notes, and "Not now" and "Update".
  standard,

  /// One line below the app: the version, "Update" and a close icon. Tapping
  /// the version shows the notes under it; the progress is a thin line along
  /// the top edge.
  compact,

  /// A pill floating over the app, in no layout space, so the app keeps its
  /// padding: tap it to update, tap its close icon or long-press it for "Not
  /// now". It shows a progress ring while downloading.
  minimal,
}

/// How the banner of `UpdateGate` appears and disappears.
enum UpdateBannerTransition {
  /// At once.
  none,

  /// Slides in from the edge it sits on, pushing the app aside; its shadow
  /// stays.
  slide,

  /// Fades in and out.
  fade,

  /// Grows from its middle, and shrinks back; it is clipped meanwhile, its
  /// shadow included.
  size,
}

/// The look of the built-in banner and blocking screen of `UpdateGate`.
///
/// Put it in `ThemeData.extensions`, and another one in `darkTheme` for dark
/// mode, or pass it to `UpdateGate.theme`, which wins field by field. A field
/// left `null` keeps the default, taken from the app's `ColorScheme` and
/// `TextTheme`; with no field set, the UI looks as it does without a theme.
/// A builder (`UpdateGate.bannerBuilder`) can read the app's one with
/// `Theme.of(context).extension<UpdateGateTheme>()`.
@immutable
class UpdateGateTheme extends ThemeExtension<UpdateGateTheme> {
  /// Creates the theme; every field is optional.
  const UpdateGateTheme({
    this.bannerColor,
    this.bannerFailedColor,
    this.foregroundColor,
    this.titleStyle,
    this.bodyStyle,
    this.errorStyle,
    this.bannerShape,
    this.bannerElevation,
    this.bannerPadding,
    this.progressColor,
    this.progressTrackColor,
    this.progressHeight,
    this.progressBorderRadius,
    this.updateButtonStyle,
    this.laterButtonStyle,
    this.requiredBackgroundColor,
    this.requiredIcon,
    this.requiredIconColor,
    this.requiredIconSize,
    this.requiredTitleStyle,
    this.requiredBodyStyle,
    this.transition,
    this.transitionDuration,
    this.transitionCurve,
    this.animateProgress,
    this.layout,
    this.minimalAlignment,
    this.minimalMargin,
  });

  /// Background of the banner; `ColorScheme.primaryContainer` by default.
  final Color? bannerColor;

  /// Background of the banner after a failure; `ColorScheme.errorContainer`
  /// by default.
  final Color? bannerFailedColor;

  /// Color of the banner's texts and icons, its error text included.
  ///
  /// Keep a contrast of at least 4.5:1 with [bannerColor] and
  /// [bannerFailedColor].
  final Color? foregroundColor;

  /// Style of the standard banner's title, over `TextTheme.titleSmall`; the
  /// compact and minimal layouts have no title.
  final TextStyle? titleStyle;

  /// Style of the banner's other texts (the notes and the progress), over
  /// `TextTheme.bodyMedium`.
  final TextStyle? bodyStyle;

  /// Style of the failure's text on the standard and compact banners and the
  /// blocking screen; in `ColorScheme.error` by default. The pill of
  /// [UpdateBannerLayout.minimal] shows no error text: it turns
  /// [bannerFailedColor] and reads the error to screen readers.
  final TextStyle? errorStyle;

  /// Shape of the banner, for example rounded top corners: of the bar in the
  /// standard and compact layouts (a rectangle by default), of the pill in
  /// [UpdateBannerLayout.minimal] (a stadium by default).
  final ShapeBorder? bannerShape;

  /// Elevation of the banner; 0 by default, 3 for [UpdateBannerLayout.minimal].
  final double? bannerElevation;

  /// Space between the banner's edge and its content: by default 16, 12, 16
  /// and 8 in the standard layout, 16 at the start and 4 at the end in the
  /// compact one, and 4 on the sides of the pill.
  final EdgeInsetsGeometry? bannerPadding;

  /// Color of the progress bar, line or ring.
  final Color? progressColor;

  /// Color of the track behind the progress.
  final Color? progressTrackColor;

  /// Thickness of the progress bar (4 by default) and of the compact
  /// layout's line (3 by default). The ring of [UpdateBannerLayout.minimal]
  /// keeps its own 3, which fits its 20 dp.
  final double? progressHeight;

  /// Corners of the progress bar and line; the ring has none.
  final BorderRadiusGeometry? progressBorderRadius;

  /// Style of the button that updates or tries again, on the standard
  /// banner, the blocking screen and the compact line (where "Try again" is an
  /// icon). The pill of [UpdateBannerLayout.minimal] is itself that button,
  /// in [foregroundColor].
  ///
  /// The buttons keep their 48 dp tap target unless the style sets
  /// `minimumSize` or `tapTargetSize`.
  final ButtonStyle? updateButtonStyle;

  /// Style of the "Not now" button, or of the close icon of the compact
  /// layouts.
  final ButtonStyle? laterButtonStyle;

  /// Background of the blocking screen of a required update.
  final Color? requiredBackgroundColor;

  /// Icon of the blocking screen; `Icons.system_update` by default.
  final IconData? requiredIcon;

  /// Color of [requiredIcon]; `ColorScheme.primary` by default.
  final Color? requiredIconColor;

  /// Size of [requiredIcon]; 64 by default.
  final double? requiredIconSize;

  /// Style of the blocking screen's title, over `TextTheme.headlineSmall`.
  final TextStyle? requiredTitleStyle;

  /// Style of the blocking screen's other texts.
  final TextStyle? requiredBodyStyle;

  /// How the banner appears and disappears; [UpdateBannerTransition.none] by
  /// default.
  ///
  /// With any other transition, the banner's steps (idle, downloading,
  /// installing, failed) also cross-fade. A banner drawn by
  /// `UpdateGate.bannerBuilder` appears at once: the theme styles only the
  /// built-in UI. Nothing moves while the system asks to remove animations
  /// (`MediaQuery.disableAnimations`).
  final UpdateBannerTransition? transition;

  /// How long [transition], the cross-fade between steps and
  /// [animateProgress] take; 250 ms by default.
  final Duration? transitionDuration;

  /// The curve of [transition], the cross-fade and [animateProgress];
  /// `Curves.easeOutCubic` by default.
  final Curve? transitionCurve;

  /// Whether the progress glides from one value to the next instead of
  /// jumping; `false` by default.
  final bool? animateProgress;

  /// How the banner is laid out; [UpdateBannerLayout.standard] by default.
  ///
  /// The blocking screen of a required update fills the screen in every
  /// layout, and a banner drawn by `UpdateGate.bannerBuilder` always sits
  /// below the app. The pill of [UpdateBannerLayout.minimal] floats above the
  /// app's navigator, so it covers the app's dialogs, bottom sheets and
  /// snack bars too: place it clear of them with [minimalMargin].
  final UpdateBannerLayout? layout;

  /// Where the pill of [UpdateBannerLayout.minimal] floats;
  /// `AlignmentDirectional.bottomEnd` by default.
  final AlignmentGeometry? minimalAlignment;

  /// Space between the pill of [UpdateBannerLayout.minimal] and the screen's
  /// safe area, for example `EdgeInsetsDirectional.only(end: 16, bottom: 88)`
  /// to clear a floating action button, or `top: kToolbarHeight + 8` below an
  /// app bar; 16 on every side by default.
  final EdgeInsetsGeometry? minimalMargin;

  @override
  UpdateGateTheme copyWith({
    Color? bannerColor,
    Color? bannerFailedColor,
    Color? foregroundColor,
    TextStyle? titleStyle,
    TextStyle? bodyStyle,
    TextStyle? errorStyle,
    ShapeBorder? bannerShape,
    double? bannerElevation,
    EdgeInsetsGeometry? bannerPadding,
    Color? progressColor,
    Color? progressTrackColor,
    double? progressHeight,
    BorderRadiusGeometry? progressBorderRadius,
    ButtonStyle? updateButtonStyle,
    ButtonStyle? laterButtonStyle,
    Color? requiredBackgroundColor,
    IconData? requiredIcon,
    Color? requiredIconColor,
    double? requiredIconSize,
    TextStyle? requiredTitleStyle,
    TextStyle? requiredBodyStyle,
    UpdateBannerTransition? transition,
    Duration? transitionDuration,
    Curve? transitionCurve,
    bool? animateProgress,
    UpdateBannerLayout? layout,
    AlignmentGeometry? minimalAlignment,
    EdgeInsetsGeometry? minimalMargin,
  }) => UpdateGateTheme(
    bannerColor: bannerColor ?? this.bannerColor,
    bannerFailedColor: bannerFailedColor ?? this.bannerFailedColor,
    foregroundColor: foregroundColor ?? this.foregroundColor,
    titleStyle: titleStyle ?? this.titleStyle,
    bodyStyle: bodyStyle ?? this.bodyStyle,
    errorStyle: errorStyle ?? this.errorStyle,
    bannerShape: bannerShape ?? this.bannerShape,
    bannerElevation: bannerElevation ?? this.bannerElevation,
    bannerPadding: bannerPadding ?? this.bannerPadding,
    progressColor: progressColor ?? this.progressColor,
    progressTrackColor: progressTrackColor ?? this.progressTrackColor,
    progressHeight: progressHeight ?? this.progressHeight,
    progressBorderRadius: progressBorderRadius ?? this.progressBorderRadius,
    updateButtonStyle: updateButtonStyle ?? this.updateButtonStyle,
    laterButtonStyle: laterButtonStyle ?? this.laterButtonStyle,
    requiredBackgroundColor:
        requiredBackgroundColor ?? this.requiredBackgroundColor,
    requiredIcon: requiredIcon ?? this.requiredIcon,
    requiredIconColor: requiredIconColor ?? this.requiredIconColor,
    requiredIconSize: requiredIconSize ?? this.requiredIconSize,
    requiredTitleStyle: requiredTitleStyle ?? this.requiredTitleStyle,
    requiredBodyStyle: requiredBodyStyle ?? this.requiredBodyStyle,
    transition: transition ?? this.transition,
    transitionDuration: transitionDuration ?? this.transitionDuration,
    transitionCurve: transitionCurve ?? this.transitionCurve,
    animateProgress: animateProgress ?? this.animateProgress,
    layout: layout ?? this.layout,
    minimalAlignment: minimalAlignment ?? this.minimalAlignment,
    minimalMargin: minimalMargin ?? this.minimalMargin,
  );

  /// This theme with the fields [other] sets in place of its own.
  UpdateGateTheme merge(UpdateGateTheme? other) => other == null
      ? this
      : copyWith(
          bannerColor: other.bannerColor,
          bannerFailedColor: other.bannerFailedColor,
          foregroundColor: other.foregroundColor,
          titleStyle: other.titleStyle,
          bodyStyle: other.bodyStyle,
          errorStyle: other.errorStyle,
          bannerShape: other.bannerShape,
          bannerElevation: other.bannerElevation,
          bannerPadding: other.bannerPadding,
          progressColor: other.progressColor,
          progressTrackColor: other.progressTrackColor,
          progressHeight: other.progressHeight,
          progressBorderRadius: other.progressBorderRadius,
          updateButtonStyle: other.updateButtonStyle,
          laterButtonStyle: other.laterButtonStyle,
          requiredBackgroundColor: other.requiredBackgroundColor,
          requiredIcon: other.requiredIcon,
          requiredIconColor: other.requiredIconColor,
          requiredIconSize: other.requiredIconSize,
          requiredTitleStyle: other.requiredTitleStyle,
          requiredBodyStyle: other.requiredBodyStyle,
          transition: other.transition,
          transitionDuration: other.transitionDuration,
          transitionCurve: other.transitionCurve,
          animateProgress: other.animateProgress,
          layout: other.layout,
          minimalAlignment: other.minimalAlignment,
          minimalMargin: other.minimalMargin,
        );

  @override
  UpdateGateTheme lerp(covariant UpdateGateTheme? other, double t) {
    if (other == null) return this;
    // What cannot blend switches halfway.
    T step<T>(T a, T b) => t < 0.5 ? a : b;
    // Sizes and places blend only between two values: from null they would
    // grow from zero, and the pill would fly in from the center.
    T? both<T>(T? a, T? b, T? Function(T?, T?, double) lerp) =>
        a == null || b == null ? step(a, b) : lerp(a, b, t);
    return UpdateGateTheme(
      bannerColor: Color.lerp(bannerColor, other.bannerColor, t),
      bannerFailedColor: Color.lerp(
        bannerFailedColor,
        other.bannerFailedColor,
        t,
      ),
      foregroundColor: Color.lerp(foregroundColor, other.foregroundColor, t),
      titleStyle: TextStyle.lerp(titleStyle, other.titleStyle, t),
      bodyStyle: TextStyle.lerp(bodyStyle, other.bodyStyle, t),
      errorStyle: TextStyle.lerp(errorStyle, other.errorStyle, t),
      bannerShape: both(bannerShape, other.bannerShape, ShapeBorder.lerp),
      bannerElevation: both(bannerElevation, other.bannerElevation, lerpDouble),
      bannerPadding: both(
        bannerPadding,
        other.bannerPadding,
        EdgeInsetsGeometry.lerp,
      ),
      progressColor: Color.lerp(progressColor, other.progressColor, t),
      progressTrackColor: Color.lerp(
        progressTrackColor,
        other.progressTrackColor,
        t,
      ),
      progressHeight: both(progressHeight, other.progressHeight, lerpDouble),
      progressBorderRadius: both(
        progressBorderRadius,
        other.progressBorderRadius,
        BorderRadiusGeometry.lerp,
      ),
      updateButtonStyle: ButtonStyle.lerp(
        updateButtonStyle,
        other.updateButtonStyle,
        t,
      ),
      laterButtonStyle: ButtonStyle.lerp(
        laterButtonStyle,
        other.laterButtonStyle,
        t,
      ),
      requiredBackgroundColor: Color.lerp(
        requiredBackgroundColor,
        other.requiredBackgroundColor,
        t,
      ),
      requiredIcon: step(requiredIcon, other.requiredIcon),
      requiredIconColor: Color.lerp(
        requiredIconColor,
        other.requiredIconColor,
        t,
      ),
      requiredIconSize: both(
        requiredIconSize,
        other.requiredIconSize,
        lerpDouble,
      ),
      requiredTitleStyle: TextStyle.lerp(
        requiredTitleStyle,
        other.requiredTitleStyle,
        t,
      ),
      requiredBodyStyle: TextStyle.lerp(
        requiredBodyStyle,
        other.requiredBodyStyle,
        t,
      ),
      transition: step(transition, other.transition),
      transitionDuration: step(transitionDuration, other.transitionDuration),
      transitionCurve: step(transitionCurve, other.transitionCurve),
      animateProgress: step(animateProgress, other.animateProgress),
      layout: step(layout, other.layout),
      minimalAlignment: both(
        minimalAlignment,
        other.minimalAlignment,
        AlignmentGeometry.lerp,
      ),
      minimalMargin: both(
        minimalMargin,
        other.minimalMargin,
        EdgeInsetsGeometry.lerp,
      ),
    );
  }

  // Equal themes keep ThemeData equal, so an inline one does not animate
  // the app's theme on every rebuild.
  @override
  bool operator ==(Object other) =>
      other is UpdateGateTheme &&
      other.bannerColor == bannerColor &&
      other.bannerFailedColor == bannerFailedColor &&
      other.foregroundColor == foregroundColor &&
      other.titleStyle == titleStyle &&
      other.bodyStyle == bodyStyle &&
      other.errorStyle == errorStyle &&
      other.bannerShape == bannerShape &&
      other.bannerElevation == bannerElevation &&
      other.bannerPadding == bannerPadding &&
      other.progressColor == progressColor &&
      other.progressTrackColor == progressTrackColor &&
      other.progressHeight == progressHeight &&
      other.progressBorderRadius == progressBorderRadius &&
      other.updateButtonStyle == updateButtonStyle &&
      other.laterButtonStyle == laterButtonStyle &&
      other.requiredBackgroundColor == requiredBackgroundColor &&
      other.requiredIcon == requiredIcon &&
      other.requiredIconColor == requiredIconColor &&
      other.requiredIconSize == requiredIconSize &&
      other.requiredTitleStyle == requiredTitleStyle &&
      other.requiredBodyStyle == requiredBodyStyle &&
      other.transition == transition &&
      other.transitionDuration == transitionDuration &&
      other.transitionCurve == transitionCurve &&
      other.animateProgress == animateProgress &&
      other.layout == layout &&
      other.minimalAlignment == minimalAlignment &&
      other.minimalMargin == minimalMargin;

  @override
  int get hashCode => Object.hashAll([
    bannerColor,
    bannerFailedColor,
    foregroundColor,
    titleStyle,
    bodyStyle,
    errorStyle,
    bannerShape,
    bannerElevation,
    bannerPadding,
    progressColor,
    progressTrackColor,
    progressHeight,
    progressBorderRadius,
    updateButtonStyle,
    laterButtonStyle,
    requiredBackgroundColor,
    requiredIcon,
    requiredIconColor,
    requiredIconSize,
    requiredTitleStyle,
    requiredBodyStyle,
    transition,
    transitionDuration,
    transitionCurve,
    animateProgress,
    layout,
    minimalAlignment,
    minimalMargin,
  ]);
}
