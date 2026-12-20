/// A small `package:daravel` for the plugin's tests: the declarations
/// `prefer_sql_identifier` trusts (`SqlIdentifier`, `ModelColumn`,
/// `ColumnPredicate`) in libraries of that package, as in the framework,
/// and a query builder to call. Add it before `super.setUp()`:
/// `daravelPackage.forEach(newPackage('daravel').addFile)`.
const Map<String, String> daravelPackage = {
  'lib/daravel.dart': '''
export 'src/database/orm/model.dart';
export 'src/database/orm/typed_columns.dart';
export 'src/database/query/query_ast.dart';
export 'src/database/query/query_builder.dart';
export 'src/database/query/sql_types.dart';
''',
  'lib/src/database/orm/model.dart': '''
abstract class Model {}
''',
  'lib/src/database/orm/typed_columns.dart': '''
import 'model.dart';

extension type const ModelColumn<M extends Model, V>._(String name)
    implements Object {
  const ModelColumn(String name) : this._(name);

  ColumnPredicate<M> eq(V value) => ColumnPredicate<M>._(name);
}

extension type const ColumnPredicate<M extends Model>._(String clause)
    implements Object {}

extension ComparableColumnConditions<M extends Model, V extends Comparable<Object>>
    on ModelColumn<M, V?> {
  ColumnPredicate<M> gte(V value) => ColumnPredicate<M>._(name);
}
''',
  'lib/src/database/query/query_ast.dart': '''
final class RawExpression {
  RawExpression(this.sql);
  final String sql;
}
''',
  'lib/src/database/query/query_builder.dart': '''
import 'query_ast.dart';

class Query {
  Query orderBy(Object column) => this;
  Query where(Object column, [Object? value]) => this;
  Query whereIn(Object column, List<Object?> values) => this;
  Query whereNull(Object column) => this;
}

abstract final class DB {
  static Query table(String name) => Query();
  static RawExpression raw(String sql) => RawExpression(sql);
}
''',
  'lib/src/database/query/sql_types.dart': '''
extension type const SqlIdentifier._(String name) implements String {
  factory SqlIdentifier(String name) => SqlIdentifier._(name);

  static SqlIdentifier? tryParse(String name) => SqlIdentifier._(name);
}
''',
};
