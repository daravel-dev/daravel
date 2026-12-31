import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_native/daravel_native.dart';

import '../routes/api.dart';
import '../routes/console.dart';
import '../routes/web.dart';
import 'database.dart';
import 'jobs.dart';
import 'listeners.dart';
import 'migrations.dart';
import 'models.dart';
import 'policies.dart';
import 'seeders.dart';

/// Builds the (unbooted) application. [env] overrides win over `.env`.
Application createApp({String? basePath, Map<String, String>? env}) =>
    Application.configure(basePath: basePath ?? Directory.current.path)
        .withEnv(env ?? const <String, String>{})
        // DARAVEL_ENGINE=native; without it dart:io serves.
        .withNativeEngine()
        // DB_CONNECTION=mysql or mariadb (sqlite and pgsql are built in).
        .withDatabaseDrivers(databaseDrivers)
        .withMigrations(migrations)
        .withSeeders(seeders)
        .withModels(models)
        .withJobs(jobs)
        .withEvents(registerListeners)
        .withPolicies(registerPolicies)
        .withSchedule(consoleRoutes)
        .withRouting(
          api: apiRoutes,
          apiPrefix: '/api/v1',
          web: webRoutes,
          health: '/up',
        )
        .withMiddleware((middleware) {
          middleware.use(const <Middleware>[
            RequestIdMiddleware(),
            SecurityHeadersMiddleware(),
            BodyLimitsMiddleware(),
          ]);
        })
        .create();
