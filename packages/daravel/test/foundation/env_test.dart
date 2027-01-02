import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  main2();
  test('parses comments, export, quotes, escapes and expansion', () {
    final values = Env.parse(r'''
# comment line
export APP_NAME="My App"
APP_ENV=local # inline comment
EMPTY=
QUOTED='single $NOT_EXPANDED'
ESCAPED="line1\nline2 \"q\""
BASE=http://localhost
URL=${BASE}/api
URL2=$BASE/v2
MISSING_REF=${NOPE}x
''');
    expect(values['APP_NAME'], 'My App');
    expect(values['APP_ENV'], 'local');
    expect(values['EMPTY'], '');
    expect(values['QUOTED'], r'single $NOT_EXPANDED');
    expect(values['ESCAPED'], 'line1\nline2 "q"');
    expect(values['URL'], 'http://localhost/api');
    // phpdotenv 5 (Laravel): only ${NAME} resolves; unknown names stay.
    expect(values['URL2'], r'$BASE/v2');
    expect(values['MISSING_REF'], r'${NOPE}x');
  });

  test('rejects malformed lines', () {
    expect(() => Env.parse('NOT A LINE'), throwsA(isA<EnvException>()));
    expect(() => Env.parse('BAD-NAME=x'), throwsA(isA<EnvException>()));
    expect(() => Env.parse('=x'), throwsA(isA<EnvException>()));
    expect(() => Env.parse('A="unterminated'), throwsA(isA<EnvException>()));
  });

  // Each expectation is what Laravel 12.75 reads from the same line.
  test('reads what phpdotenv reads', () {
    expect(
      Env.parse(r'''
DOLLAR="p\$ss"
KEPT="\${DOLLAR}"
FEEDS="a\fb\vc"
NONE= # nothing here
TAB=x	# a comment
2FA_KEY=two
app.name=dotted
ÜBER=letters
"QUOTED"=name
B=OLLAR
NESTED=${D${B}}
GONE=x
GONE
'''),
      {
        'DOLLAR': r'p$ss',
        'KEPT': r'${DOLLAR}',
        'FEEDS': 'a\fb\vc',
        'NONE': '',
        'TAB': 'x',
        '2FA_KEY': 'two',
        'app.name': 'dotted',
        'ÜBER': 'letters',
        'QUOTED': 'name',
        'B': 'OLLAR',
        'NESTED': r'p$ss',
      },
    );
    expect(Env.parse('A="one  \ntwo"\rB=3'), {'A': 'one  \ntwo', 'B': '3'});
  });

  test('a reference takes the process environment before the file', () async {
    final dir = await Directory.systemTemp.createTemp('daravel_env');
    addTearDown(() => dir.delete(recursive: true));
    final path = Platform.environment['PATH']!;
    await File(p.join(dir.path, '.env'))
        .writeAsString('PATH=of-the-file\nSEEN="${r'${PATH}'}"\n');
    final env = await Env.load(basePath: dir.path);
    expect(env.string('PATH'), path);
    expect(env.string('SEEN'), path);
  });

  test('an APP_ENV that says nothing is not set, so production', () async {
    for (final blank in ['', '  ', 'null', '(null)', 'NULL']) {
      final env = Env.fromMap({'APP_ENV': blank, 'APP_DEBUG': 'true'});
      final app = AppConfig.fromEnv(env);
      expect(app.env, 'production', reason: '"$blank"');
      expect(
        ConfigValidator()
            .validate(env, ConfigRepository()..register(app))
            .where((issue) => issue.isError)
            .single
            .message,
        contains('APP_DEBUG=true while APP_ENV=production'),
        reason: '"$blank"',
      );
    }
    final dir = await Directory.systemTemp.createTemp('daravel_env');
    addTearDown(() => dir.delete(recursive: true));
    for (final blank in ['', '" "', 'null', '(null)']) {
      await File(p.join(dir.path, '.env')).writeAsString('APP_ENV=$blank\n');
      for (final name in [
        '.env.null',
        '.env.(null)',
        // On Windows that is `.env` itself.
        if (!Platform.isWindows) '.env. ',
      ]) {
        await File(p.join(dir.path, name)).writeAsString('OVERLAY=read\n');
      }
      final env = await Env.load(basePath: dir.path, includePlatform: false);
      expect(env.string('APP_ENV', 'production'), 'production');
      expect(env.has('OVERLAY'), isFalse, reason: 'APP_ENV=$blank');
    }
    final env = Env.fromMap({'APP_ENV': 'local'});
    expect(
      env.overriddenBy({'APP_ENV': ''}).string('APP_ENV', 'production'),
      'production',
    );
  });

  // `docker run --env-file` hands the quotes of a .env over as they are.
  test('quotes around a value of the process are not part of it', () async {
    final dir = await Directory.systemTemp.createTemp('daravel_env');
    addTearDown(() => dir.delete(recursive: true));
    await File(p.join(dir.path, '.env'))
        .writeAsString('STAGE_SEEN=\${STAGE}\nMIXED=a-\${Stage}\n');
    await File(p.join(dir.path, '.env.local')).writeAsString('OVERLAY=read\n');
    await File(p.join(dir.path, '.env.encrypted')).writeAsString('secret');
    final script = File(p.join(dir.path, 'main.dart'));
    await script.writeAsString('''
import 'dart:convert';
import 'package:daravel/daravel.dart';
Future<void> main(List<String> args) async {
  final env = (await Env.load(
    basePath: args.first,
    decrypt: (contents, key) async => 'KEY_SEEN=of-\$key',
  )).toMap();
  print(jsonEncode({
    for (final name in args.skip(1)) name: env[name],
  }));
}
''');
    final expected = {
      'APP_ENV': 'local',
      'OVERLAY': 'read',
      'STAGE_SEEN': 'production',
      // The names of Windows are the same in any case.
      'MIXED': Platform.isWindows ? 'a-production' : r'a-${Stage}',
      'KEY_SEEN': 'of-base64:key',
      'QUOTED_A': 'a b',
      'QUOTED_B': '"',
      'QUOTED_C': '"half\'',
    };
    final result = await Process.run(
      Platform.resolvedExecutable,
      [
        '--packages=${(await Isolate.packageConfig)!.toFilePath()}',
        script.path,
        dir.path,
        ...expected.keys,
      ],
      // Nothing of whoever runs the test but what a process needs to start.
      includeParentEnvironment: false,
      environment: {
        for (final name in const ['SYSTEMROOT', 'TEMP', 'TMPDIR', 'HOME'])
          name: ?Platform.environment[name],
        'APP_ENV': '"local"',
        'STAGE': '"production"',
        'LARAVEL_ENV_ENCRYPTION_KEY': '"base64:key"',
        'QUOTED_A': "'a b'",
        'QUOTED_B': '"',
        'QUOTED_C': '"half\'',
      },
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    expect(jsonDecode('${result.stdout}'), expected);
  });

  test('knows the words that env() of Laravel knows', () {
    final env = Env.fromMap({
      'A': '(true)',
      'B': '(false)',
      'C': '(null)',
      'D': 'empty',
      'E': '(empty)',
    });
    expect(env.boolean('A'), isTrue);
    for (final key in ['B', 'C', 'D', 'E']) {
      expect(env.boolean(key, true), isFalse, reason: key);
    }
  });

  test('null in the .env of Laravel is no user, password or URL', () {
    for (final none in ['null', '(null)', 'NULL']) {
      final env = Env.fromMap({
        'DB_URL': none,
        'DB_USERNAME': none,
        'DB_PASSWORD': none,
        'DB_SOCKET': none,
        'MAIL_PORT': '465',
        'MAIL_SCHEME': none,
        'MAIL_ENCRYPTION': none,
        'MAIL_USERNAME': none,
        'MAIL_PASSWORD': none,
      });
      final config = DatabaseConfig.fromEnv(env, basePath: '/app');
      for (final name in ['pgsql', 'mysql', 'mariadb']) {
        expect(config.connections[name]!.username, isNull);
        expect(config.connections[name]!.password, isNull);
      }
      expect(config.connections['mysql']!.options['unix_socket'], isNull);
      final mail = MailConfig.fromEnv(env);
      expect(mail.username, isNull);
      expect(mail.password, isNull);
      expect(mail.implicitTls, isTrue, reason: 'port 465 and no scheme');
    }
  });

  test('typed accessors', () {
    final env = Env.fromMap(<String, String>{
      'PORT': '8080',
      'DEBUG': 'true',
      'OFF': 'off',
      'LIST': 'a, b ,c',
    });
    expect(env.integer('PORT'), 8080);
    expect(env.integer('MISSING', 1), 1);
    expect(env.boolean('DEBUG'), isTrue);
    expect(env.boolean('OFF'), isFalse);
    expect(env.boolean('MISSING', true), isTrue);
    expect(env.list('LIST'), <String>['a', 'b', 'c']);
    expect(env.string('MISSING', 'x'), 'x');
    expect(env.maybeString('MISSING'), isNull);
    expect(() => env.string('MISSING'), throwsA(isA<EnvException>()));
    expect(() => env.integer('DEBUG'), throwsA(isA<EnvException>()));
    expect(() => env.boolean('LIST'), throwsA(isA<EnvException>()));
  });

  test('load merges file < platform < overrides', () async {
    final dir = await Directory.systemTemp.createTemp('daravel_env_');
    addTearDown(() => dir.delete(recursive: true));
    await File(p.join(dir.path, '.env')).writeAsString('A=file\nB=file\n');

    final env = await Env.load(
      basePath: dir.path,
      overrides: <String, String>{'B': 'override'},
    );
    expect(env.string('A'), 'file');
    expect(env.string('B'), 'override');
    final platformKey = Platform.environment.keys.first;
    expect(env.has(platformKey), isTrue);

    final isolated = await Env.load(basePath: dir.path, includePlatform: false);
    expect(isolated.has(platformKey), isFalse);
    expect(isolated.string('A'), 'file');
  });

  test('load tolerates a missing .env file', () async {
    final dir = await Directory.systemTemp.createTemp('daravel_env_');
    addTearDown(() => dir.delete(recursive: true));
    final env = await Env.load(basePath: dir.path, includePlatform: false);
    expect(env.toMap(), isEmpty);
  });
}

