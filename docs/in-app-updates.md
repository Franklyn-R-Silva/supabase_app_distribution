# In-app updates

An Android app that already uses Supabase updates itself from Supabase
Storage: it reads the `latest.json` the publisher wrote, downloads the APK,
checks its size and SHA-256, and hands it to Android's installer.

## Setup

```sh
flutter pub add supabase_app_distribution
```

```dart
final updates = SupabaseAppDistribution(Supabase.instance.client);

MaterialApp(
  // In the builder, the gate covers every route of the app.
  builder: (context, child) => UpdateGate(distribution: updates, child: child!),
  home: const HomePage(),
);
```

That is all: no change to `AndroidManifest.xml`, no state management. The
plugin's manifest adds what it needs (see [Android](#android)).

## Where releases are read from

By default the app reads `downloads_app/<application id>/latest.json`, the
same place the publisher writes to by default, so neither side needs
configuration.

`bucket` and `folder` are constructor parameters, used for every request.
Pass the values the publisher used when they differ, for example when each
flavor publishes to its own folder:

```dart
final updates = SupabaseAppDistribution(
  Supabase.instance.client,
  bucket: 'releases',
  folder: const String.fromEnvironment('FLAVOR') == 'staging'
      ? 'acme-staging'
      : 'acme',
);
// Reads releases/acme-staging/latest.json in a staging build.
```

The default folder is the real application id, including an
`applicationIdSuffix`, so flavors with distinct ids are already apart.

