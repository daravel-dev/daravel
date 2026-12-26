import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

void main() {
  // The URLs are those of Laravel 12.75 for the same requests.
  test('withQueryString() keeps every value of a list', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        .withRouting(
          web: (router) => router.get(
            '/items',
            (_) => LengthAwarePaginator<int>(
              items: const [3, 4],
              total: 6,
              perPage: 2,
              currentPage: 2,
              path: Pagination.resolvePath(),
            ).withQueryString(),
          ),
        )
        .create();
    await app.boot();
    addTearDown(app.shutdown);
    Future<String> next(String query) async =>
        (await TestClient(app).get('/items?$query')).jsonMap['next_page_url']!
            as String;

    expect(
      await next('tag[]=a%26&tag[]=b&f[x][]=1&q=%C3%BC&page=2'),
      endsWith(
        '/items?tag%5B0%5D=a%26&tag%5B1%5D=b&f%5Bx%5D%5B0%5D=1&q=%C3%BC&page=3',
      ),
    );
    expect(
      await next('tag[0]=a&q=x&page=2'),
      endsWith('/items?tag%5B0%5D=a&q=x&page=3'),
    );
  });
}
