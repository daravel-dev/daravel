// The HTTP engines are experimental (#762).
// ignore_for_file: experimental_member_use

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:daravel/daravel.dart';
import 'package:daravel_mysql/daravel_mysql.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:dartisan_cli/src/address_in_use.dart';
import 'package:dartisan_cli/src/project_commands.dart'
    show sharedReadsCheck, unixSocketCheck;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../../daravel/test/support/temp_directory.dart';

/// `doctor`: the tuning notices (worker count, log level, SQLite under
/// several isolates, the PostgreSQL pool) and that a notice never fails
/// `doctor --production`, which deployments use as a gate.
void main() {
  late Directory root;

  setUp(() {
    root = Directory.systemTemp.createTempSync('dartisan_doctor');
    File(p.join(root.path, 'pubspec.yaml')).writeAsStringSync('name: demo\n');
    Directory(p.join(root.path, 'bootstrap')).createSync();
    File(p.join(root.path, '.env')).writeAsStringSync('');
  });
  tearDown(() => deleteTempDirectory(root));

  AppFactory appWith(Map<String, String> env) =>
      () => Application.configure(basePath: root.path).withEnv({
        'APP_ENV': 'local',
        'APP_KEY':
            'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
        'APP_PORT': '0',
        'DB_DATABASE': p.join(root.path, 'database.sqlite'),
        ...env,
      }).create();

  Future<T> inProject<T>(Future<T> Function() body) =>
      IOOverrides.runZoned(body, getCurrentDirectory: () => root);

  Future<List<DoctorCheck>> diagnose(Map<String, String> env) =>
      inProject(() => DoctorCommand(appWith(env)).diagnose());

  List<String> notices(List<DoctorCheck> checks) => [
    for (final c in checks)
      if (c.status == CheckStatus.notice) c.title,
  ];

  test(
    'an encrypted file of the environment without its key is told',
    () async {
          File(p.join(root.path, '.env')).writeAsStringSync('APP_ENV=local\n');
    File(p.join(root.path, '.env.local.encrypted')).writeAsStringSync('x');
      // The file of another environment is not read at boot.
      File(p.join(root.path, '.env.staging.encrypted')).writeAsStringSync('x');
      final found = [
        for (final c in await diagnose({'APP_ENV': 'local'}))
          if (c.title.contains('encrypted')) (c.status, c.title),
      ];
      expect(found, [
        (
          CheckStatus.warning,
          '.env.local.encrypted is present but no key is set',
        ),
      ]);
    },
  );

  group('singletons', () {
    Future<List<DoctorCheck>> checksWith(
      void Function(Container c) bindings, {
      bool production = false,
    }) => inProject(
      () => DoctorCommand(
        () => Application.configure(basePath: root.path)
            .withEnv({
              'APP_ENV': production ? 'production' : 'local',
              'APP_KEY':
                  'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
              'DB_DATABASE': p.join(root.path, 'database.sqlite'),
            })
            .withBindings(bindings)
            .create(),
      ).diagnose(production: production),
    );

    Iterable<DoctorCheck> about(List<DoctorCheck> checks) =>
        checks.where((c) => '${c.title} ${c.detail}'.contains('ingleton'));

    test('one that takes a scoped service fails, named once', () async {
      for (final production in [false, true]) {
        final found = about(
          await checksWith(
            (c) => c
              ..scoped<_Tenant>((_) => _Tenant())
              ..singleton<_Reports>((c) => _Reports(c()))
              ..singleton<_Export>((c) => _Export(c())),
            production: production,
          ),
        );
        expect(found, hasLength(1));
        expect(found.single.status, CheckStatus.error);
        expect(found.single.title, contains('_Reports'));
        expect(found.single.detail, contains('_Tenant'));
        expect(found.single.detail, contains('scoped()'));
      }
    });

    test('says where it is asked for, and where it was registered', () async {
      final [found] = about(
        await checksWith(
          (c) => c
            ..scoped<_Tenant>((_) => _Tenant())
            ..singleton<_Reports>(_Reports.of),
        ),
      ).toList();
      // This file is not in the project: its path stays whole.
      expect(found.detail, matches(RegExp(r'In .*doctor_test\.dart:\d+\.$')));

      final [late] = about(
        await checksWith(
          (c) => c
            ..scoped<_Tenant>((_) => _Tenant())
            ..singleton<Future<_Reports>>((c) async {
              await Future<void>.delayed(Duration.zero);
              return _Reports.of(c);
            }),
        ),
      ).toList();
      expect(
        late.detail,
        matches(
          RegExp(
            r'In .*doctor_test\.dart:\d+, from .*doctor_test\.dart:\d+\.$',
          ),
        ),
      );
    });

    test('one that cannot be built here is noted, not failed', () async {
      final found = about(
        await checksWith(
          (c) => c.singleton<_Tenant>((_) => throw StateError('no key')),
        ),
      );
      expect(found.single.status, CheckStatus.notice);
      expect(
        found.single.detail,
        allOf(contains('_Tenant'), contains('no key')),
      );
    });

    test('one that asks for what only a middleware puts there is noted with '
        'that', () async {
      final found = about(
        await checksWith((c) => c.singleton<_Reports>((c) => _Reports(c()))),
      );
      expect(found.single.status, CheckStatus.notice);
      expect(
        found.single.detail,
        allOf(contains('_Tenant'), contains('middleware')),
      );
    });

    test('the password of a URL in an error is not shown', () async {
      final found = about(
        await checksWith(
          (c) => c.singleton<_Tenant>(
            (_) => throw StateError('no answer from amqp://app:geheim@mq/'),
          ),
        ),
      );
      expect(
        found.single.detail,
        allOf(contains('amqp://app:***@mq'), isNot(contains('geheim'))),
      );
    });

    test('others pass in one line', () async {
      final found = about(
        await checksWith((c) => c.singleton<_Tenant>((_) => _Tenant())),
      );
      expect(found.single.status, CheckStatus.ok);
    });
  });

  group('HTTP_CANCEL_ON_TIMEOUT', () {
    Future<List<String>> noticesWith(
      String? mode, {
      String env = 'production',
    }) async => notices(
      await diagnose({'APP_ENV': env, 'HTTP_CANCEL_ON_TIMEOUT': ?mode}),
    ).where((title) => title.startsWith('HTTP_CANCEL_ON_TIMEOUT')).toList();

    test('observe, set or not, is noted in production', () async {
      for (final mode in [null, '', 'observe']) {
        expect(await noticesWith(mode), [
          'HTTP_CANCEL_ON_TIMEOUT=enforce is not set',
        ], reason: '$mode');
      }
    });

    test('enforce is not, nor is anything elsewhere', () async {
      expect(await noticesWith('enforce'), isEmpty);
      expect(await noticesWith(null, env: 'local'), isEmpty);
    });
  });

  group('HTTP_MAX_QUEUE_DELAY in production', () {
    Future<List<String>> noticesWith(String? delay) async => notices(
      await diagnose({'APP_ENV': 'production', 'HTTP_MAX_QUEUE_DELAY': ?delay}),
    ).where((title) => title.startsWith('HTTP_MAX_QUEUE_DELAY')).toList();

    test('a value below the 500ms default is noted', () async {
      expect(await noticesWith('200ms'), [
        'HTTP_MAX_QUEUE_DELAY=200ms is below the 500ms default',
      ]);
      expect(await noticesWith(' 250ms'), [
        'HTTP_MAX_QUEUE_DELAY=250ms is below the 500ms default',
      ]);
    });

    test('the default, more, off and unset are not', () async {
      for (final delay in ['500ms', '1s', 'off', '0', null]) {
        expect(await noticesWith(delay), isEmpty, reason: '$delay');
      }
    });

    test('a value serve cannot read is not a note, and the rest is '
        'checked', () async {
      for (final delay in ['99999999999999999999999ms', 'soon']) {
        expect(await noticesWith(delay), isEmpty, reason: delay);
        final checks = await diagnose({
          'APP_ENV': 'production',
          'HTTP_MAX_QUEUE_DELAY': delay,
        });
        expect(
          [
            for (final c in checks)
              if (c.status == CheckStatus.error) c.title,
          ],
          contains('The server settings are refused'),
          reason: delay,
        );
      }
    });

    test('settings serve refuses are an error, and the checks that do not '
        'need them still run', () async {
      List<String> errors(List<DoctorCheck> checks) => [
        for (final c in checks)
          if (c.status == CheckStatus.error) c.title,
      ];
      for (final env in [
        {'HTTP_MAX_BODY': '-1'},
        {'HTTP_MAX_CONCURRENCY': 'auto:8-4'},
        {'HTTP_MAX_QUEUE_DELAY': 'soon'},
      ]) {
        final checks = await diagnose({
          'APP_ENV': 'production',
          'LOG_LEVEL': 'debug',
          ...env,
        });
        expect(
          errors(checks),
          contains('The server settings are refused'),
          reason: '$env',
        );
        expect(
          notices(checks),
          contains('LOG_LEVEL=debug is below warning'),
          reason: '$env',
        );
      }
    });

    test('a process count that cannot be read is an error in every '
        'environment, also beside a database pool', () async {
      final checks = await diagnose({
        'DB_CONNECTION': 'pgsql',
        'DB_HOST': '127.0.0.1',
        'DB_PORT': '1',
        'APP_PROCESSES': 'oops',
      });
      expect([
        for (final c in checks)
          if (c.status == CheckStatus.error) c.title,
      ], contains('The process settings are refused'));
    });

    test('outside production nothing is said', () async {
      final checks = await diagnose({'HTTP_MAX_QUEUE_DELAY': '200ms'});
      expect(
        notices(checks).where((t) => t.startsWith('HTTP_MAX_QUEUE_DELAY')),
        isEmpty,
      );
    });
  });

  group('Native:', () {
    Future<List<(CheckStatus, String, String?)>> native(
      Map<String, String> env, {
      ServerTransport Function(Env env)? engine,
    }) async => [
      for (final check in await inProject(
        () => DoctorCommand(() {
          final builder = Application.configure(basePath: root.path).withEnv({
            'APP_ENV': 'local',
            'APP_KEY':
                'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
            'APP_PORT': '0',
            'DB_DATABASE': p.join(root.path, 'database.sqlite'),
            ...env,
          });
          if (engine != null) {
            builder.withHttpEngine('native', engine);
          }
          return builder.create();
        }).diagnose(),
      ))
        if (check.title.startsWith('Native:'))
          (check.status, check.title, check.detail),
    ];

    test('an application without the package is served by dart:io', () async {
      expect(await native({}), [
        (
          CheckStatus.ok,
          'Native: HTTP is served by dart:io, the default',
          null,
        ),
      ]);
    });

    test('names the package, what is behind it and the machine, whether or '
        'not it is selected', () async {
      final loads = (
        CheckStatus.ok,
        'Native: daravel_fake 1.2.3 loads on this machine',
        'Library: fake_backend >=2.0.0 <3.0.0 (test_x64, glibc 2.39). '
            'Experimental.',
      );
      expect(await native({}, engine: (_) => _Engine()), [
        loads,
        (
          CheckStatus.ok,
          'Native: HTTP is served by dart:io',
          'DARAVEL_ENGINE=native selects the native engine.',
        ),
      ]);
      expect(
        await native({'DARAVEL_ENGINE': 'native'}, engine: (_) => _Engine()),
        [
          loads,
          (
            CheckStatus.ok,
            'Native: HTTP is served by the native engine '
                '(DARAVEL_ENGINE=native)',
            null,
          ),
        ],
      );
    });

    test('says why the library behind it was chosen', () async {
      final checks = await native({
        'DARAVEL_ENGINE': 'native',
      }, engine: (_) => _Engine(null, false, 'It was there.'));
      expect(
        checks.first.$3,
        endsWith('Experimental.\n         It was there.'),
      );
    });

    test('a library that does not load: dart:io serves, and why', () async {
      final checks = await native({
        'DARAVEL_ENGINE': 'native',
      }, engine: (_) => _Engine('glibc 2.17 is older than 2.28.'));
      expect(
        [for (final (status, title, _) in checks) (status, title)],
        [
          (
            CheckStatus.notice,
            'Native: daravel_fake 1.2.3 does not run on this machine',
          ),
          (
            CheckStatus.notice,
            'Native: HTTP is served by dart:io, not by the native engine',
          ),
        ],
      );
      expect(checks.first.$3, startsWith('glibc 2.17 is older than 2.28.'));
    });

    test('a DARAVEL_ENGINE the server does not start with is an '
        'error', () async {
      final unknown = await native({
        'DARAVEL_ENGINE': 'relic',
      }, engine: (_) => _Engine());
      expect(unknown.single.$1, CheckStatus.error);
      expect(
        unknown.single.$3,
        startsWith('DARAVEL_ENGINE "relic" is not an HTTP engine: use io '),
      );
      final missing = await native({'DARAVEL_ENGINE': 'native'});
      expect(missing.single.$1, CheckStatus.error);
      expect(missing.single.$3, contains('dartisan install native'));
    });

    test('what the engine refuses is an error when it is selected, a note '
        'when dart:io serves', () async {
      for (final refusal in <Object>[
        const EnvException('HTTP_NATIVE_INLINE_BODY is -1.'),
        const ConfigException('HTTP_NATIVE_INLINE_BODY is refused.'),
      ]) {
        for (final (selected, status) in [
          ('native', CheckStatus.error),
          ('io', CheckStatus.notice),
          ('', CheckStatus.notice),
        ]) {
          final checks = await native({
            'DARAVEL_ENGINE': selected,
          }, engine: (env) => throw refusal);
          final reason = '$selected, ${refusal.runtimeType}';
          expect(checks.single.$1, status, reason: reason);
          expect(
            checks.single.$3,
            contains('HTTP_NATIVE_INLINE_BODY'),
            reason: reason,
          );
        }
      }
    });

    test('a trial bind that fails is a warning when the engine is selected, '
        'a note when dart:io serves', () async {
      for (final (selected, status) in [
        ('native', CheckStatus.warning),
        ('io', CheckStatus.notice),
      ]) {
        final checks = await native({
          'DARAVEL_ENGINE': selected,
        }, engine: (_) => _Engine(null, true));
        expect(checks.single.$1, status, reason: selected);
        expect(
          checks.single.$2,
          'Native: the trial bind of daravel_fake 1.2.3 on the loopback '
          'address failed',
        );
        expect(checks.single.$3, contains('APP_HOST, which was not tried'));
      }
    });

    test('an error names the engine that was asked for', () async {
      final checks = await inProject(
        () => DoctorCommand(
          () => Application.configure(basePath: root.path)
              .withEnv({
                'APP_ENV': 'local',
                'DARAVEL_ENGINE': 'other',
                'DB_DATABASE': p.join(root.path, 'database.sqlite'),
              })
              .withHttpEngine(
                'other',
                (_) => throw const ConfigException('No key.'),
              )
              .create(),
        ).diagnose(),
      );
      final check = checks.singleWhere((c) => c.title.startsWith('Native:'));
      expect(check.status, CheckStatus.error);
      expect(
        check.title,
        'Native: the server does not start with DARAVEL_ENGINE=other',
      );
      expect(check.detail, 'No key.');
    });

    test('the versions are those pub resolved for the project', () async {
      for (final (name, version) in [
        ('daravel_fake', '4.5.6'),
        ('fake_backend', '2.1.1'),
      ]) {
        Directory(p.join(root.path, name)).createSync();
        File(p.join(root.path, name, 'pubspec.yaml'))
            .writeAsStringSync('name: $name\nversion: $version\n');
      }
      Directory(p.join(root.path, '.dart_tool')).createSync();
      File(p.join(root.path, '.dart_tool', 'package_config.json'))
          .writeAsStringSync(
            jsonEncode({
              'configVersion': 2,
              'packages': [
                for (final name in ['daravel_fake', 'fake_backend'])
                  {'name': name, 'rootUri': '../$name', 'packageUri': 'lib/'},
              ],
            }),
          );
      final checks = await native({}, engine: (_) => _Engine());
      expect(
        checks.first.$2,
        'Native: daravel_fake 4.5.6 loads on this machine',
      );
      expect(checks.first.$3, startsWith('Library: fake_backend 2.1.1 ('));
    });
  });

  test('notes a SQLite file shared by several isolates', () async {
    final checks = await diagnose({'APP_ISOLATES': '4'});
    expect(notices(checks), contains('SQLite file shared by 4 isolates'));
  });

  test('warns of a memory store split between HTTP isolates', () async {
    final checks = await diagnose({
      'APP_ISOLATES': '4',
      'CACHE_STORE': 'memory',
    });
    final check = checks.singleWhere(
      (c) => c.title == 'CACHE_STORE=memory kept in each of 4 isolates',
    );
    // Advice: doctor --production still passes.
    expect(check.status, CheckStatus.notice);
    expect(check.detail, contains('CACHE_STORE=process'));
    expect(
      (await diagnose({'APP_ISOLATES': '4', 'CACHE_STORE': 'process'}))
          .where((c) => c.title.contains('kept in each')),
      isEmpty,
    );
  });

  test('the queue settings serve refuses are an error, as when it '
      'starts', () async {
    List<DoctorCheck> refused(List<DoctorCheck> checks) => [
      for (final c in checks)
        if (c.title == 'The queue settings are refused') c,
    ];
    final memory = refused(
      await diagnose({'APP_ISOLATES': '2', 'QUEUE_CONNECTION': 'memory'}),
    );
    expect(memory.single.status, CheckStatus.error);
    expect(memory.single.detail, contains('QUEUE_CONNECTION=memory'));
    // Locks of one isolate behind a store of values shared by name.
    final locks = await inProject(
      () => DoctorCommand(
        () => Application.configure(basePath: root.path)
            .withEnv({
              'APP_ENV': 'local',
              'APP_KEY':
                  'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
              'APP_PORT': '0',
              'DB_DATABASE': p.join(root.path, 'database.sqlite'),
              'APP_ISOLATES': '3',
              'APP_PROCESSES': '2',
              'CACHE_STORE': 'database',
              'CACHE_LIMITER': 'database',
              'QUEUE_UNIQUE_LOCK_STORE': 'shared',
            })
            .withBindings(
              (c) => c.make<CacheManager>().extend(
                'shared',
                () => FileStore(root.path),
                lockStore: MemoryStore(),
              ),
            )
            .create(),
      ).diagnose(),
    );
    expect(
      refused(locks).single.detail,
      contains('QUEUE_UNIQUE_LOCK_STORE=shared keeps unique-job'),
    );
    expect(refused(await diagnose({'APP_ISOLATES': '2'})), isEmpty);
  });

  test('warns of sessions that differ between processes', () async {
    final checks = await diagnose({
      'APP_PROCESSES': '2',
      'SESSION_DRIVER': 'array',
    });
    final check = checks.singleWhere(
      (c) => c.title == 'SESSION_DRIVER=array differs between the 2 processes',
    );
    expect(check.status, CheckStatus.warning);
    expect(check.detail, startsWith('With 2 processes, SESSION_DRIVER=array '));
    expect(
      (await diagnose({'APP_PROCESSES': '2', 'SESSION_DRIVER': 'database'}))
          .where((c) => c.title.contains('differs between')),
      isEmpty,
    );
  });

  test('notes a log level below warning, not warning itself', () async {
    expect(
      notices(await diagnose({'LOG_LEVEL': 'info'})),
      contains('LOG_LEVEL=info is below warning'),
    );
    expect(
      notices(await diagnose({'LOG_LEVEL': 'warning'})),
      isNot(contains(startsWith('LOG_LEVEL'))),
    );
  });

  test('notes one isolate on a machine with more cores', () async {
    final titles = notices(await diagnose({'APP_ISOLATES': '1'}));
    if (usableProcessors > 1) {
      expect(
        titles,
        contains(
          'APP_ISOLATES=1: you are using 1 of '
          '$usableProcessors cores',
        ),
      );
    } else {
      expect(titles, isNot(contains(startsWith('APP_ISOLATES=1'))));
    }
  });

  test(
    'skips the max_connections check when PostgreSQL is unreachable',
    () async {
      final checks = await diagnose({
        'DB_CONNECTION': 'pgsql',
        'DB_HOST': '127.0.0.1',
        // Nothing listens on port 1.
        'DB_PORT': '1',
        'DB_POOL_SIZE': '5',
        'APP_ISOLATES': '3',
      });
      expect(
        notices(checks),
        contains(
          'Connection pool: 5 × 3 isolates = 15 per instance '
          '(max_connections check skipped)',
        ),
      );
    },
  );

  test(
    'the pool formula counts APP_PROCESSES and the embedded workers',
    () async {
      // Each of the 2 processes runs 3 HTTP isolates plus the embedded
      // queue worker and scheduler, each with a pool of 5: 50 connections.
      final checks = await diagnose({
        'DB_CONNECTION': 'pgsql',
        'DB_HOST': '127.0.0.1',
        'DB_PORT': '1',
        'DB_POOL_SIZE': '5',
        'APP_ISOLATES': '3',
        'APP_PROCESSES': '2',
        'SERVER_EMBED_QUEUE': 'true',
        'SERVER_EMBED_SCHEDULER': 'true',
      });
      expect(
        notices(checks),
        contains(
          'Connection pool: 5 × (3 isolates + 2 embedded) × 2 processes = 50 '
          'per instance (max_connections check skipped)',
        ),
      );
    },
  );

  test('the pool formula names what a swap of SERVER_SWAP takes', () async {
    const settings = {
      'DB_CONNECTION': 'pgsql',
      'DB_HOST': '127.0.0.1',
      'DB_PORT': '1',
      'DB_POOL_SIZE': '5',
      'APP_ISOLATES': '3',
      'SERVER_SWAP': 'true',
    };
    expect(
      notices(await diagnose(settings)),
      contains(
        'Connection pool: 5 × 3 isolates = 15, 30 during a swap per instance '
        '(max_connections check skipped)',
      ),
    );
    // Not read there: its processes swap without it.
    expect(
      notices(await diagnose({...settings, 'APP_PROCESSES': '2'})),
      contains(
        startsWith('Connection pool: 5 × 3 isolates × 2 processes = 30 '),
      ),
    );
  });

  test('says what a server would start with, as its start line', () async {
    DoctorCheck? sizing(List<DoctorCheck> checks) => [
      for (final c in checks)
        if (c.title == 'What a server starts with') c,
    ].firstOrNull;
    final check = sizing(await diagnose({'APP_ISOLATES': 'auto'}));
    expect(check?.status, CheckStatus.notice);
    expect(
      check?.detail,
      'APP_ISOLATES=auto: 1 HTTP isolate (SQLite: one isolate writes).',
    );
    // Numbers given: nothing was sized.
    expect(sizing(await diagnose({'APP_ISOLATES': '2'})), isNull);
  });

  test('CACHE_STORE unset is the process store: auto is not held for '
      'it', () async {
    final checks = await diagnose(const {
      'DB_CONNECTION': 'pgsql',
      'DB_HOST': '127.0.0.1',
      'DB_PORT': '1',
    });
    final line = [
      for (final c in checks)
        if (c.title == 'What a server starts with') c.detail,
    ].single;
    expect(line, isNot(contains('CACHE_STORE')));
    expect(
      line,
      startsWith(
        'APP_ISOLATES=auto (the default): ${planServerSizing(isolates: null, pool: null, server: true, processors: usableProcessors, memory: usableMemory, budget: isolateRunBudget()).isolates} HTTP',
      ),
    );
  });

  group('APP_ISOLATES unset is auto:', () {
    DoctorCheck? sizing(List<DoctorCheck> checks) => [
      for (final c in checks)
        if (c.title == 'What a server starts with') c,
    ].firstOrNull;

    test('the start line says it is the default, and the note of one isolate '
        'is not made', () async {
      final checks = await diagnose(const {});
      expect(
        sizing(checks)?.detail,
        'APP_ISOLATES=auto (the default): 1 HTTP isolate (SQLite: one '
        'isolate writes).',
      );
      expect(notices(checks), isNot(contains(startsWith('APP_ISOLATES=1'))));
    });

    test(
      'a store of one isolate that only the booted application shows: '
      'held as a server holds it, booted once',
      () async {
        final plan = planServerSizing(
          isolates: null,
          pool: null,
          server: true,
          processors: usableProcessors,
          memory: usableMemory,
          budget: isolateRunBudget(),
        );
        var created = 0;
        final checks = await inProject(
          () => DoctorCommand(() {
            created++;
            return Application.configure(basePath: root.path)
                .withEnv({
                  'APP_ENV': 'local',
                  'APP_KEY':
                      'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
                  'APP_PORT': '0',
                  'DB_CONNECTION': 'pgsql',
                  'DB_HOST': '127.0.0.1',
                  'DB_PORT': '1',
                  'CACHE_STORE': 'local',
                })
                .withCacheStore('local', (c) => MemoryStore())
                .create();
          }).diagnose(),
        );
        expect(created, 1);
        expect(
          sizing(checks)?.detail,
          'APP_ISOLATES=auto (the default): 1 HTTP isolate (CACHE_STORE=local '
          'keeps its state in each isolate; seen once booted, so the database '
          'pool and hashing were sized for ${plan.isolates}). Database pool: '
          '${plan.pool} each, ${plan.pool} connections at most.',
        );
        expect(
          notices(checks),
          contains(
            'Connection pool: ${plan.pool} × 1 isolates = ${plan.pool} per '
            'instance (max_connections check skipped)',
          ),
        );
        expect(
          notices(checks),
          isNot(contains(startsWith('CACHE_STORE=local kept in each'))),
        );
      },
      skip:
          planServerSizing(
                isolates: null,
                pool: null,
                server: true,
                processors: usableProcessors,
                memory: usableMemory,
                budget: isolateRunBudget(),
              ).isolates ==
              1
          ? 'auto is one isolate here anyway'
          : null,
    );
  });

  test('DB_POOL_SIZE=auto: the pool the server sizes', () async {
    final checks = await diagnose({
      'DB_CONNECTION': 'pgsql',
      'DB_HOST': '127.0.0.1',
      'DB_PORT': '1',
      'DB_POOL_SIZE': 'auto',
      'APP_ISOLATES': '6',
    });
    expect(
      notices(checks),
      contains(
        'Connection pool: 6 × 6 isolates = 36 per instance '
        '(max_connections check skipped)',
      ),
    );
  });

  test(
    'APP_ISOLATES=auto is sized for the VM flags of the server',
    () async {
      final checks = await inProject(
        () => DoctorCommand(
          appWith({
            'DB_CONNECTION': 'pgsql',
            'DB_HOST': '127.0.0.1',
            'DB_PORT': '1',
            'DB_POOL_SIZE': '5',
            'APP_ISOLATES': 'auto',
            'HASH_CONCURRENCY': '1',
          }),
          dartVmOptions: '--new_gen_semi_max_size=8',
        ).diagnose(),
      );
      // (4 - 1) ~/ 2
      expect(
        notices(checks),
        contains(
          'Connection pool: 5 × 1 isolates = 5 per instance '
          '(max_connections check skipped)',
        ),
      );
    },
    skip:
        planServerSizing(
              isolates: 'auto',
              pool: null,
              server: true,
              hashing: 1,
              processors: usableProcessors,
              memory: usableMemory,
              budget: isolateRunBudget(),
            ).isolates ==
            1
        ? 'one isolate without the flags too'
        : null,
  );

  AppFactory appWithConnection(
    Map<String, String> env,
    ConnectionConfig connection,
  ) =>
      () => Application.configure(basePath: root.path)
          .withEnv({
            'APP_ENV': 'local',
            'APP_KEY':
                'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
            'APP_PORT': '0',
            'DB_CONNECTION': 'main',
            ...env,
          })
          .withDatabaseConnection('main', (env) => connection)
          .create();

  test('a pool the driver reads its own way is not counted', () async {
    final checks = await inProject(
      () => DoctorCommand(
        appWithConnection(
          const {},
          ConnectionConfig(
            driver: 'sqlite',
            database: p.join(root.path, 'database.sqlite'),
            options: const {'pool': false},
          ),
        ),
      ).diagnose(),
    );
    expect(notices(checks), isNot(contains(startsWith('Connection pool'))));
  });

  test('a connection without a pool opens the driver\'s 10', () async {
    final checks = await inProject(
      () => DoctorCommand(
        appWithConnection(
          const {'DB_POOL_SIZE': '6', 'APP_ISOLATES': '3'},
          const ConnectionConfig(
            driver: 'pgsql',
            host: '127.0.0.1',
            port: 1,
            database: 'x',
            options: {'pool': null},
          ),
        ),
      ).diagnose(),
    );
    expect(
      notices(checks),
      contains(
        'Connection pool: 10 × 3 isolates = 30 per instance '
        '(max_connections check skipped)',
      ),
    );
  });

  test(
    'APP_ISOLATES=0 serves in the process: one isolate holds a pool',
    () async {
      final checks = await diagnose({
        'DB_CONNECTION': 'pgsql',
        'DB_HOST': '127.0.0.1',
        'DB_PORT': '1',
        'DB_POOL_SIZE': '5',
        'APP_ISOLATES': '0',
      });
      expect(
        notices(checks),
        contains(
          'Connection pool: 5 × 1 isolates = 5 per instance '
          '(max_connections check skipped)',
        ),
      );
    },
  );

  test('APP_PROCESSES=0 is one process', () async {
    final checks = await diagnose({
      'DB_CONNECTION': 'pgsql',
      'DB_HOST': '127.0.0.1',
      'DB_PORT': '1',
      'DB_POOL_SIZE': '5',
      'APP_ISOLATES': '3',
      'APP_PROCESSES': '0',
    });
    expect(
      notices(checks),
      contains(
        'Connection pool: 5 × 3 isolates = 15 per instance '
        '(max_connections check skipped)',
      ),
    );
  });

  test('the pool formula counts the custom embedded workers', () async {
    final checks = await diagnose({
      'DB_CONNECTION': 'pgsql',
      'DB_HOST': '127.0.0.1',
      'DB_PORT': '1',
      'DB_POOL_SIZE': '5',
      'APP_ISOLATES': '3',
      'SERVER_EMBED_WORKERS': 'probe',
    });
    expect(
      notices(checks),
      contains(
        'Connection pool: 5 × (3 isolates + 1 embedded) = 20 per instance '
        '(max_connections check skipped)',
      ),
    );
  });

  test('the pool formula counts each embedded queue worker (#493)', () async {
    final checks = await diagnose({
      'DB_CONNECTION': 'pgsql',
      'DB_HOST': '127.0.0.1',
      'DB_PORT': '1',
      'DB_POOL_SIZE': '5',
      'APP_ISOLATES': '3',
      'SERVER_EMBED_QUEUE': 'true',
      'SERVER_EMBED_QUEUE_WORKERS': 'default;media*2',
    });
    expect(
      notices(checks),
      contains(
        'Connection pool: 5 × (3 isolates + 3 embedded) = 30 per instance '
        '(max_connections check skipped)',
      ),
    );
  });

  test('the pool check covers MySQL and MariaDB too', () async {
    for (final driver in ['mysql', 'mariadb']) {
      final checks = await diagnose({
        'DB_CONNECTION': driver,
        'DB_HOST': '127.0.0.1',
        'DB_PORT': '1',
        'DB_POOL_SIZE': '4',
        'APP_ISOLATES': '2',
      });
      expect(
        notices(checks),
        contains(
          'Connection pool: 4 × 2 isolates = 8 per instance '
          '(max_connections check skipped)',
        ),
        reason: driver,
      );
    }
  });

  test(
    'compares the pool with max_connections of a MySQL/MariaDB server',
    () async {
      final url = Platform.environment['DARAVEL_TEST_MYSQL']!;
      Application factory() => Application.configure(basePath: root.path)
          .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
          .withDatabaseDriver('mariadb', MySqlDriver.fromConfig)
          .withEnv({
            'APP_ENV': 'local',
            'APP_KEY':
                'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
            'APP_PORT': '0',
            'DB_URL': url,
            'APP_ISOLATES': '2',
          })
          .create();
      final checks = await inProject(() => DoctorCommand(factory).diagnose());
      final pool = [
        for (final c in checks)
          if (c.title.startsWith('Connection pool:')) c,
      ];
      expect(pool, hasLength(1));
      // `pool=` in the URL or DB_POOL_SIZE (10) times 2 isolates, against
      // the server's real limit (151 on MySQL, 151 on MariaDB by default).
      expect(
        pool.single.title,
        matches(
          RegExp(
            r'^Connection pool: \d+ × 2 isolates = \d+ of '
            r'max_connections=\d+$',
          ),
        ),
      );
      expect(pool.single.status, isNot(CheckStatus.notice));
    },
    skip: (Platform.environment['DARAVEL_TEST_MYSQL'] ?? '').isEmpty
        ? 'DARAVEL_TEST_MYSQL not set'
        : false,
  );

  test('the MySQL session time zone: UTC passes, any other offset is a '
      'notice with the message of the driver, which never fails the gate', () {
    final utc = mysqlSessionTimeZoneCheck('mysql', 0);
    expect(utc.status, CheckStatus.ok);
    expect(utc.title, 'Database session time zone: UTC');
    expect(mysqlSessionTimeZoneCheck('mysql', '0').status, CheckStatus.ok);

    final set = mysqlSessionTimeZoneCheck('mysql', '25200', timeZone: '+07:00');
    expect(set.status, CheckStatus.notice);
    expect(set.title, 'Database session time zone is UTC+07:00, not UTC');
    expect(
      set.detail,
      MySqlDriver.sessionOffsetWarning('mysql', 25200, timeZone: '+07:00'),
    );
    final behind = mysqlSessionTimeZoneCheck('reports', -3600);
    expect(behind.status, CheckStatus.notice);
    expect(behind.title, contains('UTC-01:00'));
    expect(behind.detail, contains('DB_TIMEZONE is not set'));
    expect(behind.detail, startsWith('MySQL connection [reports]: '));
    expect(behind.detail, MySqlDriver.sessionOffsetWarning('reports', -3600));

    final unknown = mysqlSessionTimeZoneCheck('mysql', null);
    expect(unknown.status, CheckStatus.notice);
    expect(unknown.title, 'Database session time zone not checked');
  });

  test(
    'reads the session time zone of a MySQL/MariaDB server: a notice with '
    'DB_TIMEZONE=+07:00, none with +00:00',
    () async {
      final url = Platform.environment['DARAVEL_TEST_MYSQL']!;
      Future<DoctorCheck> zone(String timeZone) async {
        Application factory() => Application.configure(basePath: root.path)
            .withDatabaseDriver('mysql', MySqlDriver.fromConfig)
            .withEnv({
              'APP_ENV': 'local',
              'APP_KEY':
                  'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
              'APP_PORT': '0',
              'DB_CONNECTION': 'mysql',
              'DB_URL': '$url?timezone=${Uri.encodeQueryComponent(timeZone)}',
            })
            .create();
        final checks = await inProject(() => DoctorCommand(factory).diagnose());
        return checks.singleWhere(
          (c) => c.title.startsWith('Database session time zone'),
        );
      }

      final utc = await zone('+00:00');
      expect(utc.status, CheckStatus.ok, reason: '${utc.detail}');
      final east = await zone('+07:00');
      expect(east.status, CheckStatus.notice);
      expect(east.title, 'Database session time zone is UTC+07:00, not UTC');
      expect(east.detail, contains('DB_TIMEZONE=+07:00'));
    },
    skip: (Platform.environment['DARAVEL_TEST_MYSQL'] ?? '').isEmpty
        ? 'DARAVEL_TEST_MYSQL not set'
        : false,
  );

  Future<int> gate(Map<String, String> env) async {
    final runner = CommandRunner<int>('dartisan', 'test')
      ..addCommand(DoctorCommand(appWith(env)));
    return await inProject<int?>(
          () => runner.run(['doctor', '--production']),
        ) ??
        0;
  }

  List<String> titled(List<DoctorCheck> checks, CheckStatus status) => [
    for (final c in checks)
      if (c.status == status) c.title,
  ];

  test('notices never fail doctor --production', () async {
    final code = await gate({
      'APP_ENV': 'production',
      'QUEUE_CONNECTION': 'database',
      'APP_ISOLATES': '4',
      'LOG_LEVEL': 'debug',
      // Notes under production, never failures.
      'APP_URL': 'http://api.example.test',
      'HASH_DRIVER': 'pbkdf2',
    });
    expect(code, 0);
  });

  group('APP_PORT held by another listener', () {
    late Process holder;
    late int holderPort;

    // The server being replaced on a redeploy: another process, listening
    // as `serve` does (`shared: true`). In this process the VM would refuse
    // the second bind itself, with no errno.
    setUp(() async {
      final script = File(p.join(root.path, 'hold_port.dart'))
        ..writeAsStringSync('''
import 'dart:io';

Future<void> main() async {
  final socket = await ServerSocket.bind('127.0.0.1', 0, shared: true);
  stdout.writeln(socket.port);
  await stdin.drain<void>();
  await socket.close();
}
''');
      holder = await Process.start(Platform.resolvedExecutable, [script.path]);
      holderPort = int.parse(
        await holder.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first,
      );
    });
    tearDown(() async {
      await holder.stdin.close();
      await holder.exitCode;
    });

    Map<String, String> envOn(int port) => {
      'APP_ENV': 'production',
      'QUEUE_CONNECTION': 'database',
      'APP_HOST': '127.0.0.1',
      'APP_PORT': '$port',
    };

    test('is a notice: doctor --production passes and says so', () async {
      final output = StringBuffer();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(DoctorCommand(appWith(envOn(holderPort))));
      final code = await IOOverrides.runZoned(
        () => runner.run(['doctor', '--production']),
        getCurrentDirectory: () => root,
        stdout: () => _Captured(output),
      );
      expect(
        output.toString(),
        contains('Port 127.0.0.1:$holderPort is in use'),
      );
      expect(code, 0, reason: '$output');
    });

    test('names both causes', () async {
      final checks = await inProject(
        () =>
            DoctorCommand(appWith(envOn(holderPort)))
                .diagnose(production: true),
      );
      final port = checks.singleWhere(
        (c) => c.title == 'Port 127.0.0.1:$holderPort is in use',
      );
      expect(port.status, CheckStatus.notice);
      expect(
        port.detail,
        allOf(
          startsWith('Expected while the server being replaced still runs'),
          contains('otherwise another program holds it'),
        ),
      );
    });

    test('an address this machine does not have fails the gate', () async {
      // TEST-NET-1 (RFC 5737): never a local address.
      final env = {...envOn(holderPort), 'APP_HOST': '192.0.2.1'};
      final output = StringBuffer();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(DoctorCommand(appWith(env)));
      final code = await IOOverrides.runZoned(
        () => runner.run(['doctor', '--production']),
        getCurrentDirectory: () => root,
        stdout: () => _Captured(output),
      );
      expect(code, 1, reason: '$output');
      final checks = await inProject(
        () => DoctorCommand(appWith(env)).diagnose(production: true),
      );
      final port = checks.singleWhere((c) => c.title.startsWith('Port '));
      expect(port.status, CheckStatus.warning);
      expect(port.title, 'Port 192.0.2.1:$holderPort cannot be bound');
      expect(port.detail, contains('APP_HOST'));
      expect(port.detail, isNot(contains('server being replaced')));
    });

    test('a free port is ok', () async {
      final free = await ServerSocket.bind('127.0.0.1', 0);
      final port = free.port;
      await free.close();
      final checks = await inProject(
        () => DoctorCommand(appWith(envOn(port))).diagnose(production: true),
      );
      expect(
        checks.singleWhere((c) => c.title.startsWith('Port ')),
        isA<DoctorCheck>()
            .having((c) => c.status, 'status', CheckStatus.ok)
            .having((c) => c.title, 'title', 'Port 127.0.0.1:$port is free'),
      );
    });
  });

  group('addressInUse', () {
    SocketException withCode(int code, [String message = 'bind failed']) =>
        SocketException(
          'Failed to create server socket',
          osError: OSError(message, code),
        );

    test('the address-in-use errno of this platform', () {
      final code = Platform.isWindows
          ? 10048
          : Platform.isMacOS || Platform.isIOS
          ? 48
          : 98;
      expect(addressInUse(withCode(code)), isTrue);
    });

    test('another errno is not, nor the in-use errno of another platform', () {
      // EADDRNOTAVAIL and EACCES on Linux.
      expect(addressInUse(withCode(99)), isFalse);
      expect(addressInUse(withCode(13)), isFalse);
      if (Platform.isLinux) {
        expect(addressInUse(withCode(48)), isFalse);
        expect(addressInUse(withCode(10048)), isFalse);
      }
    });

    test('the message when there is no errno', () {
      expect(
        addressInUse(const SocketException('Address already in use')),
        isTrue,
      );
      expect(
        addressInUse(
          const SocketException(
            'Failed',
            osError: OSError('Address already in use'),
          ),
        ),
        isTrue,
      );
      expect(
        addressInUse(
          const SocketException(
            'Only one usage of each socket address (protocol/network '
            'address/port) is normally permitted.',
          ),
        ),
        isTrue,
      );
      expect(addressInUse(const SocketException('Permission denied')), isFalse);
    });
  });

  Future<List<DoctorCheck>> diagnoseProduction(Map<String, String> env) =>
      inProject(
        () =>
            DoctorCommand(appWith({'APP_ENV': 'production', ...env}))
                .diagnose(production: true),
      );

  const vmOption = 'DART_VM_OPTIONS=--new_gen_semi_max_size=128';

  test('--production suggests processes for four isolates in one', () async {
    final checks = await diagnoseProduction({'APP_ISOLATES': '4'});
    final advice = checks.singleWhere(
      (c) => c.title == 'APP_ISOLATES=4 in one process',
    );
    expect(advice.status, CheckStatus.notice);
    final half = usableProcessors ~/ 2;
    expect(
      advice.detail,
      contains('try APP_PROCESSES=${half < 1 ? 1 : half} with APP_ISOLATES=2'),
    );
    // Advice for production only: plain doctor stays quiet.
    expect(
      notices(await diagnose({'APP_ISOLATES': '4'})),
      isNot(contains('APP_ISOLATES=4 in one process')),
    );
  });

  test('no process advice once APP_PROCESSES > 1', () async {
    final checks = await diagnoseProduction({
      'APP_ISOLATES': '4',
      'APP_PROCESSES': '2',
      'CACHE_STORE': 'database',
      'CACHE_LIMITER': 'database',
      'QUEUE_UNIQUE_LOCK_STORE': 'database',
    });
    expect([
      for (final c in checks) c.title,
    ], isNot(contains(startsWith('APP_ISOLATES=4'))));
    expect(
      titled(checks, CheckStatus.error),
      isNot(contains(startsWith('APP_PROCESSES='))),
    );
    // The stores serve refuses with several processes (ADR-027).
    final unshared = await diagnoseProduction({
      'APP_ISOLATES': '2',
      'APP_PROCESSES': '2',
    });
    expect(
      titled(unshared, CheckStatus.error),
      contains(
        'APP_PROCESSES=2 with per-process state: CACHE_STORE=process, '
        'CACHE_LIMITER=process, QUEUE_UNIQUE_LOCK_STORE=process',
      ),
    );
    // Still an error when the server settings are refused as well.
    final refusedToo = await diagnoseProduction({
      'APP_ISOLATES': '2',
      'APP_PROCESSES': '2',
      'HTTP_MAX_BODY': '-1',
    });
    expect(
      titled(refusedToo, CheckStatus.error),
      containsAll([
        'The server settings are refused',
        'APP_PROCESSES=2 with per-process state: CACHE_STORE=process, '
            'CACHE_LIMITER=process, QUEUE_UNIQUE_LOCK_STORE=process',
      ]),
    );
    // A process count or an opt-out that cannot be read is an error too,
    // beside the refused server settings.
    for (final unreadable in [
      {'APP_PROCESSES': 'oops'},
      {'APP_PROCESSES': '2', 'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'perhaps'},
    ]) {
      final checks = await diagnoseProduction({
        'HTTP_MAX_BODY': '-1',
        ...unreadable,
      });
      final errors = titled(checks, CheckStatus.error);
      expect(errors, contains('The server settings are refused'));
      expect(
        errors,
        contains('The process settings are refused'),
        reason: '$unreadable',
      );
    }
    final why = refusedToo.firstWhere(
      (c) => c.title == 'The server settings are refused',
    );
    expect(why.detail, allOf(contains('HTTP_MAX_BODY'), contains('-1')));
    final accepted = await diagnoseProduction({
      'APP_ISOLATES': '2',
      'APP_PROCESSES': '2',
      'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
    });
    expect(
      titled(accepted, CheckStatus.error),
      isNot(contains(startsWith('APP_PROCESSES='))),
    );
  });

  group('a disk on this machine (#735)', () {
    Future<List<DoctorCheck>> diagnoseMedia(
      Map<String, String> env, {
      bool production = false,
    }) => inProject(
      () => DoctorCommand(
        () => Application.configure(basePath: root.path)
            .withEnv({
              'APP_ENV': production ? 'production' : 'local',
              'APP_KEY':
                  'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
              'APP_PORT': '0',
              'DB_DATABASE': p.join(root.path, 'database.sqlite'),
              ...env,
            })
            .withSharedDisk(
              'MEDIA_DISK',
              (config) => 'public',
              holds: 'media files',
            )
            .create(),
      ).diagnose(production: production),
    );
    List<String> diskChecks(List<DoctorCheck> checks) => [
      for (final c in checks)
        if (c.title.startsWith('MEDIA_DISK')) '${c.status.name}: ${c.title}',
    ];

    test('APP_CLUSTERED=true, or production with it unset, notes it as the '
        'server warns, and --production does not fail on it', () async {
      for (final (env, production) in [
        ({'APP_CLUSTERED': 'true'}, false),
        ({'APP_CLUSTERED': 'true'}, true),
        (<String, String>{}, true),
      ]) {
        final checks = await diagnoseMedia(env, production: production);
        expect(diskChecks(checks), [
          'notice: MEDIA_DISK=public keeps its files on this machine',
        ], reason: '$env $production');
        expect(
          checks.singleWhere((c) => c.title.startsWith('MEDIA_DISK')).detail,
          contains('FILESYSTEM_SHARED_DISKS'),
        );
      }
    });

    test('a shared disk, APP_CLUSTERED=false or another environment says '
        'nothing', () async {
      for (final (env, production) in [
        ({'APP_CLUSTERED': 'true', 'FILESYSTEM_SHARED_DISKS': 'public'}, false),
        ({'APP_CLUSTERED': 'false'}, true),
        (<String, String>{}, false),
      ]) {
        expect(
          diskChecks(await diagnoseMedia(env, production: production)),
          isEmpty,
          reason: '$env $production',
        );
      }
    });
  });

  group('APP_CLUSTERED (#734)', () {
    const shared = {
      'CACHE_STORE': 'database',
      'CACHE_LIMITER': 'database',
      'QUEUE_UNIQUE_LOCK_STORE': 'database',
    };
    List<String> clusterChecks(List<DoctorCheck> checks) => [
      for (final c in checks)
        if (c.title.startsWith('APP_CLUSTERED')) '${c.status.name}: ${c.title}',
    ];

    test('=true with unshared stores is an error, as serve refuses', () async {
      for (final run in [diagnose, diagnoseProduction]) {
        final checks = await run({'APP_CLUSTERED': 'true'});
        expect(clusterChecks(checks), [
          'error: APP_CLUSTERED=true with state other instances would not '
              'see: CACHE_STORE=process, CACHE_LIMITER=process, '
              'QUEUE_UNIQUE_LOCK_STORE=process',
        ]);
        final check = checks.singleWhere(
          (c) => c.title.startsWith('APP_CLUSTERED'),
        );
        expect(check.detail, contains('serve refuses to start'));
      }
    });

    test('=true with shared stores, or the opt-out, says nothing', () async {
      expect(
        clusterChecks(await diagnose({'APP_CLUSTERED': 'true', ...shared})),
        isEmpty,
      );
      expect(
        clusterChecks(
          await diagnose({
            'APP_CLUSTERED': 'true',
            'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
          }),
        ),
        isEmpty,
      );
    });

    test('unset or false says nothing, so --production does not fail on '
        'the warning serve logs', () async {
      for (final env in [
        <String, String>{},
        {'APP_CLUSTERED': 'false'},
      ]) {
        final checks = await diagnoseProduction(env);
        expect(clusterChecks(checks), isEmpty, reason: '$env');
        expect(
          [
            for (final c in checks)
              if (c.detail?.contains('APP_CLUSTERED') ?? false) c.title,
          ],
          isEmpty,
          reason: '$env',
        );
      }
    });

    test('an opt-out that is not a boolean is read only where serve reads '
        'it', () async {
      // Unshared stores: serve parses it, and refuses to start.
      expect(
        clusterChecks(
          await diagnose({
            'APP_CLUSTERED': 'true',
            'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'y',
          }),
        ),
        [
          'error: APP_CLUSTERED=true with '
              'APP_PROCESSES_ALLOW_UNSHARED_STATE=y, which is not a boolean',
        ],
      );
      // Shared stores: serve never reads it, and starts.
      expect(
        clusterChecks(
          await diagnose({
            'APP_CLUSTERED': 'true',
            'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'y',
            ...shared,
          }),
        ),
        isEmpty,
      );
    });

    test('a value that is not a boolean is an error', () async {
      expect(clusterChecks(await diagnose({'APP_CLUSTERED': 'maybe'})), [
        'error: APP_CLUSTERED=maybe is not a boolean',
      ]);
    });

    test('names the stores that serveWith refuses, store by store', () async {
      // The two must agree on every setting and store.
      for (final setting in shared.keys) {
        for (final store in [
          'memory',
          'array',
          'process',
          'file',
          'database',
        ]) {
          final env = {'APP_CLUSTERED': 'true', ...shared, setting: store};
          final doctor = clusterChecks(await diagnose(env));
          Object? refused;
          try {
            // Two isolates over an in-memory database: refused right
            // after the APP_CLUSTERED check, so nothing is served.
            await Application.serveWith(
              appWith({...env, 'DB_DATABASE': ':memory:'}),
              host: '127.0.0.1',
              port: 0,
              isolates: 2,
            );
          } on ConfigException catch (e) {
            refused = e.message;
          }
          Container.setRoot(null);
          final clustered =
              refused is String && refused.startsWith('APP_CLUSTERED=true');
          expect(
            clustered,
            store != 'database',
            reason: '$setting=$store: $refused',
          );
          expect(
            doctor,
            clustered
                ? [
                    'error: APP_CLUSTERED=true with state other instances '
                        'would not see: $setting=$store',
                  ]
                : isEmpty,
            reason: '$setting=$store',
          );
          if (clustered) {
            expect(refused, contains('between them: $setting=$store.'));
          }
        }
      }
    });
  });

  group('what serve refuses, by the rule of the server:', () {
    const shared = {
      'CACHE_STORE': 'database',
      'CACHE_LIMITER': 'database',
      'QUEUE_UNIQUE_LOCK_STORE': 'database',
    };
    final names = RegExp(r'between them: (.*?)\. Point them');
    final own = <String, CacheStore Function(Container c)>{
      'shared': (c) => DatabaseStore(c.make<DatabaseManager>()),
      'of the machine': (_) => FileStore(p.join(root.path, 'own')),
      'of each process': (c) => ProcessStore(c.make<CoordinatorChannel>()),
      'of each isolate': (_) => MemoryStore(),
    };

    AppFactory app(
      Map<String, String> env, {
      Map<String, CacheStore Function(Container c)> stores = const {},
      String? idempotent,
    }) => () {
      var builder = Application.configure(basePath: root.path).withEnv({
        'APP_ENV': 'local',
        'APP_KEY':
            'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
        'APP_PORT': '0',
        'DB_DATABASE': p.join(root.path, 'database.sqlite'),
        ...env,
      });
      for (final MapEntry(key: name, value: make) in stores.entries) {
        builder = builder.withCacheStore(name, make);
      }
      return builder
          .withRouting(
            api: (r) {
              final route = r.post('/orders', (_) => Response.noContent());
              if (idempotent != null) {
                route.idempotent(store: idempotent);
              }
            },
          )
          .create();
    };

    /// What `serveWith` throws for the application, which it never serves:
    /// two isolates over an in-memory database are refused after the stores.
    Future<String> served(
      Map<String, String> env, {
      Map<String, CacheStore Function(Container c)> stores = const {},
      String? idempotent,
    }) async {
      try {
        await Application.serveWith(
          app(
            {...env, 'DB_DATABASE': ':memory:', 'LOG_CHANNEL': 'null'},
            stores: stores,
            idempotent: idempotent,
          ),
          host: '127.0.0.1',
          port: 0,
          isolates: 2,
        );
      } on ConfigException catch (error) {
        return error.message;
      } finally {
        Container.setRoot(null);
      }
      fail('serveWith was to refuse the in-memory database');
    }

    test('the stores of APP_PROCESSES and APP_CLUSTERED', () async {
      final seen = <String>{};
      final wrong = <String>[];
      for (final (mode, title) in [
        ({'APP_PROCESSES': '2'}, 'APP_PROCESSES=2 with per-process state: '),
        (
          {'APP_CLUSTERED': 'true'},
          'APP_CLUSTERED=true with state other instances would not see: ',
        ),
      ]) {
        for (final name in ['memory', 'array', 'process', 'file', 'mine']) {
          for (final MapEntry(key: kind, value: make) in {
            'built in': null,
            ...own,
          }.entries) {
            if (name == 'mine' && make == null) {
              continue;
            }
            for (final setting in [...shared.keys, 'idempotent']) {
              final env = {
                ...mode,
                ...shared,
                if (setting != 'idempotent') setting: name,
              };
              final stores = {name: ?make};
              final idempotent = setting == 'idempotent' ? name : null;
              final refused = names.firstMatch(
                await served(env, stores: stores, idempotent: idempotent),
              )?[1];
              final checks = await inProject(
                () => DoctorCommand(
                  app(env, stores: stores, idempotent: idempotent),
                ).diagnose(),
              );
              final said = [
                for (final c in checks)
                  if (c.status == CheckStatus.error &&
                      c.title.startsWith(title))
                    c.title.substring(title.length),
              ].join();
              if (said != (refused ?? '')) {
                wrong.add(
                  '${mode.keys.single} $setting=$name, $kind: '
                  'serve [$refused], doctor [$said]',
                );
              }
              seen.add('$kind: ${refused != null}');
            }
          }
        }
      }
      expect(wrong, isEmpty);
      expect(
        seen,
        containsAll([
          'built in: true',
          'built in: false',
          'shared: false',
          'of the machine: false',
          'of each process: true',
        ]),
      );
    });

    test('an in-memory SQLite database with an embedded worker', () async {
      const title = 'In-memory SQLite cannot be shared across isolates';
      for (final (env, refused) in [
        (const <String, String>{}, false),
        (const {'SERVER_EMBED_QUEUE': 'true'}, true),
        (const {'SERVER_EMBED_SCHEDULER': 'true'}, true),
      ]) {
        final checks = await diagnose({
          'APP_ISOLATES': '1',
          'DB_DATABASE': ':memory:',
          ...env,
        });
        expect(
          titled(checks, CheckStatus.error).contains(title),
          refused,
          reason: '$env',
        );
      }
    });

    test('an embedded worker nothing registered', () async {
      final checks = await diagnose({'SERVER_EMBED_WORKERS': 'nobody'});
      final check = checks.singleWhere(
        (c) => c.title == 'The embedded workers are refused',
      );
      expect(check.status, CheckStatus.error);
      expect(check.detail, contains('Unknown embedded worker [nobody]'));
    });

    test('a store of your own that outlives the process keeps what a JWT '
        'guard and an idempotent route need, whatever its name', () async {
      for (final (name, MapEntry(key: kind, value: make)) in [
        for (final name in ['memory', 'mine'])
          for (final entry in own.entries) (name, entry),
      ]) {
        final checks = await inProject(
          () => DoctorCommand(
            () => Application.configure(basePath: root.path)
                .withEnv({
                  'APP_ENV': 'production',
                  'APP_KEY':
                      'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
                  'APP_PORT': '0',
                  'DB_DATABASE': p.join(root.path, 'database.sqlite'),
                  'CACHE_STORE': name,
                })
                .withCacheStore(name, make)
                .withAuth(
                  (auth) => auth.jwt<DoctorUser>(
                    'jwt',
                    ModelUserProvider<DoctorUser>(DoctorUser.definition),
                  ),
                )
                .withRouting(
                  api: (r) => r
                      .post('/orders', (_) => Response.noContent())
                      .idempotent(),
                )
                .create(),
          ).diagnose(),
        );
        expect(
          titled(
            checks,
            CheckStatus.warning,
          ).where((title) => title.contains('$name cache store')),
          hasLength(kind.startsWith('of each') ? 2 : 0),
          reason: '$name $kind',
        );
      }
    });
  });

  test('--production prints the VM option with several workers', () async {
    for (final env in [
      {'APP_ISOLATES': '2'},
      {
        'APP_ISOLATES': '1',
        'APP_PROCESSES': '2',
        'APP_PROCESSES_ALLOW_UNSHARED_STATE': 'true',
      },
    ]) {
      expect(
        notices(await diagnoseProduction(env)),
        contains(vmOption),
        reason: '$env',
      );
    }
    expect(
      notices(await diagnoseProduction({'APP_ISOLATES': '1'})),
      isNot(contains(vmOption)),
    );
  });

  group('isolates the Dart VM runs at a time:', () {
    const title =
        'More isolates can be busy at once than the Dart VM runs at a time';
    late int workers;

    // `Concurrency.maxWorkers` is the smaller of the processors and 4.
    setUp(() {
      workers = Concurrency.maxWorkers;
      Concurrency.maxWorkers = 4;
    });
    tearDown(() => Concurrency.maxWorkers = workers);

    Future<List<DoctorCheck>> diagnoseWith(
      Map<String, String> env, {
      String vm = '',
      bool production = false,
    }) => inProject(
      () => DoctorCommand(
        appWith({if (production) 'APP_ENV': 'production', ...env}),
        dartVmOptions: vm,
      ).diagnose(production: production),
    );

    test('a note when the HTTP isolates and their pools are more', () async {
      // 1 + 2 * (1 + 8 + 4) = 27.
      final checks = await diagnoseWith({
        'APP_ISOLATES': '2',
        'HASH_CONCURRENCY': '8',
      });
      final check = checks.singleWhere((c) => c.title == title);
      expect(check.status, CheckStatus.notice);
      expect(
        check.detail,
        allOf([
          startsWith(
            'Up to 27 isolates of one server process can be busy at once',
          ),
          contains(
            '2 HTTP isolates (APP_ISOLATES), each with up to 8 hashing '
            'isolates (HASH_CONCURRENCY) and 4 Concurrency workers; the '
            'main isolate',
          ),
          contains('the Dart VM runs 16 at a time with its default flags'),
          endsWith(
            'DART_VM_OPTIONS in the environment doctor runs in: not set. '
            'The VM does not read it from .env.',
          ),
        ]),
      );
    });

    test('HASH_CONCURRENCY unset: no note for one or two HTTP isolates, '
        'whatever the processors', () async {
      // The default leaves the budget to them (#574): one per processor
      // was 1 + 48 + 4 = 53 for one HTTP isolate on 48.
      for (final isolates in ['1', '2']) {
        for (final hashing in [
          <String, String>{},
          {'HASH_CONCURRENCY': '0'},
        ]) {
          expect(
            notices(await diagnoseWith({'APP_ISOLATES': isolates, ...hashing})),
            isNot(contains(title)),
            reason: 'APP_ISOLATES=$isolates $hashing',
          );
        }
      }
    });

    test('HASH_CONCURRENCY unset: the default is held against '
        'DART_VM_OPTIONS of the environment doctor runs in', () async {
      // 8 MB: 4 at a time, nothing left: 1 hashing isolate, 1 + 1 + 4 = 6.
      final checks = await diagnoseWith({
        'APP_ISOLATES': '1',
      }, vm: '--new_gen_semi_max_size=8');
      expect(
        checks.singleWhere((c) => c.title == title).detail,
        allOf([
          startsWith('Up to 6 isolates'),
          contains(
            '(the HTTP isolate with up to 1 hashing isolate '
            '(HASH_CONCURRENCY) and 4 Concurrency workers)',
          ),
          contains(
            'the Dart VM runs 4 at a time with this --new_gen_semi_max_size',
          ),
        ]),
      );
    });

    test('no note within it, and one more isolate brings it', () async {
      // 1 + 11 + 4 = 16.
      const env = {'APP_ISOLATES': '1', 'HASH_CONCURRENCY': '11'};
      expect(notices(await diagnoseWith(env)), isNot(contains(title)));
      // And the scheduler beside it: 17.
      final checks = await diagnoseWith({
        ...env,
        'SERVER_EMBED_SCHEDULER': 'true',
      });
      expect(
        checks.singleWhere((c) => c.title == title).detail,
        allOf([
          startsWith('Up to 17 isolates'),
          contains('; 1 embedded isolate)'),
        ]),
      );
    });

    test('DART_VM_OPTIONS of the environment moves the number', () async {
      const env = {'APP_ISOLATES': '2', 'HASH_CONCURRENCY': '8'};
      // 27 isolates: 64 MB run 32 at a time, 32 MB run 16.
      expect(
        notices(
          await diagnoseWith(
            env,
            vm: '--old_gen_heap_size=2048,--new_gen_semi_max_size=64',
          ),
        ),
        isNot(contains(title)),
      );
      final checks = await diagnoseWith(env, vm: '--new_gen_semi_max_size=32');
      expect(
        checks.singleWhere((c) => c.title == title).detail,
        allOf([
          contains(
            'the Dart VM runs 16 at a time with this --new_gen_semi_max_size',
          ),
          contains('doctor runs in: --new_gen_semi_max_size=32. The VM'),
        ]),
      );
    });

    test('DART_VM_OPTIONS in .env does not count: the VM does not read it '
        'there', () async {
      final checks = await diagnoseWith({
        'APP_ISOLATES': '2',
        'HASH_CONCURRENCY': '8',
        'DART_VM_OPTIONS': '--new_gen_semi_max_size=128',
      });
      expect(notices(checks), contains(title));
    });

    test('it is a note under --production too: the gate passes', () async {
      const env = {
        'APP_ENV': 'production',
        'QUEUE_CONNECTION': 'database',
        'APP_ISOLATES': '2',
        'HASH_CONCURRENCY': '8',
        'LOG_LEVEL': 'warning',
      };
      final checks = await diagnoseWith(env, production: true);
      expect(titled(checks, CheckStatus.notice), contains(title));
      expect(await gate(env), 0);
    });
  });

  test('doctor --production needs APP_ENV=production', () async {
    // The production-only checks are skipped under any other environment,
    // so the gate used to pass on a configuration never deployed as such.
    expect(await gate({'APP_ENV': 'local'}), 1);
    final checks = await inProject(
      () =>
          DoctorCommand(appWith({'APP_ENV': 'staging'}))
              .diagnose(production: true),
    );
    expect(titled(checks, CheckStatus.error), [
      'doctor --production with APP_ENV=staging',
    ]);
    // Without the flag the same configuration is not an error.
    expect(
      titled(await diagnose({'APP_ENV': 'staging'}), CheckStatus.error),
      isEmpty,
    );
  });

  test('a default guard that nobody registered: a warning, and a note with '
      '--production, which a container starts with', () async {
    Future<List<DoctorCheck>> checks(
      Map<String, String> env, {
      bool production = false,
      bool guard = true,
    }) async {
      final builder = Application.configure(basePath: root.path).withEnv({
        'APP_ENV': 'production',
        'APP_KEY':
            'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
        'DB_DATABASE': p.join(root.path, 'database.sqlite'),
        ...env,
      });
      if (guard) {
        builder.withAuth(
          (auth) => auth.viaRequest<DoctorUser>('web', (_) => null),
        );
      }
      return [
        for (final check in await inProject(
          () => DoctorCommand(builder.create).diagnose(production: production),
        ))
          if (check.title.startsWith('The default auth guard')) check,
      ];
    }

    final unset = (await checks(const {})).single;
    expect(unset.status, CheckStatus.warning);
    expect(unset.title, 'The default auth guard [token] is not registered');
    expect(unset.detail, allOf(contains('AUTH_GUARD'), contains('web')));
    expect(
      (await checks(const {'AUTH_GUARD': 'wbe'})).single.title,
      contains('[wbe]'),
    );
    expect(
      (await checks(const {}, production: true)).single.status,
      CheckStatus.notice,
    );
    expect(await checks(const {'AUTH_GUARD': 'web'}), isEmpty);
    expect(await checks(const {}, guard: false), isEmpty);
  });

  test('production: a JWT denylist in a volatile cache store warns', () async {
    AppFactory jwtApp(Map<String, String> env) =>
        () => Application.configure(basePath: root.path)
            .withEnv({
              'APP_ENV': 'production',
              'APP_KEY':
                  'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
              'APP_PORT': '0',
              'DB_DATABASE': p.join(root.path, 'database.sqlite'),
              ...env,
            })
            .withAuth(
              (auth) => auth.jwt<DoctorUser>(
                'jwt',
                ModelUserProvider<DoctorUser>(DoctorUser.definition),
              ),
            )
            .create();
    Future<List<String>> warnings(Map<String, String> env) async => titled(
      await inProject(() => DoctorCommand(jwtApp(env)).diagnose()),
      CheckStatus.warning,
    );
    // Unset is the process store.
    expect(
      await warnings(const {}),
      contains('JWT denylist in the process cache store in production'),
    );
    expect(
      await warnings(const {'CACHE_STORE': 'memory'}),
      contains('JWT denylist in the memory cache store in production'),
    );
    expect(
      await warnings(const {'CACHE_STORE': 'database'}),
      isNot(contains(startsWith('JWT denylist'))),
    );
    // Without a JWT guard the store does not matter.
    expect(
      titled(await diagnose({'APP_ENV': 'production'}), CheckStatus.warning),
      isNot(contains(startsWith('JWT denylist'))),
    );
  });

  test('production: answers of idempotent routes in a volatile cache store '
      'warn', () async {
    Future<List<String>> warnings(
      Map<String, String> env, {
      String? store,
    }) async => [
      for (final title in titled(
        await inProject(
          () => DoctorCommand(
            () => Application.configure(basePath: root.path)
                .withEnv({
                  'APP_ENV': 'production',
                  'APP_KEY':
                      'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
                  'APP_PORT': '0',
                  'DB_DATABASE': p.join(root.path, 'database.sqlite'),
                  ...env,
                })
                .withRouting(
                  api: (r) => r
                      .post('/orders', (_) => Response.noContent())
                      .idempotent(store: store),
                )
                .create(),
          ).diagnose(),
        ),
        CheckStatus.warning,
      ))
        if (title.startsWith('Idempotent')) title,
    ];
    // Unset is the process store.
    expect(await warnings(const {}), [
      'Idempotent routes in the process cache store in production',
    ]);
    expect(await warnings(const {'CACHE_STORE': 'database'}), isEmpty);
    expect(await warnings(const {}, store: 'database'), isEmpty);
    expect(await warnings(const {'CACHE_STORE': 'database'}, store: 'memory'), [
      'Idempotent routes in the memory cache store in production',
    ]);
    // Without such a route the store does not matter.
    expect(
      titled(await diagnose({'APP_ENV': 'production'}), CheckStatus.warning),
      isNot(contains(startsWith('Idempotent'))),
    );
  });

  test('production: an idempotent route that a guest may call without a '
      'throttle is a notice', () async {
    Future<Iterable<DoctorCheck>> notices(
      List<String> middleware, {
      bool global = false,
    }) async => (await inProject(
      () => DoctorCommand(
        () => Application.configure(basePath: root.path)
            .withEnv({
              'APP_ENV': 'production',
              'APP_KEY':
                  'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
              'APP_PORT': '0',
              'DB_DATABASE': p.join(root.path, 'database.sqlite'),
              'CACHE_STORE': 'database',
            })
            .withMiddleware((m) {
              m.group('limited', ['throttle:60,1']);
              if (global) {
                m.use([
                  ThrottleMiddleware.fromParams(const ['60', '1']),
                ]);
              }
            })
            .withRouting(
              api: (r) => r
                  .post('/orders', (_) => Response.noContent())
                  .middleware(middleware)
                  .idempotent(),
            )
            .create(),
      ).diagnose(),
    )).where((check) => check.title.startsWith('Idempotent'));

    final open = (await notices(const [])).single;
    expect(open.status, CheckStatus.notice);
    expect(open.title, 'Idempotent route without throttle or auth');
    expect(open.detail, contains('POST /api/orders'));
    expect(await notices(const ['throttle:60,1']), isEmpty);
    expect(await notices(const ['limited']), isEmpty);
    expect(await notices(const ['auth']), isEmpty);
    expect(await notices(const [], global: true), isEmpty);
  });

  test('production: header and multipart limits turned off warn', () async {
    final checks = await diagnose({
      'APP_ENV': 'production',
      'HTTP_MAX_HEADER_BYTES': '0',
      'HTTP_MAX_HEADERS': '0',
      'HTTP_MULTIPART_MAX_PARTS': '0',
      'HTTP_MULTIPART_MAX_PART_HEADER_BYTES': '0',
      'HTTP_SEND_TIMEOUT': '0',
    });
    expect(
      titled(checks, CheckStatus.warning),
      containsAll([
        'HTTP_MAX_HEADER_BYTES, HTTP_MAX_HEADERS=0 in production',
        'HTTP_MULTIPART_MAX_PARTS, HTTP_MULTIPART_MAX_PART_HEADER_BYTES=0 '
            'in production',
        'HTTP_SEND_TIMEOUT=0 in production',
      ]),
    );
    // The defaults (unset) do not warn.
    final defaults = await diagnose({'APP_ENV': 'production'});
    expect(
      titled(defaults, CheckStatus.warning),
      isNot(contains(contains('HTTP_MAX_HEADER'))),
    );
    expect(
      titled(defaults, CheckStatus.warning),
      isNot(contains(contains('HTTP_MULTIPART'))),
    );
  });

  test('production: the send timeout of the engine that serves warns when it '
      'is off', () async {
    Future<List<String>> warned(Map<String, String> env) async => titled(
      await diagnose({'APP_ENV': 'production', ...env}),
      CheckStatus.warning,
    ).where((title) => title.contains('SEND_TIMEOUT')).toList();
    const native = {'DARAVEL_ENGINE': 'native'};
    const off = ['HTTP_SEND_TIMEOUT=0 in production'];
    const nativeOff = ['HTTP_NATIVE_SEND_TIMEOUT=0 in production'];
    expect(await warned(const {}), isEmpty, reason: 'the default, 300 s');
    expect(await warned(const {'HTTP_SEND_TIMEOUT': '0'}), off);
    // The native engine takes its own first.
    expect(await warned({...native, 'HTTP_SEND_TIMEOUT': '0'}), off);
    expect(
      await warned({
        ...native,
        'HTTP_SEND_TIMEOUT': '0',
        'HTTP_NATIVE_SEND_TIMEOUT': '30',
      }),
      isEmpty,
    );
    expect(
      await warned({...native, 'HTTP_NATIVE_SEND_TIMEOUT': '0'}),
      nativeOff,
    );
    // Which dart:io does not read.
    expect(await warned(const {'HTTP_NATIVE_SEND_TIMEOUT': '0'}), isEmpty);
    expect(
      await warned(const {
        'HTTP_SEND_TIMEOUT': '0',
        'HTTP_NATIVE_SEND_TIMEOUT': '30',
      }),
      off,
    );
  });

  test('production: a JSON depth off or above 1 024 warns', () async {
    Future<List<String>> warned(Map<String, String> env) async => titled(
      await diagnose({'APP_ENV': 'production', ...env}),
      CheckStatus.warning,
    ).where((title) => title.startsWith('HTTP_JSON_MAX_DEPTH')).toList();
    expect(await warned(const {}), isEmpty, reason: 'the default, 512');
    expect(await warned(const {'HTTP_JSON_MAX_DEPTH': '1024'}), isEmpty);
    expect(await warned(const {'HTTP_JSON_MAX_DEPTH': '64'}), isEmpty);
    expect(await warned(const {'HTTP_JSON_MAX_DEPTH': '1025'}), [
      'HTTP_JSON_MAX_DEPTH=1025 in production',
    ]);
    expect(await warned(const {'HTTP_JSON_MAX_DEPTH': '0'}), [
      'HTTP_JSON_MAX_DEPTH=0 in production',
    ]);
  });

  test('body limits: shown by type; turned off in production warns', () async {
    List<String> limits(List<DoctorCheck> checks) => [
      for (final title in titled(checks, CheckStatus.ok))
        if (title.startsWith('Body limits')) title,
    ];
    expect(limits(await diagnose(const {})), [
      'Body limits: JSON 1 MiB, form 1 MiB, other 50 MiB',
    ]);
    // Never above HTTP_MAX_BODY; 0 is no limit of its own.
    expect(
      limits(
        await diagnose(const {
          'HTTP_MAX_BODY': '524288',
          'HTTP_MAX_JSON_BODY': '0',
          'HTTP_MAX_FORM_BODY': '2048',
        }),
      ),
      ['Body limits: JSON 512 KiB, form 2 KiB, other 512 KiB'],
    );
    // BodyLimitsMiddleware replaces the engine's JSON and form limits, and
    // is never above HTTP_MAX_BODY either.
    Future<List<DoctorCheck>> withMiddleware(
      Map<String, String> env,
    ) => inProject(
      () => DoctorCommand(
        () => Application.configure(basePath: root.path)
            .withEnv({
              'APP_ENV': 'local',
              'APP_KEY':
                  'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
              'APP_PORT': '0',
              'DB_DATABASE': p.join(root.path, 'database.sqlite'),
              ...env,
            })
            .withMiddleware(
              (m) => m.use(const [BodyLimitsMiddleware(json: 5 << 20)]),
            )
            .create(),
      ).diagnose(),
    );
    expect(limits(await withMiddleware(const {})), [
      'Body limits (BodyLimitsMiddleware): JSON 5 MiB, form 1 MiB, '
          'other 50 MiB',
    ]);
    expect(limits(await withMiddleware(const {'HTTP_MAX_BODY': '524288'})), [
      'Body limits (BodyLimitsMiddleware): JSON 512 KiB, form 512 KiB, '
          'other 512 KiB',
    ]);
    expect(limits(await withMiddleware(const {'HTTP_MAX_BODY': '0'})), [
      'Body limits (BodyLimitsMiddleware): JSON 5 MiB, form 1 MiB, '
          'other 50 MiB',
    ]);
    expect(
      titled(
        await diagnose(const {
          'APP_ENV': 'production',
          'HTTP_MAX_JSON_BODY': '0',
          'HTTP_MAX_FORM_BODY': '0',
        }),
        CheckStatus.warning,
      ),
      contains('HTTP_MAX_JSON_BODY, HTTP_MAX_FORM_BODY=0 in production'),
    );
    expect(
      titled(await diagnose({'APP_ENV': 'production'}), CheckStatus.warning),
      isNot(contains(contains('HTTP_MAX_JSON_BODY'))),
    );
  });

  test('production: no APP_KEY is an error, weak hashing warns', () async {
    final checks = await diagnose({
      'APP_ENV': 'production',
      'APP_KEY': '',
      'HASH_VERIFY': 'false',
      'BCRYPT_ROUNDS': '4',
      'APP_URL': 'http://api.example.test',
      'HTTP_MAX_BODY': '0',
    });
    expect(
      titled(checks, CheckStatus.error),
      contains('APP_KEY is not set in production'),
    );
    expect(
      titled(checks, CheckStatus.warning),
      containsAll([
        'HASH_VERIFY=false in production',
        'BCRYPT_ROUNDS=4 in production',
        'HTTP_MAX_BODY=0 in production',
      ]),
    );
    expect(
      notices(checks),
      containsAll([
        'APP_URL=http://api.example.test is plain http',
        'Secrets are in a plain .env',
      ]),
    );
    expect(
      notices(checks),
      isNot(contains('APP_URL is https; the server itself speaks plain HTTP')),
    );
    // TLS ends at a proxy: requests see https only from a trusted one.
    final https = await diagnose({
      'APP_ENV': 'production',
      'APP_URL': 'https://api.example.test',
    });
    expect(
      notices(https),
      contains('APP_URL is https; the server itself speaks plain HTTP'),
    );
    // Laravel's defaults pass, and none of it fires outside production.
    final defaults = await diagnose({'APP_ENV': 'production'});
    expect(
      titled(defaults, CheckStatus.warning),
      isNot(contains(startsWith('HASH_'))),
    );
    final local = await diagnose({
      'APP_KEY': '',
      'HASH_VERIFY': 'false',
      'BCRYPT_ROUNDS': '4',
    });
    expect([
      ...titled(local, CheckStatus.error),
      ...titled(local, CheckStatus.warning),
    ], isNot(contains(contains('in production'))));
  });

  test('names how many short reads share a connection, and why', () {
    String? found(String driver, Map<String, String> values) {
      final env = Env.fromMap(values);
      final config = DatabaseConfig.fromEnv(env, basePath: '/srv');
      final check = sharedReadsCheck(config.connections[driver], env);
      return check == null
          ? null
          : '${check.status.name}: ${check.title}. ${check.detail}';
    }

    const native = {'DARAVEL_ENGINE': 'native'};
    const io = {'DARAVEL_ENGINE': 'io'};
    expect(
      found('pgsql', native),
      allOf(
        startsWith('ok: Shared reads: up to 8 short reads use one connection'),
        contains('the default with DARAVEL_ENGINE=native'),
        contains('DB_PGSQL_SHARED_READS=0'),
      ),
    );
    expect(
      found('mariadb', native),
      allOf(contains('DB_MYSQL_SHARED_READS=0'), contains('ProxySQL')),
    );
    expect(
      found('pgsql', {...io, 'DB_PGSQL_SHARED_READS': '4'}),
      allOf(contains('up to 4'), contains('DB_PGSQL_SHARED_READS=4')),
    );
    expect(
      found('mysql', {...native, 'DB_MYSQL_SHARED_READS': '0'}),
      allOf(contains('none'), contains('DB_MYSQL_SHARED_READS=0')),
    );
    expect(found('pgsql', io), isNull);
    expect(found('mysql', io), isNull);
    expect(found('sqlite', native), isNull);
    expect(found('pgsql', {...native, 'DB_PGSQL_CLIENT': 'package'}), isNull);
    expect(sharedReadsCheck(null, Env.fromMap(native)), isNull);
  });

  group('a database on this machine that is reached over TCP', () {
    Future<String?> found(
      Map<String, String> env, {
      Map<String, Object?>? server,
      String socket = '/var/run/postgresql/.s.PGSQL.5432',
    }) async {
      final config = DatabaseConfig.fromEnv(Env.fromMap(env), basePath: '/srv');
      final check = await unixSocketCheck(
        config.connections[config.defaultConnection],
        (sql) async => [server ?? (throw StateError('no answer'))],
        hasUrl: env.containsKey('DB_URL'),
        hostname: 'here',
        isSocket: (path) => path == socket,
      );
      return check == null
          ? null
          : '${check.status.name}: ${check.title}. ${check.detail}';
    }

    const pgsql = {'DB_CONNECTION': 'pgsql'};
    const postgres = {'host': '127.0.0.1', 'port': '5432'};
    const mysql = {'DB_CONNECTION': 'mysql', 'DB_HOST': 'localhost'};
    const mysqld = {'host': 'here', 'port': 3306, 'path': '/run/mysqld.sock'};

    test('a notice with the setting for its Unix socket', () async {
      expect(
        await found(pgsql, server: postgres),
        allOf(
          startsWith('notice: The database is on this machine'),
          contains('DB_HOST=/var/run/postgresql connects'),
          contains('pg_hba.conf'),
          isNot(contains('DB_SSLMODE')),
        ),
      );
      expect(
        await found(
          {...pgsql, 'DB_HOST': '::1', 'DB_SSLMODE': 'require'},
          server: {...postgres, 'host': '::1'},
          socket: '/tmp/.s.PGSQL.5432',
        ),
        allOf(contains('DB_HOST=/tmp connects'), contains('DB_SSLMODE out')),
      );
      expect(
        await found(mysql, server: mysqld, socket: '/run/mysqld.sock'),
        allOf(
          contains('DB_SOCKET=/run/mysqld.sock connects'),
          contains("'localhost'"),
          contains('if several run here'),
          isNot(contains('DB_URL')),
        ),
      );
    });

    test('with DB_URL, whose host and sslmode win, it says what to take out '
        'there', () async {
      expect(
        await found({
          'DB_URL': 'postgres://app:x@127.0.0.1/shop?sslmode=require',
        }, server: postgres),
        allOf(
          contains('DB_HOST=/var/run/postgresql connects'),
          contains('Take the host out of DB_URL'),
          contains('sslmode out'),
        ),
      );
      expect(
        await found(
          {'DB_URL': 'mysql://app:x@127.0.0.1/shop'},
          server: mysqld,
          socket: '/run/mysqld.sock',
        ),
        allOf(contains('DB_SOCKET='), isNot(contains('Take the host out'))),
      );
    });

    test('nothing without a socket of that server here', () async {
      // A tunnel: the server has another address than the one called.
      expect(
        await found({...pgsql, 'DB_HOST': '127.0.0.2'}, server: postgres),
        isNull,
      );
      // In a container: its own address, name, or port.
      expect(
        await found(pgsql, server: {...postgres, 'host': '172.17.0.2'}),
        isNull,
      );
      expect(
        await found({...pgsql, 'DB_PORT': '5433'}, server: postgres),
        isNull,
      );
      expect(
        await found(
          mysql,
          server: {...mysqld, 'host': 'f00d'},
          socket: '/run/mysqld.sock',
        ),
        isNull,
      );
      expect(await found(pgsql, server: postgres, socket: '/else'), isNull);
      expect(await found(mysql, server: mysqld), isNull);
      // It does not say.
      expect(await found(pgsql), isNull);
    });

    test('nothing for another machine, a socket already, or SQLite', () async {
      expect(
        await found({...pgsql, 'DB_HOST': 'db.internal'}, server: postgres),
        isNull,
      );
      expect(
        await found({
          ...pgsql,
          'DB_HOST': '/var/run/postgresql',
        }, server: postgres),
        isNull,
      );
      expect(
        await found(
          {...mysql, 'DB_SOCKET': '/run/mysqld.sock'},
          server: mysqld,
          socket: '/run/mysqld.sock',
        ),
        isNull,
      );
      expect(await found({}, server: postgres), isNull);
    });
  }, testOn: '!windows');

  test('DB_IDLE_TRANSACTION_TIMEOUT: shown for PostgreSQL and MariaDB, a '
      'notice on MySQL', () {
    ConnectionConfig of(String driver, [String? seconds]) => ConnectionConfig(
      driver: driver,
      database: 'app',
      options: {'idle_transaction_timeout': seconds},
    );
    expect(idleTransactionTimeoutCheck(null), isNull);
    expect(idleTransactionTimeoutCheck(of('pgsql')), isNull);
    expect(idleTransactionTimeoutCheck(of('pgsql', '0')), isNull);
    final pgsql = idleTransactionTimeoutCheck(of('pgsql', '15'))!;
    expect(pgsql.status, CheckStatus.ok);
    expect(pgsql.title, 'Idle transaction timeout: 15s');
    expect(pgsql.detail, contains('idle_in_transaction_session_timeout'));
    expect(
      idleTransactionTimeoutCheck(of('mariadb', '15'))!.detail,
      contains('(idle_transaction_timeout)'),
    );
    expect(
      idleTransactionTimeoutCheck(of('mysql', '15'))!.status,
      CheckStatus.notice,
    );
    expect(idleTransactionTimeoutCheck(of('sqlite', '15')), isNull);
  });

  group('the MCP server in .mcp.json', () {
    void mcpJson(Object? daravel) => File(p.join(root.path, '.mcp.json'))
        .writeAsStringSync(
          jsonEncode({
            'mcpServers': {
              'other': {'command': 'powershell'},
              'daravel': ?daravel,
            },
          }),
        );

    test('nothing to say without one, or with what mcp:install writes', () {
      expect(mcpConfigCheck(root.path), isNull, reason: 'no .mcp.json');
      mcpJson(null);
      expect(mcpConfigCheck(root.path), isNull, reason: 'no daravel server');
      installMcp(root.path);
      expect(mcpConfigCheck(root.path), isNull);
      mcpJson(mcpDdevServerEntry);
      expect(mcpConfigCheck(root.path), isNull, reason: 'DDEV');
    });

    test('a shell of one operating system', () {
      for (final shell in [
        'powershell',
        'pwsh',
        r'C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe',
        'cmd.exe',
        'bash',
        '/bin/sh',
        'zsh',
      ]) {
        mcpJson({
          'command': shell,
          'args': ['-File', 'scripts/mcp-serve.ps1'],
        });
        final check = mcpConfigCheck(root.path);
        expect(check?.status, CheckStatus.warning, reason: shell);
        expect(check?.title, contains('one operating system'));
        expect(check?.detail, contains('dartisan mcp:install --force'));
        expect(check?.detail, contains('dart tool/dartisan_mcp.dart'));
      }
    });

    test('dart run, which compiles on every start', () {
      mcpJson(mcpDartRunServerEntry);
      final check = mcpConfigCheck(root.path);
      expect(check?.status, CheckStatus.warning);
      expect(check?.title, contains('dart run'));
      expect(check?.detail, contains('dartisan mcp:install'));
      // dart.exe too, and with its arguments in another form.
      mcpJson({
        'command': 'dart.exe',
        'args': ['run', 'bin/dartisan.dart', 'mcp:serve', '--allow-write'],
      });
      expect(mcpConfigCheck(root.path)?.title, contains('dart run'));
    });

    test('a script the project does not have', () {
      mcpJson(mcpServerEntry);
      final check = mcpConfigCheck(root.path);
      expect(check?.status, CheckStatus.warning);
      expect(check?.title, contains('tool/dartisan_mcp.dart'));
      expect(check?.detail, contains('dartisan mcp:install'));
    });

    test('a file that is not JSON', () {
      File(p.join(root.path, '.mcp.json')).writeAsStringSync('{ not json');
      expect(mcpConfigCheck(root.path)?.status, CheckStatus.warning);
    });

    test('doctor runs it, but not for --production', () async {
      mcpJson({
        'command': 'powershell',
        'args': ['-File', 'scripts/mcp-serve.ps1'],
      });
      bool warns(List<DoctorCheck> checks) => checks.any(
        (c) =>
            c.status == CheckStatus.warning &&
            c.title.contains('one operating system'),
      );
      expect(warns(await diagnose({})), isTrue);
      final production = await inProject(
        () => DoctorCommand(appWith({})).diagnose(production: true),
      );
      expect(warns(production), isFalse);
    });
  });

  test("package_config.json resolved on another system", () {
    final dir = Directory(p.join(root.path, ".dart_tool"))..createSync();
    final config = File(p.join(dir.path, "package_config.json"));
    expect(
      packageConfigCheck(root.path, windows: false),
      isNull,
      reason: "no file",
    );

    config.writeAsStringSync(
      '{"packages": [{"name": "daravel", "rootUri": "file:///C:/Users/dev/AppData/Local/Pub/Cache/hosted/pub.dev/daravel-1.17.0"}]}',
    );
    final linux = packageConfigCheck(root.path, windows: false);
    expect(linux?.status, CheckStatus.error);
    expect(linux?.detail, contains("ddev exec dart pub get"));
    expect(packageConfigCheck(root.path, windows: true), isNull);

    config.writeAsStringSync(
      '{"packages": [{"name": "daravel", "rootUri": "file:///home/dev/.pub-cache/hosted/pub.dev/daravel-1.17.0"}, {"name": "app", "rootUri": "../"}]}',
    );
    expect(packageConfigCheck(root.path, windows: false), isNull);
    expect(
      packageConfigCheck(root.path, windows: true)?.status,
      CheckStatus.error,
    );
  });

  test(
    'doctor --fix-tooling resolves the packages again on this system',
    timeout: const Timeout(Duration(minutes: 2)),
    () async {
      // A package_config.json from the other kind of system.
      final dir = Directory(p.join(root.path, '.dart_tool'))..createSync();
      final foreign = Platform.isWindows
          ? 'file:///home/dev/.pub-cache/hosted/pub.dev/path-1.9.0'
          : 'file:///C:/Users/dev/AppData/Local/Pub/Cache/hosted/pub.dev/path-1.9.0';
      File(p.join(dir.path, 'package_config.json')).writeAsStringSync(
        '{"configVersion": 2, "packages": [{"name": "path", "rootUri": "$foreign", "packageUri": "lib/"}]}',
      );
      File(p.join(root.path, 'pubspec.yaml'))
          .writeAsStringSync('name: demo\nenvironment:\n  sdk: ^3.0.0\n');
      final broken = await inProject(
        () => DoctorCommand(appWith(const {})).diagnose(),
      );
      expect(
        titled(broken, CheckStatus.error),
        contains(startsWith('Packages resolved on')),
      );
      final fixed = await inProject(
        () => DoctorCommand(appWith(const {})).diagnose(fixTooling: true),
      );
      expect(
        titled(fixed, CheckStatus.error),
        isNot(contains(startsWith('Packages resolved on'))),
      );
      expect(
        titled(fixed, CheckStatus.ok),
        contains('Packages resolved again on this system (--fix-tooling)'),
      );
      expect(
        packageConfigCheck(root.path, windows: Platform.isWindows),
        isNull,
      );
    },
  );

  group('jobs nobody takes (#453)', () {
    const daravelJob = '{"job":"SendWelcome","data":{}}';
    const laravelJob =
        r'{"job":"Illuminate\\Queue\\CallQueuedHandler@call",'
        r'"data":{"commandName":"App\\Jobs\\Report","command":"O:8:..."}}';

    /// Creates the jobs table in the database file (kept for the next boot)
    /// with jobs available for ten minutes (one on `default`, two on
    /// `lifecycle`) and, never counted, one on `fresh` (just now), one on
    /// `reserved` (taken by a worker) and one on `delayed` (dispatched ten
    /// minutes ago with a delay that has not run out).
    Future<void> fillJobs({List<(String, String)> extra = const []}) async {
      final now = Clock.now().millisecondsSinceEpoch ~/ 1000;
      final old = now - 600;
      Map<String, Object?> job(
        String queue,
        int at, {
        int? reserved,
        int? created,
        String payload = daravelJob,
      }) => {
        'queue': queue,
        'payload': payload,
        'attempts': 0,
        'reserved_at': reserved,
        'available_at': at,
        'created_at': created ?? at,
      };
      await DB.manager.statement(
        'CREATE TABLE jobs (id INTEGER PRIMARY KEY, queue TEXT, '
        'payload TEXT, attempts INTEGER, reserved_at INTEGER, '
        'available_at INTEGER, created_at INTEGER)',
      );
      await DB.table('jobs').insert(job('default', old));
      await DB.table('jobs').insert(job('lifecycle', old));
      await DB.table('jobs').insert(job('lifecycle', old));
      await DB.table('jobs').insert(job('fresh', now));
      await DB.table('jobs').insert(job('reserved', old, reserved: now));
      await DB.table('jobs').insert(job('delayed', now + 600, created: old));
      for (final (queue, payload) in extra) {
        await DB.table('jobs').insert(job(queue, old, payload: payload));
      }
    }

    /// `waitingJobsChecks` in an application with [env] (the database queue
    /// unless it says otherwise) after [fillJobs] with [extra], and
    /// [before] run in the booted application.
    Future<List<DoctorCheck>> checksWith(
      Map<String, String> env, {
      Duration waiting = const Duration(minutes: 5),
      List<(String, String)> extra = const [],
      Future<void> Function(Application app)? before,
    }) async {
      final app = appWith({'QUEUE_CONNECTION': 'database', ...env})();
      await app.boot();
      try {
        return await app.run(() async {
          await fillJobs(extra: extra);
          await before?.call(app);
          return waitingJobsChecks(app, waiting: waiting);
        });
      } finally {
        await app.shutdown();
      }
    }

    test('the embedded worker on the default queue only', () async {
      final checks = await checksWith({'SERVER_EMBED_QUEUE': 'true'});
      expect(checks.map((c) => c.title), [
        '1 job(s) on queue [default] waiting over 5 minutes',
        '2 job(s) on queue [lifecycle] waiting over 5 minutes',
      ]);
      expect(checks.every((c) => c.status == CheckStatus.notice), isTrue);
      expect(checks.first.detail, contains('behind or not running'));
      expect(
        checks.last.detail,
        contains('`SERVER_EMBED_QUEUES=default,lifecycle`'),
      );
    });

    test('SERVER_EMBED_QUEUES lists the queue', () async {
      final checks = await checksWith({
        'SERVER_EMBED_QUEUE': 'true',
        'SERVER_EMBED_QUEUES': 'default, lifecycle',
      });
      expect(checks, hasLength(2));
      expect(
        checks.map((c) => c.detail),
        everyElement(contains('behind or not running')),
      );
    });

    test(
      'SERVER_EMBED_QUEUES set but empty: the worker takes nothing',
      () async {
        final checks = await checksWith({
          'SERVER_EMBED_QUEUE': 'true',
          'SERVER_EMBED_QUEUES': '',
        });
        expect(
          checks.first.detail,
          allOf(
            contains('consumes no queue'),
            contains('`SERVER_EMBED_QUEUES=default,lifecycle`'),
          ),
        );
      },
    );

    test('QUEUE_DEFAULT is the queue the embedded worker takes', () async {
      final checks = await checksWith({
        'SERVER_EMBED_QUEUE': 'true',
        'QUEUE_DEFAULT': 'main',
      });
      expect(
        checks.first.detail,
        allOf(
          contains('consumes main only'),
          contains('`SERVER_EMBED_QUEUES=main,default,lifecycle`'),
        ),
      );
    });

    test('several queues it misses get one value', () async {
      final checks = await checksWith(
        {'SERVER_EMBED_QUEUE': 'true'},
        extra: [('reports', daravelJob)],
      );
      expect(checks.map((c) => c.title), hasLength(3));
      for (final check in checks.skip(1)) {
        expect(
          check.detail,
          contains('`SERVER_EMBED_QUEUES=default,lifecycle,reports`'),
        );
      }
    });

    test('SERVER_EMBED_QUEUE_WORKERS: its queues, and one more group for '
        'a queue they miss (#493)', () async {
      final checks = await checksWith({
        'SERVER_EMBED_QUEUE': 'true',
        'SERVER_EMBED_QUEUES': 'default,lifecycle',
        'SERVER_EMBED_QUEUE_WORKERS': 'default;media*2',
      });
      expect(checks.first.detail, contains('behind or not running'));
      expect(
        checks.last.detail,
        allOf(
          contains('The embedded workers consume default,media only'),
          contains('`SERVER_EMBED_QUEUE_WORKERS=default;media*2;lifecycle`'),
        ),
      );
      final app = appWith({
        'SERVER_EMBED_QUEUE': 'true',
        'SERVER_EMBED_QUEUE_WORKERS': 'a,b;b,c*2',
      })();
      await app.boot();
      addTearDown(app.shutdown);
      expect(embeddedQueueNames(app.env, app.config.section<QueueConfig>()), [
        'a',
        'b',
        'c',
      ]);
    });

    test('no embedded worker', () async {
      final checks = await checksWith(const {});
      final detail = checks.last.detail!;
      expect(detail, contains('cannot see `serve --embed-queue`'));
      expect(detail, contains('queue:work --queue=lifecycle'));
      expect(
        detail,
        contains(
          'SERVER_EMBED_QUEUE=true and `SERVER_EMBED_QUEUES=default,lifecycle`.',
        ),
      );
      // The default queue is the one SERVER_EMBED_QUEUE=true would take.
      expect(checks.first.detail, endsWith('SERVER_EMBED_QUEUE=true.'));
      expect(detail, isNot(contains('SERVER_EMBED_WORKERS')));
    });

    test(
      'server settings serve refuses give the notices, not a throw',
      () async {
        // doctor reports the refusal itself; serve does not start, so
        // nothing is embedded.
        final checks = await checksWith({'SERVER_EMBED_QUEUE': 'perhaps'});
        expect(checks, hasLength(2));
        expect(checks.last.detail, contains('Doctor sees no worker'));
      },
    );

    test(
      'an embedded worker of its own beside the embedded queue worker',
      () async {
        final checks = await checksWith({
          'SERVER_EMBED_QUEUE': 'true',
          'SERVER_EMBED_WORKERS': 'horizon',
        });
        // The queue the embedded queue worker takes names it alone.
        expect(checks.first.detail, isNot(contains('SERVER_EMBED_WORKERS')));
        expect(
          checks.last.detail,
          allOf(
            contains('SERVER_EMBED_QUEUES=default,lifecycle'),
            contains('SERVER_EMBED_WORKERS=horizon runs beside serve'),
          ),
        );
      },
    );

    test('an embedded worker of its own, no embedded queue worker', () async {
      final alone = await checksWith({'SERVER_EMBED_WORKERS': 'horizon'});
      expect(
        alone.last.detail,
        allOf(
          contains('queue:work --queue=lifecycle'),
          contains('SERVER_EMBED_WORKERS=horizon runs beside serve'),
        ),
      );
    });

    test('a paused queue is said to be paused', () async {
      final checks = await checksWith(
        {'SERVER_EMBED_QUEUE': 'true', 'QUEUE_SIGNAL_STORE': 'array'},
        before: (app) => app.container.make<QueueManager>().pause('lifecycle'),
      );
      expect(
        checks.last.detail,
        'Queue [lifecycle] is paused: workers skip it until '
        '`dartisan queue:continue lifecycle`.',
      );
      expect(checks.first.detail, contains('behind or not running'));
    });

    test("another runtime's jobs get no SERVER_EMBED_QUEUES advice", () async {
      final checks = await checksWith(
        {'SERVER_EMBED_QUEUE': 'true', 'SERVER_EMBED_WORKERS': 'horizon'},
        extra: [('laravel', laravelJob)],
      );
      expect(checks.map((c) => c.title), [
        '1 job(s) on queue [default] waiting over 5 minutes',
        '1 job(s) on queue [laravel] waiting over 5 minutes',
        '2 job(s) on queue [lifecycle] waiting over 5 minutes',
      ]);
      expect(
        checks[1].detail,
        'They were pushed by another runtime (Laravel?), whose own workers '
        'take them: those workers are behind or not running.',
      );
      // Nor is it in the value suggested for the other queues.
      expect(
        checks.last.detail,
        contains('`SERVER_EMBED_QUEUES=default,lifecycle`'),
      );
    });

    for (final foreignFirst in [true, false]) {
      test('a queue with Daravel jobs keeps its advice, also with a foreign '
          'one ${foreignFirst ? 'first' : 'last'}', () async {
        final foreign = [('mixed', laravelJob)];
        final checks = await checksWith(
          {'SERVER_EMBED_QUEUE': 'true'},
          extra: [
            if (foreignFirst) ...foreign,
            for (var i = 0; i < 100; i++) ('mixed', daravelJob),
            if (!foreignFirst) ...foreign,
          ],
        );
        final mixed = checks.singleWhere(
          (c) =>
              c.title == '101 job(s) on queue [mixed] waiting over 5 minutes',
        );
        expect(
          mixed.detail,
          startsWith(
            'The embedded worker consumes default only: set '
            '`SERVER_EMBED_QUEUES=default,lifecycle,mixed`',
          ),
        );
        // The oldest 50 are read: the foreign job is among them only when
        // it came first.
        expect(
          mixed.detail,
          foreignFirst
              ? contains(
                  'Of the 50 oldest checked, 1 was pushed by another runtime',
                )
              : isNot(contains('another runtime')),
        );
      });
    }

    test('the oldest waiting jobs are the ones checked', () async {
      // Inserted last, but the oldest: read first only through ORDER BY.
      final checks = await checksWith(
        {'SERVER_EMBED_QUEUE': 'true'},
        extra: [for (var i = 0; i < 60; i++) ('mixed', daravelJob)],
        before: (_) => DB.table('jobs').insert({
          'queue': 'mixed',
          'payload': laravelJob,
          'attempts': 0,
          'reserved_at': null,
          'available_at': Clock.now().millisecondsSinceEpoch ~/ 1000 - 3600,
          'created_at': Clock.now().millisecondsSinceEpoch ~/ 1000 - 3600,
        }),
      );
      expect(
        checks.singleWhere((c) => c.title.contains('[mixed]')).detail,
        contains('Of the 50 oldest checked, 1 was pushed by another runtime'),
      );
    });

    test('an undecodable payload beside Daravel jobs is counted', () async {
      final checks = await checksWith(
        {'SERVER_EMBED_QUEUE': 'true'},
        extra: [('lifecycle', '{')],
      );
      expect(
        checks.last.detail,
        allOf(
          startsWith('The embedded worker consumes default only'),
          endsWith(
            'Of the 3 oldest checked, 1 cannot be decoded, so no worker '
            'runs it.',
          ),
        ),
      );
    });

    test('payloads that cannot be read: the queue is taken as ours', () async {
      // A jobs table without `id`: the count reads, the sample does not.
      final checks = await checksWith(
        {'QUEUE_TABLE': 'legacy_jobs'},
        before: (_) async {
          await DB.manager.statement(
            'CREATE TABLE legacy_jobs (queue TEXT, payload TEXT, '
            'reserved_at INTEGER, available_at INTEGER)',
          );
          await DB.table('legacy_jobs').insert({
            'queue': 'reports',
            'payload': laravelJob,
            'reserved_at': null,
            'available_at': 0,
          });
        },
      );
      expect(checks.single.title, contains('[reports]'));
      expect(checks.single.detail, startsWith('Doctor sees no worker'));
    });

    test('a payload that cannot be decoded is not foreign', () async {
      final checks = await checksWith(
        {'SERVER_EMBED_QUEUE': 'true'},
        extra: [('broken', '{'), ('broken', '[1]')],
      );
      final broken = checks.singleWhere((c) => c.title.contains('[broken]'));
      expect(
        broken.detail,
        'Their payloads cannot be decoded (2 of 2 checked), so no worker runs '
        'them: remove them, or fix the payload.',
      );
      // Nor is it in the value suggested for the other queues.
      expect(
        checks.last.detail,
        contains('`SERVER_EMBED_QUEUES=default,lifecycle`'),
      );
    });

    test('a paused queue whose name holds a colon', () async {
      final checks = await checksWith(
        {'SERVER_EMBED_QUEUE': 'true', 'QUEUE_SIGNAL_STORE': 'array'},
        extra: [('emails:priority', daravelJob)],
        before: (app) =>
            app.container.make<QueueManager>().pause('emails:priority'),
      );
      final paused = checks.singleWhere(
        (c) => c.title.contains('[emails:priority]'),
      );
      // queue:continue reads up to the first colon as the connection.
      expect(
        paused.detail,
        'Queue [emails:priority] is paused: workers skip it until '
        '`dartisan queue:continue database:emails:priority`.',
      );
      expect(parseQueueTarget('database:emails:priority'), (
        'database',
        'emails:priority',
      ));
    });

    test('a longer waiting: leaves younger jobs out', () async {
      expect(
        await checksWith(const {}, waiting: const Duration(minutes: 20)),
        isEmpty,
      );
    });

    test('a waiting time that is not whole minutes', () async {
      final checks = await checksWith(
        const {},
        waiting: const Duration(seconds: 90),
      );
      expect(
        checks.first.title,
        '1 job(s) on queue [default] waiting over 90 seconds',
      );
    });

    test('doctor --production passes and prints them', () async {
      final booted = appWith({'QUEUE_CONNECTION': 'database'})();
      await booted.boot();
      try {
        await booted.run(fillJobs);
      } finally {
        await booted.shutdown();
      }
      final output = StringBuffer();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(
          DoctorCommand(
            appWith({'APP_ENV': 'production', 'QUEUE_CONNECTION': 'database'}),
          ),
        );
      final code = await IOOverrides.runZoned(
        () => runner.run(['doctor', '--production']),
        getCurrentDirectory: () => root,
        stdout: () => _Captured(output),
      );
      expect(
        output.toString(),
        contains('2 job(s) on queue [lifecycle] waiting over 5 minutes'),
      );
      expect(code, 0, reason: '$output');
    });

    test('a jobs table that cannot be read: one skipped notice', () async {
      final noTable = appWith({'QUEUE_CONNECTION': 'database'})();
      await noTable.boot();
      try {
        final checks = await noTable.run(() => waitingJobsChecks(noTable));
        expect(checks.single.status, CheckStatus.notice);
        expect(checks.single.title, 'Waiting jobs (check skipped)');
        expect(checks.single.detail, startsWith('The table [jobs] could not'));
      } finally {
        await noTable.shutdown();
      }
    });

    test('an unreachable database: skipped without a query', () async {
      final app = appWith({'QUEUE_CONNECTION': 'database'})();
      await app.boot();
      try {
        final checks = await app.run(() async {
          await fillJobs();
          return waitingJobsChecks(app, reachable: false);
        });
        expect(checks.single.detail, 'The database is unreachable.');
      } finally {
        await app.shutdown();
      }
    });

    test('doctor skips the query when the database is unreachable', () async {
      // A file where the database's directory should be: it cannot open.
      File(p.join(root.path, 'blocker')).writeAsStringSync('');
      final checks = await diagnose({
        'QUEUE_CONNECTION': 'database',
        'DB_DATABASE': p.join(root.path, 'blocker', 'database.sqlite'),
      });
      expect(
        checks.where((c) => c.title.startsWith('Database [')).single.status,
        CheckStatus.error,
      );
      expect(
        checks
            .where((c) => c.title == 'Waiting jobs (check skipped)')
            .single
            .detail,
        'The database is unreachable.',
      );
    });

    test('embeddedQueueNames reads the queues as serve does', () {
      List<String> names(Map<String, String> values) {
        final env = Env.fromMap(values);
        return embeddedQueueNames(env, QueueConfig.fromEnv(env));
      }

      expect(names(const {}), isEmpty);
      expect(names({'SERVER_EMBED_QUEUE': 'true'}), ['default']);
      expect(names({'SERVER_EMBED_QUEUE': 'true', 'QUEUE_DEFAULT': 'main'}), [
        'main',
      ]);
      expect(
        names({'SERVER_EMBED_QUEUE': 'true', 'SERVER_EMBED_QUEUES': ' a, ,b'}),
        ['a', 'b'],
      );
      // serve refuses it, so nothing is embedded; no throw.
      expect(names({'SERVER_EMBED_QUEUE': 'perhaps'}), isEmpty);
    });

    test('other drivers give nothing, whatever the jobs table holds', () async {
      expect(await checksWith({'QUEUE_CONNECTION': 'sync'}), isEmpty);
    });
  });

  group('a build bundle', () {
    late Directory elsewhere;

    setUp(() {
      elsewhere = Directory.systemTemp.createTempSync('dartisan_doctor_cwd');
    });
    tearDown(() => deleteTempDirectory(elsewhere));

    /// What `dartisan build --with-cli` leaves in [directory]: compiled
    /// executables and no sources.
    void bundleIn(String directory, {String server = 'server'}) {
      for (final name in [server, 'dartisan']) {
        File(p.join(directory, 'bin', name))
          ..createSync(recursive: true)
          ..writeAsStringSync('compiled');
      }
    }

    /// [root] as a deployed bundle: no pubspec.yaml, no bootstrap/.
    void deployed() {
      File(p.join(root.path, 'pubspec.yaml')).deleteSync();
      Directory(p.join(root.path, 'bootstrap')).deleteSync();
      bundleIn(root.path);
    }

    /// An application whose base path is [basePath], as the generated
    /// `createApp` takes it from the working directory.
    AppFactory appAt(String basePath, [Map<String, String> env = const {}]) =>
        () => Application.configure(basePath: basePath).withEnv({
          'APP_ENV': 'local',
          'APP_KEY':
              'base64:${base64.encode(List<int>.generate(32, (i) => i + 7))}',
          'APP_PORT': '0',
          'DB_DATABASE': p.join(root.path, 'database.sqlite'),
          ...env,
        }).create();

    Future<T> inDirectory<T>(String directory, Future<T> Function() body) =>
        IOOverrides.runZoned(
          body,
          getCurrentDirectory: () => Directory(directory),
        );

    /// `dartisan doctor` with [args] run in [directory]: the exit code and
    /// what it printed.
    Future<({int code, String output})> doctor(
      String directory,
      DoctorCommand command, [
      List<String> args = const [],
    ]) async {
      final output = StringBuffer();
      final runner = CommandRunner<int>('dartisan', 'test')
        ..addCommand(command);
      final code = await IOOverrides.runZoned(
        () => runner.run(['doctor', ...args]),
        getCurrentDirectory: () => Directory(directory),
        stdout: () => _Captured(output),
      );
      return (code: code ?? 0, output: output.toString());
    }

    const skipped = 'Source-tree checks skipped in a build bundle';
    const notHere = 'The application does not read from this bundle';
    const projectOnly = '--fix-tooling applies to a project only';

    test('is recognized by its compiled server, under both names', () {
      for (final server in ['server', 'server.exe']) {
        final directory = Directory(p.join(elsewhere.path, server))
          ..createSync();
        expect(buildBundleRoot(directory.path), isNull, reason: 'empty');
        File(p.join(directory.path, 'bin', server))
          ..createSync(recursive: true)
          ..writeAsStringSync('compiled');
        expect(
          buildBundleRoot(directory.path),
          p.normalize(directory.path),
          reason: 'bin/$server',
        );
      }
    });

    test('is not a directory with an empty bin/server, a directory named '
        'bin/server, or another executable', () async {
      final empty = Directory(p.join(elsewhere.path, 'empty'))..createSync();
      File(p.join(empty.path, 'bin', 'server')).createSync(recursive: true);
      expect(buildBundleRoot(empty.path), isNull);

      final folder = Directory(p.join(elsewhere.path, 'folder'))..createSync();
      Directory(p.join(folder.path, 'bin', 'server'))
          .createSync(recursive: true);
      expect(buildBundleRoot(folder.path), isNull);

      final other = Directory(p.join(elsewhere.path, 'other'))..createSync();
      File(p.join(other.path, 'bin', 'dartisan'))
        ..createSync(recursive: true)
        ..writeAsStringSync('compiled');
      expect(buildBundleRoot(other.path), isNull);

      // doctor in the directory with the empty file: no bundle, no project.
      final checks = await inDirectory(
        empty.path,
        () => DoctorCommand(appAt(empty.path)).diagnose(),
      );
      expect(titled(checks, CheckStatus.error), contains('Project root'));
      expect(
        checks.firstWhere((c) => c.title == 'Project root').detail,
        allOf(contains('Not inside a Daravel project'), contains('bundle')),
      );
      expect(
        titled(checks, CheckStatus.ok),
        isNot(contains('storage/ is writable')),
      );
      expect(Directory(p.join(empty.path, 'storage')).existsSync(), isFalse);
    });

    test('is checked like a release: .env and storage/ in it, the '
        'source-tree checks named once as skipped', () async {
      deployed();
      File(p.join(root.path, '.env')).deleteSync();
      expect(buildBundleRoot(root.path), p.normalize(root.path));

      final checks = await diagnose(const {});
      expect(titled(checks, CheckStatus.error), isEmpty);
      expect(
        titled(checks, CheckStatus.ok),
        containsAll([
          'Build bundle at ${p.normalize(root.path)}',
          'storage/ is writable',
        ]),
      );
      // The .env checks run against the bundle.
      expect(titled(checks, CheckStatus.warning), ['.env is missing']);
      expect(
        checks.where((c) => c.title == skipped),
        hasLength(1),
        reason: 'said once',
      );
      expect(
        checks.firstWhere((c) => c.title == skipped).detail,
        allOf(contains('package_config.json'), contains('sqlite3')),
      );
      expect(notices(checks), isNot(contains(projectOnly)));
      expect(notices(checks), isNot(contains(notHere)));
      expect(Directory(p.join(root.path, 'storage')).existsSync(), isTrue);
    });

    test('healthy: doctor passes and says so', () async {
      deployed();
      final result = await doctor(root.path, DoctorCommand(appWith(const {})));
      expect(result.code, 0, reason: result.output);
      expect(
        result.output,
        allOf(
          contains('[ok]   Build bundle at ${p.normalize(root.path)}'),
          contains('[ok]   storage/ is writable'),
          contains('[note] $skipped'),
          contains('All checks passed.'),
        ),
      );
      expect(result.output, isNot(contains('[FAIL]')));
      expect(result.output, isNot(contains('[warn]')));
    });

    test('with storage replaced by a file: doctor fails', () async {
      deployed();
      File(p.join(root.path, 'storage')).writeAsStringSync('not a directory');
      final result = await doctor(root.path, DoctorCommand(appWith(const {})));
      expect(result.code, 1, reason: result.output);
      expect(result.output, contains('[FAIL] storage/ is not writable'));
      expect(result.output, contains('1 check(s) need attention.'));
      expect(result.output, isNot(contains('All checks passed.')));
    });

    test('names the keys whose value Laravel ends at a `#`', () async {
      deployed();
      File(p.join(root.path, '.env')).writeAsStringSync(
        'APP_ENV=local\nMAIL_PASSWORD=s3cr#t\nPLAIN=ab # a comment\n'
        'QUOTED="s3cr#t"\n',
      );
      File(p.join(root.path, '.env.local')).writeAsStringSync('TOKEN=x#y\n');
      final result = await doctor(root.path, DoctorCommand(appWith(const {})), [
        '--production',
      ]);
      final lines = const LineSplitter().convert(result.output);
      final at = lines.indexWhere((line) => line.contains('Laravel ends'));
      expect(lines[at], startsWith('[note] '));
      expect(
        lines[at + 1],
        allOf(contains('MAIL_PASSWORD (.env)'), contains('TOKEN (.env.local)')),
      );
      expect(
        lines[at + 1],
        isNot(anyOf(contains('PLAIN'), contains('QUOTED'))),
      );
      expect(result.output, isNot(anyOf(contains('s3cr'), contains('x#y'))));
    });

    test('the production gate: passes when healthy, notes a plain .env, '
        'fails without storage/', () async {
      deployed();
      File(p.join(root.path, '.env')).writeAsStringSync('APP_ENV=production\n');
      const env = {
        'APP_ENV': 'production',
        'QUEUE_CONNECTION': 'database',
        'APP_URL': 'https://api.example.test',
      };
      final healthy = await doctor(root.path, DoctorCommand(appWith(env)), [
        '--production',
      ]);
      expect(healthy.code, 0, reason: healthy.output);
      expect(healthy.output, contains('[note] Secrets are in a plain .env'));

      Directory(p.join(root.path, 'storage')).deleteSync(recursive: true);
      File(p.join(root.path, 'storage')).writeAsStringSync('not a directory');
      final broken = await doctor(root.path, DoctorCommand(appWith(env)), [
        '--production',
      ]);
      expect(broken.code, 1, reason: broken.output);
      expect(broken.output, contains('[FAIL] storage/ is not writable'));
    });

    test('that also holds a pubspec.yaml (and a bootstrap/) is still a '
        'bundle', () async {
      // setUp left pubspec.yaml and bootstrap/ in place: a deploy copied
      // them next to the compiled server.
      bundleIn(root.path);
      expect(ProjectPaths.locate(root.path).root, root.path);
      expect(buildBundleRoot(root.path), p.normalize(root.path));
      var checks = await diagnose(const {});
      expect(
        titled(checks, CheckStatus.ok),
        contains('Build bundle at ${p.normalize(root.path)}'),
      );
      expect(titled(checks, CheckStatus.error), isEmpty);

      // The pubspec.yaml alone.
      Directory(p.join(root.path, 'bootstrap')).deleteSync();
      checks = await diagnose(const {});
      expect(
        titled(checks, CheckStatus.ok),
        contains('Build bundle at ${p.normalize(root.path)}'),
      );
      expect(titled(checks, CheckStatus.error), isEmpty);
    });

    test(
      'a project with a compiled server left in bin/ stays a project',
      () async {
        File(p.join(root.path, 'bin', 'server.dart'))
          ..createSync(recursive: true)
          ..writeAsStringSync('void main() {}');
        bundleIn(root.path, server: 'server.exe');
        bundleIn(root.path);
        expect(buildBundleRoot(root.path), isNull);

        final checks = await diagnose(const {});
        expect(
          titled(checks, CheckStatus.ok),
          containsAll(['Project demo at ${root.path}', 'storage/ is writable']),
        );
        expect(
          titled(checks, CheckStatus.ok),
          isNot(contains(startsWith('Build bundle at'))),
        );
        expect(notices(checks), isNot(contains(skipped)));
      },
    );

    test('inside the tree of its project: the bundle is checked, not the '
        'project above it', () async {
      // The project: sources, an .env and its example.
      File(p.join(root.path, 'bin', 'server.dart'))
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}');
      File(p.join(root.path, '.env')).writeAsStringSync('APP_NAME=demo\n');
      File(p.join(root.path, '.env.example')).writeAsStringSync('APP_NAME=\n');
      final bundle = p.join(root.path, 'build', 'server', 'bundle');
      bundleIn(bundle);
      expect(ProjectPaths.locate(bundle).root, root.path, reason: 'above');

      final checks = await inDirectory(
        bundle,
        () => DoctorCommand(appAt(bundle)).diagnose(),
      );
      expect(
        titled(checks, CheckStatus.ok),
        contains('Build bundle at $bundle'),
      );
      expect(
        titled(checks, CheckStatus.ok),
        isNot(contains(startsWith('Project demo'))),
      );
      // The bundle has no .env; the project's is not the one that counts.
      expect(titled(checks, CheckStatus.warning), ['.env is missing']);
      expect(
        titled(checks, CheckStatus.ok),
        isNot(contains('.env has every key from .env.example')),
      );
      expect(Directory(p.join(bundle, 'storage')).existsSync(), isTrue);
      expect(Directory(p.join(root.path, 'storage')).existsSync(), isFalse);
      expect(notices(checks), isNot(contains(notHere)));

      // From the project root it is the project.
      final project = await diagnose(const {});
      expect(
        titled(project, CheckStatus.ok),
        contains('Project demo at ${root.path}'),
      );
    });

    test('found beside the executable from another working directory: a '
        'warning says where the application reads from', () async {
      deployed();
      final executable = p.join(root.path, 'bin', 'dartisan');
      // The generated createApp takes the working directory as base path.
      final checks = await inDirectory(
        elsewhere.path,
        () => DoctorCommand(
          appAt(elsewhere.path),
          executable: executable,
        ).diagnose(),
      );
      final bundleAt = 'Build bundle at ${p.normalize(root.path)}';
      expect(titled(checks, CheckStatus.ok), contains(bundleAt));
      expect(titled(checks, CheckStatus.warning), [notHere]);
      final warning = checks.firstWhere((c) => c.title == notHere);
      expect(
        warning.detail,
        allOf(
          contains(elsewhere.path),
          contains(p.normalize(root.path)),
          contains('working directory'),
          contains('.env, storage/ and public/'),
        ),
      );
      expect(
        checks.indexOf(warning),
        checks.indexWhere((c) => c.title == bundleAt) + 1,
        reason: 'right below the bundle it is about',
      );
      // The bundle is what is checked; the other directory is left alone.
      expect(titled(checks, CheckStatus.ok), contains('storage/ is writable'));
      expect(Directory(p.join(root.path, 'storage')).existsSync(), isTrue);
      expect(elsewhere.listSync(), isEmpty);
    });

    test('found beside the executable: the warning fails the production '
        'gate, and passes without --production', () async {
      deployed();
      final executable = p.join(root.path, 'bin', 'dartisan.exe');
      const env = {
        'APP_ENV': 'production',
        'QUEUE_CONNECTION': 'database',
        'APP_URL': 'https://api.example.test',
      };
      DoctorCommand command() =>
          DoctorCommand(appAt(elsewhere.path, env), executable: executable);
      final gate = await doctor(elsewhere.path, command(), ['--production']);
      expect(gate.code, 1, reason: gate.output);
      expect(gate.output, contains('[warn] $notHere'));
      expect(gate.output, contains('1 check(s) need attention.'));

      final plain = await doctor(elsewhere.path, command());
      expect(plain.code, 0, reason: plain.output);
      expect(plain.output, contains('[warn] $notHere'));
    });

    test('from its own bin/ directory: the same warning', () async {
      deployed();
      final bin = p.join(root.path, 'bin');
      final checks = await inDirectory(
        bin,
        () => DoctorCommand(
          appAt(bin),
          executable: p.join(bin, 'dartisan'),
        ).diagnose(),
      );
      expect(
        titled(checks, CheckStatus.ok),
        contains('Build bundle at ${p.normalize(root.path)}'),
      );
      expect(titled(checks, CheckStatus.warning), contains(notHere));
    });

    test('found beside the executable by an application that takes the '
        'bundle as its base path: no warning', () async {
      deployed();
      final checks = await inDirectory(
        elsewhere.path,
        () => DoctorCommand(
          appAt(root.path),
          executable: p.join(root.path, 'bin', 'dartisan'),
        ).diagnose(),
      );
      expect(
        titled(checks, CheckStatus.ok),
        contains('Build bundle at ${p.normalize(root.path)}'),
      );
      expect(titled(checks, CheckStatus.warning), isEmpty);
    });

    test('an executable that belongs to no bundle finds none', () async {
      // The Dart VM of this test run, and a dartisan beside no server.
      for (final executable in [
        Platform.resolvedExecutable,
        p.join(elsewhere.path, 'bin', 'dartisan'),
      ]) {
        final checks = await inDirectory(
          elsewhere.path,
          () => DoctorCommand(
            appAt(elsewhere.path),
            executable: executable,
          ).diagnose(),
        );
        expect(
          titled(checks, CheckStatus.error),
          contains('Project root'),
          reason: executable,
        );
        expect(notices(checks), isNot(contains(skipped)));
      }
    });

    test('--fix-tooling says that it applies to a project only', () async {
      deployed();
      final checks = await inProject(
        () => DoctorCommand(appWith(const {})).diagnose(fixTooling: true),
      );
      final note = checks.firstWhere((c) => c.title == projectOnly);
      expect(note.status, CheckStatus.notice);
      expect(titled(checks, CheckStatus.error), isEmpty);
      // Nothing was resolved here.
      expect(Directory(p.join(root.path, '.dart_tool')).existsSync(), isFalse);
      expect(File(p.join(root.path, 'pubspec.lock')).existsSync(), isFalse);

      final printed = await doctor(
        root.path,
        DoctorCommand(appWith(const {})),
        ['--fix-tooling'],
      );
      expect(printed.code, 0, reason: printed.output);
      expect(printed.output, contains('[note] $projectOnly'));
    });
  });

  test('a directory with neither pubspec.yaml nor bin/server', () async {
    File(p.join(root.path, 'pubspec.yaml')).deleteSync();
    expect(buildBundleRoot(root.path), isNull);
    final checks = await diagnose(const {});
    expect(titled(checks, CheckStatus.error), contains('Project root'));
  });

  test('minimumDartSdk matches pubspec.yaml sdk constraint', () {
    final local = File('pubspec.yaml');
    final pubspec =
        local.existsSync() &&
            local.readAsStringSync().contains('name: dartisan_cli')
        ? local
        : File(p.join('packages', 'dartisan_cli', 'pubspec.yaml'));
    final match = RegExp(
      r'^\s*sdk:\s*\^(\d+)\.(\d+)\.',
      multiLine: true,
    ).firstMatch(pubspec.readAsStringSync());
    expect(match, isNotNull, reason: 'sdk constraint in ${pubspec.path}');
    expect(minimumDartSdk, (
      int.parse(match!.group(1)!),
      int.parse(match.group(2)!),
    ));
  });
}

