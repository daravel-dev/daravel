import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel/src/database/column_rows.dart';
import 'package:daravel/src/database/result_buffer.dart';
import 'package:test/test.dart';

import '../support/wire_rows.dart';

final class Note extends Model {
  Note();

  static ModelDefinition<Note> definition = make();

  static ModelDefinition<Note> make() => ModelDefinition<Note>(
    table: 'notes',
    factory: Note.new,
    guarded: const [],
    casts: {'done': Cast.boolean},
    hidden: ['secret'],
    accessors: {
      'broken': (_) => throw const FormatException('not yours'),
      'fine': (_) => 1,
    },
  );

  @override
  ModelDefinition<Note> get modelDefinition => definition;
}

/// Counts what it is hydrated from.
final class Watched extends Note {
  static final ModelDefinition<Watched> watched = ModelDefinition<Watched>(
    table: 'notes',
    factory: Watched.new,
  );

  Map<String, Object?>? row;

  @override
  void hydrateFrom(Map<String, Object?> row, {DatabaseManager? db}) {
    this.row = row;
    super.hydrateFrom({...row, 'added': true}, db: db);
  }
}

String body(Object? value) => switch (value) {
  final Response response => utf8.decode((response.body as BytesBody).bytes),
  _ => body(Response.json(value)),
};

