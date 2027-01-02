import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import '../support/temp_directory.dart';

/// A cache store, a queue connection or a mail transport that nothing has
/// registered: the start names it, and not only the first request that uses it.
void main() {
  late Directory base;

  setUp(() async {
    base = await Directory.systemTemp.createTemp('daravel_unknown_driver_');
  });
  tearDown(() async {
    Container.setRoot(null);
    await deleteTempDirectory(base);
  });

  /// What the log of a start with [env] says, and what `dartisan doctor` is
  /// told of the application.
  Future<(String, List<String>)> start(
    Map<String, String> env, {
    void Function(ApplicationBuilder builder)? configure,
  }) async {
    final logs = Directory('${base.path}/logs');
    final builder = Application.configure(basePath: base.path).withEnv({
      'APP_ENV': 'local',
      'APP_KEY': 'base64:AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=',
      'DB_CONNECTION': 'sqlite',
      'DB_DATABASE': ':memory:',
      'LOG_CHANNEL': 'daily',
      'LOG_PATH': logs.path,
      ...env,
    });
    configure?.call(builder);
    final app = builder.create();
    await app.boot();
    final issues = [
      for (final check in app.configChecks) ...check(app.env, app.config),
    ];
    await app.shutdown();
    final written = !logs.existsSync()
        ? ''
        : [
            for (final file in logs.listSync().whereType<File>())
              file.readAsStringSync(),
          ].join();
    return (written, [for (final issue in issues) issue.message]);
  }

  for (final (setting, names) in [
    ('CACHE_STORE', 'memory, process, file, database'),
    ('CACHE_LIMITER', 'memory, process, file, database'),
    ('QUEUE_CONNECTION', 'sync, memory, database'),
    ('MAIL_MAILER', 'smtp, log, array'),
  ]) {
    test(setting, () async {
      final (written, issues) = await start({setting: 'nonsense'});
      expect(issues, [
        allOf(startsWith('$setting=nonsense '), contains('($names)')),
      ]);
      expect(written, contains('Config: ${issues.single}'));
    });
  }

  test('one that is registered is known, as `array` is', () async {
    void own(ApplicationBuilder builder) => builder
        .withCacheStore('mine', (c) => MemoryStore())
        .withQueueDriver('mine', (c) => MemoryQueue())
        .withMailTransport('mine', (config) => ArrayTransport());
    for (final name in ['mine', 'array']) {
      final (_, issues) = await start({
        'CACHE_STORE': name,
        'CACHE_LIMITER': name,
        'MAIL_MAILER': name,
        if (name == 'mine') 'QUEUE_CONNECTION': name,
      }, configure: own);
      expect(issues, isEmpty, reason: name);
    }
  });
}
