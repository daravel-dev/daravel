import 'package:daravel/daravel.dart';
import 'package:dartisan_cli/dartisan_cli.dart';
import 'package:test/test.dart';

/// The state adapters give the client every field a route declares. A map
/// among them was left out like the untyped `body`, so a required one made
/// adapters that did not compile, and an optional one could not be sent.
void main() {
  late GeneratedClient client;

  setUpAll(() {
    Future<Response> nothing(Request _) async => Response.json(const {});
    final router = Router();
    router
        .post('/api/shops', nothing)
        .name('shops.store')
        .validates(const _Shop());
    router
        .get('/api/shops', nothing)
        .name('shops.index')
        .validates(const _Search())
        .returns({'type': 'object'});
    router.post('/api/any', nothing).name('any.store');
    client = generateClient(
      router.routes,
      packageName: 'app_client',
      baseUrl: 'x',
      states: {'riverpod', 'bloc', 'cubit'},
    );
  });

  String file(String name) => client.files['lib/src/$name.dart']!;

  test('a declared map is a parameter of the cubit and the event', () {
    final cubits = file('cubits');
    expect(cubits, contains('required Map<String, Object?> settings'));
    expect(cubits, contains('Map<String, Object?>? extra'));
    expect(cubits, contains('settings: settings, extra: extra'));
    final blocs = file('blocs');
    expect(blocs, contains('final Map<String, Object?> settings;'));
    expect(blocs, contains('settings: event.settings, extra: event.extra'));
  });

  test('a declared map is the argument of the provider', () {
    expect(file('providers'), contains('filter: filter'));
  });

  test('the untyped body stays out', () {
    expect(file('cubits'), isNot(contains('body')));
    expect(file('blocs'), isNot(contains('body')));
  });
}

final class _Shop extends FormRequest {
  const _Shop();

  @override
  Map<String, Object> rules(Request request) => {
    'name': Rules.required().string(),
    'settings': Rules.required().map(),
    'extra': Rules.nullable().map(),
  };
}

final class _Search extends FormRequest {
  const _Search();

  @override
  Map<String, Object> rules(Request request) => {
    'filter': Rules.required().map(),
  };
}
