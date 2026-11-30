@Tags(['conformance'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import 'conformance_app.dart';
import 'pagination_edges_support.dart';

const _fixtures = 'test/conformance/fixtures';
const _generator = '../../tool/conformance/laravel_pagination_edges.php';

/// What the paginators make of a page number, a page size and a cursor out
/// of the ordinary, against Laravel: each row of the golden is a paginator
/// call, the request it reads and the rows the database answers with, then
/// the statements Laravel ran with the MySQL, PostgreSQL and SQLite
/// grammars and its paginator's `toArray()` (or what it threw). See
/// [EdgeCase] for the row.
///
/// The golden is `fixtures/laravel_pagination_edges.json`, written by
/// `tool/conformance/laravel_pagination_edges.php` with a real Laravel
/// 13.44.1. Until that file is recorded, the test reads
/// `laravel_pagination_edges.expected-from-source.json` instead: the same
/// rows with the answers expected from reading the source at that tag.
/// The names of the tests say which of the two was read.
///
/// Daravel runs each row through a route, with a database that records the
/// statements and answers with the same rows. A row either equals Laravel's
/// (the statements in the common form of [daravelForm] and [laravelForm],
/// the page key for key) or is one of [knownDifferences], where Daravel
/// answers differently by design and its answer is pinned in
/// `fixtures/daravel_pagination_edges.json`.
void main() {
  final measured = File('$_fixtures/laravel_pagination_edges.json');
  final golden = jsonDecode(
    (measured.existsSync()
            ? measured
            : File(
                '$_fixtures/laravel_pagination_edges.expected-from-source.json',
              ))
        .readAsStringSync(),
  ) as Map<String, Object?>;
  final source = measured.existsSync()
      ? 'measured with Laravel ${golden['laravel']}'
      : 'expected from the source of Laravel ${golden['laravel']}, not '
            'measured';
  final rows = [
    for (final row in golden['rows']! as List<Object?>)
      EdgeCase(row! as List<Object?>),
  ];
  final pinned = jsonDecode(
    File('$_fixtures/daravel_pagination_edges.json').readAsStringSync(),
  ) as Map<String, Object?>;

  group('the golden ($source)', () {
    test('is of Laravel 13, with every row', () {
      expect(golden['laravel'], startsWith('13.'));
      expect(rows, hasLength(109));
      expect({for (final row in rows) row.id}, hasLength(rows.length));
    });

    test('holds the cases of the generator, in order', () {
      final cases = [
        for (final line in File(_generator).readAsLinesSync())
          if (RegExp(r"^    '(\[.*\])',$").firstMatch(line) case final match?)
            jsonDecode(match.group(1)!) as List<Object?>,
      ];
      expect(
        [
          for (final row in golden['rows']! as List<Object?>)
            jsonEncode((row! as List<Object?>).sublist(0, 8)),
        ],
        [for (final written in cases) jsonEncode(written)],
      );
    });

    test('the known differences are rows of it, each with a pinned '
        'answer', () {
      expect(
        knownDifferences.keys.toSet().difference({
          for (final row in rows) row.id,
        }),
        isEmpty,
      );
      expect(pinned.keys.toSet(), knownDifferences.keys.toSet());
    });
  });

  for (final grammar in edgeGrammars.keys) {
    group('$grammar ($source)', () {
      late EdgeApp app;

      setUpAll(() async => app = await EdgeApp.boot(grammar));
      tearDownAll(() => app.close());

      test('a row is a page with Laravel\'s statements and JSON, or a '
          'known difference with its pinned answer', () async {
        final different = <String>[];
        var same = 0;
        for (final row in rows) {
          final (statements, status, body) = await app.run(row);
          final daravel = jsonEncode({
            'sql': [
              for (final (sql, bindings) in statements) [sql, bindings],
            ],
            'page': body,
          });
          final laravel = jsonEncode({
            'sql': [
              for (final (sql, bindings) in row.laravelStatements(grammar))
                [sql, bindings],
            ],
            'page': row.outcome['page'],
          });
          if (status != 200) {
            different.add('${row.id}: status $status, $body');
          } else if (!knownDifferences.containsKey(row.id)) {
            if (daravel == laravel) {
              same++;
            } else {
              different.add(
                '${row.id}:\n  Laravel ${row.outcome.containsKey('error') ? jsonEncode(row.outcome) : laravel}\n'
                '  Daravel $daravel',
              );
            }
          } else {
            final answer = jsonEncode({
              'sql': [
                for (final (sql, bindings) in app.driver.statements)
                  [sql, bindings],
              ],
              'page': body,
            });
            final entry = pinned[row.id]! as Map<String, Object?>;
            final expected = jsonEncode({
              'sql': (entry['sql']! as Map<String, Object?>)[grammar],
              'page': entry['page'],
            });
            if (answer != expected) {
              different.add(
                '${row.id} (a known difference):\n  pinned  $expected\n'
                '  Daravel $answer',
              );
            } else if (daravel == laravel) {
              different.add(
                '${row.id} is listed as a known difference, but Daravel '
                'answers as Laravel does: $daravel',
              );
            }
          }
        }
        expect(
          different,
          isEmpty,
          reason:
              '${different.length} of ${rows.length} rows differ:\n'
              '${different.join('\n')}',
        );
        expect(same, rows.length - knownDifferences.length);
      });
    });
  }

  group('over HTTP, with a database', () {
    late Application app;
    late TestClient client;

    setUp(() async {
      (app, client) = await bootConformanceApp();
      await seedPosts(app, 5);
    });
    tearDown(() => app.shutdown());

    String cursor(String json) =>
        base64Url.encode(utf8.encode(json)).replaceAll('=', '');
    List<Object?> ids(TestResponse response) => [
      for (final post in response.jsonMap['data']! as List<Object?>)
        (post! as Map<String, Object?>)['id'],
    ];

    test('every page number is answered 200: a page, page 1, or an empty '
        'page', () async {
      const pages = <String, (int, List<int>)>{
        '1': (1, [1, 2]),
        '2': (2, [3, 4]),
        '3': (3, [5]),
        '0': (1, [1, 2]),
        '-1': (1, [1, 2]),
        'abc': (1, [1, 2]),
        '1.5': (1, [1, 2]),
        '': (1, [1, 2]),
        '4': (4, []),
        '1000000': (1000000, []),
        '2305843009213693953': (2305843009213693953, []),
        '9223372036854775807': (9223372036854775807, []),
        '9223372036854775808': (1, [1, 2]),
        '123456789012345678901234567890': (1, [1, 2]),
      };
      for (final MapEntry(key: page, value: (current, expected))
          in pages.entries) {
        for (final route in ['/api/posts', '/api/posts/simple']) {
          final response = await client.get('$route?page=$page');
          expect(response.status, 200, reason: '$route?page=$page');
          expect(
            response.jsonMap['current_page'],
            current,
            reason: '$route?page=$page',
          );
          expect(ids(response), expected, reason: '$route?page=$page');
        }
        final counted = (await client.get('/api/posts?page=$page')).jsonMap;
        expect(counted['total'], 5, reason: 'page=$page');
        expect(counted['last_page'], 3, reason: 'page=$page');
        expect(counted['per_page'], 2, reason: 'page=$page');
      }
    });

    test('every cursor is answered 200: its page, or the first '
        'page', () async {
      final cursors = <String, List<int>>{
        cursor('{"id":2,"_pointsToNextItems":true}'): [3, 4],
        cursor('{"id":4,"_pointsToNextItems":true}'): [5],
        cursor('{"id":5,"_pointsToNextItems":false}'): [3, 4],
        cursor('{"id":5,"_pointsToNextItems":true}'): [],
        cursor('{"id":2,"extra":[1],"_pointsToNextItems":true}'): [3, 4],
        cursor('{"id":2.5,"_pointsToNextItems":true}'): [3, 4],
        // Every id follows NULL.
        cursor('{"id":null,"_pointsToNextItems":true}'): [1, 2],
        cursor('{"id":null,"_pointsToNextItems":false}'): [],
        // No cursor: the first page.
        '': [1, 2],
        '!!!': [1, 2],
        cursor('not json'): [1, 2],
        cursor('[1,2]'): [1, 2],
        cursor('5'): [1, 2],
        cursor('{"id":2}'): [1, 2],
        cursor('{"other":2,"_pointsToNextItems":true}'): [1, 2],
        cursor('{"id":[2],"_pointsToNextItems":true}'): [1, 2],
        cursor('{"id":{"a":2},"_pointsToNextItems":true}'): [1, 2],
        cursor('{"id":1e999,"_pointsToNextItems":true}'): [1, 2],
      };
      for (final MapEntry(key: value, value: expected) in cursors.entries) {
        for (final route in [
          '/api/posts/cursor',
          '/api/posts/resource/cursor',
        ]) {
          final response = await client.get('$route?cursor=$value');
          expect(response.status, 200, reason: '$route?cursor=$value');
          expect(ids(response), expected, reason: '$route?cursor=$value');
        }
      }
    });
  });
}
