import 'dart:convert';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/conformance.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

final class CreatePosts extends Migration {
  const CreatePosts();
  @override
  String get name => '2026_01_01_000000_create_posts';
  @override
  Future<void> up(SchemaBuilder schema) => schema.create('posts', (t) {
    t.id();
    t.string('title');
  });
  @override
  Future<void> down(SchemaBuilder schema) => schema.dropIfExists('posts');
}

/// The `COMPAT_LARAVEL_VERSION` values the framework accepts.
const List<int> versions = [8, 9, 10, 11, 12, 13];

/// 29 posts of 2 per page: 15 pages, so the first, a middle and the last
/// page have `...` separators, and page 99 is an empty page past the end.
const List<String> pages = ['1', '8', '15', '99'];

/// Boots an application whose `.env.testing` sets
/// `COMPAT_LARAVEL_VERSION=[version]`, with 29 posts behind `/api/posts`.
Future<TestClient> boot(int version) async {
  final base = Directory.systemTemp.createTempSync('daravel_paginator');
  File(p.join(base.path, '.env.testing'))
      .writeAsStringSync('COMPAT_LARAVEL_VERSION=$version\n');
  final app = Application.configure(basePath: base.path)
      .withEnv(testEnv())
      .withLogLevel(LogLevel.critical)
      .withMigrations(const [CreatePosts()])
      .withRouting(
        api: (r) => r.get(
          '/posts',
          (_) async =>
              (await DB.table('posts').orderBy('id').paginate(perPage: 2))
                  .withQueryString(),
        ),
      )
      .create();
  await app.boot();
  addTearDown(() async {
    await app.shutdown();
    base.deleteSync(recursive: true);
  });
  await app.run(() async {
    await App.make<Migrator>().run();
    for (var i = 1; i <= 29; i++) {
      await DB.table('posts').insert({'title': 'Post $i'});
    }
  });
  return TestClient(app);
}

