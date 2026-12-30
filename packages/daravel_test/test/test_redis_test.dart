import 'dart:convert';
import 'dart:io';

import 'package:daravel_test/daravel_test.dart';
import 'package:test/test.dart';

/// What `RedisStore` sends and gets back is tested in daravel_redis.
void main() {
  test('SET with XX writes a key that is there, and no other', () async {
    final redis = await TestRedis.start();
    final url = Uri.parse(redis.url);
    final socket = await Socket.connect(url.host, url.port);
    addTearDown(socket.destroy);
    // `Cache.replace` sends XX.
    for (final command in [
      'SET key first XX',
      'GET key',
      'SET key second',
      'SET key third XX',
      'GET key',
    ]) {
      final words = command.split(' ');
      socket.write(
        '*${words.length}\r\n'
        '${words.map((w) => '\$${w.length}\r\n$w\r\n').join()}',
      );
    }
    final answers = <String>[];
    await for (final line
        in socket
            .cast<List<int>>()
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .timeout(const Duration(seconds: 5))) {
      answers.add(line);
      if (line == 'third' || line == 'first') {
        break;
      }
    }
    expect(answers, [r'$-1', r'$-1', '+OK', '+OK', r'$5', 'third']);
  });
}
