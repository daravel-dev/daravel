import 'column_names.dart';
import 'model.dart';
import 'model_definition.dart';

/// Whether [name] names one of [definition]'s generated columns as the
/// grammar reads it: trimmed, without a JSON path (`meta->x`), and with or
/// without the model's table and schema (`people.full_name`,
/// `app.people.full_name`), in any letter case. Another table's prefix
/// (`others.full_name`) names another column, as in `Model.increment`'s
/// check of the primary key.
bool _namesGenerated(ModelDefinition<Model> definition, String name) {
  final parts = columnNameParts(name);
  if (!definition.isGenerated(parts.last)) {
    return false;
  }
  final table = [
    for (final part in definition.table.split('.')) part.trim().toLowerCase(),
  ];
  final prefix = [
    for (final part in parts.sublist(0, parts.length - 1)) part.toLowerCase(),
  ];
  // The table's names and the prefix's agree from the right: `people`,
  // `app.people` and `people` with the table `app.people`.
  for (var i = 1; i <= prefix.length && i <= table.length; i++) {
    if (prefix[prefix.length - i] != table[table.length - i]) {
      return false;
    }
  }
  return true;
}

/// Throws an [ArgumentError] naming the first of [columns] that names one
/// of [definition]'s generated columns ([ModelDefinition.generated]), as
/// the grammar reads it ([_namesGenerated]): [method] would send the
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
    if (_namesGenerated(definition, column)) {
      throw ArgumentError.value(
        column,
        argument,
        '$method writes the generated column [$column] of '
        '[${definition.table}], which the database computes',
      );
    }
  }
}
