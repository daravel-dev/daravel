import 'dart:io';

import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

import '../../bootstrap/app.dart';

/// What the Chirper benchmark's k6 preflight and checks read.
final db = refreshDatabase(
  () => createApp(basePath: Directory.current.path, env: testEnv()),
);

void main() {
  db.test('the feed is 50 chirps with authors, newest first', () async {
    (await db.client.get('/api/v1/chirps'))
        .assertOk()
        .assertJsonCount(50, 'data')
        .assertJsonPath('current_page', 1)
        .assertJsonPath('total', 200)
        .assertJsonPath('per_page', 50)
        .assertJsonPath('data.0.id', 200)
        .assertJsonPath('data.0.author.id', 10)
        .assertJsonPath('data.0.author.username', 'author10');
  });

  db.test('the second page links back to the first', () async {
    final response = (await db.client.get('/api/v1/chirps?page=2'))
        .assertOk()
        .assertJsonCount(50, 'data')
        .assertJsonPath('current_page', 2)
        .assertJsonPath('data.0.id', 150);
    final body = response.json! as Map<String, Object?>;
    expect(body['next_page_url'], endsWith('/api/v1/chirps?page=3'));
    expect(body['prev_page_url'], endsWith('/api/v1/chirps?page=1'));
  });

  db.test('one chirp, bound by route model binding', () async {
    (await db.client.get('/api/v1/chirps/7'))
        .assertOk()
        .assertJsonPath('id', 7)
        .assertJsonPath('text', 'Chirp 7')
        .assertJsonPath('author.id', 7);
    (await db.client.get('/api/v1/chirps/201')).assertNotFound();
  });
}
