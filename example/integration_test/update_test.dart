import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// Not for `flutter test`: tool/android_e2e.sh builds this file as build 1 of
// the example, starts it on an emulator next to a fake Storage serving build 2,
// and checks from outside what Android did. A silent update ends this process,
// so nothing after install() can be asserted here.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('updates build 1 to build 2', (_) async {
    // The runner's port 8080, as the emulator sees it.
    final updates = SupabaseAppDistribution(
      SupabaseClient('http://10.0.2.2:8080', 'unused'),
    );
    expect(await updates.installedBuild(), 1);

    final release = await updates.checkForUpdate();
    expect(release?.build, 2);
    await updates.install(await updates.download(release!));
  });
}
