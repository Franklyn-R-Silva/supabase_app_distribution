/// Ship Android APKs from Supabase Storage.
///
/// Publish with `dart run supabase_app_distribution`; check, download and
/// install the update from the app with [SupabaseAppDistribution] and
/// [UpdateGate].
library;

export 'src/release_manifest.dart';
export 'src/supabase_app_distribution.dart'
    hide
        canUpdateSilently,
        installSilently,
        isNetworkMetered,
        lockHeartbeat,
        NeedsConfirmation,
        reopenAnswer,
        reportFailure,
        updateStarts;
export 'src/update_gate.dart';
export 'src/update_gate_theme.dart';
