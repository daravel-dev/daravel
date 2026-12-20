/// The conditions of a typed column (`User.cols.age.gte(18)`): the public
/// methods of `ModelColumn` and its extensions in `package:daravel` that
/// give a `ColumnPredicate`. `prefer_sql_identifier` reads a parsed unit
/// without types, so it knows them by name; `test/column_conditions_test.dart`
/// checks this set against the framework's source.
///
/// Not exported: an implementation detail of `daravel_lints`.
const Set<String> typedColumnConditions = {
  'eq',
  'neq',
  'inValues',
  'notInValues',
  'isNull',
  'isNotNull',
  'gt',
  'gte',
  'lt',
  'lte',
  'between',
  'notBetween',
  'like',
  'startsWith',
  'endsWith',
  'contains',
};
