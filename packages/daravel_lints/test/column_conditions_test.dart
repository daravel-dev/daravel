import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:daravel_lints/src/column_conditions.dart';
import 'package:test/test.dart';

/// `prefer_sql_identifier` reads a parsed unit without types, so it knows
/// the conditions of a typed column (`User.cols.age.gte(18)`) by name. The
/// names must be the framework's: a condition added to `ModelColumn` (or
/// one of its extensions) without adding it here would be reported as a
/// computed column by `dartisan lint`.
void main() {
  test('typedColumnConditions are the conditions of ModelColumn', () {
    // The tests run from packages/daravel_lints in the workspace.
    const path = '../daravel/lib/src/database/orm/typed_columns.dart';
    final unit = parseString(content: File(path).readAsStringSync()).unit;
    bool isModelColumn(TypeAnnotation? type) =>
        type is NamedType && type.name.lexeme == 'ModelColumn';
    final members = [
      for (final declaration in unit.declarations)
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
    final conditions = {
      for (final member in members)
        if (member case MethodDeclaration(:final name, :final returnType)
            when !name.lexeme.startsWith('_') &&
                returnType is NamedType &&
                returnType.name.lexeme == 'ColumnPredicate')
          name.lexeme,
    };
    expect(conditions, isNotEmpty);
    expect(typedColumnConditions, conditions);
  });
}
