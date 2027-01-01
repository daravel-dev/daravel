// The Daravel side of bench/interop/by_chance.sh, which makes the cases too:
// requests by chance, each asked of a real Laravel (by_chance.php) and of
// Daravel on the same database. Where the two differ, the case is made
// smaller while they do, and shown with its seed.
//
//   dart run bin/by_chance.dart validation --seed=1 --cases=20000
//   dart run bin/by_chance.dart --case='{"kind":"validation",...}'
//
// Exits 1 for a difference, and 2 when a side died or fewer cases were asked.
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_bench/chance.dart';
import 'package:daravel_bench/chance_queries.dart';
import 'package:daravel_bench/chance_tables.dart';
import 'package:daravel_bench/chance_validation.dart';
import 'package:daravel_bench/chance_writes.dart';
import 'package:daravel_mysql/daravel_mysql.dart';

Application _app() =>
    Application.configure(basePath: Directory.current.path)
        .withLogLevel(LogLevel.critical)
        .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
        .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
        .create();

Future<void> main(List<String> args) async {
  final options = {
    for (final arg in args)
      if (arg.startsWith('--'))
        arg.substring(2).split('=').first: arg.split('=').skip(1).join('='),
  };
  final seed = int.parse(options['seed'] ?? '1');
  final cases = int.parse(options['cases'] ?? '1000');
  final most = Duration(seconds: int.parse(options['seconds'] ?? '480'));
  final judge = await Judge.start(
    (options['judge'] ?? 'php ../bench/interop/by_chance.php').split(' '),
  );
  final app = _app();
  await app.boot();
  final code = await app.run(() async {
    final run = _Run(judge, seed);
    stdout.writeln(
      'The judge: ${jsonEncode(await judge.ask({'kind': 'version'}))}',
    );
    try {
      if (options['case'] case final text?) {
        return await run.show(jsonDecode(text) as Case);
      }
      final parts = args.where((arg) => !arg.startsWith('--'));
      var code = 0;
      for (final part in parts.isEmpty ? _parts.keys : parts) {
        code = max(code, await run.part(part, cases, most));
      }
      return code;
    } on StateError catch (error) {
      stdout.writeln('FAIL ${error.message}');
      return 2;
    }
  });
  await judge.end();
  await app.shutdown();
  exitCode = code;
}

final Map<String, Chance> _parts = {
  'validation': ValidationByChance(),
  'query': QueriesByChance(),
  'write': WritesByChance(),
};

final class _Run {
  _Run(this._judge, this._seed);

  final Judge _judge;
  final int _seed;

  late String _driver;

  Future<void> _prepare(String part) async {
    final version = await _judge.ask({'kind': 'version'}) as Map?;
    _driver = '${version!['database']}';
    final said = await _judge.ask({
      'kind': 'run',
      'sql': part == 'validation'
          ? ValidationByChance.tables
          : ChanceTable.statements(_driver),
    });
    if (said is! Map || !said.containsKey('ran')) {
      throw StateError('Laravel could not make the tables: $said');
    }
  }

  Future<Object?> _ours(Chance part, Case one) async {
    try {
      return jsonDecode(jsonEncode(await part.answer(one)));
    } on Object catch (error) {
      return {'throws': '${error.runtimeType}', 'why': '$error'};
    }
  }

  Future<(String?, Object?, Object?)> _asked(Chance part, Case one) async {
    final before = part.before(one, _driver);
    Future<void> begin() async {
      if (before.isNotEmpty) {
        await _judge.ask({'kind': 'run', 'sql': before});
      }
    }

    await begin();
    final laravel = await _judge.ask(one);
    await begin();
    final daravel = await _ours(part, one);
    return (part.difference(one, laravel, daravel), laravel, daravel);
  }

  /// One case alone, with both answers.
  Future<int> show(Case one) async {
    final name = '${one['kind']}';
    await _prepare(name);
    final (difference, laravel, daravel) = await _asked(_parts[name]!, one);
    stdout
      ..writeln('Laravel: ${jsonEncode(laravel)}')
      ..writeln('Daravel: ${jsonEncode(daravel)}')
      ..writeln(difference == null ? 'The same.' : 'FAIL $difference');
    return difference == null ? 0 : 1;
  }

  Future<int> part(String name, int cases, Duration most) async {
    final part = _parts[name]!;
    await _prepare(name);
    final clock = Stopwatch()..start();
    final families = <String, int>{};
    var asked = 0;
    var refused = 0;
    var threw = 0;
    for (; asked < cases && clock.elapsed < most; asked++) {
      final seed = _seed + asked;
      final one = part.make(Random(seed));
      final (difference, laravel, _) = await _asked(part, one);
      if (laravel is Map) {
        refused += laravel.containsKey('errors') ? 1 : 0;
        threw += laravel.containsKey('throws') ? 1 : 0;
      }
      if (difference == null) {
        continue;
      }
      final (small, kind) = await _smallest(part, one, difference);
      final family = '$kind: ${part.family(small)}';
      final count = families.update(family, (n) => n + 1, ifAbsent: () => 1);
      if (count == 1) {
        final (_, laravel, daravel) = await _asked(part, small);
        stdout
          ..writeln('FAIL $name, seed $seed, $family')
          ..writeln('  case:    ${jsonEncode(small)}')
          ..writeln('  Laravel: ${jsonEncode(laravel)}')
          ..writeln('  Daravel: ${jsonEncode(daravel)}');
      }
    }
    final differences = families.values.fold(0, (sum, n) => sum + n);
    stdout.writeln(
      '${differences == 0 && asked == cases ? 'PASS' : 'FAIL'} $name: $asked of '
      '$cases cases from seed $_seed in ${clock.elapsed.inSeconds} s, '
      '$differences differ in ${families.length} ways '
      '(Laravel refused $refused and threw for $threw)',
    );
    final most5 = families.entries.toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    for (final MapEntry(:key, :value) in most5.take(40)) {
      stdout.writeln('  $value x $key');
    }
    return asked < cases
        ? 2
        : differences > 0
        ? 1
        : 0;
  }

  Future<(Case, String)> _smallest(Chance part, Case one, String kind) async {
    var small = one;
    var found = true;
    while (found) {
      found = false;
      for (final less in part.smaller(small)) {
        if (!part.isFair(less)) {
          continue;
        }
        final (difference, _, _) = await _asked(part, less);
        if (difference == kind) {
          small = less;
          found = true;
          break;
        }
      }
    }
    return (small, kind);
  }
}