void main() {
  for (final version in versions) {
    group('COMPAT_LARAVEL_VERSION=$version', () {
      late TestClient client;
      setUp(() async => client = await boot(version));

      test('the matcher follows the application', () async {
        for (final page in pages) {
          final res = await client.get('/api/posts?page=$page&sort=x');
          res.assertOk();
          final links = res.jsonMap['links']! as List<Object?>;
          // The shape the paginator writes for this version.
          expect((links.first! as Map<String, Object?>).keys, [
            'url',
            'label',
            if (version >= 12) 'page',
            'active',
          ]);
          expect(
            res.json,
            isLaravelLengthAwarePaginator(),
            reason: 'page $page',
          );
        }
      });

      test(
        'laravelCompat: matches this version\'s shape, not the other',
        () async {
          for (final page in pages) {
            final body = (await client.get('/api/posts?page=$page&sort=x'))
                .json;
            for (final other in versions) {
              expect(
                body,
                (other >= 12) == (version >= 12)
                    ? isLaravelLengthAwarePaginator(laravelCompat: other)
                    : isNot(
                        isLaravelLengthAwarePaginator(laravelCompat: other),
                      ),
                reason: 'page $page against Laravel $other',
              );
            }
          }
        },
      );
    });
  }

  group('a body that is not the paginator\'s fails', () {
    /// Each change made to a body the paginator wrote.
    final changes = <String, void Function(Map<String, Object?> body)>{
      'a link without active': (body) => link(body, 2).remove('active'),
      'the current page not active': (body) => link(body, 7)['active'] = false,
      'another page active': (body) => link(body, 2)['active'] = true,
      'a page label off': (body) => link(body, 4)['label'] = '99',
      'a separator with a url': (body) => link(body, 3)['url'] = 'x',
      'a separator with a page': (body) => link(body, 3)['page'] = 3,
      'link keys in another order': (body) {
        final active = link(body, 1).remove('active');
        link(body, 1)
          ..remove('url')
          ..['active'] = active
          ..['url'] = null;
      },
      'a previous link to another url': (body) => link(body, 0)['url'] = 'x',
      'a next link to another url': (body) => link(body, 14)['url'] = 'x',
      'a link to page 1 with another url': (body) => link(body, 1)['url'] = 'x',
      'a link to the last page with another url': (body) =>
          link(body, 13)['url'] = 'x',
      'a missing link': (body) => (body['links']! as List<Object?>).removeAt(5),
      'from off by one': (body) => body['from'] = 16,
      'to off by one': (body) => body['to'] = 15,
      'last_page off by one': (body) => body['last_page'] = 16,
      'no prev_page_url on page 8': (body) => body['prev_page_url'] = null,
      'no next_page_url on page 8': (body) => body['next_page_url'] = null,
      'the link to page 6 with the url of page 7': (body) =>
          link(body, 5)['url'] = link(body, 6)['url'],
      'the previous urls of page 8 to page 9': (body) {
        body['prev_page_url'] = body['next_page_url'];
        link(body, 0)['url'] = body['next_page_url'];
      },
      'the next urls of page 8 to page 7': (body) {
        body['next_page_url'] = body['prev_page_url'];
        link(body, 14)['url'] = body['prev_page_url'];
      },
      'no previous url at all on page 8': (body) {
        body['prev_page_url'] = null;
        link(body, 0)['url'] = null;
      },
      'no next url at all on page 8': (body) {
        body['next_page_url'] = null;
        link(body, 14)['url'] = null;
      },
      'a total that is not a number': (body) => body['total'] = '29',
      'the keys in another order': (body) {
        final total = body.remove('total');
        body.remove('current_page');
        body['total'] = total;
        body['current_page'] = 8;
      },
    };

    for (final version in [10, 12]) {
      test('Laravel $version', () async {
        final client = await boot(version);
        final body = (await client.get('/api/posts?page=8')).jsonMap;
        expect(body, isLaravelLengthAwarePaginator());
        changes.forEach((name, change) {
          final changed = jsonDecode(jsonEncode(body)) as Map<String, Object?>;
          change(changed);
          expect(changed, isNot(isLaravelLengthAwarePaginator()), reason: name);
        });
        if (version >= 12) {
          final changed = jsonDecode(jsonEncode(body)) as Map<String, Object?>;
          link(changed, 4)['page'] = 99;
          expect(changed, isNot(isLaravelLengthAwarePaginator()));
          link(changed, 4)['page'] = 5;
          expect(changed, isLaravelLengthAwarePaginator());
          link(changed, 0)['page'] = null;
          expect(changed, isNot(isLaravelLengthAwarePaginator()));
        }
      });
    }
  });

  test('a mismatch names the version and the link', () async {
    final client = await boot(10);
    final body = (await client.get('/api/posts')).json;
    expect(
      () => expect(body, isLaravelLengthAwarePaginator(laravelCompat: 12)),
      throwsA(
        isA<TestFailure>().having(
          (e) => e.message,
          'message',
          allOf(
            contains('Expected: a Laravel 12 LengthAwarePaginator body'),
            contains(
              'has link 0 with the keys [url, label, active]: Laravel 12 '
              'writes [url, label, page, active]',
            ),
          ),
        ),
      ),
    );
  });

  test('outside an application the matcher reads Laravel 12', () {
    final body = jsonDecode(
      jsonEncode(
        LengthAwarePaginator<int>(
          items: const [1, 2],
          total: 29,
          perPage: 2,
          currentPage: 8,
          path: 'http://localhost/posts',
        ).toJson(),
      ),
    );
    expect(link(body as Map<String, Object?>, 0).keys, contains('page'));
    expect(body, isLaravelLengthAwarePaginator());
    expect(body, isNot(isLaravelLengthAwarePaginator(laravelCompat: 11)));
  });

  test('laravelCompat: is 8 to 13', () {
    expect(
      () => isLaravelLengthAwarePaginator(laravelCompat: 7),
      throwsArgumentError,
    );
    expect(
      () => isLaravelLengthAwarePaginator(laravelCompat: 14),
      throwsArgumentError,
    );
  });
}

/// Link [index] of a paginator body.
Map<String, Object?> link(Map<String, Object?> body, int index) =>
    (body['links']! as List<Object?>)[index]! as Map<String, Object?>;
