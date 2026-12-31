import 'package:meta/meta.dart';

import 'migration.dart';
import 'schema_builder.dart';

/// A migration that keeps a table it finds, for Laravel may have made it.
///
/// That one may be of an older release of Laravel's package, without a column
/// that is read and written here. `migrate` looks at the tables of each such
/// migration after its run, also of one that is recorded: Laravel's own may
/// have the same name.
@internal
abstract interface class KeepsTables implements Migration {
  /// What the tables that are there lack, a line for each
  /// ([SchemaBuilder.lacking]).
  Future<List<String>> lacking(SchemaBuilder schema);
}
