// Seeder registry (explicit, AOT-friendly). The first entry is the root seeder.
import 'package:daravel/daravel.dart';

// <dartisan:imports>
import '../database/seeders/database_seeder.dart';

// </dartisan:imports>

final List<Seeder> seeders = <Seeder>[
  // <dartisan:entries>
  const DatabaseSeeder(),
  // </dartisan:entries>
];
