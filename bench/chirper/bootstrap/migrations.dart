// Migration registry (explicit, AOT-friendly).
import 'package:daravel/daravel.dart';

// <dartisan:imports>
import '../database/migrations/m_2026_11_17_000000_create_chirper_tables.dart';
import '../database/migrations/m_2026_11_17_000001_seed_chirper_data.dart';

// </dartisan:imports>

/// Maintained by `dartisan make:*`; entries may also be added by hand.
final List<Migration> migrations = <Migration>[
  // <dartisan:entries>
  const CreateChirperTables(),
  const SeedChirperData(),
  // </dartisan:entries>
];