void main() {
  List<Note> notes([int count = 2]) => Note.definition.hydrateAll(
    ColumnRows(
      ['id', 'text', 'done', 'secret'],
      [
        for (var i = 1; i <= count; i++) [i, 'note $i', i % 2, 's'],
      ],
    ),
  );

  setUp(() => Note.definition = Note.make());

  group('a row under shared columns', () {
    RowMap row() => RowMap(ColumnTable(['a', 'b']), const [1, null]);

    test('is the map a select gives', () {
      final map = {'a': 1, 'b': null};
      expect(row(), map);
      expect(row().keys, ['a', 'b']);
      expect(row().values, [1, null]);
      expect(
        [for (final e in row().entries) (e.key, e.value)],
        [('a', 1), ('b', null)],
      );
      expect(row().containsKey('b'), isTrue);
      expect(row().containsKey('c'), isFalse);
      expect(row()['c'], isNull);
      expect(row().length, 2);
      expect({...row()}, map);
      expect(jsonEncode(row()), jsonEncode(map));
    });

    test('becomes a map of its own by a write', () {
      final table = ColumnTable(['a', 'b']);
      final cells = <Object?>[1, 2];
      final written = RowMap(table, cells);
      final other = RowMap(table, cells);
      written['c'] = 3;
      written['a'] = 9;
      expect(written.remove('b'), 2);
      expect(written, {'a': 9, 'c': 3});
      expect(written.keys, ['a', 'c']);
      expect(other, {'a': 1, 'b': 2});
      expect(cells, [1, 2]);
      expect(other.remove('none'), isNull);
      expect(other.columns, same(table));
      other.clear();
      expect(other, isEmpty);
    });
  });

  group('models of rows read by position', () {
    test('are written to one by one', () {
      final [first, second] = notes();
      first.setAttr('text', 'changed');
      expect(first.getDirty(), {'text': 'changed'});
      expect(first.original['text'], 'note 1');
      expect(second.getAttr<String>('text'), 'note 2');
      expect(second.isDirty(), isFalse);
      expect(second.attributes.keys, ['id', 'text', 'done', 'secret']);
      expect(body([first, second]), contains('"text":"changed"'));
    });

    test('keep the columns of a pivot apart', () {
      final [note] = Note.definition.hydrateAll(
        ColumnRows(
          ['id', 'pivot_role'],
          [
            [1, 'owner'],
          ],
        ),
      );
      expect(note.pivot, {'role': 'owner'});
      expect(note.attributes, {'id': 1});
      expect(body(note), '{"id":1,"pivot":{"role":"owner"}}');
    });

    test('go through a hydrateFrom of their own', () {
      final [watched] = Watched.watched.hydrateAll(
        ColumnRows(
          ['id'],
          [
            [7],
          ],
        ),
      );
      expect(watched.row, {'id': 7});
      expect(watched.attributes, {'id': 7, 'added': true});
    });

    test(
      'can be sent to another isolate, also after they were written',
      () async {
        final sent = notes();
        final here = body(sent);
        expect(await Isolate.run(() => body(sent)), here);
      },
    );
  });

  group('models of a reply as it came', () {
    ResultBuffer reply(int seed, {int rows = 3}) => wireRows(Random(seed), [
      'id',
      'text',
      'done',
      'secret',
      'created_at',
      'data',
    ], rows);

    test('are as those of its maps, read and written', () {
      for (var seed = 0; seed < 2000; seed++) {
        final random = Random(seed);
        final wire = reply(seed);
        final models = Note.definition.hydrateAll(wire);
        for (final (i, model) in models.indexed) {
          final row = wire[i];
          final other = Note.definition.hydrate(row);
          final name = row.keys.elementAt(random.nextInt(row.length));
          // In any order: a cell alone first, or the whole row.
          if (random.nextBool()) {
            expect('${model.attributes[name]}', '${other.attributes[name]}');
          }
          expect(model.attributes.keys, other.attributes.keys);
          expect('${model.attributes}', '${other.attributes}');
          expect(model.isDirty(), isFalse);
          model.setAttr(name, 'x');
          other.setAttr(name, 'x');
          expect('${model.getDirty()}', '${other.getDirty()}');
          expect('${model.original}', '$row');
          expect('${wire[i]}', '$row');
        }
      }
    });

    test('give the same list each time, so an edit in place is seen', () {
      final wire = ResultBuffer(
        ColumnTable([
          'id',
          'data',
        ], Uint8List.fromList([CellKind.int64Le, CellKind.boxed])),
        1,
        Uint8List(8)..[0] = 5,
        Int32List.fromList([0, 8, 0, 0]),
        boxed: [
          <Object?>[1, 2],
        ],
      );
      final note = Note.definition.hydrateAll(wire).single;
      (note.attributes['data']! as List<Object?>).add(3);
      final plain = Note.definition.hydrate({
        'id': 5,
        'data': <Object?>[1, 2],
      });
      (plain.attributes['data']! as List<Object?>).add(3);
      expect(note.getDirty(), plain.getDirty());
      expect(body(note), body(plain));
    });

    test('can be sent to another isolate, read before or not', () async {
      for (final seed in [1, 2, 3, 4]) {
        final sent = Note.definition.hydrateAll(reply(seed));
        if (seed.isEven) {
          sent.first.attributes['text'];
        }
        final here = body(sent);
        expect(await Isolate.run(() => body(sent)), here);
        expect(
          await Isolate.run(() => '${[for (final n in sent) n.attributes]}'),
          '${[for (final n in sent) n.attributes]}',
        );
      }
    });

    test('keep the columns of a pivot apart', () {
      final wire = wireRows(Random(3), ['id', 'pivot_role'], 2);
      final notes = Note.definition.hydrateAll(wire);
      expect(notes.first.attributes.keys, ['id']);
      expect(notes.first.pivot!.keys, ['role']);
    });
  });

  group('the JSON of a model', () {
    test('follows a definition that changes after the first answer', () {
      final [note] = notes(1);
      expect(body(note), '{"id":1,"text":"note 1","done":true}');
      Note.definition.casts['done'] = Cast.integer;
      expect(body(note), '{"id":1,"text":"note 1","done":1}');
      Note.definition.hidden
        ..clear()
        ..add('text');
      expect(body(note), '{"id":1,"done":1,"secret":"s"}');
    });

    test('fails with the error of the application', () {
      final note = notes(1).single..append(['broken']);
      final request = Request.fake();
      expect(() => note.toResponse(request), throwsA(isA<FormatException>()));
      expect(
        () => Response.json(note),
        throwsA(
          isA<JsonUnsupportedObjectError>().having(
            (error) => error.cause,
            'cause',
            isA<FormatException>(),
          ),
        ),
      );
      // The next answer is not touched by it.
      expect(
        body((notes(1).single..append(['fine'])).toResponse(request)),
        '{"id":1,"text":"note 1","done":true,"fine":1}',
      );
    });

    test('answers with the headers of Response.json', () {
      final note = notes(1).single;
      final direct = note.toResponse(Request.fake());
      final json = Response.json(note.toJson());
      expect(direct.status, json.status);
      expect(direct.headers['content-type'], json.headers['content-type']);
      expect(body(direct), body(json));
    });
  });

  test('the page URLs of a paginator are those of url()', () {
    for (final query in <Map<String, String>>[
      {},
      {'q': 'a b/é&=', 'z': ''},
      {'page': '4', 'after': 'x'},
      {'before': 'x', 'page': '4', 'after': 'y'},
    ]) {
      for (final path in ['/', 'http://x.test/a', '/a?b=1', '/a/']) {
        for (final pageName in ['page', 'p[n]', 'séite']) {
          final page = LengthAwarePaginator<int>(
            items: const [1],
            total: 200,
            perPage: 10,
            currentPage: 7,
            path: path,
            pageName: pageName,
            query: query,
          );
          final json = page.toJson();
          expect(json['first_page_url'], page.url(1));
          expect(json['last_page_url'], page.url(20));
          expect(json['next_page_url'], page.nextPageUrl);
          expect(json['prev_page_url'], page.previousPageUrl);
          expect(json['links'], page.links);
          final links = page.links;
          expect(links.first['url'], page.url(6));
          expect(links.last['url'], page.url(8));
          for (final link in links.sublist(1, links.length - 1)) {
            final number = int.tryParse('${link['label']}');
            expect(link['url'], number == null ? isNull : page.url(number));
          }
        }
      }
    }
  });
}
