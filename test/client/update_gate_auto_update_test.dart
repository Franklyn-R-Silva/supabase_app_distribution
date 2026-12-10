import 'dart:async';
import 'dart:io';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/src/supabase_app_distribution.dart'
    show NeedsConfirmation;
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

import 'fake_distribution.dart';

const _plugin = MethodChannel('supabase_app_distribution');

// Counts the failures the gate would report to the fleet view.
class _Reporting extends FakeDistribution {
  _Reporting(super.release, this.onAsked);

  final void Function() onAsked;

  @override
  bool get reportCheckIns {
    onAsked();
    return false;
  }
}

/// What the plugin answers about the network and the next install; `null`
/// answers as a plugin without these calls.
void _device(WidgetTester tester, {bool? metered, bool? silent}) {
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    _plugin,
    (call) async => switch (call.method) {
      _ when metered == null => throw MissingPluginException(),
      'isNetworkMetered' => metered,
      'canUpdateSilently' => silent,
      _ => null,
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      _plugin,
      null,
    ),
  );
}

Future<void> _pump(
  WidgetTester tester,
  FakeDistribution fake,
  AutoUpdate autoUpdate,
) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => UpdateGate(
        // A new gate for each fake: one test pumps two.
        key: ObjectKey(fake),
        distribution: fake,
        autoUpdate: autoUpdate,
        child: child!,
      ),
      home: const Scaffold(body: Text('app')),
    ),
  );
  await tester.pump();
  await tester.pump();
}

/// The APK download() is waiting on arrives.
Future<void> _downloaded(WidgetTester tester, FakeDistribution fake) async {
  fake.downloading.complete(File('update.apk'));
  await tester.pump();
  await tester.pump();
}