/// A standard stream that writes to [_buffer].
final class _Captured implements Stdout {
  _Captured(this._buffer);

  final StringBuffer _buffer;

  @override
  void write(Object? object) => _buffer.write(object);

  @override
  void writeln([Object? object = '']) => _buffer.writeln(object);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

/// A user model for the JWT guard of the denylist check.
final class DoctorUser extends Model with AuthenticatableModel {
  static final ModelDefinition<DoctorUser> definition =
      ModelDefinition<DoctorUser>(table: 'users', factory: DoctorUser.new);

  @override
  ModelDefinition<DoctorUser> get modelDefinition => DoctorUser.definition;
}

/// An engine that says why it cannot serve, and is never asked to.
final class _Engine implements ServerTransport {
  _Engine([this.reason, this.trialFails = false, this.note]);

  final String? reason;
  final bool trialFails;
  final String? note;

  @override
  ServerTransportInfo get info => ServerTransportInfo(
    package: 'daravel_fake',
    version: '1.2.3',
    backend: 'fake_backend',
    backendVersion: '>=2.0.0 <3.0.0',
    platform: 'test_x64, glibc 2.39',
    note: note,
  );

  @override
  Future<String?> unavailableReason() async =>
      trialFails ? throw const SocketException('No address') : reason;

  @override
  Future<ServerTransportListener> bind(
    ServeOptions options,
    void Function(ServerTransportExchange exchange) onExchange,
  ) => throw StateError('doctor starts no server');
}

class _Tenant {}

class _Reports {
  _Reports(this.tenant);
  static _Reports of(Container c) => _Reports(c());
  final _Tenant tenant;
}

class _Export {
  _Export(this.reports);
  final _Reports reports;
}
