import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

final class FakeUser implements Authenticatable {
  const FakeUser(this.id, {this.admin = false});

  final int id;
  final bool admin;

  @override
  Object get authIdentifier => id;
  @override
  String get authIdentifierName => 'id';
  @override
  String? get authPassword => null;
  @override
  String get authPasswordName => 'password';
  @override
  String? get rememberToken => null;
}

final class Post {
  const Post(this.ownerId, {this.published = false});
  final int ownerId;
  final bool published;
}

final class Draft extends Post {
  const Draft(super.ownerId);
}

final class PostPolicy extends Policy<Post> {
  const PostPolicy();

  @override
  Object? viewAny(Authenticatable? user) => true;

  @override
  Object? view(Authenticatable? user, Post model) =>
      model.published || (user is FakeUser && user.id == model.ownerId);

  @override
  Object? create(Authenticatable? user) => user != null;

  @override
  Object? update(Authenticatable? user, Post model) =>
      user is FakeUser && user.id == model.ownerId
      ? true
      : const AuthResponse.deny('You do not own this post.', 'not-owner');

  @override
  Map<String, GateCallback> get extra => {
    'publish': (user, args) => user is FakeUser && user.admin,
    'postIn': (user, args) => args.single == 'news',
  };
}

final class Invoice {
  const Invoice();
}

final class InvoicePolicy extends Policy<Invoice> {
  const InvoicePolicy();

  @override
  Object? view(Authenticatable? user, Invoice model) => user != null;
}

/// Nobody updates a draft.
final class DraftPolicy extends Policy<Draft> {
  const DraftPolicy();
}

