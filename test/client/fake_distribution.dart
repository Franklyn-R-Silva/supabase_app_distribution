import 'dart:async';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

/// A distribution whose every step the test drives.
class FakeDistribution implements SupabaseAppDistribution {
  FakeDistribution(this.release);

  ReleaseManifest? release;

  /// A check still waiting for an answer; `null` answers [release] at once.
  Completer<ReleaseManifest?>? checking;
  int checks = 0;
  Completer<File> downloading = Completer();

  /// The build of each release download() was called with.
  final downloads = <int>[];
  void Function(int received, int total)? onProgress;
  bool downloaded = false;
  final installing = Completer<void>();
  int installs = 0;

  /// What releaseNotices() streams; `hasListener` tells whether the gate
  /// listens.
  final notices = StreamController<void>.broadcast();

  @override
  Future<ReleaseManifest?> checkForUpdate() {
    checks++;
    return checking?.future ?? Future.value(release);
  }

  @override
  Future<int> installedBuild() async => 7;

  @override
  Future<bool> isDownloaded(ReleaseManifest release) async => downloaded;

  @override
  Future<File> download(
    ReleaseManifest release, {
    void Function(int received, int total)? onProgress,
  }) {
    downloads.add(release.build);
    this.onProgress = onProgress;
    return downloading.future;
  }

  @override
  Future<void> install(File apk) {
    installs++;
    return installing.future;
  }

  @override
  Stream<void> releaseNotices() => notices.stream;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

ReleaseManifest fakeRelease({
  int build = 8,
  int? minSupportedBuild,
  String notes = '- Faster sync',
}) => ReleaseManifest(
  semver: '1.1.0',
  build: build,
  url: 'https://cdn.example.com/app.apk',
  sha256: 'abc',
  sizeBytes: 43 * 1024 * 1024,
  notes: notes,
  minSupportedBuild: minSupportedBuild,
);

/// The app goes to the background and comes back, as Android reports it.
Future<void> backToForeground(WidgetTester tester) async {
  for (final state in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(state);
  }
  await tester.pump();
  await tester.pump();
}
