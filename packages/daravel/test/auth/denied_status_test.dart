import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:daravel_test/daravel_test.dart' show TestClient;
import 'package:test/test.dart';

final class Letter {
  const Letter(this.id);
  final int id;
}

/// What a policy answers, by the ability asked.
final class LetterPolicy extends Policy<Letter> {
  const LetterPolicy();

  @override
  Object? view(Authenticatable? user, Letter model) =>
      const AuthResponse.denyAsNotFound();

  @override
  Object? update(Authenticatable? user, Letter model) =>
      AuthResponse.denyAsNotFound('No letter ${model.id}.', 'not-owner');

  @override
  Object? delete(Authenticatable? user, Letter model) =>
      AuthResponse.denyWithStatus(423);

  @override
  Object? restore(Authenticatable? user, Letter model) =>
      throw AuthorizationException.withStatus(404, null, 'thrown');

  @override
  Object? forceDelete(Authenticatable? user, Letter model) =>
      throw const AuthorizationException('Never.', 'kept');
}

final class LetterRequest extends FormRequest {
  const LetterRequest();

  @override
  Future<bool> authorize(Request request) async {
    await Gate.authorize('view', [request.binding<Letter>('letter')]);
    return true;
  }

  @override
  Map<String, Object> rules(Request request) => {'title': 'required'};
}

