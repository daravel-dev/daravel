// Migration registry (explicit, AOT-friendly). See BLUEPRINT_V2 ADR-002.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
import '../database/migrations/m_2026_12_02_000001_create_users_table.dart';
import '../database/migrations/m_2026_12_02_000002_create_notes_table.dart';

// </dartisan:imports>

final List<Migration> migrations = <Migration>[
  // Framework-provided: Sanctum-compatible `personal_access_tokens`.
  const CreatePersonalAccessTokensTable(),
  // <dartisan:entries>
  const CreateUsersTable(),
  const CreateNotesTable(),
  // </dartisan:entries>
];