void main() {
  // The rule nobody can try by hand once the fleet is in the field: every
  // policy, on both networks, required or not, silent or not.
  for (final policy in AutoUpdate.values) {
    for (final required in [false, true]) {
      for (final metered in [false, true]) {
        for (final silent in [false, true]) {
          final starts =
              policy != AutoUpdate.off &&
              (required || !metered || policy == AutoUpdate.always);
          final name =
              '${policy.name}, ${required ? 'required' : 'optional'}, '
              '${metered ? 'metered' : 'unmetered'}, '
              '${silent ? 'silent' : 'confirmed'}: '
              '${!starts
                  ? 'waits for the tap'
                  : silent
                  ? 'installs'
                  : 'downloads only'}';
          testWidgets(name, (tester) async {
            _device(tester, metered: metered, silent: silent);
            final fake = FakeDistribution(
              fakeRelease(minSupportedBuild: required ? 8 : null),
            );
            await _pump(tester, fake, policy);

            if (!starts) {
              expect(fake.downloads, isEmpty);
              expect(find.text('Update'), findsOneWidget);
              return;
            }
            expect(fake.downloads, [8]);
            expect(find.textContaining('Downloading the update'), findsWidgets);

            await _downloaded(tester, fake);
            expect(fake.installs, silent ? 1 : 0);
            if (!silent) {
              // The confirmation opens only after the user's own tap.
              expect(find.text('Install'), findsOneWidget);
              await tester.tap(find.text('Install'));
              await tester.pump();
              expect(fake.installs, 1);
            }
          });
        }
      }
    }
  }

  testWidgets('without the plugin answering, it neither uses mobile data nor '
      'installs by itself', (tester) async {
    _device(tester);
    final unmetered = FakeDistribution(fakeRelease());
    await _pump(tester, unmetered, AutoUpdate.unmetered);
    expect(unmetered.downloads, isEmpty);

    final always = FakeDistribution(fakeRelease());
    await _pump(tester, always, AutoUpdate.always);
    expect(always.downloads, [8]);
    await _downloaded(tester, always);
    expect(always.installs, 0);
    expect(find.text('Install'), findsOneWidget);
  });

  testWidgets('an APK already downloaded waits for Install when the '
      'confirmation would show', (tester) async {
    _device(tester, metered: false, silent: false);
    final fake = FakeDistribution(fakeRelease())..downloaded = true;
    await _pump(tester, fake, AutoUpdate.unmetered);

    expect(fake.downloads, isEmpty);
    expect(fake.installs, 0);
    expect(find.text('Version 1.1.0 is ready to install'), findsOneWidget);
  });

  testWidgets('a failed install is not started again by itself', (
    tester,
  ) async {
    _device(tester, metered: false, silent: true);
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake, AutoUpdate.unmetered);
    await _downloaded(tester, fake);
    fake.installing.completeError(
      const UpdateException(UpdateFailure.installFailed, 'No space.'),
    );
    await tester.pump();
    expect(find.text('No space.'), findsOneWidget);

    await backToForeground(tester);
    expect(fake.downloads, [8]);
    expect(fake.installs, 1);
    expect(find.text('Update'), findsOneWidget);

    // Still by hand.
    await tester.tap(find.text('Update'));
    await tester.pump();
    expect(fake.downloads, [8, 8]);
  });

  testWidgets('an automatic install that comes back is not started again by '
      'itself', (tester) async {
    _device(tester, metered: false, silent: true);
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake, AutoUpdate.always);
    await _downloaded(tester, fake);
    fake.installing.complete();
    await tester.pump();

    await backToForeground(tester);
    expect(fake.installs, 1);
    expect(fake.downloads, [8]);
  });

  testWidgets('when Android would ask to confirm, it waits for Install', (
    tester,
  ) async {
    _device(tester, metered: false, silent: true);
    final fake = FakeDistribution(fakeRelease(minSupportedBuild: 8));
    await _pump(tester, fake, AutoUpdate.unmetered);
    await _downloaded(tester, fake);
    fake.installing.completeError(const NeedsConfirmation());
    await tester.pump();
    expect(fake.installs, 1);
    expect(find.text('Update required'), findsOneWidget);
    expect(find.text('Install'), findsOneWidget);

    fake.downloaded = true;
    await backToForeground(tester);
    expect(fake.downloads, [8]);
    expect(fake.installs, 1);

    await tester.tap(find.text('Install'));
    await tester.pump();
    await tester.pump();
    expect(fake.installs, 2);
  });

  testWidgets('without signal it fails quietly, and tries again on the next '
      'check', (tester) async {
    _device(tester, metered: true, silent: true);
    var checkIns = 0;
    final fake = _Reporting(
      fakeRelease(minSupportedBuild: 8),
      () => checkIns++,
    );
    await _pump(tester, fake, AutoUpdate.unmetered);
    fake.downloading.completeError(
      const UpdateException(UpdateFailure.network, 'Offline.'),
    );
    await tester.pump();
    expect(find.text('Offline.'), findsNothing);
    expect(find.text('Update'), findsOneWidget);
    expect(checkIns, 0);

    fake.downloading = Completer();
    await backToForeground(tester);
    expect(fake.downloads, [8, 8]);
  });

  testWidgets('a corrupted download is not downloaded again by itself', (
    tester,
  ) async {
    _device(tester, metered: true, silent: true);
    final fake = FakeDistribution(fakeRelease(minSupportedBuild: 8));
    await _pump(tester, fake, AutoUpdate.unmetered);
    fake.downloading.completeError(
      const UpdateException(UpdateFailure.corrupted, 'Incomplete.'),
    );
    await tester.pump();
    expect(find.text('Incomplete.'), findsOneWidget);

    fake.downloading = Completer();
    await backToForeground(tester);
    expect(fake.downloads, [8]);
  });

  testWidgets('a newer build starts by itself again', (tester) async {
    _device(tester, metered: false, silent: true);
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake, AutoUpdate.unmetered);
    await _downloaded(tester, fake);
    fake.installing.complete();
    await tester.pump();

    fake
      ..release = fakeRelease(build: 9)
      ..downloading = Completer();
    await backToForeground(tester);
    expect(fake.downloads, [8, 9]);
  });

  testWidgets('"Not now" stops it for that build', (tester) async {
    _device(tester, metered: true, silent: true);
    final fake = FakeDistribution(fakeRelease());
    await _pump(tester, fake, AutoUpdate.unmetered);
    await tester.tap(find.text('Not now'));
    await tester.pump();

    _device(tester, metered: false, silent: true);
    await backToForeground(tester);
    expect(fake.downloads, isEmpty);
  });
}
