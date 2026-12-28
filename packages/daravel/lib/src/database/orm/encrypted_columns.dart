import 'model.dart';
import 'model_definition.dart';

/// Throws an [ArgumentError] when [column] names a column of [definition]
/// that is encrypted ([ModelDefinition.encryptedColumn]): the database would
/// add a number to the encrypted text, which no key reads afterwards.
void refuseEncryptedSum(
  ModelDefinition<Model> definition,
  String column,
  String method,
) {
  final encrypted = definition.encryptedColumn(column);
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
