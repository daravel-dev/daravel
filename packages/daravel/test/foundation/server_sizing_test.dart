import 'package:daravel/src/foundation/exceptions.dart';
import 'package:daravel/src/foundation/server_sizing.dart';
import 'package:test/test.dart';

const int mib = 1024 * 1024;
const int gib = 1024 * mib;

ServerSizing plan({
  String? isolates = 'auto',
  String? pool,
  bool server = true,
  int processes = 1,
  int embedded = 0,
  int hashing = 1,
  int processors = 8,
  int? memory,
  int budget = 16,
  bool sqlite = false,
  bool urlPool = false,
  List<String> isolateState = const [],
}) => planServerSizing(
  isolates: isolates,
  pool: pool,
  server: server,
  processes: processes,
  embedded: embedded,
  hashing: hashing,
  processors: processors,
  memory: memory,
  budget: budget,
  sqlite: sqlite,
  urlPool: urlPool,
  isolateState: isolateState,
);

void main() {
  group('APP_ISOLATES=auto', () {
    for (final (processors, expected) in [
      (1, 1),
      (2, 2),
      (4, 4),
      (7, 7),
      (8, 7),
      (48, 7),
    ]) {
      test('$processors usable processors: $expected', () {
        expect(plan(processors: processors).isolates, expected);
      });
    }

    test('one isolate for each process of the processors, rounded down', () {
      expect(plan(processes: 2).isolates, 4);
      expect(plan(processes: 3).isolates, 2);
      expect(plan(processes: 16).isolates, 1);
    });

    test('auto:MAX holds it to MAX', () {
      expect(plan(isolates: 'auto:4').isolates, 4);
      expect(plan(isolates: 'auto:4').heldBy, SizingLimit.maximum);
      expect(plan(isolates: 'auto:12', processors: 48).isolates, 7);
      expect(plan(isolates: ' Auto:2 ').isolates, 2);
    });

    group('the memory limit, 256 MiB for each isolate:', () {
      for (final (memory, expected) in [
        (100 * mib, 1),
        (512 * mib, 2),
        (767 * mib, 2),
        (gib, 4),
        (2 * gib, 7),
      ]) {
        test('${memory ~/ mib} MiB: $expected', () {
          expect(plan(memory: memory).isolates, expected);
        });
      }

      test('a limit of 0: one', () {
        expect(plan(memory: 0).isolates, 1);
        expect(plan(memory: 0).heldBy, SizingLimit.memory);
      });

      test('shared by the processes', () {
        expect(plan(memory: gib, processes: 2).isolates, 2);
      });

      test('says it held the number', () {
        expect(plan(memory: gib).heldBy, SizingLimit.memory);
        expect(plan(memory: 2 * gib).heldBy, SizingLimit.vm);
      });
    });

    test('the isolates the VM runs at a time, at most 8', () {
      // (16 - 1 - 0) ~/ (1 + 4)
      expect(plan(hashing: 4).isolates, 3);
      expect(plan(hashing: 4).heldBy, SizingLimit.vm);
      // (16 - 1 - 2) ~/ 2
      expect(plan(embedded: 2).isolates, 6);
      // (64 - 1) ~/ 2 is 31, past 8
      expect(plan(budget: 64, processors: 48).isolates, 8);
      expect(plan(budget: 2, processors: 48).isolates, 1);
    });

    test('held by the processors when they are fewest', () {
      expect(plan(processors: 4).heldBy, SizingLimit.processors);
    });

    test('SQLite: one isolate', () {
      expect(plan(sqlite: true).isolates, 1);
      expect(plan(sqlite: true).heldBy, SizingLimit.sqlite);
    });

    test('commands size the isolates too', () {
      expect(plan(server: false).isolates, 7);
    });

    for (final value in ['auto:', 'auto:0', 'auto:-1', 'auto:x', 'autox']) {
      test('"$value" is refused', () {
        expect(() => plan(isolates: value), throwsA(isA<EnvException>()));
      });
    }

    test('a number is left as it is', () {
      expect(plan(isolates: '3').isolates, isNull);
      expect(plan(isolates: '1').isolates, isNull);
      expect(plan(isolates: '3').environment, isEmpty);
    });

    group('unset or empty, for a server, is auto:', () {
      for (final value in [null, '', '  ']) {
        test('"$value"', () {
          expect(plan(isolates: value).isolates, 7);
          expect(plan(isolates: value).heldBy, SizingLimit.vm);
          expect(plan(isolates: value).isolatesByDefault, isTrue);
          expect(plan(isolates: value, sqlite: true).isolates, 1);
        });
      }

      test('a command leaves it unset: it reads 1', () {
        expect(plan(isolates: null, server: false).isolates, isNull);
        expect(plan(isolates: '', server: false).environment, isEmpty);
      });

      test('a number, 1 among them, is not', () {
        expect(plan(isolates: '1').isolatesByDefault, isFalse);
        expect(plan(isolates: 'auto').isolatesByDefault, isFalse);
      });
    });

    group('state kept in each isolate: one isolate', () {
      test('for one setting', () {
        final sizing = plan(isolateState: ['CACHE_STORE=memory']);
        expect(sizing.isolates, 1);
        expect(sizing.heldBy, SizingLimit.isolateState);
        expect(sizing.isolateState, ['CACHE_STORE=memory']);
      });

      test('written or by default', () {
        for (final value in [null, 'auto', 'auto:4']) {
          expect(
            plan(
              isolates: value,
              isolateState: ['QUEUE_CONNECTION=memory'],
            ).isolates,
            1,
            reason: value,
          );
        }
      });

      test('SQLite is said first', () {
        expect(
          plan(sqlite: true, isolateState: ['CACHE_STORE=memory']).heldBy,
          SizingLimit.sqlite,
        );
      });

      test('a number is left as it is', () {
        expect(
          plan(isolates: '4', isolateState: ['CACHE_STORE=memory']).isolates,
          isNull,
        );
      });

      test('none: not held', () {
        expect(plan(isolateState: const []).isolates, 7);
      });
    });
  });

  group('the database pool of a server:', () {
    for (final (processors, embedded, processes, pool, total) in [
      (1, 0, 1, 10, 10),
      (2, 0, 1, 10, 20),
      (4, 0, 1, 10, 40),
      (5, 0, 1, 8, 40),
      (8, 0, 1, 5, 35),
      (8, 1, 1, 5, 40),
      (8, 2, 1, 5, 40),
      (8, 0, 2, 5, 40),
    ]) {
      test('$processors processors, $embedded embedded, $processes '
          'processes: $pool each, $total at most', () {
        final sizing = plan(
          processors: processors,
          embedded: embedded,
          processes: processes,
        );
        expect(sizing.pool, pool);
        expect(sizing.connections, total);
      });
    }

    test('past 40 from 9 isolates that hold a pool', () {
      final sizing = plan(isolates: '9', pool: 'auto', processors: 48);
      expect(sizing.pool, 5);
      expect(sizing.connections, 45);
    });

    test('DB_POOL_SIZE=auto with a number of isolates', () {
      expect(plan(isolates: '3', pool: 'auto').pool, 10);
      expect(plan(isolates: '6', pool: ' AUTO ').pool, 6);
    });

    test('a number in DB_POOL_SIZE is kept', () {
      expect(plan(pool: '4').pool, isNull);
      expect(plan(pool: '4').environment, {'APP_ISOLATES': '7'});
    });

    test('DB_POOL_SIZE=auto with SQLite: sized, for the other '
        'connections', () {
      expect(plan(isolates: '6', pool: 'auto', sqlite: true).pool, 6);
    });

    test('unset with SQLite: not sized, nothing said of it', () {
      expect(plan(sqlite: true).pool, isNull);
      expect(plan(sqlite: true).environment, {'APP_ISOLATES': '1'});
    });

    test('the pool of DB_URL wins: not sized; DB_POOL_SIZE=auto said as '
        'the 10 it stands for', () {
      expect(plan(urlPool: true).pool, isNull);
      expect(plan(urlPool: true).describe(), isNot(contains('pool')));
      // Read as 10 rather than refused; DB_URL's pool is what opens.
      expect(plan(pool: 'auto', urlPool: true).pool, 10);
      expect(
        plan(pool: 'auto', urlPool: true).describe(),
        endsWith(' DB_POOL_SIZE=auto: 10, as the pool in DB_URL wins.'),
      );
      expect(
        plan(isolates: '6', pool: 'auto', urlPool: true).describe(),
        'DB_POOL_SIZE=auto: 10, as the pool in DB_URL wins.',
      );
    });

    test('unset with a number of isolates: the default stays', () {
      expect(plan(isolates: '4').pool, isNull);
      expect(plan(isolates: '1').pool, isNull);
    });

    test('unset with APP_ISOLATES unset: sized, as with auto', () {
      expect(plan(isolates: null).pool, 5);
      expect(plan(isolates: '', processors: 4).pool, 10);
      expect(plan(isolates: null, sqlite: true).pool, isNull);
    });
  });

  group('the pool of a command:', () {
    test('auto is 10', () {
      expect(plan(server: false, pool: 'auto').pool, 10);
    });

    test('unset stays unset', () {
      expect(plan(server: false).pool, isNull);
      expect(plan(server: false).environment, {'APP_ISOLATES': '7'});
    });
  });

  test('a plan made by hand counts no connections it was not given', () {
    expect(const ServerSizing(poolSized: true).connections, isNull);
  });

  test('the environment a server hands its isolates and processes', () {
    expect(plan(processors: 4).environment, {
      'APP_ISOLATES': '4',
      'DB_POOL_SIZE': '10',
    });
  });

  group('what the server says:', () {
    test('processors', () {
      expect(
        plan(processors: 4).describe(),
        'APP_ISOLATES=auto: 4 HTTP isolates (4 usable processors). '
        'Database pool: 10 each, 40 connections at most.',
      );
    });

    test('memory', () {
      expect(
        plan(memory: gib).describe(),
        'APP_ISOLATES=auto: 4 HTTP isolates (8 usable processors; held to 4 '
        'by the 1 GiB memory limit). Database pool: 10 each, 40 connections '
        'at most.',
      );
      expect(
        plan(memory: 1536 * mib).describe(),
        contains('held to 6 by the 1.5 GiB memory limit'),
      );
      expect(
        plan(memory: 512 * mib).describe(),
        contains('held to 2 by the 512 MiB memory limit'),
      );
    });

    test('the VM, the maximum, SQLite', () {
      expect(
        plan().describe(),
        'APP_ISOLATES=auto: 7 HTTP isolates (8 usable processors; held to 7 '
        'by the isolates the VM runs at a time). Database pool: 5 each, 35 '
        'connections at most.',
      );
      expect(
        plan(isolates: 'auto:2', pool: '4').describe(),
        'APP_ISOLATES=auto:2: 2 HTTP isolates (8 usable processors; held to '
        '2 by auto:2).',
      );
      expect(
        plan(sqlite: true, processors: 1).describe(),
        'APP_ISOLATES=auto: 1 HTTP isolate (SQLite: one isolate writes).',
      );
    });

    test('auto by default', () {
      expect(
        plan(isolates: null, processors: 4).describe(),
        'APP_ISOLATES=auto (the default): 4 HTTP isolates (4 usable '
        'processors). Database pool: 10 each, 40 connections at most.',
      );
      expect(
        plan(isolates: '', sqlite: true).describe(),
        'APP_ISOLATES=auto (the default): 1 HTTP isolate (SQLite: one '
        'isolate writes).',
      );
    });

    test('state kept in each isolate', () {
      expect(
        plan(isolates: null, isolateState: ['CACHE_STORE=memory']).describe(),
        'APP_ISOLATES=auto (the default): 1 HTTP isolate (CACHE_STORE=memory '
        'keeps its state in each isolate). Database pool: 10 each, 10 '
        'connections at most.',
      );
      expect(
        plan(
          isolateState: ['CACHE_STORE=memory', 'QUEUE_CONNECTION=memory'],
          pool: '4',
        ).describe(),
        'APP_ISOLATES=auto: 1 HTTP isolate (CACHE_STORE=memory and '
        'QUEUE_CONNECTION=memory keep their state in each isolate).',
      );
    });

    test('processes', () {
      expect(
        plan(processes: 2).describe(),
        'APP_ISOLATES=auto: 4 HTTP isolates in each of 2 processes (8 usable '
        'processors). Database pool: 5 each, 40 connections at most.',
      );
    });

    test('past 40 connections', () {
      expect(
        plan(isolates: '9', pool: 'auto', processors: 48).describe(),
        'DB_POOL_SIZE=auto: 5 each for 9 HTTP isolates, 45 connections at '
        'most; check the database\'s max_connections.',
      );
    });

    test('the embedded isolates are not counted as HTTP isolates', () {
      expect(
        plan(
          isolates: '5',
          pool: 'auto',
          embedded: 1,
          processors: 48,
        ).describe(),
        'DB_POOL_SIZE=auto: 6 each for 5 HTTP isolates and 1 embedded '
        'isolate, 36 connections at most.',
      );
      expect(
        plan(isolates: '2', pool: 'auto', embedded: 2, processes: 2).describe(),
        'DB_POOL_SIZE=auto: 5 each for 2 HTTP isolates and 2 embedded '
        'isolates in each of 2 processes, 40 connections at most.',
      );
    });

    test('the pool the default connection opens', () {
      expect(
        plan(processors: 4).describe(defaultPool: 20),
        'APP_ISOLATES=auto: 4 HTTP isolates (4 usable processors). '
        'Database pool: 10 each, 40 connections at most. The default '
        'connection opens 20 each (its own pool), 80 connections at most; '
        "check the database's max_connections.",
      );
      expect(
        plan(processors: 4).describe(defaultPool: 10),
        plan(processors: 4).describe(),
      );
    });

    test('a pool in DB_URL: what DB_POOL_SIZE=auto stands for, and what '
        'the default connection opens', () {
      expect(
        planServerSizing(
          isolates: '6',
          pool: 'auto',
          server: true,
          processors: 8,
          budget: 16,
          urlPool: true,
        ).describe(defaultPool: 3),
        'DB_POOL_SIZE=auto: 10, as the pool in DB_URL wins. The default '
        'connection opens 3 each (its own pool), 18 connections at most.',
      );
    });

    test('nothing sized, nothing said', () {
      expect(plan(isolates: '4').describe(), isNull);
      expect(plan(isolates: '1').describe(), isNull);
      expect(plan(isolates: null, server: false).describe(), isNull);
      expect(plan(server: false, pool: 'auto').describe(), isNull);
    });
  });
}
