import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class _Node extends Model {
  static final ModelDefinition<_Node> d = ModelDefinition<_Node>(
    table: 'nodes',
    factory: _Node.new,
    guarded: const [],
    accessors: {
      'upper': (model) => '${model.attributes['name']}'.toUpperCase(),
      'friend': (model) => model.relations['peer'],
    },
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

/// A model that its own loaded relations lead back to is written there with
/// its attributes and appends, without its relations. The texts are what
/// Laravel 13.42 writes for the same models.
void main() {
  _Node node(int id) => _Node()..hydrateFrom({'id': id, 'name': 'n$id'});
  _Other other(int id) => _Other()..hydrateFrom({'id': id, 'name': 'n$id'});
  ModelCollection<_Other> many(List<_Other> models) => ModelCollection(models);

  test('a parent with children that hold it', () {
    final parent = node(1);
    final a = other(2)..setRelation('owner', parent);
    final b = other(3)..setRelation('owner', parent);
    parent.setRelation('children', many([a, b]));
    expect(
      jsonEncode(parent),
      '{"id":1,"name":"n1","children":['
      '{"id":2,"name":"n2","owner":{"id":1,"name":"n1"}},'
      '{"id":3,"name":"n3","owner":{"id":1,"name":"n1"}}]}',
    );
    expect(
      jsonEncode(a),
      '{"id":2,"name":"n2","owner":{"id":1,"name":"n1","children":['
      '{"id":2,"name":"n2"},'
      '{"id":3,"name":"n3","owner":{"id":1,"name":"n1"}}]}}',
    );
    parent.append(['upper']);
    expect(
      jsonEncode(parent),
      '{"id":1,"name":"n1","upper":"N1","children":['
      '{"id":2,"name":"n2","owner":{"id":1,"name":"n1","upper":"N1"}},'
      '{"id":3,"name":"n3","owner":{"id":1,"name":"n1","upper":"N1"}}]}',
    );
  });

  test('a model that holds itself, alone and below another', () {
    final self = node(1);
    self.setRelation('parent', self);
    expect(
      jsonEncode(self),
      '{"id":1,"name":"n1","parent":{"id":1,"name":"n1"}}',
    );
    expect(
      jsonEncode(other(2)..setRelation('owner', self)),
      '{"id":2,"name":"n2","owner":'
      '{"id":1,"name":"n1","parent":{"id":1,"name":"n1"}}}',
    );
  });

  test('an append that gives the owner back', () {
    final parent = node(1);
    final child = other(2)
      ..setRelation('owner', parent)
      ..makeHidden(['owner'])
      ..append(['back']);
    parent.setRelation('child', child);
    expect(
      jsonEncode(parent),
      '{"id":1,"name":"n1","child":'
      '{"id":2,"name":"n2","back":{"id":1,"name":"n1"}}}',
    );
    expect(
      jsonEncode(child),
      '{"id":2,"name":"n2","back":{"id":1,"name":"n1","child":'
      '{"id":2,"name":"n2","back":{"id":1,"name":"n1"}}}}',
    );
  });

  test('a model held twice side by side is written whole each time', () {
    final shared = node(9)..append(['upper']);
    final top = other(5)
      ..setRelation('l', shared)
      ..setRelation('r', shared);
    expect(
      jsonEncode(top),
      '{"id":5,"name":"n5","l":{"id":9,"name":"n9","upper":"N9"},'
      '"r":{"id":9,"name":"n9","upper":"N9"}}',
    );
    shared.setRelation('top', top);
    expect(
      jsonEncode(top),
      '{"id":5,"name":"n5",'
      '"l":{"id":9,"name":"n9","upper":"N9","top":{"id":5,"name":"n5"}},'
      '"r":{"id":9,"name":"n9","upper":"N9","top":{"id":5,"name":"n5"}}}',
    );
  });

  test('hidden attributes stay hidden, and the pivot goes with the '
      'relations', () {
    final parent = node(1)..makeHidden(['name']);
    final child = other(2)
      ..setRelation('owner', parent)
      ..pivot = {'id': 7};
    parent.setRelation('children', many([child]));
    expect(
      jsonEncode(parent),
      '{"id":1,"children":'
      '[{"id":2,"name":"n2","owner":{"id":1},"pivot":{"id":7}}]}',
    );
    expect(
      jsonEncode(child),
      '{"id":2,"name":"n2","owner":{"id":1,"children":'
      '[{"id":2,"name":"n2"}]},"pivot":{"id":7}}',
    );
  });

  test('an answer of the server has the same text, also with a model on the '
      'way that writes its own JSON', () {
    final parent = node(1)..append(['upper']);
    final child = other(2)..setRelation('owner', parent);
    parent.setRelation('children', many([child]));
    final own = _Own()
      ..hydrateFrom({'id': 3})
      ..setRelation('owner', parent);
    final self = node(4);
    self.setRelation('own', _Own()..setRelation('owner', self));
    for (final value in <Object>[parent, child, own, self]) {
      final body = Response.json({'data': value}).body as BytesBody;
      expect(utf8.decode(body.bytes), jsonEncode({'data': value}));
    }
    expect(
      jsonEncode(self),
      '{"id":4,"name":"n4","own":{"own":true,"owner":{"id":4,"name":"n4"}}}',
    );
  });

  test('appends that lead to each other are an error (Laravel runs out of '
      'stack), and the next model is written as ever', () {
    final a = node(1);
    final b = node(2);
    for (final (model, peer) in [(a, b), (b, a)]) {
      model
        ..setRelation('peer', peer)
        ..makeHidden(['peer'])
        ..append(['friend']);
    }
    expect(
      a.toJson,
      throwsA(
        isA<StateError>().having(
          (e) => e.message,
          'message',
          contains('_Node'),
        ),
      ),
    );
    expect(node(3).toJson(), {'id': 3, 'name': 'n3'});
  });

  test('an error of the application in the JSON stays that error', () {
    final parent = node(1);
    parent.setRelation('parent', parent);
    parent.setRelation('bad', _Bad());
    expect(parent.toJson, throwsFormatException);
    expect(node(1).toJson(), {'id': 1, 'name': 'n1'});
  });

  test('a chain of 500 is no loop, also with one at its end', () {
    final last = node(500);
    var chain = last;
    for (var i = 499; i > 0; i--) {
      chain = node(i)..setRelation('parent', chain);
    }
    Object? end() {
      Object? at = chain.toJson();
      for (var i = 1; i < 500; i++) {
        at = (at! as Map<String, Object?>)['parent'];
      }
      return at;
    }

    expect(end(), {'id': 500, 'name': 'n500'});
    last.setRelation('self', last);
    expect(end(), {
      'id': 500,
      'name': 'n500',
      'self': {'id': 500, 'name': 'n500'},
    });
  });
}

final class _Own extends Model {
  static final ModelDefinition<_Own> d = ModelDefinition<_Own>(
    table: 'others',
    factory: _Own.new,
    guarded: const [],
  );
  @override
  ModelDefinition<_Own> get modelDefinition => d;
  @override
  Map<String, Object?> toJson() => {'own': true, ...super.toJson()};
}

final class _Bad implements JsonSerializable {
  @override
  Object? toJson() => throw const FormatException();
}
