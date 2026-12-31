import 'dart:async';

import 'package:daravel_mysql/src/wire/mysql_dart.dart';
import 'package:test/test.dart';

import 'support/fake_mysql.dart';

/// A pool asks a connection that has rested for a minute `SELECT 1` before it
/// lends it: something in between may have forgotten it without a word.
void main() {
  test(
    'a rested connection whose server says nothing gives its place back',
    () async {
      final server = await FakeMySql.start();
      addTearDown(server.close);
      // The limits run out by hand, once the question has come: a time short
      // enough to wait for is too short for a login on a busy machine.
      final limits = <void Function()>[];
      await runZoned(
        () async {
          final pool = MySQLConnectionPool(
            host: '127.0.0.1',
            port: server.port,
            userName: 'u',
            password: 'p',
            maxConnections: 1,
            secure: false,
            timeoutMs: _limit.inMilliseconds,
            idleTestThreshold: Duration.zero,
          );
          addTearDown(pool.close);
          Future<void> use() async =>
              pool.withConnection((c) => c.execute('DO 1'));

          await use();
          final before = server.connections;
          final asked = Completer<void>();
          server.other = (_, text) {
            if (text != 'SELECT 1') {
              return null;
            }
            asked.complete();
            return [];
          };
          limits.clear();
          final used = use();
          await asked.future;
          expect(limits, isNotEmpty, reason: 'it would wait for ever');
          for (final runOut in limits.toList()) {
            runOut();
          }
          await used;
          expect(server.connections, before + 1);
          expect(pool.status().activeConnections, 0);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (duration != _limit) {
              return parent.createTimer(zone, duration, callback);
            }
            final timer = parent.createTimer(zone, _limit, callback);
            limits.add(() {
              if (timer.isActive) {
                timer.cancel();
                callback();
              }
            });
            return timer;
          },
        ),
      );
    },
  );
}

/// Longer than the test may take: nothing but the test ends it.
const Duration _limit = Duration(minutes: 10);