void main() {
  const owner = FakeUser(1);
  const stranger = FakeUser(2);
  const admin = FakeUser(3, admin: true);
  const post = Post(1);

  AuthorizationGate gateFor(Authenticatable? user) =>
      AuthorizationGate(userResolver: () async => user)
        ..policy<Post>(const PostPolicy())
        ..define('edit-settings', (user, _) => user is FakeUser && user.admin);

  test('policies dispatch standard abilities by model type', () async {
    final gate = gateFor(owner);
    expect(await gate.allows('viewAny', [Post]), isTrue);
    expect(await gate.allows('view', [post]), isTrue);
    expect(await gate.allows('update', [post]), isTrue);
    expect(await gate.allows('delete', [post]), isFalse); // default deny
    expect(await gate.allows('create', [Post]), isTrue);
    expect(await gateFor(null).allows('create', [Post]), isFalse);
    expect(await gateFor(stranger).allows('view', [post]), isFalse);
    expect(
      await gateFor(stranger).allows('view', [const Post(1, published: true)]),
      isTrue,
    );
    // Subclasses match through the `is` check.
    expect(await gate.allows('update', [const Draft(1)]), isTrue);
  });

  test('with several policies, each model is asked of its own', () async {
    final gate = gateFor(stranger)..policy<Invoice>(const InvoicePolicy());
    const invoice = Invoice();
    expect(gate.policyFor(invoice), isA<InvoicePolicy>());
    expect(gate.policyFor(Invoice), isA<InvoicePolicy>());
    expect(gate.policyFor(post), isA<PostPolicy>());
    expect(gate.policyFor(const Draft(1)), isA<PostPolicy>());
    expect(gate.policyFor('no model'), isNull);
    expect(await gate.allows('viewAny', [Post]), isTrue);
    expect(await gate.allows('viewAny', [Invoice]), isFalse);
    expect(await gate.allows('view', [invoice]), isTrue);
    expect(await gate.allows('view', [post]), isFalse);
  });

  test('a policy of the subclass goes before that of its superclass', () async {
    final gate = gateFor(owner)..policy<Draft>(const DraftPolicy());
    expect(gate.policyFor(const Draft(1)), isA<DraftPolicy>());
    expect(gate.policyFor(post), isA<PostPolicy>());
    expect(await gate.allows('update', [post]), isTrue);
    expect(await gate.allows('update', [const Draft(1)]), isFalse);
  });

  test('an ability of a policy gets what is behind the type', () async {
    final gate = gateFor(owner);
    expect(await gate.allows('postIn', [Post, 'news']), isTrue);
    expect(await gate.allows('postIn', [Post, 'staff']), isFalse);
  });

  test('inspect carries message and code; authorize throws 403', () async {
    final gate = gateFor(stranger);
    final response = await gate.inspect('update', [post]);
    expect(response.denied, isTrue);
    expect(response.message, 'You do not own this post.');
    expect(response.code, 'not-owner');
    expect(
      () => gate.authorize('update', [post]),
      throwsA(
        isA<AuthorizationException>()
            .having((e) => e.status, 'status', 403)
            .having((e) => e.message, 'message', 'You do not own this post.')
            .having((e) => e.code, 'code', 'not-owner'),
      ),
    );
    expect((await gateFor(owner).authorize('update', [post])).allowed, isTrue);
  });

  test('abilities, extra policy abilities, undefined → deny', () async {
    expect(await gateFor(admin).allows('edit-settings'), isTrue);
    expect(await gateFor(owner).denies('edit-settings'), isTrue);
    expect(await gateFor(admin).allows('publish', [post]), isTrue);
    expect(await gateFor(owner).allows('publish', [post]), isFalse);
    expect(await gateFor(admin).allows('does-not-exist'), isFalse);
    expect(gateFor(admin).has('edit-settings'), isTrue);
    expect(
      await gateFor(admin).check(['edit-settings', 'publish'], [post]),
      isTrue,
    );
    expect(
      await gateFor(owner).any(['edit-settings', 'update'], [post]),
      isTrue,
    );
    expect(
      await gateFor(owner).none(['edit-settings', 'publish'], [post]),
      isTrue,
    );
  });

  test('before hooks short-circuit, after hooks see the result', () async {
    final gate = gateFor(stranger)
      ..before(
        (user, ability, _) => user is FakeUser && user.admin ? true : null,
      );
    expect(await gate.allows('update', [post]), isFalse);
    expect(await gate.forUser(admin).allows('update', [post]), isTrue);
    expect(await gate.forUser(admin).allows('delete', [post]), isTrue);

    final audited = <String>[];
    gate.after((user, ability, result, _) {
      audited.add('$ability:${result.allowed}');
      return true;
    });
    // The policy said no, and no hook after it says yes.
    expect(await gate.allows('update', [post]), isFalse);
    expect(audited, ['update:false']);
  });

  // `$result ??= $afterResult` (Gate.php, callAfterCallbacks).
  test('an after hook allows only what nothing else decided', () async {
    final results = <bool>[];
    final gate = AuthorizationGate(userResolver: () async => owner)
      ..policy<Post>(const PostPolicy())
      ..define('no', (_, _) => false)
      ..define('yes', (_, _) => true)
      ..define('none', (_, _) => null)
      ..after((_, _, _, _) => true)
      ..after((_, _, result, _) {
        results.add(result.allowed);
        return null;
      });
    expect(await gate.allows('no'), isFalse);
    expect(await gate.allows('yes'), isTrue);
    expect(await gate.allows('none'), isTrue);
    expect(await gate.allows('nowhere defined'), isTrue);
    // A policy method that is not written has no answer either.
    expect(await gate.allows('restore', [post]), isTrue);
    expect(results, [false, true, true, true, true]);

    final before = AuthorizationGate(userResolver: () async => owner)
      ..before((_, _, _) => false)
      ..after((_, _, _, _) => true);
    expect(await before.allows('nowhere defined'), isFalse);
    final silent = AuthorizationGate(userResolver: () async => owner)
      ..policy<Post>(const PostPolicy())
      ..after((_, _, _, _) => null);
    expect(await silent.allows('restore', [post]), isFalse);
    expect(await silent.allows('nowhere defined'), isFalse);
  });

  // Laravel ignores it, and allows. An application of before 1.36.0 that takes
  // a permission back this way must not open with an upgrade.
  test('an after hook refuses what was allowed', () async {
    final gate = AuthorizationGate(userResolver: () async => owner)
      ..define('yes', (_, _) => const AuthResponse.allow('Welcome.'))
      ..define('none', (_, _) => null)
      ..after((_, _, _, _) => true)
      ..after((_, _, _, _) => const AuthResponse.denyAsNotFound('Gone.'))
      ..after((_, _, _, _) => true)
      ..after((_, _, _, _) => false);
    for (final ability in ['yes', 'none', 'nowhere defined']) {
      final answer = await gate.inspect(ability);
      expect(
        (answer.allowed, answer.status, answer.message),
        (false, 404, 'Gone.'),
        reason: ability,
      );
    }
    final before = AuthorizationGate(userResolver: () async => owner)
      ..before((_, _, _) => true)
      ..after((_, _, _, _) => false);
    expect(await before.allows('anything'), isFalse);
  });

  test(
    'forUser evaluates for another user without touching the resolver',
    () async {
      var resolved = 0;
      final gate = AuthorizationGate(
        userResolver: () async {
          resolved++;
          return owner;
        },
      )..policy<Post>(const PostPolicy());
      expect(await gate.forUser(stranger).allows('update', [post]), isFalse);
      expect(await gate.forUser(null).allows('create', [Post]), isFalse);
      expect(resolved, 0);
      expect(await gate.allows('update', [post]), isTrue);
      expect(resolved, 1);
    },
  );

  test(
    'check, any and none ask for the user once, for all abilities',
    () async {
      for (final (name, ask, answer) in [
        (
          'check',
          (AuthorizationGate gate) => gate.check(['read', 'publish']),
          false,
        ),
        (
          'any',
          (AuthorizationGate gate) => gate.any(['nothing', 'publish']),
          false,
        ),
        (
          'none',
          (AuthorizationGate gate) => gate.none(['nothing', 'publish']),
          true,
        ),
      ]) {
        Authenticatable current = owner;
        var asked = 0;
        final gate = AuthorizationGate(
          userResolver: () async {
            asked++;
            return current;
          },
        );
        // While the first ability is checked, the request gets another user.
        Future<bool> meanwhile(bool answer) async {
          current = admin;
          await null;
          return answer;
        }

        gate
          ..define('read', (user, _) => meanwhile(identical(user, owner)))
          ..define('nothing', (user, _) => meanwhile(false))
          ..define('publish', (user, _) => identical(user, admin));
        expect(await ask(gate), answer, reason: name);
        expect(asked, 1, reason: name);
      }
      var asked = 0;
      final none = AuthorizationGate(
        userResolver: () async {
          asked++;
          return owner;
        },
      );
      expect(await none.check([]), isTrue);
      expect(asked, 0, reason: 'nobody is asked for without an ability');
    },
  );

  group('beforeWith reads its value when the check is asked for', () {
    late AuthorizationGate gate;
    var current = 'one';

    setUp(() {
      current = 'one';
      // The user is resolved first, after a wait: what the caller changes
      // meanwhile must not reach the hook.
      gate =
          AuthorizationGate(
            userResolver: () async {
              await Future<void>.delayed(Duration.zero);
              return const FakeUser(1);
            },
          )..beforeWith(
            () => current,
            (user, ability, args, seen) =>
                seen == 'one' && ability != 'nope' ? true : null,
          );
    });

    Future<void> asked(Future<Object?> Function() check, Object? one) async {
      current = 'one';
      final result = check();
      current = 'two';
      expect(await result, one);
    }

    test('allows, denies, inspect and authorize', () async {
      await asked(() => gate.allows('x'), true);
      await asked(() => gate.denies('x'), false);
      await asked(() async => (await gate.inspect('x')).allowed, true);
      await asked(() async => (await gate.authorize('x')).allowed, true);
      await asked(() => gate.forUser(const FakeUser(2)).allows('x'), true);
    });

    test('check, any and none read it once, when they are called', () async {
      await asked(() => gate.check(['x', 'y']), true);
      await asked(() => gate.any(['x', 'y']), true);
      // The second ability is checked after the first was awaited.
      await asked(() => gate.any(['nope', 'x']), true);
      await asked(() => gate.check(['x', 'y']), true);
      await asked(() => gate.none(['x', 'y']), false);
    });

    test(
      'a plain before hook still runs, and a later call reads anew',
      () async {
        final seen = <String>[];
        gate.before((user, ability, args) {
          seen.add(ability);
          return null;
        });
        current = 'two';
        expect(await gate.allows('y'), isFalse);
        expect(seen, ['y']);
      },
    );
  });
}
