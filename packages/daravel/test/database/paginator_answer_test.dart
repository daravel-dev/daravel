import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// A page as an answer is written without the maps of its `toJson`: the bytes
/// are those of that map.
final class Priced implements JsonSerializable {
  Priced(this.cents);

  final int cents;

  @override
  Map<String, Object?> toJson() => {'price': cents / 100, 'at': DateTime(0)};
}

final class Labels implements TranslationLines {
  @override
  String? line(String key, {String? locale, bool fallback = true}) =>
      '« "$key" »';
}

String text(Response response) =>
    utf8.decode((response.body as BytesBody).bytes);

final Request request = Request.fake(path: '/items');

/// Random pages, each held against its map; how many had an ellipsis.
int compare(int seed, {required bool paged}) {
  final random = Random(seed);
  var gaps = 0;
  for (var round = 0; round < 600; round++) {
    final perPage = random.nextInt(20);
    final total = random.nextInt(random.nextBool() ? 40 : 2000);
    final page = LengthAwarePaginator<Object?>(
      items: [
        for (var i = random.nextInt(4); i > 0; i--)
          switch (random.nextInt(6)) {
            0 => null,
            1 => {'id': i, 'name': 'é "$i"\n'},
            2 => Priced(random.nextInt(1000)),
            3 => [i, 1.5, true],
            4 => DateTime.utc(2026, 1, i),
            _ => 'item $i',
          },
      ],
      total: total,
      perPage: perPage,
      currentPage: random.nextInt(4 + total ~/ max(1, perPage)) - 1,
      path: [
        '/',
        '/items',
        'https://a.test/café?x=1',
        '/"\\\n\u{1F600}\uD800',
      ][random.nextInt(4)],
      pageName: ['page', 'p[x]'][random.nextInt(2)],
      query: [
        const <String, String>{},
        const {'q': 'a & b', 'ü': '"'},
      ][random.nextInt(2)],
      onEachSide: random.nextInt(5),
    );
    final map = page.toJson();
    expect(text(page.toResponse(request)), text(Response.json(map)));
    final links = map['links']! as List<Map<String, Object?>>;
    expect(links.first.containsKey('page'), paged);
    gaps += links.where((link) => link['label'] == '...').length;
  }
  return gaps;
}

void main() {
  test('random pages', () {
    expect(compare(38, paged: true), greaterThan(100));
  });

  test('the links as Laravel 12 has them', () {
    final page = LengthAwarePaginator<int>(
      items: [1],
      total: 20,
      perPage: 1,
      currentPage: 8,
      path: '/i',
      onEachSide: 1,
    );
    Map<String, Object?> link(int? to, {String? label, bool active = false}) =>
        {
          'url': to == null ? null : '/i?page=$to',
          'label': label ?? '$to',
          'page': to,
          'active': active,
        };
    // No `page` at all.
    const gap = {'url': null, 'label': '...', 'active': false};
    final expected = [
      link(7, label: '&laquo; Previous'),
      for (final n in [1, 2]) link(n),
      gap,
      for (final n in [7, 8, 9]) link(n, active: n == 8),
      gap,
      for (final n in [19, 20]) link(n),
      link(9, label: 'Next &raquo;'),
    ];
    final body = jsonDecode(text(page.toResponse(request))) as Map;
    expect(jsonEncode(body['links']), jsonEncode(expected));
    expect(jsonEncode(page.toJson()['links']), jsonEncode(expected));
  });

  test('labels of the application', () async {
    final container = Container()..instance<TranslationLines>(Labels());
    await container.runScoped<void>('test', (_) {
      final page = LengthAwarePaginator<int>(
        items: [1],
        total: 1,
        perPage: 1,
        currentPage: 1,
      );
      final body = text(page.toResponse(request));
      expect(body, contains(r'"label":"« \"pagination.next\" »"'));
      expect(body, text(Response.json(page.toJson())));
    });
  });

  test('links without a page before Laravel 12', () async {
    final base = Directory.systemTemp.createTempSync('daravel_page_');
    final app = Application.configure(basePath: base.path).withEnv({
      'APP_ENV': 'testing',
      'DB_DATABASE': ':memory:',
      'COMPAT_LARAVEL_VERSION': '11',
    }).create();
    await app.boot();
    addTearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });
    await app.run(() async => compare(11, paged: false));
  });

  test('an item that is no JSON fails as in a map', () {
    final page = LengthAwarePaginator<Object?>(
      items: [1, Object()],
      total: 2,
      perPage: 2,
      currentPage: 1,
    );
    String failure(Response Function() answer) {
      try {
        return text(answer());
      } on Object catch (error) {
        return '${error.runtimeType}';
      }
    }

    final direct = failure(() => page.toResponse(request));
    expect(direct, failure(() => Response.json(page.toJson())));
    expect(direct, contains('Error'));
  });
}
