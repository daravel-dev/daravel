import 'dart:io';

import 'package:analyzer/dart/analysis/utilities.dart';
import 'package:analyzer/dart/ast/ast.dart';
import 'package:test/test.dart';

/// The VM makes an object of up to 240 bytes in place: a header, and 29 words
/// for the type arguments and the fields. It asks its runtime for a larger
/// one, which costs as much as some hundred small ones. So one field more in
/// an object made for every request or every statement is felt, and nothing
/// else says so.
const int _words = 29;

/// The fields each object of [name] in [path] has, by the source.
int _fieldsOf(String path, String name) {
  final unit = parseString(content: File(path).readAsStringSync()).unit;
  final declaration = unit.declarations
      .whereType<ClassDeclaration>()
      .singleWhere((one) => one.namePart.typeName.lexeme == name);
  return declaration.body.members
      .whereType<FieldDeclaration>()
      .where((field) => !field.isStatic && field.abstractKeyword == null)
      .fold(0, (sum, field) => sum + field.fields.variables.length);
}

void main() {
  test('a request is made in place', () {
    final fields = _fieldsOf('lib/src/http/request.dart', 'Request');
    // Fewer than this, and the fields are declared where this does not look.
    expect(fields, inInclusiveRange(20, _words));
  });

  test('a model that is only read holds nothing for its writes', () {
    final fields = _fieldsOf('lib/src/database/orm/model.dart', 'Model');
    // Every row of a page is one of these, of 144 bytes with 17 fields. What
    // a save alone needs belongs to `_Writes`.
    expect(fields, inInclusiveRange(10, 17));
  });

  test('a statement sent to PostgreSQL is made in place', () {
    const path = 'lib/src/database/postgres/pg_connection.dart';
    final own = _fieldsOf(path, '_Call');
    expect(own, greaterThan(20));
    for (final kind in [
      '_RowsCall',
      '_CellsCall',
      '_ValueCall',
      '_CountCall',
      '_ScriptCall',
    ]) {
      // One word is the type argument.
      final words = 1 + own + _fieldsOf(path, kind);
      expect(words, lessThanOrEqualTo(_words), reason: kind);
    }
  });
}
