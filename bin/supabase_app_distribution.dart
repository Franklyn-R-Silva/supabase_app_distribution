import 'dart:io';

import 'package:supabase_app_distribution/src/publisher/cli.dart';

/// `dart run supabase_app_distribution`: see `--help`.
Future<void> main(List<String> args) async {
  // exitCode rather than exit(): lets stdout flush before the VM ends.
  exitCode = await Publisher().run(args);
}
