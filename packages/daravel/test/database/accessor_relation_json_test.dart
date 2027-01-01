import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// An accessor may set a relation while its model is written: it is part of
/// the answer, as it is of `toJson`.
final class Loud extends Model {
  static final ModelDefinition<Loud> definition = ModelDefinition<Loud>(
    table: 'louds',
    factory: Loud.new,
    timestamps: false,
    appends: ['shout'],
    accessors: {
      'shout': (Loud it) {
        it.setRelation('owner', null);
        return 'hello';
      },
    },
  );

  @override
  ModelDefinition<Loud> get modelDefinition => definition;
}

void main() {
  for (final before in [
    <String>[],
    ['first'],
    ['first', 'second'],
  ]) {
    test('a relation set by an accessor, behind ${before.length}', () {
      Loud made() {
        final model = Loud.definition.hydrate({'id': 1});
        for (final name in before) {
          model.setRelation(name, null);
        }
        return model;
      }

      final expected = {
        'id': 1,
        'shout': 'hello',
        for (final name in before) name: null,
        'owner': null,
      };
      expect(made().toJson(), expected);
      final answer = Response.json(made());
      expect(
        utf8.decode((answer.body as BytesBody).bytes),
        jsonEncode(expected),
      );
      // Also one whose relations somebody looks at.
      final seen = made();
      expect(seen.relations.keys, before);
      expect(
        utf8.decode((Response.json(seen).body as BytesBody).bytes),
        jsonEncode(expected),
      );
    });
  }
}