The app also reads `candidate.json` next to it, a
[staged rollout](publishing.md#staged-rollouts), and takes it when its build
is higher and the device is in its group: each install keeps a random id in
its private files, outside backups, and is in the group when the SHA-256 of
`<id>:<build>` modulo 100 is below the rollout's percentage
(`ReleaseManifest.isInRollout`).

### Channels

With `channel:`, the app follows a [release channel](publishing.md#channels)
besides production:

```dart
final updates = SupabaseAppDistribution(
  Supabase.instance.client,
  channel: isTester ? 'beta' : null,
);
```

It reads `<folder>/channels/beta/latest.json` alongside `latest.json` and
takes the higher build, so a tester never falls behind production. Who
follows which channel is up to the app: a setting, a flag on the user's
profile, a build flavor.

- What is offered, highest first: a staged rollout's `candidate.json` when
  the device is in its group and it is above both, then the channel when it
  is above `latest.json` and the device can install it, then `latest.json`.
- A channel that is missing or cannot be read falls back to production,
  without an error.
- The release offered is required when either one is: it has the higher
  `minSupportedBuild` of the two. A `--mandatory` release of the channel is
  required only for the apps that follow it.
- Offline, a required update comes from the last check, the channel's
  included. Once a check falls back to production, production's counts.
- Leaving a channel does not take its build back: Android refuses a lower
  build, so the device keeps it until production passes it.

For a [private channel](supabase-setup.md#private-channels), also pass
`privateChannels: true`. The app then reads the channel from the private
bucket with the client's session, which Storage answers only for the
channel's testers, and downloads its APK through a URL Storage signs for the
user, valid for a minute. Signed out, or no longer a tester, the app gets
production. A [background download](#downloading-in-the-background) needs a
signed-in client too.

## What the user sees

`UpdateGate` checks when the app starts and every time it returns to the
foreground. An app that stays open all day, such as a kiosk, a scanner or a
dashboard, rarely leaves the foreground, so a required update would wait for
the next restart. `checkEvery` makes it check again while it is open:

```dart
builder: (context, child) => UpdateGate(
  distribution: updates,
  checkEvery: const Duration(minutes: 30),
  child: child!,
),
```

Each check is one small GET of the public `latest.json` per device per
interval, only while the app is in the foreground. The interval counts from the
end of the last check, whatever started it; in the background nothing runs, and
the return checks at once. It is off by default: most apps leave the foreground
often enough.

To hear of a release soon after it is published, `listenForReleases`
subscribes to a Supabase Realtime Broadcast topic of the app's folder, on
which the publisher sends a "check now" notice once `latest.json` has moved:

```dart
builder: (context, child) => UpdateGate(
  distribution: updates,
  listenForReleases: true,
  child: child!,
),
```

- **When it checks.** After a notice the app waits 60 s, the time the Storage
  CDN may still serve the previous `latest.json`, then up to 30 s more at
  random, so the fleet does not check in the same second. Notices during the
  wait start one check, and the wait outlives a trip to the background: a
  return within it checks at once, and again when it ends. After rejoining
  the channel following a lost connection it checks the same way, since a
  notice may have been missed.
- **The notice carries nothing.** Anyone with the project's publishable key
  can send to a public channel, so a fake notice can only make the apps read
  `latest.json` once more. `latest.json` stays the only source of truth.
- **Only in the foreground.** The gate subscribes at start and on each
  return to the foreground, and leaves the channel when the app goes to the
  background or the gate is disposed. The client's WebSocket, shared with the
  app's other channels, closes shortly after its last channel is left (about
  50 s with `realtime_client` 2.13), so the devices in use hold most of the
  connections.
- **The quota.** Realtime caps the concurrent connections of a project: 200
  on the Free plan and 500 on Pro (up to 10,000 on Pro without the spend
  cap, billed past 500), counting the app's own Realtime use. With
  more devices in the foreground at once, use `checkEvery` instead. Messages
  are no concern: a publish counts one per device listening, against 2
  million a month on Free.
- **Private-only projects.** The topic is a public channel. A project with
  "Allow public access" turned off in its Realtime settings refuses the join
  (`PrivateOnly`), so no notice arrives: turn `listenForReleases` off and
  use `checkEvery` there. The gate logs the refusal.
- Outside Android it subscribes to nothing.

Which one: `checkEvery` costs one small GET per device per interval, with no
limit on devices; `listenForReleases` brings the update within about 90 s of
the publish, up to the connection quota. Both can be on: a notice missed
then waits for the next interval. The publisher's `--no-notify` skips the
notice (see [Publishing](publishing.md#options)).

<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_app_distribution/main/screenshots/states.png" alt="A notes app in four states: the optional-update banner with Not now and Update; the banner downloading at 62%; a failed download in red with Not now and Try again; and the full-screen Update required page with the notes and an Update button" width="860">
</p>

- **Optional update**: a banner below the app with the version, size, notes,
  "Update" and "Not now". "Not now" hides it until a newer release or the next
  start. While downloading, the banner shows the progress, with no "Not now"
  unless [`allowLaterWhileDownloading`](#not-now-during-a-download) is on. When the APK is
  already downloaded ([in the background](#downloading-in-the-background)),
  the banner says it is ready to install, and its button, "Install" (on the
  required screen too), installs it at once.
- **Required update**: when `release.isRequiredFor(installedBuild)` is true,
  that is, the installed build is below the release's `minSupportedBuild` (the
  publisher's `--mandatory` sets it), the app is replaced by a screen that
  cannot be dismissed. Back leaves the app instead of entering it.
- **A release the device cannot install**: one that needs a newer Android
  than the device's (`minSdk`) or, published per ABI, has no APK for its
  processor, is never shown, required or not, online or offline. The app
  stays on its build, with no blocking screen, until a release it can
  install.
- **Offline**: the last `latest.json` read is kept in the app's private
  files, outside its cache. When a check fails (no signal, or a captive
  portal's page instead of the manifest) and that release is required for the
  installed build, the blocking screen shows anyway; "Update" then fails until
  there is a connection, and the next resume checks again. Clearing the app's
  cache, by hand or with a cleaner, keeps it; clearing the app's data forgets
  it until the next successful check. A check that finds nothing published,
  such as after deleting `latest.json` to withdraw a release, forgets it too.
- **Failures**: an automatic check that fails (no signal, server down) stays
  silent and is retried on the next resume, or after `checkEvery`. A failed
  download or install shows why, and "Try again".

To send each failed check to the app's own logs or telemetry, pass
`onCheckError`. The gate stays quiet either way, and the next check tries
again:

```dart
builder: (context, child) => UpdateGate(
  distribution: updates,
  onCheckError: (error) => telemetry.record('update_check_failed', error),
  child: child!,
),
```

The error is usually an `UpdateException`: `UpdateFailure.network` is routine
without signal, while `UpdateFailure.invalidManifest` is a `latest.json` no
device can read, such as one broken by a hand edit. Without `onCheckError`,
the gate only prints it in debug builds.

The built-in UI uses the app's Material theme, announces progress and
failures to screen readers, and reflows with large text. To change its look,
see [Styling the built-in UI](#styling-the-built-in-ui); to draw your own, see
[Your own UI](#your-own-ui).

### Updating by itself

By default every update waits for a tap on "Update", the required screen's
included. For a fleet of company phones, `autoUpdate` starts it after the
check instead:

```dart
builder: (context, child) => UpdateGate(
  distribution: updates,
  autoUpdate: AutoUpdate.unmetered,
  child: child!,
),
```

| `autoUpdate` | Optional update | Required update |
|---|---|---|
| `AutoUpdate.off` (default) | waits for "Update" | waits for "Update" |
| `AutoUpdate.unmetered` | starts on an unmetered network (Wi-Fi); waits for "Update" on a metered one (mobile data) | starts on any network |
| `AutoUpdate.always` | starts on any network | starts on any network |

A required update starts on mobile data too: it blocks the app anyway, and
the only way out is to download it.

- **It installs by itself only when the update is silent.** When Android is
  going to ask to confirm (see [Silent updates](#silent-updates): before
  Android 12, without "Install unknown apps", or with the permission
  removed), the gate only downloads the APK; the banner, or the required
  screen, then says it is ready to install and waits for "Install". A system
  confirmation that opens with no tap looks like a scam, and people refuse
  it. The gate's guess is only a first filter: when Android asks to confirm
  after all (a newer Android raising the `targetSdk` floor, say), the
  plugin drops that install instead of showing the confirmation, and the
  gate waits for "Install" the same way. The banner shows the download's
  progress either way.
- **The network.** Android says whether the active network is metered
  (`ConnectivityManager.isActiveNetworkMetered`): a Wi-Fi hotspot marked as
  metered counts as mobile data, and no network, or an answer the gate cannot
  get, counts as metered. So does Wi-Fi under a VPN app that targets Android
  10+ and does not call `VpnService.Builder.setMetered(false)`, which Android
  then treats as metered: with an always-on VPN, `AutoUpdate.unmetered`
  never starts an optional update by itself, and `AutoUpdate.always` does.
- **No loops.** A lost connection fails quietly, as a failed check does: the
  banner or the required screen shows "Update", and the next check tries
  again. Any other failure of an automatic update (shown with "Try again"),
  or an install that comes back, is not started again by itself for that
  build until the app restarts: the button still works. "Not now" stops it
  for that build until the next start too. A newer build starts by itself
  again.
- A silent update closes the app to replace it; see
  [Reopening after the update](#reopening-after-the-update) to have it open
  again by itself.

### "Not now" during a download

By default the banner offers "Not now" before and after a download, not
during it: a hidden download would still install, so Android's confirmation,
or a silent update closing the app, would come out of nowhere. With
`allowLaterWhileDownloading`, "Not now" hides it while it downloads too:

```dart
builder: (context, child) => UpdateGate(
  distribution: updates,
  allowLaterWhileDownloading: true,
  child: child!,
),
```

- **The download goes on** behind the hidden banner. Once the APK is ready,
  the banner comes back, says the update is ready to install, and waits for
  "Install": an update hidden this way never installs by itself, with
  [`autoUpdate`](#updating-by-itself) too.
- A download that fails meanwhile stays hidden until the next start, as
  after any "Not now". A required update still has no "Not now".
- **An update started elsewhere** in the app, through `download()` or
  `install()` on the same `SupabaseAppDistribution`, say from a settings
  screen, brings back a banner hidden with "Not now". Without the option it
  stays hidden until a newer release or the next start, as before.

### Texts

Every text of the built-in UI has an English default and can be replaced,
for example with the app's localizations. `texts` does not reach a
[builder](#your-own-ui), which draws its own:

```dart
UpdateGate(
  distribution: updates,
  texts: UpdateTexts(
    available: (r) => 'New version ${r.semver}',
    ready: (r) => 'Version ${r.semver} is ready',
    requiredTitle: 'Please update',
    requiredBody: (r) => 'Install version ${r.semver} to continue.',
    update: 'Get it',
    install: 'Install now',
    later: 'Later',
    downloading: (percent) =>
        percent == null ? 'Downloading…' : 'Downloading… $percent%',
    installing: 'Installing…',
    retry: 'Retry',
    // To translate each cause, see "Without the widget".
    error: (e) => e is UpdateException ? e.message : 'Something went wrong.',
    // The prompt of askToReopen, also shown with builders.
    reopenTitle: 'Reopen after updates',
    reopenBody: 'Pick this app on the next screen and turn on "Display '
        'over other apps", so it opens again by itself after an update.',
    reopenAllow: 'Allow',
    reopenLater: 'Later',
    // The compact banner's line and the minimal pill's progress.
    shortVersion: (r) => r.semver,
    percent: (percent) => '$percent %',
  ),
  child: child!,
)
```

## Styling the built-in UI

`UpdateGateTheme` changes the look of the built-in banner and blocking screen
without touching the rest of the app. It is a `ThemeExtension`, so it is set
once with the app's theme:

```dart
MaterialApp(
  theme: ThemeData(
    extensions: [
      UpdateGateTheme(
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
      ),
    ],
  ),
  builder: (context, child) => UpdateGate(distribution: updates, child: child!),
)
```

Every field is optional, and one left `null` keeps today's look, taken from
the app's `ColorScheme` and `TextTheme`. `UpdateGate(theme: ...)` styles one
gate; its fields win over the ones in `ThemeData`, field by field.

| Part | Fields |
| --- | --- |
| Banner | `bannerColor`, `bannerFailedColor`, `foregroundColor` (texts and icons), `bannerShape`, `bannerElevation`, `bannerPadding` |
| Texts | `titleStyle`, `bodyStyle` (notes and progress), `errorStyle` |
| Progress | `progressColor`, `progressTrackColor`, `progressHeight`, `progressBorderRadius` |
| Buttons | `updateButtonStyle`, `laterButtonStyle` |
| Blocking screen | `requiredBackgroundColor`, `requiredIcon`, `requiredIconColor`, `requiredIconSize`, `requiredTitleStyle`, `requiredBodyStyle` |
| Motion | `transition`, `transitionDuration`, `transitionCurve`, `animateProgress` |
| Layout | `layout`, `minimalAlignment`, `minimalMargin` |

### Layouts

<p align="center">
  <img src="https://raw.githubusercontent.com/Franklyn-R-Silva/supabase_app_distribution/main/screenshots/layouts.png" alt="The notes app four times: the standard banner styled dark green with rounded top corners and a thick green bar at 62%; the compact layout, one line reading 1.4.0 (31.1 MB) with Update and a close icon; the minimal layout, a floating pill reading Update with a close icon above the floating action button; and the same pill showing a progress ring at 62%" width="860">
</p>

- **`UpdateBannerLayout.standard`** (the default): the banner below the app,
  with the version, the notes and two buttons.
- **`compact`**: one line, 48 dp tall: the version, "Update" and a close icon
  for "Not now". Tapping the version opens the notes under the line (the gate
  sits above the app's navigator, so there is no bottom sheet). While
  downloading, the progress is a thin line along the top edge, with the
  percentage; a failure turns the line red and offers a retry icon.
- **`minimal`**: a pill floating over the app, in no layout space, so the app
  keeps all its padding. Tap it to update; tap its close icon, or long-press
  it, for "Not now". While downloading it shows a progress ring. Place it with
  `minimalAlignment` (`AlignmentDirectional.bottomEnd` by default) and
  `minimalMargin` (16 by default). The pill sits above the app's navigator,
  so it also covers the app's dialogs, bottom sheets and snack bars: keep it
  clear of them, for example of a floating action button with
  `minimalMargin: EdgeInsetsDirectional.only(end: 16, bottom: 88)`, or below
  an app bar with `minimalAlignment: AlignmentDirectional.topEnd` and
  `minimalMargin: EdgeInsetsDirectional.only(top: kToolbarHeight + 8, end: 16)`. With
  `askToReopen`, the pill floats above its prompt, clear of the prompt's
  buttons.

Most fields apply to every layout, and each field's dartdoc says what it does
in each one:

- the compact and minimal layouts have no title, so `titleStyle` is for the
  standard banner only;
- the pill is itself the update button, in `foregroundColor`: it takes no
  `updateButtonStyle`, and it shows no error text (`errorStyle`), it turns
  `bannerFailedColor` and reads the error to screen readers;
- `bannerShape`, `bannerElevation` and `bannerPadding` style the bar in the
  standard and compact layouts and the pill in the minimal one (a stadium
  with elevation 3 by default);
- `progressHeight` and `progressBorderRadius` style the bar and the compact
  line; the ring keeps its own 3 dp.

The blocking screen of a required update fills the screen in every layout,
because it has to block. The theme styles only the built-in UI: a banner from
`bannerBuilder` always sits below the app and shows at once.

The banner always sits at the bottom. At the top it would take the status
bar's place from the app's `AppBar`, whose `AnnotatedRegion` sets the status
bar icons, and the builders would need another safe area. For the top of the
screen, use `minimal` with `minimalAlignment: AlignmentDirectional.topEnd`.

### Motion

`transition` brings the banner in and out: `slide`, `fade`, `size` or `none`
(the default), over `transitionDuration` (250 ms) with `transitionCurve`
(`Curves.easeOutCubic`). With a transition, the steps (idle, downloading,
installing, failed) cross-fade too. `animateProgress: true` makes the
progress glide from one value to the next instead of jumping. `slide` keeps
the banner's shadow; `size` clips the banner while it grows, shadow included.

When the system asks to remove animations (Android's "Remove animations",
`MediaQuery.disableAnimations`), nothing moves: the bar or ring of an
unknown progress (installing, or a download of unknown size) stands still,
drawn full.

### Dark mode

Put another `UpdateGateTheme` in `darkTheme`. When the app switches between
the two, the colors, styles and sizes blend over the theme's animation, and a
running download goes on.

### Accessibility

- **Contrast.** Custom colors can make text unreadable: keep a contrast of
  at least 4.5:1 between `foregroundColor` and both `bannerColor` and
  `bannerFailedColor`, and between each button's text and background. The
  example above does.
- **Tap targets.** Every button keeps its 48 × 48 dp tap target, the icons of
  the compact layouts included; a button style keeps it unless it sets
  `minimumSize` or `tapTargetSize`.
- **Screen readers.** Progress and failures stay live regions in every layout.
  The pill reads in full ("Version 1.4.0 is available (31.1 MB)", then
  "Update"), and the compact version says whether its notes are open.
- **Large text.** At 200% the compact line wraps to two lines instead of
  cutting its buttons off, and a failure shows at most three lines of its
  text, so "Try again" stays on screen; screen readers read it in full.

### Styling or your own UI

The theme changes how the built-in UI looks: colors, fonts, shapes, the
progress, the motion and the layout. When the banner has to hold something
else, such as the app's own components, an image or another order of
elements, draw it with the [builders](#your-own-ui). A builder can read the
app's theme to stay consistent:
`Theme.of(context).extension<UpdateGateTheme>()`.

The [example](../example/lib/main.dart) has a styled variant
(`--dart-define=STYLED=true`) and switches between the three layouts from its
home screen.

## Your own UI

To match the app's design system, pass `bannerBuilder`, `requiredBuilder` or
both. The gate keeps the logic: when to check, hiding the banner until a newer
build, the offline required update, the download, and the layout. Each builder is
optional; without one, the built-in UI is used.

```dart
UpdateGate(
  distribution: updates,
  bannerBuilder: (context, update) => MyUpdateBanner(update),
  requiredBuilder: (context, update) => MyRequiredUpdatePage(update),
  child: child!,
)
```

`update` is an `UpdateState`:

| Field | Meaning |
| --- | --- |
| `release` | The `ReleaseManifest`: version, size, notes |
| `step` | `UpdateStep.idle`, `downloading`, `installing` or `failed` |
| `percent` | Download progress while `downloading`; `null` when the size is unknown |
| `error` | Why it failed, usually an `UpdateException`; set only when `failed` |
| `update()` | Downloads and installs, or tries again after a failure; does nothing while downloading or installing |
| `later()` | Hides the banner until a newer build or the next start; `null` for a required update, while installing, and while downloading unless `allowLaterWhileDownloading` (the banner then comes back once the download ends) |
| `downloaded` | The APK is already downloaded, for example [in the background](#downloading-in-the-background): `update()` installs it without downloading it again |

```dart
class MyUpdateBanner extends StatelessWidget {
  const MyUpdateBanner(this.update, {super.key});

  final UpdateState update;

  @override
  Widget build(BuildContext context) {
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
    // Nothing above the gate is a Material: bring one for text and buttons.
    return Material(
      color: Colors.indigo.shade50,
      // The system's bottom inset belongs to the banner while it shows.
      child: SafeArea(
        top: false,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              // Screen readers read each new status.
              Semantics(liveRegion: true, child: Text(status)),
              if (u.step == UpdateStep.idle || u.step == UpdateStep.failed)
                Wrap(
                  alignment: WrapAlignment.end,
                  children: [
                    if (u.later != null)
                      TextButton(onPressed: u.later, child: const Text('Later')),
                    TextButton(
                      onPressed: u.update,
                      child: Text(
                        u.step == UpdateStep.failed ? 'Try again' : 'Update',
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
  }
}
```

The gate still:

- places the banner below the app, removes the app's bottom padding while it
  shows, and hides it while the keyboard is open;
- shows the required screen in place of the app's navigator, so Back leaves
  the app instead of entering it;
- checks at start, on every resume, after `checkEvery` and after a release
  notice (`listenForReleases`), never two at a time;
- starts the update by itself with [`autoUpdate`](#updating-by-itself),
  reporting it through `UpdateState` as after a tap.

What the builders own:

- **Semantics.** The built-in UI announces progress and failures through live
  regions; a builder must do it itself, as above, and mark the title of a
  required screen with `Semantics(header: true)`.
- **Safe area.** The banner gets the system's bottom inset: wrap it in
  `SafeArea(top: false)`. To hide it, call `later`; an empty widget would take
  the app's bottom padding away with nothing on screen.
- **No `Material`, `Scaffold`, `Navigator` or `Overlay`.** The builders sit
  above the app's navigator. Bring a `Material` for text and buttons, and use
  no tooltips (`IconButton.tooltip` needs an `Overlay`), menus, dialogs,
  bottom sheets or text fields. Label icons with `Semantics` instead.
- **Texts.** `UpdateTexts` applies only to the built-in UI, and to the
  [reopen prompt](#reopening-after-the-update), which shows with the
  builders too; to draw that one as well, see `shouldAskToReopen()` there.

`MyRequiredUpdatePage` is built the same way, filling the screen; its
`later` is always `null`, and it should scroll, so large text never cuts off
its button. The [example](../example/lib/main.dart) draws both
with one widget: run it with `--dart-define=CUSTOM_UI=true`. `UpdateState` has
a public constructor, so a widget test can pump the app's banner in every step
without the gate.

## Without the widget

To draw your own UI, prefer the [builders](#your-own-ui): they keep the
checks, the required update and the layout. Without the widget, the app does
all of that itself:

```dart
final release = await updates.checkForUpdate(); // null: up to date or not Android
if (release != null) {
  final required = release.isRequiredFor(await updates.installedBuild());
  final apk = await updates.download(
    release,
    onProgress: (received, total) => print('$received / $total'),
  );
  await updates.install(apk);
}
```

`download` streams to the app's private cache, rejects a file whose size or
SHA-256 differs from the manifest, and reuses an intact APK already
downloaded. A download cut short is kept and resumes where it stopped on the
next try (with an HTTP `Range` request; a server that ignores it sends the
whole file again). Two calls at the same time, such as the UI and a
background isolate, don't collide: the second one waits for the first,
reporting its progress, then returns the same APK. A download whose app was
killed is taken over at once on the next try, and one stopped while the app
lives (Back on the required screen, a background job Android stopped)
within a minute. `isDownloaded(release)` tells,
without hashing the APK, whether `download` already saved it, for a "ready
to install" label.

A release published with `--split-per-abi` has one APK per ABI. `download`
takes the first ABI of the device's `Build.SUPPORTED_ABIS`, its order of
preference, that the manifest lists under `apks`: a 64-bit phone gets
`arm64-v8a`, a 32-bit one `armeabi-v7a`, and a 64-bit-only phone, which does
not list `armeabi-v7a`, never gets a 32-bit APK. When the device supports none
of them, `download` fails with `installFailed` before downloading anything:
the top-level APK (`arm64-v8a`) would not install either. `checkForUpdate`
already returns the device's `url` and `sizeBytes`.

`install` may never return: a silent update ends the process. Otherwise it
returns as soon as Android shows its confirmation. When the app is in the
background by then (the user left during the download), Android 10+ would
block that screen without a word, so the plugin keeps it, with its session,
and shows it when the app comes back; `install` returns then, or fails with
`installFailed` after 5 minutes, and the confirmation still shows on return.
What happens after that (the user cancels, or Android fails and says why on
its own screen) is not reported to the app; `UpdateGate` simply offers
"Update" again.

Failures are `UpdateException`s; `failure` says who can fix them:

| `UpdateFailure` | Meaning | Fix |
| --- | --- | --- |
| `network` | No connection, timeout or server error | Try again later |
| `invalidManifest` | `latest.json` is not a release manifest | Publish again |
| `apkUnavailable` | The manifest points at an APK the server refuses (4xx) | Publish again |
| `corrupted` | The download does not match the manifest | Try again |
| `signatureMismatch` | The APK is signed with another key | Uninstall and install by hand |
| `installFailed` | Android refused it before asking the user (storage, …), or the release has no APK for the device's processor | See `reason` below |

For `installFailed`, `reason` says why when the package knows, so the app can
show its own text without reading the English `message`:

| `InstallFailureReason` | Meaning | Next step |
| --- | --- | --- |
| `storage` | Not enough free storage | Free some space, then try again |
| `incompatible` | The update does not run on this device, such as no APK for its processor | Ask for a version that supports it |
| `developerNotVerified` | Android's developer verification refused it | Contact whoever publishes the app |
| `blocked` | Something on the device, such as a policy or a verifier, refused it | Contact whoever manages the device or publishes the app |
| `timeout` | The installer did not finish in time | Try again |
| `null` | Any other cause | See `message` and `code` |

`code` is what the installation failed with, for a log or a support request:
`STATUS_2`, for example, is `STATUS_FAILURE_BLOCKED` of Android's
[`PackageInstaller`](https://developer.android.com/reference/android/content/pm/PackageInstaller).
It is `null` when Android gave none: the installer did not answer in 5 minutes,
or `download` found no APK for the device's processor. In the app's language:

```dart
UpdateTexts(
  error: (e) => switch (e) {
    UpdateException(reason: InstallFailureReason.storage) =>
      'Libere espaço no celular e tente de novo.',
    UpdateException(reason: InstallFailureReason.blocked) =>
      'O celular bloqueou a atualização. Chame o suporte.',
    UpdateException(reason: InstallFailureReason.incompatible) =>
      'Esta versão não funciona neste celular. Chame o suporte.',
    UpdateException(reason: InstallFailureReason.developerNotVerified) =>
      'O Android recusou o app. Avise quem o publica.',
    UpdateException(failure: UpdateFailure.signatureMismatch) =>
      'Este app foi assinado com outra chave. Chame o suporte.',
    _ => 'Não foi possível atualizar. Tente de novo.',
  },
)
```

What the app cannot know:

- **A failed first install.** The app is not on the device yet.
- **What happens after Android's confirmation screen.** `signatureMismatch`,
  and `installFailed` from Android, come from a silent update or a session
  refused up front; after a confirmation, Android shows a cancel or a failure
  itself.
- **The exact culprit.** Android does not always say why it refused an
  install: `blocked` does not tell a device policy from a verifier.
- **A disk that fills up during the download.** That is a `network` failure
  with no `reason`; `storage` covers the installation only.

From 2027, certified devices refuse to update an app that is not registered
by a verified developer (see
[Developer verification](publishing.md#developer-verification)). What the app
sees is documented only for Android 16 QPR2 or later, on a silent update: with
`targetSdk` 36 or lower, Android's own screen explains it; from `targetSdk` 37,
`install` throws `installFailed` with a message that says so. After a
confirmation the app is not told, and the update just does not happen.

When nothing is published yet, `checkForUpdate` returns `null`, not an error.
A bucket that does not exist is an error. When the check fails but the last
manifest read is required for the installed build, `checkForUpdate` returns
that manifest instead of throwing, so a forced update holds offline.
`checkForUpdate` also returns `null` (offline, it throws) for a release the
device cannot install, its `minSdk` above the device's Android version or no
APK for its ABIs: required, it would block the app for good.

## Downloading in the background

With a 50–100 MB APK, "Update" can mean a long wait on mobile data. The app
can download updates ahead of time with
[workmanager](https://pub.dev/packages/workmanager), on unmetered networks
such as Wi-Fi; the next time it opens, `UpdateGate` says the update is ready, and "Update" installs
it at once. This package does not depend on workmanager: the app adds it.

```dart
const supabaseUrl = String.fromEnvironment('SUPABASE_URL');
const supabaseKey = String.fromEnvironment('SUPABASE_KEY');

// Runs in a background isolate: no Activity, and no Supabase.instance.
@pragma('vm:entry-point')
void downloadUpdates() {
  Workmanager().executeTask((task, inputData) async {
    // The client only builds the public URL of latest.json: no session.
    final updates = SupabaseAppDistribution(
      SupabaseClient(supabaseUrl, supabaseKey),
    );
    try {
      final release = await updates.checkForUpdate();
      if (release != null) await updates.download(release);
      return true;
    } on UpdateException catch (e) {
      // false: WorkManager tries again later, with backoff. A cut transfer
      // (corrupted) downloads again; retrying does not fix the others.
      return e.failure != UpdateFailure.network &&
          e.failure != UpdateFailure.corrupted;
    }
  });
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(url: supabaseUrl, publishableKey: supabaseKey);
  if (defaultTargetPlatform == TargetPlatform.android) {
    await Workmanager().initialize(downloadUpdates);
    await Workmanager().registerPeriodicTask(
      'download-updates',
      'download-updates',
      frequency: const Duration(hours: 6),
      constraints: Constraints(
        networkType: NetworkType.unmetered,
        requiresBatteryNotLow: true,
        requiresStorageNotLow: true,
      ),
      existingWorkPolicy: ExistingPeriodicWorkPolicy.keep,
    );
  }
  runApp(const MyApp());
}
```

- **The constraints.** `unmetered` is a network not billed by use, usually
  Wi-Fi; Android counts a phone's hotspot as metered. With the battery and
  storage constraints, the job never costs the user data, a low battery or
  the last free space.
- **`keep`.** The app registers the job on every start, and `keep` leaves the
  scheduled one alone. `replace` would restart its period each time, so an
  app opened more often than every 6 hours would never run it. To change the
  frequency or the constraints later, register under another name, or use
  `ExistingPeriodicWorkPolicy.update`.
- **Only the download.** By default the job never installs: Android may ask
  for a confirmation, and a silent update would close the app under the user.
  A required update still blocks the app; it only installs sooner. To install
  as well while the app is closed, see
  [Installing with the app closed](#installing-with-the-app-closed).
- **Next to `UpdateGate`.** `checkForUpdate` and `download` need no
  Activity: the plugin answers them from the application context, which the
  background engine has too. The job and the UI share one download (see
  [Without the widget](#without-the-widget)), and an APK whose release was
  replaced since fails the size and SHA-256 check and is downloaded again.
  The cache keeps one APK at a time, and `checkForUpdate` deletes it once the
  app is up to date.

### Installing with the app closed

A phone nobody opens (a kiosk, a scanner used through other apps, a phone in
a drawer) stays on the old build until someone opens the app, even with the
new APK on disk. `installInBackground` installs it from the job instead,
when nothing has to show and nobody is interrupted. It is off unless the job
calls it, in place of the recipe's `download` line:

```dart
if (release != null) {
  final apk = await updates.download(release);
  await updates.installInBackground(apk);
}
```

- **Only a silent update.** It installs only when Android will not ask to
  confirm (see [Silent updates](#silent-updates)): Android 12+, "Install
  unknown apps" allowed, `UPDATE_PACKAGES_WITHOUT_USER_ACTION` kept and a
  recent enough `targetSdk`. When Android asks anyway, the plugin drops the
  install, as for [`autoUpdate`](#updating-by-itself): a confirmation never
  opens from the background. It returns `false`, and the APK stays
  downloaded for the next start, which shows "Install" as without it.
- **Only with the app closed.** An update ends the app, so it waits while a
  screen of the app is open, even in the background or behind a screen that
  is off, and while the app runs a foreground service; it returns `false`
  then too. An app that stays open updates as before: with a tap, or with
  `autoUpdate` after a check.
- **A foreground service that never stops.** An app whose foreground service
  runs all day, such as a push connection, would never count as closed, and
  never update this way. `ignoreForegroundService: true` stops counting it:

  ```dart
  await updates.installInBackground(apk, ignoreForegroundService: true);
  ```

  The update then ends the service with the app. Turn it on only for a
  service that starts again by itself after an update (on
  `MY_PACKAGE_REPLACED`), as a push library's does, and whose work can stop
  for the seconds the update takes. An open screen still counts. Off by
  default.
- **Nothing pops up.** Android ends the process to replace the app, so
  `installInBackground` does not return, and the job ends with it. The app
  is not reopened and no "tap to open" notification is posted, even with
  [Reopening after the update](#reopening-after-the-update) set up: the next
  start simply runs the new build.
- **The retry.** WorkManager may count the job as stopped and run it again.
  On the new build `checkForUpdate` returns `null`, and deletes the APK, so
  the job does nothing.
- **Failures.** An install Android refuses (another signing key, no room)
  throws `UpdateException`, as `install` does, and the recipe does not retry
  it; the next start shows "Install", and the failure after a tap.

## Fleet view

After a publish, `dart run supabase_app_distribution status` shows which
build the devices run, which ones stopped checking in and which updates
failed (see
[Fleet view](https://github.com/Franklyn-R-Silva/supabase_app_distribution/blob/main/docs/publishing.md#fleet-view)
in the publishing docs). It needs the app to report it, which is off by
default:

```dart
final updates = SupabaseAppDistribution(
  Supabase.instance.client,
  reportCheckIns: true,
);
```

The app then calls `app_distribution_check_in`, a function of the SQL setup,
on your Supabase project:

- after each `checkForUpdate()`, so with `UpdateGate` at start, on return to
  the foreground and every `checkEvery`;
- after an update that `UpdateGate` runs fails to download or install. An app
  that calls `download()` and `install()` itself reports its checks, not its
  failures.

It calls at most once an hour, unless what it reports changed: a new build, or
a new failure. Nothing waits for the call, and its errors are ignored (only a
`debugPrint`), so a slow or failing project never delays or breaks an update.
Run `dart run supabase_app_distribution init` again and apply the migration
it writes: without the function, the calls fail, quietly.

### What is stored

One row per install in `app_distribution_devices`, replaced by each check-in:

| Column | What |
|---|---|
| `install_id` | 128 random bits the app creates once and keeps in its private files, left out of backups. A staged rollout uses the same id. Clearing the app's data makes a new one. |
| `folder` | The app's folder in the bucket: its application id unless set. |
| `build`, `semver` | The installed `versionCode` and `versionName`. |
| `android_sdk` | The Android API level, such as 34 for Android 14. |
| `last_failure`, `last_failure_build` | The `UpdateFailure` of the last failed update, and the build it was to. Cleared once the device runs that build or a later one. |
| `checked_at` | When the row was last written, by the database's clock. |

Nothing else: no user or account, no device model, IMEI, serial number or
other hardware id, and no IP address in the table (like any request to your
project, the call shows in Supabase's API logs). If your app has a privacy
notice, mention that it reports these to your own server.

Only publishers can read the table, and apps cannot read or write it except
through the function, which writes the row of the install id it is given.
Anyone holding the publishable key, which every APK ships with, can call it
too, so the numbers are a diagnostic, not an audit: someone could add made-up
installs. The function refuses anything malformed (an id that is not 32 hex
digits, a failure that is not an `UpdateFailure` name, a build below 1, text
with control characters), and past 100,000 rows it takes no new install, only
the ones it has. Ids are random, so no one can overwrite another install's
row without reading it first, which only publishers can. To clear old or
made-up rows, in the SQL editor:

```sql
delete from public.app_distribution_devices where checked_at < now() - interval '30 days';
```

Each row is small: 100,000 of them take about 20 MB of the Free plan's 500 MB
database.

## Android

The plugin's manifest is merged into the app's:

- `INTERNET`;
- `REQUEST_INSTALL_PACKAGES`, to start an installation;
- `UPDATE_PACKAGES_WITHOUT_USER_ACTION`, for silent updates (below);
- `ACCESS_NETWORK_STATE`, so that [`autoUpdate`](#updating-by-itself) knows
  whether the network is metered; a normal permission, granted at install;
- a non-exported receiver for the installer's status and for
  `MY_PACKAGE_REPLACED`, to reopen the app after its update.

There is no `FileProvider`: the APK is written into a `PackageInstaller`
session by the app itself, not opened by another app through a URI.

### Silent updates

`ACTION_VIEW` on an APK, what most OTA plugins do, always shows the system's
confirmation. A `PackageInstaller` session can skip it, on Android 12+, when
all of these hold; otherwise Android shows its confirmation, and the update
still works:

- the user allowed **Install unknown apps** for this app;
- the app declares `UPDATE_PACKAGES_WITHOUT_USER_ACTION` (the plugin does);
- the app's `targetSdk` is recent enough (the floor rises with each Android
  release: 29+ on Android 12, 30+ on 13, 31+ on 14, 33+ on 15, 34+ on 16,
  35+ on 17);
- the new APK is signed with the same key.

[`autoUpdate`](#updating-by-itself) checks the first three before installing
by itself (it assumes the floor stays two below the release after Android
17, and takes the installed app's `targetSdk` for the update's); the
publisher keeps the fourth. When one is missing it only downloads and waits
for "Install", and when Android asks to confirm anyway, the plugin drops
that install rather than show the confirmation unasked. So does
[`installInBackground`](#installing-with-the-app-closed), for a job that
installs with the app closed.

"Install unknown apps" can only be granted by the user, or when provisioning
the device:

```sh
adb shell appops set <application id> REQUEST_INSTALL_PACKAGES allow
```

From the app, `canRequestInstalls()` tells whether it is allowed and
`openInstallSettings()` opens the setting and answers when the user returns;
a settings screen can offer it so later updates are silent.

To always ask the user, remove the permission in the app's manifest:

```xml
<uses-permission
    android:name="android.permission.UPDATE_PACKAGES_WITHOUT_USER_ACTION"
    tools:node="remove" />
```

### Reopening after the update

Android ends the app to replace it. The plugin then posts a "tap to open"
notification and tries to open the app; Android 10+ only allows the latter
when the app holds **Display over other apps**, which the app has to declare
(`SYSTEM_ALERT_WINDOW`) and the user, or `adb shell appops set <application id>
SYSTEM_ALERT_WINDOW allow`, has to grant. On Android 13+ the notification
needs the app's `POST_NOTIFICATIONS` permission. Only an update started by the
app does either; `flutter run`, an APK installed by hand and an update
[installed with the app closed](#installing-with-the-app-closed) do not. One
[`autoUpdate`](#updating-by-itself) started does only when the app is on
screen as it installs: after the person switched to another app during the
download, the app must not jump back over it.

The plugin does not declare the permission: not every app wants it. To have
the app reopen, declare it in the app's manifest and let `UpdateGate` ask for
it:

```xml
<uses-permission android:name="android.permission.SYSTEM_ALERT_WINDOW" />
```

```dart
UpdateGate(distribution: updates, askToReopen: true, child: child!)
```

The prompt shows below the app, says why it asks, and opens the setting on
"Allow": Android 10 opens the app's own page, Android 11+ the list of apps,
where the user picks this one. It shows at most once per device, and only
when it helps:

- the app declares `SYSTEM_ALERT_WINDOW`;
- Android 10+, with "Install unknown apps" allowed (`canRequestInstalls()`).
  Android 10 and 11 confirm every update, and that confirmation just closes
  when the user taps "Install", with no "Open" button. On Android 12+, only
  when updates are silent: `UPDATE_PACKAGES_WITHOUT_USER_ACTION` not removed;
- the app cannot reopen yet (`canReopenAfterUpdate()` is false);
- the device is not an Android Go (low-RAM) one, which has no such setting
  since Android 10;
- the user was never asked: "Not now" is an answer too;
- no required update blocks the app.

The answer is kept in the app's no-backup files (`noBackupFilesDir`), not
its cache: clearing the cache does not ask again, clearing the app's data
does, and Auto Backup does not carry it to a new device. A user who turns the
permission off later is not asked again; the notification still comes.

Its texts are `reopenTitle`, `reopenBody`, `reopenAllow` and `reopenLater`
in [`UpdateTexts`](#texts), and it shows with the [builders](#your-own-ui)
too. To draw your own prompt, leave `askToReopen` off:

- `shouldAskToReopen()` is true when asking helps: every condition above but
  the last two. Remembering that the user was asked is up to the app;
- `openReopenSettings()` opens the setting and answers, when the user
  returns, whether the app can reopen now;
- `canReopenAfterUpdate()` tells whether it can, at any time.

Both `canReopenAfterUpdate()` and `openReopenSettings()` answer `false`, and
open nothing, when the app does not declare the permission or the device runs
Android Go.

**Google Play** treats `SYSTEM_ALERT_WINDOW` as a sensitive permission: an
app distributed on Play should not declare it (see [Google Play](#google-play)).

On the device:

- **Vendor versions of Android** (MIUI, ColorOS, …) can have an extra
  "autostart" or "start in background" switch of their own. The app may still
  not reopen there; the notification is the fallback.
- **Each Android release tightens starting an activity from the
  background.** Check the reopen again on the newest version.

The notification's texts are Android string resources
(`supabase_app_distribution_channel`, `supabase_app_distribution_updated`,
`supabase_app_distribution_tap_to_open`) and its icon is the drawable
`supabase_app_distribution_notification`; define the same names in the app to
translate or replace them.

### Signing key

Android only replaces an app with an APK signed by the same key. With another
key the install fails (with `signatureMismatch` on a silent update, on
Android's own screen otherwise), and no update can fix it: each user has to
uninstall the app and install the new version by hand. Keep the
release keystore safe.

### Google Play

Google Play does not allow an app it distributes to update itself by other
means, and restricts `REQUEST_INSTALL_PACKAGES`. This package is for apps
distributed outside Play, such as company apps and sideloaded builds.

## Other platforms

On iOS, web and desktop, `checkForUpdate` returns `null` without touching the
network, and `UpdateGate` shows only the app.
