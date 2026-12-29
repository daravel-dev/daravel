import 'model.dart';
import 'model_definition.dart';

/// Throws an [ArgumentError] when [column] names a column of [definition]
/// that is encrypted ([ModelDefinition.encryptedColumn]): the database would
/// add a number to the encrypted text, which no key reads afterwards. [alias]
/// is what the query calls the table, if not by its name.
void refuseEncryptedSum(
  ModelDefinition<Model> definition,
  String column,
  String method, {
  String? alias,
}) {
  final encrypted = definition.encryptedColumn(column, alias: alias);
  if (encrypted != null) {
    throw ArgumentError.value(
      column,
      'column',
      '$method of the encrypted column [$encrypted] of '
          '[${definition.table}]: the database cannot add to it; set the '
          'attribute and save the model',
    );
  }
}

/// Throws an [ArgumentError] when a name of [columns] is a JSON path into a
/// column of [definition] that is encrypted: the database would write its
/// value as plain text. [alias] as in [refuseEncryptedSum].
void refuseEncryptedPaths(
  ModelDefinition<Model> definition,
  Iterable<String> columns,
  String method,
  String argument, {
  String? alias,
}) {
  for (final column in columns) {
    if (!column.contains('->')) {
      continue;
    }
    if (definition.encryptedColumn(column, alias: alias)
        case final encrypted?) {
      throw ArgumentError.value(
        column,
        argument,
        '$method with a JSON path into the encrypted column [$encrypted] of '
        '[${definition.table}]: the database cannot set a part of it; set '
        'the attribute and save the model',
      );
    }
  }
}
