import 'package:flutter/material.dart';
import 'package:supabase_app_distribution/supabase_app_distribution.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

// flutter run --dart-define=SUPABASE_URL=https://<project>.supabase.co \
//   --dart-define=SUPABASE_KEY=<publishable or anon key>
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await Supabase.initialize(
    url: const String.fromEnvironment('SUPABASE_URL'),
    publishableKey: const String.fromEnvironment('SUPABASE_KEY'),
  );
  // Reads downloads_app/<application id>/latest.json.
  final updates = SupabaseAppDistribution(Supabase.instance.client);

  runApp(
    MaterialApp(
      title: 'Updater example',
      // In the builder, the gate covers every route of the app.
      builder: (context, child) =>
          UpdateGate(distribution: updates, child: child!),
      home: const Scaffold(body: Center(child: Text('Version 1.0.0+1'))),
    ),
  );
}
