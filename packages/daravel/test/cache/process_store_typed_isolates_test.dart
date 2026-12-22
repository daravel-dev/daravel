import 'dart:convert';
import 'dart:isolate';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

/// The `process` store between two isolates, as the isolates of one server
/// use it: a typed value (`Map<String, int>`, `List<String>`, a nested
/// typed map) crosses as the object, copied with its type, so `remember`
/// in another isolate finds it instead of computing it again. A JSON-shaped
/// value (as `jsonDecode` gives it) crosses as JSON.
void main() {
  late Coordinator coordinator;

  setUp(() => coordinator = createStandardCoordinator());
  tearDown(() => coordinator.close());

  /// Runs `remember` for every value in a new isolate, on its own channel
  /// to [coordinator]; answers how many values it computed and the runtime
  /// type of each value it got.
  Future<(int, List<String>)> rememberElsewhere(SendPort port) =>
      Isolate.run(() async {
        final channel = RemoteCoordinatorChannel(port);
        try {
          final cache = CacheRepository(ProcessStore(channel));
          var calls = 0;
          Future<T> once<T>(String key, T value) =>
              cache.remember<T>(key, const Duration(minutes: 1), () {
                calls++;
                return value;
              });
          final got = <Object?>[
            await once('counts', <String, int>{'a': 1}),
            await once('names', <String>['ada']),
            await once('nested', <String, Map<String, List<int>>>{
              'x': {
                'y': [1, 2],
              },
            }),
            await once('json', jsonDecode('{"a": [1, "b"]}')),
          ];
          return (
            calls,
            [
              for (final value in got)
                switch (value) {
                  Map<String, int>() => 'Map<String, int> $value',
                  List<String>() => 'List<String> $value',
                  Map<String, Map<String, List<int>>>() =>
                    'nested ${value['x']!['y']!.runtimeType} $value',
                  Map<String, dynamic>() => 'json $value',
                  _ => 'other ${value.runtimeType}',
                },
            ],
          );
        } finally {
          channel.close();
        }
      });

  test('remember in another isolate finds a typed value', () async {
    final first = await rememberElsewhere(coordinator.listen());
    final second = await rememberElsewhere(coordinator.listen());
    expect(first.$1, 4, reason: 'the first isolate computes everything');
    expect(second.$1, 0, reason: 'the second isolate finds everything');
    expect(second.$2, first.$2);
    expect(second.$2, [
      'Map<String, int> {a: 1}',
      'List<String> [ada]',
      'nested List<int> {x: {y: [1, 2]}}',
      'json {a: [1, b]}',
    ]);
  });

  test('the coordinator holds JSON for a JSON-shaped value only', () async {
    await rememberElsewhere(coordinator.listen());
    final service =
        coordinator.service(ProcessCacheService.serviceName)!
            as ProcessCacheService;
    expect(await service.store.get('json'), '{"a":[1,"b"]}');
    expect(await service.store.get('counts'), isA<Map<String, int>>());
    expect(await service.store.get('names'), isA<List<String>>());
  });
}
