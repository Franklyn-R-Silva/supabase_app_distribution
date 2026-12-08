import 'dart:async';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

import 'fake_distribution.dart';

const _every = Duration(minutes: 30);
const _second = Duration(seconds: 1);

Future<void> _pump(
  WidgetTester tester,
  FakeDistribution fake, {
  Duration? checkEvery = _every,
}) async {
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) =>
          UpdateGate(distribution: fake, checkEvery: checkEvery, child: child!),
      home: const Scaffold(body: Text('app')),
    ),
  );
  await tester.pump();
}

/// The first half of [backToForeground]: the app goes to the background.
void _hide(WidgetTester tester) {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

/// The second half of [backToForeground]: the app comes back.
Future<void> _show(WidgetTester tester) async {
  for (final state in [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('checks again after the interval, counted from the last check', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake);
    expect(fake.checks, 1);

    await tester.pump(_every - _second);
    expect(fake.checks, 1);
    await tester.pump(_second);
    expect(fake.checks, 2);

    // A slow check: the interval starts when it ends.
    fake.checking = Completer();
    await tester.pump(_every);
    expect(fake.checks, 3);
    await tester.pump(_every * 2);
    expect(fake.checks, 3);
    fake.checking!.complete(null);
    fake.checking = null;
    await tester.pump(_every - _second);
    expect(fake.checks, 3);
    await tester.pump(_second);
    expect(fake.checks, 4);
  });

  testWidgets('no check in the background; the return checks and restarts', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake);
    await tester.pump(const Duration(minutes: 10));

    _hide(tester);
    await tester.pump(_every * 3);
    expect(fake.checks, 1);

    await _show(tester);
    expect(fake.checks, 2);
    await tester.pump(_every - _second);
    expect(fake.checks, 2);
    await tester.pump(_second);
    expect(fake.checks, 3);
  });

  testWidgets('a check that ends in the background schedules nothing', (
    tester,
  ) async {
    final fake = FakeDistribution(null)..checking = Completer();
    await _pump(tester, fake);
    expect(fake.checks, 1);

    _hide(tester);
    fake.checking!.complete(null);
    fake.checking = null;
    await tester.pump(_every * 3);
    expect(fake.checks, 1);

    await _show(tester);
    expect(fake.checks, 2);
    await tester.pump(_every);
    expect(fake.checks, 3);
  });

  testWidgets('a timer that fires during a check joins it', (tester) async {
    final fake = FakeDistribution(null)..checking = Completer();
    await _pump(tester, fake, checkEvery: null);
    expect(fake.checks, 1);

    // Turned on during the check: its timer fires before the check ends.
    await _pump(tester, fake);
    await tester.pump(_every * 2);
    expect(fake.checks, 1);

    fake.checking!.complete(null);
    fake.checking = null;
    await tester.pump(_every - _second);
    expect(fake.checks, 1);
    await tester.pump(_second);
    expect(fake.checks, 2);
  });

  testWidgets('off when null, and a new interval applies at once', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake, checkEvery: null);
    await tester.pump(const Duration(days: 1));
    expect(fake.checks, 1);

    await _pump(tester, fake);
    await tester.pump(_every);
    expect(fake.checks, 2);

    await _pump(tester, fake, checkEvery: const Duration(minutes: 5));
    await tester.pump(const Duration(minutes: 5));
    expect(fake.checks, 3);

    await _pump(tester, fake, checkEvery: null);
    await tester.pump(const Duration(days: 1));
    expect(fake.checks, 3);
  });

  testWidgets('no timer is left after dispose', (tester) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(_every * 2);
    expect(fake.checks, 1);
    // flutter_test also fails a test that ends with a timer pending.
  });
}
