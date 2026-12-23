import 'dart:convert';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// A captured response whose body is [body] encoded as JSON.
TestResponse respond(Object? body) => TestResponse(
  status: 200,
  headers: Headers({'content-type': 'application/json'}),
  bodyBytes: utf8.encode(jsonEncode(body)),
  request: Request.fake(),
);

Matcher failsWith(String fragment) => throwsA(
  isA<TestFailure>().having((e) => e.message, 'message', contains(fragment)),
);

Matcher get fails => throwsA(isA<TestFailure>());

final Map<String, Object?> post = {
  'data': {
    'id': 1,
    'title': 'Hello',
    'deleted_at': null,
    'tags': ['a', 'b'],
    'author': null,
    'meta': <String, Object?>{},
  },
  'items': [
    {'id': 1},
    {'id': 2},
  ],
};

void main() {
  group('assertJsonPathExists', () {
    final response = respond(post);

    test('passes for a present value, also a null one', () {
      response
          .assertJsonPathExists('data.id')
          .assertJsonPathExists('data.deleted_at')
          .assertJsonPathExists('data.tags.1')
          .assertJsonPathExists('items.0.id');
    });

    test('fails for a missing key, naming it and the keys there', () {
      expect(
        () => response.assertJsonPathExists('data.removed_at'),
        failsWith(
          'JSON path [data.removed_at] is missing: key [removed_at] is '
          'missing at [data] (keys there: id, title, deleted_at, tags, '
          'author, meta)',
        ),
      );
      expect(
        () => response.assertJsonPathExists('nope'),
        failsWith('key [nope] is missing at [\$] (keys there: data, items)'),
      );
      expect(
        () => response.assertJsonPathExists('data.meta.x'),
        failsWith('key [x] is missing at [data.meta] (an empty object)'),
      );
    });

    test('fails for an index out of range, with the list length', () {
      expect(
        () => response.assertJsonPathExists('data.tags.2'),
        failsWith('index [2] is out of range at [data.tags] (list length 2)'),
      );
      expect(
        () => response.assertJsonPathExists('items.-1.id'),
        failsWith('index [-1] is out of range at [items] (list length 2)'),
      );
    });

    test('fails for a segment that is not an index of a list', () {
      expect(
        () => response.assertJsonPathExists('items.first'),
        failsWith('[first] is not a list index at [items] (list length 2)'),
      );
    });

    test('fails for a segment under a value that is not a container', () {
      expect(
        () => response.assertJsonPathExists('data.title.length'),
        failsWith(
          '[length] cannot be read at [data.title]: it is a string, not an '
          'object or a list',
        ),
      );
      expect(
        () => response.assertJsonPathExists('data.author.name'),
        failsWith(
          '[name] cannot be read at [data.author]: it is null, not an '
          'object or a list',
        ),
      );
      expect(
        () => response.assertJsonPathExists('data.id.x'),
        failsWith('it is a number, not'),
      );
      expect(
        () => respond(true).assertJsonPathExists('x'),
        failsWith('[x] cannot be read at [\$]: it is a boolean, not'),
      );
    });

    test('names at most 20 keys', () {
      final wide = {for (var i = 0; i < 23; i++) 'k$i': i};
      expect(
        () => respond(wide).assertJsonPathExists('zz'),
        failsWith('k18, k19, and 3 more)'),
      );
      expect(
        () =>
            respond({for (var i = 0; i < 20; i++) 'k$i': i})
                .assertJsonPathExists('zz'),
        failsWith('k18, k19)'),
      );
    });

    test('quotes the body', () {
      expect(
        () => response.assertJsonPathExists('data.removed_at'),
        failsWith('\nBody: ${jsonEncode(post)}'),
      );
    });
  });

  group('assertJsonMissingPath', () {
    final response = respond(post);

    test('passes for every way a path can be missing', () {
      response
          .assertJsonMissingPath('data.removed_at')
          .assertJsonMissingPath('data.tags.2')
          .assertJsonMissingPath('items.first')
          .assertJsonMissingPath('data.title.length')
          .assertJsonMissingPath('data.author.name');
    });

    test('fails for a present null, saying what it found', () {
      expect(
        () => response.assertJsonMissingPath('data.deleted_at'),
        failsWith('Unexpected JSON at [data.deleted_at]: found null.'),
      );
      expect(
        () => response.assertJsonMissingPath('data.tags'),
        failsWith('Unexpected JSON at [data.tags]: found ["a","b"].'),
      );
      expect(
        () => respond({'long': 'x' * 300}).assertJsonMissingPath('long'),
        failsWith('found "${'x' * 199}....\nBody:'),
      );
    });
  });

  group('assertJsonPath', () {
    final response = respond(post);

    test('compares the value at the path', () {
      response
          .assertJsonPath('data.title', 'Hello')
          .assertJsonPath('data.tags', ['a', 'b'])
          .assertJsonPath('items.1.id', 2)
          .assertJsonPath('data.deleted_at', null);
      expect(() => response.assertJsonPath('data.title', 'Bye'), fails);
    });

    test('passes for null when the path is missing, as Laravel', () {
      response
          .assertJsonPath('data.removed_at', null)
          .assertJsonPath('data.tags.9', null)
          .assertJsonPath('data.author.name', null)
          .assertJsonPath('data.removed_at', isNull);
    });

    test('fails for a missing path naming the segment', () {
      expect(
        () => response.assertJsonPath('data.removed_at', 'x'),
        failsWith(
          'JSON path [data.removed_at] is missing: key [removed_at] is '
          'missing at [data] (keys there:',
        ),
      );
      expect(
        () => response.assertJsonPath('data.removed_at', 'x'),
        failsWith("author, meta).\nExpected: 'x'\nBody:"),
      );
      expect(
        () => response.assertJsonPath('data.tags.5', 'c'),
        failsWith('index [5] is out of range at [data.tags] (list length 2)'),
      );
      expect(
        () => response.assertJsonPath('data.removed_at', isNotNull),
        failsWith('Expected: not null'),
      );
    });
  });

  group('assertJsonCount', () {
    final response = respond(post);

    test('counts the collection at the path', () {
      response.assertJsonCount(2, 'items').assertJsonCount(6, 'data');
    });

    test('a missing path names the segment', () {
      expect(
        () => response.assertJsonCount(1, 'data.comments'),
        failsWith(
          'JSON path [data.comments] is missing: key [comments] is missing '
          'at [data]',
        ),
      );
      expect(
        () => response.assertJsonCount(1, 'data.title'),
        failsWith('JSON at [data.title] is not a collection.'),
      );
    });
  });

  group('assertJsonStructure', () {
    final response = respond(post);

    test('a missing path names the segment', () {
      expect(
        () => response.assertJsonStructure(['id'], 'data.comments'),
        failsWith(
          'JSON structure mismatch: JSON path [data.comments] is missing: '
          'key [comments] is missing at [data]',
        ),
      );
    });

    test('an empty structure needs its path too', () {
      for (final empty in const <Object>[<Object?>[], <String, Object?>{}]) {
        expect(
          () => response.assertJsonStructure(empty, 'data.comments'),
          failsWith(
            'JSON structure mismatch: JSON path [data.comments] is missing: '
            'key [comments] is missing at [data]',
          ),
        );
        response.assertJsonStructure(empty, 'data').assertJsonStructure(empty);
      }
    });
  });

  test('a strict null check, as the testing guide shows it', () {
    final response = respond({
      'data': {'id': 1, 'deleted_at': null},
    });
    // #region json-paths
    response
        .assertJsonPathExists('data.deleted_at') // present, even when null
        .assertJsonPath('data.deleted_at', null)
        .assertJsonMissingPath('data.password'); // absent
    // #endregion json-paths
    expect(
      () => respond({
        'data': {'id': 1},
      }).assertJsonPathExists('data.deleted_at'),
      failsWith('key [deleted_at] is missing at [data] (keys there: id)'),
    );
  });
}
