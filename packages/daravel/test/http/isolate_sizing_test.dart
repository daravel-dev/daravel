import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  test('advises more isolates only for one isolate in production', () {
    final advice = isolateSizingAdvice(
      production: true,
      isolates: 1,
      processors: 8,
    );
    expect(advice, startsWith('APP_ISOLATES=1 on 8 cores'));
    expect(advice, contains('RateLimiter'));
    expect(
      isolateSizingAdvice(production: false, isolates: 1, processors: 8),
      isNull,
    );
    expect(
      isolateSizingAdvice(production: true, isolates: 4, processors: 8),
      isNull,
    );
    expect(
      isolateSizingAdvice(production: true, isolates: 1, processors: 1),
      isNull,
    );
  });

  test('the advice for more isolates names what bounds them', () {
    final advice = isolateSizingAdvice(
      production: true,
      isolates: 1,
      processors: 32,
    )!;
    expect(
      advice,
      allOf([
        contains('about the number of cores, as long as'),
        contains('stay within the 16 the Dart VM runs at a time'),
        contains('APP_PROCESSES'),
        contains('DART_VM_OPTIONS=--new_gen_semi_max_size'),
      ]),
    );
  });

  group('isolateRunBudget:', () {
    test('16 without the flag, half its megabytes with it', () {
      expect(defaultIsolateRunBudget, 16);
      expect(isolateRunBudget(const []), 16);
      expect(isolateRunBudget(const ['--old_gen_heap_size=2048']), 16);
      // The values the probe of the issue was run with.
      const measured = {8: 4, 16: 8, 32: 16, 33: 16, 64: 32, 128: 64};
      for (final MapEntry(key: megabytes, value: budget) in measured.entries) {
        expect(
          isolateRunBudget(['--new_gen_semi_max_size=$megabytes']),
          budget,
          reason: '$megabytes MB',
        );
      }
    });

    test('at least 1; hyphens for underscores; the last flag counts', () {
      for (final megabytes in [0, 1, 2, 3]) {
        expect(
          isolateRunBudget(['--new_gen_semi_max_size=$megabytes']),
          1,
          reason: '$megabytes MB',
        );
      }
      expect(isolateRunBudget(const ['--new-gen-semi-max-size=64']), 32);
      expect(
        isolateRunBudget(const [
          '--new_gen_semi_max_size=64',
          '--new_gen_semi_max_size=16',
        ]),
        8,
      );
    });

    test('a value the VM ignores, or another flag, changes nothing', () {
      // Each measured: the VM says "Ignoring flag", or the piece is no
      // flag to it, and it runs 16 at a time.
      for (final argument in [
        '--new_gen_semi_max_size=abc',
        '--new_gen_semi_max_size',
        '--new_gen_semi_max_size=64m',
        '--new_gen_semi_max_size=64.0',
        '--new_gen_semi_max_size=64 ',
        '--new_gen_semi_max_size= ',
        '--new_gen_semi_max_size=+',
        '--new_gen_semi_max_size=0x',
        '--new_gen_semi_max_size=0X40',
        'new_gen_semi_max_size=64',
        '--new_gen_semi_max_size=64 --verbose_gc',
      ]) {
        expect(isolateRunBudget([argument]), 16, reason: '"$argument"');
      }
      // A flag of another name is not this one. (Measured: with a name
      // the VM does not know, a compiled program does not start at all:
      // "Unrecognized flags", exit code 255.)
      expect(isolateRunBudget(const ['--xnew_gen_semi_max_size=64']), 16);
      // A flag the VM ignored does not undo the one before it (measured).
      expect(
        isolateRunBudget(const [
          '--new_gen_semi_max_size=64',
          '--new_gen_semi_max_size=abc',
        ]),
        32,
      );
    });

    test('the value as the VM reads it', () {
      // Each measured with the program of the issue: the number of
      // isolates beside which the timer of the main isolate is late.
      const measured = {
        // No value is 0, which runs one isolate at a time.
        '': 1,
        '0': 1,
        '-0': 1,
        // A negative one: "using 16 instead".
        '-1': 8,
        '-8': 8,
        '-64': 8,
        '+64': 32,
        ' 64': 32,
        '064': 32,
        '0000000064': 32,
        '0x40': 32,
        '0x10': 8,
        '0x2a': 21,
        '0x2A': 21,
      };
      for (final MapEntry(key: value, value: budget) in measured.entries) {
        expect(
          isolateRunBudget(['--new_gen_semi_max_size=$value']),
          budget,
          reason: '"$value"',
        );
      }
      // An empty value after a number: the last one counts.
      expect(
        isolateRunBudget(const [
          '--new_gen_semi_max_size=64',
          '--new_gen_semi_max_size=',
        ]),
        1,
      );
    });

    test('vmOptions cuts DART_VM_OPTIONS at its commas, as the VM does: '
        'nothing is trimmed, an option of the runtime itself is passed '
        'over, and nothing is read after another piece that is no flag', () {
      const flag = '--new_gen_semi_max_size=64';
      const other = '--old_gen_heap_size=2048';
      expect(vmOptions(null), isEmpty);
      expect(vmOptions(''), isEmpty);
      expect(vmOptions('$other,$flag'), [other, flag]);
      // Each measured: what the VM runs at a time with this value.
      const measured = {
        '$other,$flag': 32,
        '$flag,-x': 32,
        '$flag, ': 32,
        // A space after the comma: the flag behind it is not read.
        '$other, $flag': 16,
        ' $flag': 16,
        ',$flag': 16,
        '$other,,$flag': 16,
        '--,$flag': 16,
        '-x,$flag': 16,
        // The runtime's own options do not end the list; what only looks
        // like one does.
        '-Dfoo=bar,$flag': 32,
        '-D,$flag': 32,
        '-v,-r,$flag': 32,
        '$other,-Dapp.env=prod,$flag': 32,
        '$flag,-Dfoo=bar': 32,
        '-vv,$flag': 16,
        '-rx,$flag': 16,
        '-d,$flag': 16,
        // A space behind the number: the VM ignores the value.
        '$flag ': 16,
        // Spaces do not separate flags: one flag with a value the VM
        // ignores.
        '$other $flag': 16,
        '$flag $other': 16,
      };
      for (final MapEntry(key: value, value: budget) in measured.entries) {
        expect(isolateRunBudget(vmOptions(value)), budget, reason: '"$value"');
      }
      expect(vmOptions('$other, $flag'), [other]);
      expect(vmOptions('$other,-Dapp.env=prod,-v,$flag'), [other, flag]);
      expect(vmOptions('$flag '), ['$flag ']);
    });
  });

  group('isolateBudgetAdvice:', () {
    String? advice({
      required int isolates,
      required int hashing,
      int concurrency = 4,
      int embedded = 0,
      List<String> vm = const [],
    }) => isolateBudgetAdvice(
      isolates: isolates,
      hashing: hashing,
      concurrency: concurrency,
      embedded: embedded,
      vmArguments: vm,
    );

    test('one HTTP isolate: itself, its hashing isolates and its workers', () {
      // 1 + 11 + 4 = 16: what the VM runs at a time.
      expect(advice(isolates: 1, hashing: 11), isNull);
      // Fewer than one is one: the main isolate serves.
      expect(advice(isolates: 0, hashing: 11), isNull);
      expect(advice(isolates: 0, hashing: 12), startsWith('Up to 17 '));
      // 1 + 12 + 4 = 17.
      final over = advice(isolates: 1, hashing: 12)!;
      expect(over, startsWith('Up to 17 isolates of one server process'));
      expect(
        over,
        contains(
          '(the HTTP isolate with up to 12 hashing isolates '
          '(HASH_CONCURRENCY) and 4 Concurrency workers)',
        ),
      );
      expect(
        over,
        contains('the Dart VM runs 16 at a time with its default flags'),
      );
      expect(over, isNot(contains('main isolate')));
    });

    test('several HTTP isolates: the pools once for each of them, and the '
        'main isolate', () {
      // 1 + 3 * (1 + 2 + 2) = 16.
      expect(advice(isolates: 3, hashing: 2, concurrency: 2), isNull);
      // 1 + 3 * (1 + 2 + 2) + 1 = 17.
      final embedded = advice(
        isolates: 3,
        hashing: 2,
        concurrency: 2,
        embedded: 1,
      )!;
      expect(embedded, startsWith('Up to 17 isolates'));
      expect(embedded, contains('; the main isolate; 1 embedded isolate)'));
      // 1 + 8 * (1 + 8 + 4) = 105.
      final eight = advice(isolates: 8, hashing: 8)!;
      expect(eight, startsWith('Up to 105 isolates'));
      expect(
        eight,
        contains(
          '(8 HTTP isolates (APP_ISOLATES), each with up to 8 hashing '
          'isolates (HASH_CONCURRENCY) and 4 Concurrency workers; the main '
          'isolate)',
        ),
      );
      // 1 + 2 * (1 + 1 + 1) + 9 = 16, then 17.
      expect(
        advice(isolates: 2, hashing: 1, concurrency: 1, embedded: 9),
        isNull,
      );
      expect(
        advice(isolates: 2, hashing: 1, concurrency: 1, embedded: 10),
        allOf([
          startsWith('Up to 17 isolates'),
          contains(
            'each with up to 1 hashing isolate (HASH_CONCURRENCY) '
            'and 1 Concurrency worker;',
          ),
          contains('10 embedded isolates)'),
        ]),
      );
    });

    test('the flag moves the number the count is held against', () {
      const flag64 = ['--new_gen_semi_max_size=64'];
      // 1 + 2 * (1 + 8 + 4) = 27.
      expect(advice(isolates: 2, hashing: 8), startsWith('Up to 27 '));
      expect(advice(isolates: 2, hashing: 8, vm: flag64), isNull);
      // 1 + 2 * (1 + 12 + 4) = 35 against 32.
      expect(
        advice(isolates: 2, hashing: 12, vm: flag64),
        contains(
          'the Dart VM runs 32 at a time with this --new_gen_semi_max_size',
        ),
      );
      // A flag that lowers it: 1 + 4 + 2 = 7 against 4.
      expect(
        advice(
          isolates: 1,
          hashing: 4,
          concurrency: 2,
          vm: const ['--new_gen_semi_max_size=8'],
        ),
        startsWith('Up to 7 isolates'),
      );
    });

    test('says what to change', () {
      expect(
        advice(isolates: 4, hashing: 4),
        allOf([
          contains('Lower HASH_CONCURRENCY'),
          contains('APP_ISOLATES'),
          contains('APP_PROCESSES'),
          contains(
            'DART_VM_OPTIONS=--new_gen_semi_max_size=<megabytes> in the '
            'environment of a compiled server',
          ),
          contains('half that number'),
          endsWith('(Deployment guide, "Concurrency").'),
        ]),
      );
      // At 1, where the default of HASH_CONCURRENCY ends for many HTTP
      // isolates (#574), there is nothing lower to advise:
      // 1 + 3 * (1 + 1 + 4) = 19.
      expect(
        advice(isolates: 3, hashing: 1),
        allOf([
          startsWith('Up to 19 isolates'),
          contains('also when cores are idle. Lower APP_ISOLATES, spread'),
          isNot(contains('Lower HASH_CONCURRENCY')),
        ]),
      );
    });
  });

  test('ServeOptions counts the embedded isolates', () {
    expect(ServeOptions.fromEnv(Env.fromMap({})).embeddedIsolates, 0);
    expect(
      ServeOptions.fromEnv(
        Env.fromMap({
          'SERVER_EMBED_QUEUE': 'true',
          'SERVER_EMBED_SCHEDULER': 'true',
          'SERVER_EMBED_WORKERS': 'horizon,ticker',
        }),
      ).embeddedIsolates,
      4,
    );
    expect(
      ServeOptions.fromEnv(Env.fromMap({'SERVER_EMBED_SCHEDULER': 'true'}))
          .embeddedIsolates,
      1,
    );
  });
}