enum Driver { sqlite, pgsql }

void main2() {
  test('typed accessors: duration, enumValue, url', () {
    final env = Env.fromMap({
      'TTL': '5m',
      'TIMEOUT': '45',
      'TICK': '250ms',
      'DRIVER': 'PgSql',
      'URL': 'https://example.test/app',
    });
    expect(env.duration('TTL'), const Duration(minutes: 5));
    expect(env.duration('TIMEOUT'), const Duration(seconds: 45));
    expect(env.duration('TICK'), const Duration(milliseconds: 250));
    expect(env.duration('NOPE', Duration.zero), Duration.zero);
    expect(() => env.duration('DRIVER'), throwsA(isA<EnvException>()));
    // The largest that fits in a Duration, and one more.
    expect(
      Env.fromMap({'D': '9223372036854775ms'}).duration('D'),
      const Duration(milliseconds: 9223372036854775),
    );
    expect(
      Env.fromMap({'D': '106751991d'}).duration('D'),
      const Duration(days: 106751991),
    );
    for (final raw in [
      '9223372036854776ms',
      '106751992d',
      '18446744073709552ms',
    ]) {
      expect(
        () => Env.fromMap({'D': raw}).duration('D'),
        throwsA(isA<EnvException>()),
        reason: raw,
      );
    }
    // A number too large for an int is refused with the variable's name.
    expect(
      () =>
          Env.fromMap({'DELAY': '99999999999999999999999ms'}).duration('DELAY'),
      throwsA(
        isA<EnvException>().having(
          (e) => e.message,
          'message',
          contains('DELAY'),
        ),
      ),
    );
    expect(env.enumValue('DRIVER', Driver.values), Driver.pgsql);
    expect(env.enumValue('NOPE', Driver.values, Driver.sqlite), Driver.sqlite);
    expect(
      () => env.enumValue('TTL', Driver.values),
      throwsA(isA<EnvException>()),
    );
    expect(env.url('URL').host, 'example.test');
    expect(() => env.url('TTL'), throwsA(isA<EnvException>()));
  });

  test('load applies the .env.{APP_ENV} overlay between the base file and overrides', () async {
    final dir = await Directory.systemTemp.createTemp('daravel_env_');
    addTearDown(() => dir.delete(recursive: true));
    await File(p.join(dir.path, '.env'))
        .writeAsString('APP_ENV=testing\nA=base\nB=base\nC=base\n');
    await File(p.join(dir.path, '.env.testing'))
        .writeAsString('B=overlay\nC=overlay\nD=\${A}-overlay\n');

    final env = await Env.load(
      basePath: dir.path,
      includePlatform: false,
      overrides: {'C': 'override'},
    );
    expect(env.string('A'), 'base');
    expect(env.string('B'), 'overlay');
    expect(env.string('C'), 'override');
    expect(env.string('D'), 'base-overlay');

    final other = await Env.load(
      basePath: dir.path,
      includePlatform: false,
      overrides: {'APP_ENV': 'production'},
    );
    expect(other.string('B'), 'base');
  });

  test('keysCutByLaravel: a `#` in a value without quotes', () {
    const contents = r'''
# A=x#y
CUT=ab#cd
export ALSO = a#b # and a comment
FIRST=#abc
TWICE=a#b
TWICE=ab
COMMENT=ab # c#d
EMPTY= #abc
SINGLE='a#b'
DOUBLE="a#b"
LINES="first
INSIDE=a#b
last"
REFERENCE=${CUT}
BARE
''';
    expect(Env.keysCutByLaravel(contents), ['CUT', 'ALSO', 'FIRST']);
    // What it is about: the value is whole here.
    expect(Env.parse(contents)['CUT'], 'ab#cd');
  });

  test('an empty key variable does not hide the key in the next one', () async {
    final dir = Directory.systemTemp.createTempSync('daravel_env_key');
    addTearDown(() => dir.deleteSync(recursive: true));
    File(p.join(dir.path, '.env.encrypted')).writeAsStringSync('sealed');
    final env = await Env.load(
      basePath: dir.path,
      includePlatform: false,
      // What a deployment leaves of a secret that is not set.
      overrides: const {
        'DARAVEL_ENV_ENCRYPTION_KEY': '',
        'LARAVEL_ENV_ENCRYPTION_KEY': 'base64:key',
      },
      decrypt: (contents, key) async => 'OPENED=$contents with $key',
    );
    expect(env.maybeString('OPENED'), 'sealed with base64:key');
  });
}
