import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The default of `HASH_CONCURRENCY` (#574): what the isolates the VM runs
/// at a time leave to the hashing isolates of each HTTP isolate.
void main() {
  int byDefault({
    int processors = 48,
    int budget = 16,
    int isolates = 1,
    int concurrency = 4,
    int embedded = 0,
  }) => HashConfig.defaultConcurrency(
    processors: processors,
    budget: budget,
    isolates: isolates,
    concurrency: concurrency,
    embedded: embedded,
  );

  group('HashConfig.defaultConcurrency:', () {
    test('one HTTP isolate: the budget less itself and its workers, at most '
        'one per processor', () {
      // 16 - 1 - 4 = 11.
      expect(byDefault(), 11);
      expect(byDefault(processors: 20), 11);
      expect(byDefault(processors: 11), 11);
      // Below that the processors bound it, as before.
      expect(byDefault(processors: 8), 8);
      expect(byDefault(processors: 4), 4);
      // Concurrency.maxWorkers is the smaller of the processors and 4.
      expect(byDefault(processors: 2, concurrency: 2), 2);
      expect(byDefault(processors: 1, concurrency: 1), 1);
      // Fewer than one HTTP isolate is one: the main isolate serves.
      expect(byDefault(isolates: 0), 11);
    });

    test('several HTTP isolates share what is left after them, the main '
        'isolate and their workers', () {
      // (16 - 1 - 2 * (1 + 4)) ~/ 2 = 2.
      expect(byDefault(isolates: 2), 2);
      // (16 - 1 - 2 * (1 + 2)) ~/ 2 = 4, bound by each one's share of the
      // 2 processors, 2 ~/ 2 = 1, raised to 2: the hashing isolates of one
      // HTTP isolate do not take another's logins, and connections do not
      // spread evenly, so with 1 each logins wait in one while the other
      // is idle (measured: 87% of the logins of one HTTP isolate, 100%
      // with 2 each).
      expect(byDefault(isolates: 2, processors: 2, concurrency: 2), 2);
      // 3 ~/ 2 = 1, raised to 2; 4 ~/ 2 = 2.
      expect(byDefault(isolates: 2, processors: 3, concurrency: 3), 2);
      expect(byDefault(isolates: 2, processors: 4), 2);
      // Never more than the processors: one processor, 1 each.
      expect(byDefault(isolates: 2, processors: 1, concurrency: 1), 1);
      // 2 also with more HTTP isolates than processors, when the budget
      // leaves it: (16 - 1 - 3 * (1 + 1)) ~/ 3 = 3.
      expect(byDefault(isolates: 3, processors: 2, concurrency: 1), 2);
      // (16 - 1 - 2 * (1 + 1)) ~/ 2 = 5.
      expect(byDefault(isolates: 2, concurrency: 1), 5);
      // 16 - 1 - 3 * (1 + 4) = 0: at least 1.
      expect(byDefault(isolates: 3), 1);
      expect(byDefault(isolates: 8), 1);
      expect(byDefault(isolates: 48), 1);
    });

    test('the embedded isolates count once for the process', () {
      // 16 - 1 - 4 - 2 = 9.
      expect(byDefault(embedded: 2), 9);
      // (16 - 1 - 2 * (1 + 1) - 3) ~/ 2 = 4.
      expect(byDefault(isolates: 2, concurrency: 1, embedded: 3), 4);
      expect(byDefault(embedded: 20), 1);
    });

    test('the budget of DART_VM_OPTIONS=--new_gen_semi_max_size', () {
      // 64 MB: 32 at a time. 32 - 1 - 4 = 27.
      expect(byDefault(budget: 32), 27);
      expect(byDefault(budget: 32, processors: 16), 16);
      // (32 - 1 - 2 * (1 + 4)) ~/ 2 = 10.
      expect(byDefault(budget: 32, isolates: 2), 10);
      // (64 - 1 - 4 * (1 + 4)) ~/ 4 = 10.
      expect(byDefault(budget: 64, isolates: 4), 10);
      // On 8 processors each of the four takes its share: 8 ~/ 4 = 2.
      expect(byDefault(budget: 64, isolates: 4, processors: 8), 2);
      // A flag that lowers it: 4 - 1 - 4 < 1.
      expect(byDefault(budget: 4), 1);
      expect(byDefault(budget: 1), 1);
    });

    test('at least 1 and at most the share of the processors of each HTTP '
        'isolate (2 with several, when the share is less), and '
        'within the budget '
        'isolateBudgetAdvice counts unless one each is already more', () {
      for (final budget in [1, 4, 8, 16, 32, 64]) {
        final flags = ['--new_gen_semi_max_size=${budget * 2}'];
        for (final processors in [1, 2, 3, 4, 8, 12, 16, 20, 48, 96]) {
          for (final isolates in [1, 2, 3, 4, 8, 16]) {
            for (final embedded in [0, 1, 2, 5]) {
              final concurrency = min(processors, 4);
              final hashing = byDefault(
                processors: processors,
                budget: budget,
                isolates: isolates,
                concurrency: concurrency,
                embedded: embedded,
              );
              final reason =
                  'budget $budget, $processors processors, $isolates HTTP '
                  'isolates, $embedded embedded: $hashing';
              final share = isolates > 1
                  ? min(processors, max(2, processors ~/ isolates))
                  : processors;
              expect(hashing, inInclusiveRange(1, share), reason: reason);
              // All the hashing isolates together: no more than the
              // processors, unless 2 for each HTTP isolate (1 on one
              // processor) already is.
              expect(
                isolates * hashing,
                lessThanOrEqualTo(
                  max(isolates * min(2, processors), processors),
                ),
                reason: reason,
              );
              final atOne = isolateBudgetAdvice(
                isolates: isolates,
                hashing: 1,
                concurrency: concurrency,
                embedded: embedded,
                vmArguments: flags,
              );
              final advice = isolateBudgetAdvice(
                isolates: isolates,
                hashing: hashing,
                concurrency: concurrency,
                embedded: embedded,
                vmArguments: flags,
              );
              if (atOne == null) {
                expect(advice, isNull, reason: reason);
              } else {
                expect(hashing, 1, reason: reason);
              }
              // Each one's share of the processors stays wherever
              // isolateBudgetAdvice has nothing to say of it, and is lower
              // wherever it has (but never below 1).
              final before = isolateBudgetAdvice(
                isolates: isolates,
                hashing: share,
                concurrency: concurrency,
                embedded: embedded,
                vmArguments: flags,
              );
              if (before == null) {
                expect(hashing, share, reason: reason);
              } else if (share > 1) {
                expect(hashing, lessThan(share), reason: reason);
              }
              // Hashing alone never takes the whole budget, unless the
              // HTTP isolates alone are as many.
              if (isolates < budget) {
                expect(isolates * hashing, lessThan(budget), reason: reason);
              }
            }
          }
        }
      }
    });
  });

  group('HashConfig.fromEnv:', () {
    late int workers;
    setUp(() {
      workers = Concurrency.maxWorkers;
      Concurrency.maxWorkers = 4;
    });
    tearDown(() => Concurrency.maxWorkers = workers);

    HashConfig config(Map<String, String> env) =>
        HashConfig.fromEnv(Env.fromMap(env));
    final processors = usableProcessors;

    test('unset or 0: the default, for the isolates the server runs', () {
      for (final unset in [
        <String, String>{},
        {'HASH_CONCURRENCY': '0'},
      ]) {
        final defaults = config(unset);
        expect(defaults.concurrency, isNull);
        expect(defaults.serverIsolates, 1);
        expect(defaults.embeddedIsolates, 0);
        expect(
          defaults.effectiveConcurrency,
          HashConfig.defaultConcurrency(
            processors: processors,
            budget: isolateRunBudget(),
            isolates: 1,
            concurrency: 4,
          ),
        );
      }
      final served = config({
        'APP_ISOLATES': '2',
        'SERVER_EMBED_QUEUE': 'true',
        'SERVER_EMBED_SCHEDULER': 'yes',
        'SERVER_EMBED_WORKERS': 'mailer, ,pusher',
      });
      expect(served.serverIsolates, 2);
      expect(served.embeddedIsolates, 4);
      // The flags of a compiled server's DART_VM_OPTIONS, as doctor passes
      // them: (16 - 1 - 2 * (1 + 4) - 4) ~/ 2 < 1, and
      // (64 - 1 - 2 * (1 + 4) - 4) ~/ 2 = 24, at most each HTTP isolate's
      // share of the processors (2 when that is less).
      final share = min(processors, max(2, processors ~/ 2));
      expect(served.effectiveConcurrencyFor(const []), 1);
      expect(
        served.effectiveConcurrencyFor(const ['--new_gen_semi_max_size=128']),
        min(share, 24),
      );
      // Concurrency.maxWorkers is read when the number is asked for.
      Concurrency.maxWorkers = 1;
      // (16 - 1 - 2 * (1 + 1) - 4) ~/ 2 = 3.
      expect(served.effectiveConcurrencyFor(const []), min(share, 3));
    });

    test('a value serve refuses counts as unset: every other command still '
        'boots', () {
      final odd = config({
        'APP_ISOLATES': 'many',
        'SERVER_EMBED_QUEUE': 'perhaps',
        'SERVER_EMBED_SCHEDULER': 'true',
      });
      expect(odd.serverIsolates, 1);
      expect(odd.embeddedIsolates, 1);
    });

    test('a HASH_CONCURRENCY that is set is the number, whatever the rest', () {
      for (final value in [1, 3, 11, 64]) {
        final set = config({
          'HASH_CONCURRENCY': '$value',
          'APP_ISOLATES': '8',
          'SERVER_EMBED_SCHEDULER': 'true',
        });
        expect(set.concurrency, value);
        expect(set.effectiveConcurrency, value);
        expect(
          set.effectiveConcurrencyFor(const ['--new_gen_semi_max_size=2']),
          value,
        );
        expect(
          set.effectiveConcurrencyFor(const ['--new_gen_semi_max_size=512']),
          value,
        );
      }
      expect(
        () => config({'HASH_CONCURRENCY': '-1'}),
        throwsA(isA<ConfigException>()),
      );
    });

    test('the hash pool of a manager takes the default', () async {
      final hash = HashManager(
        HashConfig.fromEnv(
          Env.fromMap(const {'APP_ENV': 'testing', 'APP_ISOLATES': '3'}),
        ),
      );
      addTearDown(hash.close);
      // 16 - 1 - 3 * (1 + 4) = 0, so 1 with the default flags.
      final expected = hash.config.effectiveConcurrency;
      expect(
        expected,
        isolateRunBudget() == defaultIsolateRunBudget ? 1 : greaterThan(0),
      );
      final made = [for (var i = 0; i < 4; i++) hash.make('secret')];
      // The others wait for the isolates the default allows.
      expect(hash.waiting, max(0, 4 - expected));
      expect(await Future.wait(made), everyElement(startsWith(r'$2y$04$')));
      expect(hash.isolates, min(4, expected));
    });
  });
}
