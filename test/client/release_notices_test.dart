import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase/supabase.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';

/// A channel that records what [SupabaseAppDistribution] asks of it.
class _Channel extends Fake implements RealtimeChannel {
  String? event;
  void Function(Map<String, dynamic> payload)? broadcast;
  void Function(RealtimeSubscribeStatus status, Object? error)? status;

  @override
  RealtimeChannel onBroadcast({
    required String event,
    required void Function(Map<String, dynamic> payload) callback,
  }) {
    this.event = event;
    broadcast = callback;
    return this;
  }

  @override
  RealtimeChannel subscribe([
    void Function(RealtimeSubscribeStatus status, Object? error)? callback,
    Duration? timeout,
  ]) {
    status = callback;
    return this;
  }
}

class _Client extends Fake implements SupabaseClient {
  final topics = <String>[];
  final channels = <_Channel>[];
  final removed = <RealtimeChannel>[];

  @override
  RealtimeChannel channel(
    String name, {
    RealtimeChannelConfig opts = const RealtimeChannelConfig(),
  }) {
    expect(opts.private, isFalse);
    topics.add(name);
    return (channels..add(_Channel())).last;
  }

  @override
  Future<String> removeChannel(RealtimeChannel channel) async {
    removed.add(channel);
    return 'ok';
  }
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('a broadcast, and a rejoin after an error, are notices; cancel '
      'removes the channel', () async {
    final client = _Client();
    var notices = 0;
    final listening = SupabaseAppDistribution(
      client,
      folder: 'acme-staging',
    ).releaseNotices().listen((_) => notices++);
    expect(client.topics, ['app_distribution:acme-staging']);
    final channel = client.channels.single;
    expect(channel.event, 'release');

    // The first join follows the check at start: nothing to catch up on.
    channel.status!(RealtimeSubscribeStatus.subscribed, null);
    await _settle();
    expect(notices, 0);

    // Whatever it carries.
    channel.broadcast!({'build': 99});
    await _settle();
    expect(notices, 1);

    for (final failure in [
      RealtimeSubscribeStatus.channelError,
      RealtimeSubscribeStatus.timedOut,
    ]) {
      channel.status!(failure, Exception('offline'));
      channel.status!(failure, Exception('offline'));
      await _settle();
      expect(notices, 1, reason: '$failure');
      channel.status!(RealtimeSubscribeStatus.subscribed, null);
      await _settle();
      expect(notices, 2, reason: '$failure');
      notices = 1;
    }
    channel.status!(RealtimeSubscribeStatus.closed, null);
    channel.status!(RealtimeSubscribeStatus.subscribed, null);
    await _settle();
    expect(notices, 1);

    await listening.cancel();
    expect(client.removed, [channel]);
  });

  test('a join refused at once is reported, once', () async {
    final client = _Client();
    var notices = 0;
    final errors = <Object>[];
    final listening = SupabaseAppDistribution(
      client,
      folder: 'acme',
    ).releaseNotices().listen((_) => notices++, onError: errors.add);
    final channel = client.channels.single;

    channel.status!(
      RealtimeSubscribeStatus.channelError,
      Exception('PrivateOnly'),
    );
    channel.status!(RealtimeSubscribeStatus.channelError, Exception('again'));
    await _settle();
    expect(errors, [
      isA<Exception>().having((e) => '$e', 'e', contains('PrivateOnly')),
    ]);
    expect(notices, 0);

    // Not after a join: the client joins again by itself.
    channel.status!(RealtimeSubscribeStatus.subscribed, null);
    channel.status!(RealtimeSubscribeStatus.channelError, Exception('drop'));
    await _settle();
    expect(errors, hasLength(1));
    expect(notices, 1);
    await listening.cancel();
  });

  test("the default folder is the app's package", () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          const MethodChannel('supabase_app_distribution'),
          (call) async => {'packageName': 'com.example.app', 'build': 7},
        );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            const MethodChannel('supabase_app_distribution'),
            null,
          ),
    );
    final client = _Client();
    final distribution = SupabaseAppDistribution(client);
    final listening = distribution.releaseNotices().listen((_) {});
    await _settle();
    expect(client.topics, ['app_distribution:com.example.app']);
    await listening.cancel();
    expect(client.removed, hasLength(1));

    // Cancelled before the package is known: no channel is left behind.
    await distribution.releaseNotices().listen((_) {}).cancel();
    await _settle();
    expect(client.topics, hasLength(1));
  });

  test('outside Android nothing subscribes', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final client = _Client();
    final listening = SupabaseAppDistribution(
      client,
      folder: 'acme',
    ).releaseNotices().listen((_) {});
    await _settle();
    expect(client.topics, isEmpty);
    await listening.cancel();
    expect(client.removed, isEmpty);
  });
}