void main() {
  const letter = Letter(7);

  AuthorizationGate newGate() =>
      AuthorizationGate(userResolver: () async => null)
        ..policy<Letter>(const LetterPolicy());

  Matcher denial(int status, String message, [Object? code]) => throwsA(
    isA<AuthorizationException>()
        .having((e) => e.status, 'status', status)
        .having((e) => e.message, 'message', message)
        .having((e) => e.code, 'code', code),
  );

  group('the gate', () {
    test('inspect tells the status, and no message that nobody gave', () async {
      final gate = newGate();
      final seen = await gate.inspect('view', [letter]);
      expect((seen.allowed, seen.status, seen.message), (false, 404, null));
      final named = await gate.inspect('update', [letter]);
      expect(
        (named.status, named.message, named.code),
        (404, 'No letter 7.', 'not-owner'),
      );
      expect((await gate.inspect('unknown', [letter])).status, isNull);
      expect(await gate.allows('view', [letter]), isFalse);
    });

    test('authorize throws it, with the phrase of the status', () async {
      final gate = newGate();
      await expectLater(
        gate.authorize('view', [letter]),
        denial(404, 'Not Found'),
      );
      await expectLater(
        gate.authorize('update', [letter]),
        denial(404, 'No letter 7.', 'not-owner'),
      );
      await expectLater(
        gate.authorize('delete', [letter]),
        denial(423, 'Locked'),
      );
      // Not the sentence of a 403: Laravel's `?:` passes over an empty one.
      expect(
        const AuthResponse.denyAsNotFound('').authorize,
        denial(404, 'Not Found'),
      );
      expect(
        AuthResponse.denyWithStatus(499).authorize,
        denial(499, 'Whoops, looks like something went wrong.'),
      );
    });

    test('what a policy throws is its answer', () async {
      final gate = newGate();
      expect(await gate.allows('restore', [letter]), isFalse);
      expect(await gate.denies('forceDelete', [letter]), isTrue);
      expect(await gate.any(['restore', 'forceDelete'], [letter]), isFalse);
      final kept = await gate.inspect('forceDelete', [letter]);
      expect((kept.status, kept.message, kept.code), (null, 'Never.', 'kept'));
      await expectLater(
        gate.authorize('restore', [letter]),
        denial(404, 'Not Found', 'thrown'),
      );
      await expectLater(
        gate.authorize('forceDelete', [letter]),
        denial(403, 'Never.', 'kept'),
      );
    });

    test('before and after hooks give it, and no denial is replaced', () async {
      final before = newGate()
        ..before((_, _, _) => const AuthResponse.denyAsNotFound());
      await expectLater(before.authorize('any'), denial(404, 'Not Found'));

      final statuses = <int?>[];
      final after = newGate()
        ..define('open', (_, _) => true)
        ..after((_, ability, result, _) {
          statuses.add(result.status);
          return switch (ability) {
            'nowhere' => const AuthResponse.denyAsNotFound(),
            'view' => result.allowed,
            _ => const AuthResponse.deny('Not yours.'),
          };
        });
      await expectLater(after.authorize('open'), denial(403, 'Not yours.'));
      await expectLater(after.authorize('nowhere'), denial(404, 'Not Found'));
      // A 404 of the policy stays one after a hook that gives `allowed`.
      await expectLater(
        after.authorize('view', [letter]),
        denial(404, 'Not Found'),
      );
      await expectLater(
        after.authorize('update', [letter]),
        denial(404, 'No letter 7.', 'not-owner'),
      );
      expect(statuses, [null, null, 404, 404]);
    });

    test('a status that is no error is refused', () {
      for (final status in [-1, 0, 99, 200, 302, 399, 600, 1000]) {
        expect(
          () => AuthResponse.denyWithStatus(status),
          throwsArgumentError,
          reason: '$status',
        );
        expect(
          () => AuthorizationException.withStatus(status),
          throwsArgumentError,
          reason: '$status',
        );
      }
      for (final status in [400, 599]) {
        expect(AuthResponse.denyWithStatus(status).status, status);
        expect(AuthorizationException.withStatus(status).status, status);
      }
    });
  });

  group('a request', () {
    late Application app;
    late Directory base;
    late TestClient client;

    Future<void> boot([void Function(ExceptionHandler)? exceptions]) async {
      base = Directory.systemTemp.createTempSync('denied_status');
      app = Application.configure(basePath: base.path)
          .withEnv({'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
          .withLogLevel(LogLevel.critical)
          .withRouting(
            api: (router) {
              router.bind('letter', (value, _) => Letter(int.parse(value)));
              router.get('/view/{letter}', (_) => 'ok').middleware([
                Mw.can('view', ['letter']),
              ]);
              router.get('/delete/{letter}', (_) => 'ok').middleware([
                Mw.can('delete', ['letter']),
              ]);
              router.get('/busy', (_) => 'ok').middleware([Mw.can('busy')]);
              router.get('/broken', (_) => throw const HttpException(503, 'x'));
              router
                  .post('/form/{letter}', (_) => 'ok')
                  .validates(const LetterRequest());
            },
          )
          .withPolicies(
            (gate) => gate
              ..policy<Letter>(const LetterPolicy())
              ..define(
                'busy',
                (_, _) => AuthResponse.denyWithStatus(503, 'Come back later.'),
              ),
          )
          .withExceptions((e) => exceptions?.call(e))
          .create();
      await app.boot();
      client = TestClient(app);
    }

    tearDown(() async {
      await app.shutdown();
      base.deleteSync(recursive: true);
    });

    test('through can: and a form request', () async {
      await boot();
      for (final answer in [
        await client.get('/api/view/7'),
        // Before the 422 of the missing title.
        await client.post('/api/form/7'),
      ]) {
        expect(answer.status, 404);
        expect(answer.body, '{\n    "message": "Not Found"\n}');
      }
      final locked = await client.get('/api/delete/7');
      expect(locked.status, 423);
      expect(locked.json, {'message': 'Locked'});
    });

    test('one of 500 or more is answered, and not logged', () async {
      final reported = <Object>[];
      await boot((e) => e.report<Object>((error, _, _) => reported.add(error)));
      final log = MemoryHandler();
      app.container.make<ExceptionHandler>().logger = Logger(handlers: [log]);
      final answer = await client.get('/api/busy');
      expect(answer.status, 503);
      expect(answer.json, {'message': 'Come back later.'});
      expect(log.records, isEmpty);
      expect(reported.single, isA<AuthorizationException>());
      // Any other 503 is.
      expect((await client.get('/api/broken')).status, 503);
      expect(log.records, hasLength(1));
    });

    test('an error page of the application gets the 404', () async {
      await boot(
        (e) => e.render<HttpException>(
          (error, request) => Response.html(
            '<h1>${e.statusOf(error, request).status} ${error.message}</h1>',
            status: error.status,
          ),
        ),
      );
      final page = await client.get(
        '/api/view/7',
        headers: {'accept': 'text/html'},
      );
      expect((page.status, page.body), (404, '<h1>404 Not Found</h1>'));
    });
  });
}
