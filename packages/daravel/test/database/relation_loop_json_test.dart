import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Node extends Model {
  static final ModelDefinition<_Node> d = ModelDefinition<_Node>(
    table: 'nodes',
    factory: _Node.new,
    guarded: const [],
  );
  @override
  ModelDefinition<_Node> get modelDefinition => d;
}

final class _Other extends Model {
  static final ModelDefinition<_Other> d = ModelDefinition<_Other>(
    table: 'others',
    factory: _Other.new,
    guarded: const [],
    accessors: {'back': (model) => model.relations['owner']},
  );
  @override
  ModelDefinition<_Other> get modelDefinition => d;
}

/// The JSON of models whose loaded relations lead back to one of them ends
/// with an error that names the relations, not with a stack overflow.
void main() {
  _Node node(int id) => _Node()..hydrateFrom({'id': id});
  _Other other(int id) => _Other()..hydrateFrom({'id': id});
  Matcher loop(String path) => throwsA(
    isA<StateError>().having((e) => e.message, 'message', contains(path)),
  );

  test('a parent and its child that hold each other', () {
    final parent = node(1);
    final child = other(2)..setRelation('owner', parent);
    parent.setRelation('children', ModelCollection<_Other>([child]));
    expect(parent.toJson, loop('_Node.children -> _Other.owner'));
    expect(child.toJson, loop('_Other.owner -> _Node.children'));
    expect(
      () => jsonEncode({'data': parent}),
      throwsA(
        isA<JsonUnsupportedObjectError>().having(
          (e) => '${e.cause}',
          'cause',
          contains('_Other.owner'),
        ),
      ),
    );
  });

  test('a model that holds itself', () {
    final self = node(1);
    self.setRelation('parent', self);
    expect(self.toJson, loop('_Node.parent'));
  });

  test('a loop below other models names the loop alone', () {
    final self = node(1);
    self.setRelation('parent', self);
    final top = other(2)..setRelation('owner', self);
    expect(
      top.toJson,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          allOf(contains('_Node.parent'), isNot(contains('_Other'))),
        ),
      ),
    );
  });

  test('an accessor that gives the owner back', () {
    final parent = node(1);
    final child = other(2)
      ..setRelation('owner', parent)
      ..makeHidden(['owner'])
      ..append(['back']);
    parent.setRelation('child', child);
    expect(parent.toJson, loop('_Node.child -> _Other.back'));
  });

  test('the way out: one side is hidden, and models are written again after '
      'a loop', () {
    final parent = node(1);
    final child = other(2)..setRelation('owner', parent);
    parent.setRelation('child', child);
    expect(parent.toJson, throwsStateError);
    child.makeHidden(['owner']);
    expect(parent.toJson(), {
      'id': 1,
      'child': {'id': 2},
    });
  });

  test('a model that several hold, and a chain of 500, are no loop', () {
    final shared = node(0);
    final list = [
      for (var i = 0; i < 200; i++) other(i)..setRelation('owner', shared),
    ];
    final top = node(1)..setRelation('all', ModelCollection<_Other>(list));
    expect((top.toJson()['all']! as List<Object?>), hasLength(200));

    var chain = node(500)..setRelation('all', ModelCollection<_Other>(list));
    for (var i = 499; i > 0; i--) {
      chain = node(i)..setRelation('parent', chain);
    }
    Object? at = chain.toJson();
    for (var i = 1; i < 500; i++) {
      at = (at! as Map<String, Object?>)['parent'];
    }
    expect((at! as Map<String, Object?>)['id'], 500);
  });
}
