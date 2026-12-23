import 'model.dart';
import 'model_definition.dart';

/// Throws an [ArgumentError] naming the first of [columns] that names one
/// of [definition]'s generated columns ([ModelDefinition.generated]), as
/// the grammar reads it ([ModelDefinition.isGenerated]): [method] would send the
/// database a value for a column it computes. [argument] is the parameter
/// that named it.
void refuseGeneratedColumns(
  ModelDefinition<Model> definition,
  Iterable<String> columns,
  String method,
  String argument,
) {
  if (definition.generated.isEmpty) {
    return;
  }
  for (final column in columns) {
    if (definition.isGenerated(column)) {
      throw ArgumentError.value(
        column,
        argument,
        '$method writes the generated column [$column] of '
        '[${definition.table}], which the database computes',
      );
    }
  }
}
