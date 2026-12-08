import 'dart:async';

// shortcut: Flutter 3.50 deprecates this import for package:material_ui,
// which the older Flutter versions this package supports lack; switch
// when the minimum Flutter ships it.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

import 'fake_distribution.dart';

// The shortest and the longest wait after a notice.
const _min = Duration(seconds: 60);
const _max = Duration(seconds: 90);
const _ms = Duration(milliseconds: 1);

Widget _app(FakeDistribution fake, {bool listen = true}) => MaterialApp(
  builder: (context, child) =>
      UpdateGate(distribution: fake, listenForReleases: listen, child: child!),
  home: const Scaffold(body: Text('app')),
);

Future<void> _pump(
  WidgetTester tester,
  FakeDistribution fake, {
  bool listen = true,
}) async {
  await tester.pumpWidget(_app(fake, listen: listen));
  await tester.pump();
}

void _hide(WidgetTester tester) {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
}

Future<void> _show(WidgetTester tester) async {
  for (final state in [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
  await tester.pump();
}

void main() {
  testWidgets('listens only when asked, in the foreground and while mounted', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake, listen: false);
    expect(fake.notices.hasListener, isFalse);

    await _pump(tester, fake);
    expect(fake.notices.hasListener, isTrue);

    _hide(tester);
    expect(fake.notices.hasListener, isFalse);
    await _show(tester);
    expect(fake.notices.hasListener, isTrue);

    // Turned off or disposed, a waiting notice check goes too.
    fake.notices.add(null);
    await _pump(tester, fake, listen: false);
    expect(fake.notices.hasListener, isFalse);
    await tester.pump(_max);
    expect(fake.checks, 2);
    await _pump(tester, fake);
    expect(fake.notices.hasListener, isTrue);

    fake.notices.add(null);
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    expect(fake.notices.hasListener, isFalse);
    await tester.pump(_max);
    expect(fake.checks, 2);
  });

  testWidgets('a gate built in the background listens once shown', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    _hide(tester);
    // As the warm-up frame of runApp does, even in the background.
    await tester.pumpWidget(_app(fake));
    tester.binding.scheduleForcedFrame();
    await tester.pump();
    expect(find.text('app'), findsOneWidget);
    expect(fake.notices.hasListener, isFalse);

    await _show(tester);
    expect(fake.notices.hasListener, isTrue);
  });

  testWidgets('a notice checks after 60 to 90 s, once for several', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake);
    expect(fake.checks, 1);

    fake.notices.add(null);
    await tester.pump(_min - _ms);
    expect(fake.checks, 1);
    fake.notices
      ..add(null)
      ..add(null);
    await tester.pump(_max - _min + _ms);
    expect(fake.checks, 2);
    await tester.pump(_max * 3);
    expect(fake.checks, 2);

    // The next one waits again.
    fake.notices.add(null);
    await tester.pump(_min - _ms);
    expect(fake.checks, 2);
    await tester.pump(_max - _min + _ms);
    expect(fake.checks, 3);

    // A failing stream is only logged.
    fake.notices.addError(StateError('no Realtime'));
    await tester.pump(_max * 3);
    expect(fake.checks, 3);
  });

  testWidgets('a notice outlives a short trip to the background', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake);
    fake.notices.add(null);
    await tester.pump(const Duration(seconds: 10));
    _hide(tester);
    await tester.pump(const Duration(seconds: 10));

    // The return checks, maybe through the CDN's old copy, and the notice's
    // check still comes.
    await _show(tester);
    expect(fake.checks, 2);
    await tester.pump(_max - const Duration(seconds: 20) + _ms);
    expect(fake.checks, 3);
    await tester.pump(_max * 3);
    expect(fake.checks, 3);
  });

  testWidgets('a notice check due in the background is left to the return', (
    tester,
  ) async {
    final fake = FakeDistribution(null);
    await _pump(tester, fake);
    fake.notices.add(null);
    await tester.pump(const Duration(seconds: 10));

    _hide(tester);
    await tester.pump(_max * 3);
    expect(fake.checks, 1);

    await _show(tester);
    expect(fake.checks, 2);
    await tester.pump(_max * 3);
    expect(fake.checks, 2);
  });

  testWidgets('a notice check that comes during a check joins it', (
    tester,
  ) async {
    final fake = FakeDistribution(null)..checking = Completer();
    await _pump(tester, fake);
    fake.notices.add(null);
    await tester.pump(_max);
    expect(fake.checks, 1);

    fake.checking!.complete(null);
    fake.checking = null;
    await tester.pump(_max * 3);
    expect(fake.checks, 1);
  });
}
