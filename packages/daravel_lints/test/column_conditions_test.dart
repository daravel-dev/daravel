import 'dart:io';

import 'package:analyzer/dart/analysis/results.dart';
import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:daravel_lints/src/column_conditions.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// `prefer_sql_identifier` reads a parsed unit without types, so it knows
/// the conditions of a typed column (`User.cols.age.gte(18)`) by name. The
/// names must be the framework's: a condition added to `ModelColumn` (or
/// one of its extensions) without adding it here would be reported as a
/// computed column by `dartisan lint`.
void main() {
  test('typedColumnConditions are the conditions of ModelColumn', () async {
    // The tests run from packages/daravel_lints in the workspace.
    final path = p.normalize(
      p.absolute('../daravel/lib/src/database/orm/typed_columns.dart'),
    );
    final conditions = await _conditionsIn(path);
    expect(conditions, isNotEmpty);
    expect(typedColumnConditions, conditions);
  });

  test('a condition is a public instance method giving a predicate, '
      'through a typedef too', () async {
    final directory = Directory.systemTemp.createTempSync('conditions');
    addTearDown(() => directory.deleteSync(recursive: true));
    final file = File(p.join(directory.path, 'typed_columns.dart'))
      ..writeAsStringSync('''
abstract class Model {}
extension type const ModelColumn<M extends Model, V>._(String name)
    implements Object {
  ColumnPredicate<M> eq(V value) => ColumnPredicate<M>._(name);
  static ColumnPredicate<Model> any() => ColumnPredicate<Model>._('');
  ColumnPredicate<M> get always => ColumnPredicate<M>._(name);
  ColumnPredicate<M> operator ~() => ColumnPredicate<M>._(name);
  ColumnPredicate<M> _hidden() => ColumnPredicate<M>._(name);
  String label() => name;
}
extension type const ColumnPredicate<M extends Model>._(String clause)
    implements Object {}
typedef Predicate<M extends Model> = ColumnPredicate<M>;
extension Additional<M extends Model> on ModelColumn<M, String> {
  Predicate<M> matches(String value) => eq(value);
}
extension Elsewhere on String {
  ColumnPredicate<Model> other() => ColumnPredicate<Model>._(this);
}
''');
    expect(await _conditionsIn(file.path), {'eq', 'matches'});
  });
}

/// The public instance methods of `ModelColumn` and of the extensions on
/// it, in the library at [path], whose resolved return type is
/// `ColumnPredicate` (written so or through a typedef).
Future<Set<String>> _conditionsIn(String path) async {
  final result = await resolveFile(path: path) as ResolvedUnitResult;
  bool isModelColumn(TypeAnnotation? type) =>
      type is NamedType && type.name.lexeme == 'ModelColumn';
  final members = [
    for (final declaration in result.unit.declarations)
      ...switch (declaration) {
        ExtensionTypeDeclaration(:final namePart, :final body)
            when namePart.typeName.lexeme == 'ModelColumn' =>
          body.members,
        ExtensionDeclaration(:final onClause?, :final body)
            when isModelColumn(onClause.extendedType) =>
          body.members,
        _ => const <ClassMember>[],
      },
  ];
  return {
    for (final member in members)
      if (member
          case MethodDeclaration(
            :final name,
            :final declaredFragment?,
            isStatic: false,
            isGetter: false,
            isSetter: false,
            isOperator: false,
          )
          when !name.lexeme.startsWith('_') &&
              declaredFragment.element.returnType.element?.name ==
                  'ColumnPredicate')
        name.lexeme,
  };
}
