import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class Member extends Model {
  static final ModelDefinition<Member> definition = ModelDefinition<Member>(
    table: 'members',
    factory: Member.new,
    timestamps: false,
    fillable: const ['name'],
    generated: const ['slug'],
  );
  @override
  ModelDefinition<Member> get modelDefinition => definition;
}

final class Badge extends Model {
  static final ModelDefinition<Badge> definition = ModelDefinition<Badge>(
    table: 'badges',
    factory: Badge.new,
    timestamps: false,
    guarded: const ['level'],
  );
  @override
  ModelDefinition<Badge> get modelDefinition => definition;
}

/// What mass assignment drops is said once, in debug mode and in tests;
/// what is written, and what throws, stays Laravel's.
void main() {
  late MemoryHandler log;
  Application? app;

  Future<void> boot(Map<String, String> env) async {
    log = MemoryHandler();
    app = Application.configure(basePath: Directory.systemTemp.path).withEnv({
      'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': ':memory:',
      'LOG_CHANNEL': 'null',
      ...env,
    }).create();
    await app!.boot();
    app!.container.make<Logger>().addHandler(log);
  }

  List<String> reports() => [
    for (final record in log.records)
      if (record.message.contains('mass assignment')) record.message,
  ];

  tearDown(() async {
    Model.preventSilentlyDiscardingAttributes = false;
    await app?.shutdown();
    app = null;
  });

  test('a test names the model, the attributes and the way out', () async {
    await boot({'APP_ENV': 'testing'});
    late Member member;
    await app!.run(() async {
      member = Member.definition.newInstance({
        'name': 'Ana',
        'role': 'admin',
        'plan': 'secret-value',
      });
    });
    expect(member.attributes, {'name': 'Ana'});
    final report = reports().single;
    expect(
      report,
      startsWith('Member: mass assignment ignored "role", "plan"'),
    );
    expect(report, contains('`fillable`'));
    expect(report, contains("member['role'] = "));
    expect(report, contains('forceFill'));
    expect(report, isNot(contains('secret-value')));
    expect(log.records.last.level, LogLevel.warning);
  });

  test('a model with guarded is not told to add to fillable', () async {
    await boot({'APP_ENV': 'testing'});
    await app!.run(() async => Badge().fill({'name': 'x', 'level': 3}));
    expect(reports().single, contains('`guarded`'));
    expect(reports().single, isNot(contains('`fillable`')));
  });

  test('once per attribute, however often it is dropped', () async {
    await boot({'APP_ENV': 'testing'});
    await app!.run(() async {
      for (var i = 0; i < 3; i++) {
        Member().fill({'role': 'admin'});
      }
      Member().fill({'role': 'admin', 'plan': 'x'});
    });
    expect(reports(), hasLength(2));
    expect(reports().last, contains('ignored "plan"'));
  });

  test("not a form's own fields, nor a generated column", () async {
    await boot({'APP_ENV': 'testing'});
    await app!.run(
      () async => Member().fill({'_token': 'x', '_method': 'PUT', 'slug': 's'}),
    );
    expect(reports(), isEmpty);
  });

  test('names from the input stay short, and few', () async {
    await boot({'APP_ENV': 'testing'});
    await app!.run(
      () async => Member().fill({
        'x' * 5000: 1,
        for (var i = 0; i < 100; i++) 'key$i': i,
      }),
    );
    expect(reports().single.length, lessThan(1200));
    expect(reports().single, contains('and 91 more'));
  });

  test('debug mode reports, production without it does not', () async {
    await boot({'APP_ENV': 'local', 'APP_DEBUG': 'true'});
    await app!.run(() async => Member().fill({'role': 'admin'}));
    expect(reports(), hasLength(1));
    await app!.shutdown();

    await boot({'APP_ENV': 'production', 'APP_DEBUG': 'false'});
    await app!.run(() async => Member().fill({'role': 'admin'}));
    expect(reports(), isEmpty);
  });

  test('preventSilentlyDiscardingAttributes throws and reports nothing '
      'else', () async {
    await boot({'APP_ENV': 'testing'});
    Model.preventSilentlyDiscardingAttributes = true;
    await app!.run(() async {
      expect(
        () => Member().fill({'role': 'admin'}),
        throwsA(isA<MassAssignmentException>()),
      );
    });
    expect(reports(), isEmpty);
  });

  test('without an application fill stays silent', () {
    expect(Member().fill({'role': 'admin'}).attributes, isEmpty);
  });
}
