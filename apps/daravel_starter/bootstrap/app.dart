import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_starter/app/models/user.dart';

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

/// Builds the (unbooted) application. Pure: safe to call once per isolate.
///
/// [env] overrides take precedence over `.env` and the OS environment, which
/// is how tests select an in-memory database.
Application createApp({String? basePath, Map<String, String>? env}) =>
    Application.configure(basePath: basePath ?? Directory.current.path)
        .withEnv(env ?? const <String, String>{})
        // DB_CONNECTION=mysql or mariadb (sqlite and pgsql are built in).
        .withDatabaseDrivers(databaseDrivers)
        .withMigrations(migrations)
        .withSeeders(seeders)
        .withModels(models)
        .withJobs(jobs)
        .withSchedule(consoleRoutes)
        .withEvents(registerListeners)
        .withPolicies(registerPolicies)
        .withRouting(
          api: apiRoutes,
          web: webRoutes,
          apiPrefix: '/api',
          health: '/up',
        )
        .withMiddleware((middleware) {
          middleware.use(const <Middleware>[
            // Only honour X-Forwarded-* from these proxies (none by default).
            // TrustProxiesMiddleware(proxies: ['10.0.0.0/8']),
            RequestIdMiddleware(),
            SecurityHeadersMiddleware(),
            BodyLimitsMiddleware(),
            TrimStringsMiddleware(),
            ConvertEmptyStringsToNullMiddleware(),
          ]);
          // Every api: route runs the api group, as in Laravel (empty
          // here); `apiMiddleware:` of withRouting names another list.
          middleware.group('api', const <Object>[]);
        })
        .withAuth((auth) {
          // Sanctum-style bearer tokens stored in `personal_access_tokens`.
          auth.token<User>('token', ModelUserProvider<User>(User.definition));
          // Stateless JWTs signed with JWT_SECRET (or APP_KEY):
          // auth.jwt<User>('jwt', ModelUserProvider<User>(User.definition));
        })
        .withRateLimits((limiter) {
          limiter.define('login', (request) async {
            // Lowercased, as in Breeze's LoginRequest; an array or an
            // object sent as the email reads as ''.
            final email = (await request.string('email')).toLowerCase();
            // While the store of the limits is down (Redis, say), a login is
            // refused, not counted by each server for itself.
            return Limit.perMinute(5).by('$email|${request.ip}').failsClosed();
          });
          limiter.define(
            'register',
            (request) => Limit.perMinute(5).by(request.ip),
          );
        })
        .withExceptions((exceptions) {
          // Custom renderers/reporters go here, e.g.
          // exceptions.render<MyException>((e, req) => Response.json({...}));
        })
        .create();
