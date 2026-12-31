import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:daravel_redis/daravel_redis.dart';
import 'package:test/test.dart';

/// An application on the Redis (or Valkey) at [url] whose queue `jobs` is a
/// [RedisQueue] of [engine] with keys of its own and a short [retryAfter];
/// `failed_jobs` is in SQLite, or in the database that [database] (`DB_*`)
/// names. All of it goes when the test ends.
Future<Application> bootRedisQueue(
  String url,
  RedisQueueEngine engine,
  List<JobDefinition> jobs, {
  Duration retryAfter = const Duration(milliseconds: 300),
  Map<String, String> database = const {},
}) async {
  final dir = Directory.systemTemp.createTempSync('daravel_redis_queue_');
  final prefix = 'test_${Random().nextInt(1 << 32)}_';
  final app = Application.configure(basePath: dir.path)
      .withRedis()
      .withEnv({
        'APP_ENV': 'testing',
        'DB_CONNECTION': 'sqlite',
        'DB_DATABASE': '${dir.path}${Platform.pathSeparator}app.sqlite',
        ...database,
        'QUEUE_CONNECTION': 'jobs',
        'QUEUE_REDIS_ENGINE': engine.name,
        'QUEUE_UNIQUE_LOCK_STORE': 'memory',
        'REDIS_URL': url,
        'REDIS_PREFIX': prefix,
      })
      .withLogLevel(LogLevel.critical)
      .withQueueDriver(
        'jobs',
        (c) => RedisQueue(
          c.make<RedisManager>().connection(),
          prefix: prefix,
          namespace: 'jobs', // Not where the connection `redis` has its own.
          retryAfter: retryAfter,
          engine: engine,
        ),
      )
      .withJobs(jobs)
      .create();
  await app.boot();
  await app.run(() async {
    final schema = await Schema.builder();
    // A database is used again.
    for (final table in ['failed_jobs', 'job_batches', 'jobs']) {
      await schema.dropIfExists(table);
    }
    await const CreateJobsTable().up(schema);
  });
  addTearDown(() async {
    final client = RedisClient(RedisConnectionConfig.fromUrl(url));
    var cursor = '0';
    do {
      final reply =
          (await client.command(['SCAN', cursor, 'MATCH', '$prefix*']))!
              as List;
      cursor = reply[0]! as String;
      final keys = (reply[1]! as List).cast<String>();
      if (keys.isNotEmpty) {
        await client.command(['DEL', ...keys]);
      }
    } while (cursor != '0');
    await client.close();
    await app.shutdown();
    try {
      dir.deleteSync(recursive: true);
    } on FileSystemException {
      // Windows may still hold the file.
    }
  });
  return app;
}
