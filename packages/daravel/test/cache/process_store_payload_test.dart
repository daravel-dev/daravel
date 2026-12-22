// ADR-031: what the `process` cache store sends across isolates.
//
// The VM shares a string between the isolates of a process but copies a
// map or list, serialized by the sender, which for a cache read is the
// coordinator's single event loop. The store therefore sends a JSON-shaped
// value (strings, and maps and lists exactly as `jsonDecode` builds them:
// `Map<String, dynamic>` and `List<dynamic>`) as one JSON string, and
// numbers, booleans and null as they are (so `increment` works on a stored
// number). Anything else, typed collections included (`Map<String, int>`,
// `List<String>`), crosses as the object, copied with its type: JSON would
// read it back as `Map<String, dynamic>`, and `get<T>` and `remember<T>`
// would miss it. Correctness over the gain. These tests pin the wire form,
// the round trip of every value kind, and that callers never share a
// decoded object with the near cache.
import 'dart:collection';
import 'dart:convert';

import 'package:collection/collection.dart';
import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

void main() {
  late Coordinator coordinator;
  late _WireChannel channel;

  setUp(() {
    coordinator = createStandardCoordinator();
    channel = _WireChannel(LocalCoordinatorChannel(coordinator));
  });
  tearDown(() => coordinator.close());

  test(
    'JSON-shaped maps, lists and strings cross as one JSON string',
    () async {
      final store = ProcessStore(channel);
      await store.put('map', <String, dynamic>{
        'theme': 'dark',
        'n': <dynamic>[1, 2],
      });
      await store.put('list', <dynamic>[1, 'two', null]);
      await store.put('text', 'hello');
      expect(channel.sent['map'], '{"theme":"dark","n":[1,2]}');
      expect(channel.sent['list'], '[1,"two",null]');
      expect(channel.sent['text'], '"hello"');
      expect(channel.sent.values, everyElement(isA<String>()));
    },
  );

  test('what jsonDecode gives back crosses as JSON again', () async {
    final store = ProcessStore(channel);
    const text = '{"a":[1,2.5,"x",true,null,{"b":{}}],"c":[]}';
    await store.put('decoded', jsonDecode(text));
    expect(channel.sent['decoded'], text);
    final back = await store.get('decoded');
    expect(back, isA<Map<String, dynamic>>());
    expect(jsonEncode(back), text);
  });

  test('typed collections cross as the object, types kept', () async {
    final store = ProcessStore(channel);
    final values = <String, Object>{
      'counts': <String, int>{'a': 1},
      'names': <String>['ada'],
      'nested': <String, Map<String, List<int>>>{
        'x': {
          'y': [1],
        },
      },
      'deep': <String, dynamic>{
        'ok': <dynamic>[1],
        'typed': <dynamic>[
          <int>[2],
        ],
      },
      'objects': <String, Object>{'a': 1},
      'keys': <Object?, Object?>{'a': 1},
      'constant': const <String, dynamic>{'a': 1},
      'hash': HashMap<String, dynamic>.of({'a': 1}),
    };
    await store.putMany(values);
    for (final MapEntry(:key, :value) in values.entries) {
      expect(channel.sent[key], same(value), reason: key);
      final back = await store.get(key);
      expect(back.runtimeType, value.runtimeType, reason: key);
      expect(back, value, reason: key);
    }
  });

  test(
    'maps of Object? and lists that report List<dynamic> cross as '
    'JSON: get<T> finds them, as is-checks read Object? as dynamic',
    () async {
      final store = ProcessStore(channel);
      final values = <String, Object>{
        'objects': <String, Object?>{
          'a': <Object?>[1, null],
        },
        // The VM reports every List<dynamic> as that: a fixed-length or
        // unmodifiable one cannot be told apart without calling a mutator,
        // and comes back growable.
        'fixed': List<dynamic>.filled(1, 1),
        'unmodifiable': List<dynamic>.unmodifiable(<dynamic>[1]),
      };
      await store.putMany(values);
      for (final MapEntry(:key, :value) in values.entries) {
        expect(channel.sent[key], isA<String>(), reason: key);
        expect(await store.get(key), value, reason: key);
      }
      expect(
        await CacheRepository(store).get<Map<String, Object?>>('objects'),
        values['objects'],
      );
    },
  );

  group('a collection whose meaning JSON would lose crosses as the '
      'object', () {
    final equal = [
      String.fromCharCodes('key'.codeUnits),
      String.fromCharCodes('key'.codeUnits),
    ];
    final cases = <String, Object>{
      // Two equal strings, two keys: JSON would keep one.
      'identity': LinkedHashMap<String, dynamic>.identity()
        ..[equal.first] = 1
        ..[equal.last] = 2,
      'case-insensitive': LinkedHashMap<String, dynamic>(
        equals: (a, b) => a.toLowerCase() == b.toLowerCase(),
        hashCode: (key) => key.toLowerCase().hashCode,
      )..['Key'] = 1,
      // A cast adapter over a List<int>: JSON would give a list that
      // takes strings.
      'cast': <int>[1].cast<dynamic>(),
      'delegating list': DelegatingList<dynamic>(<dynamic>[1]),
      'delegating map': DelegatingMap<String, dynamic>(<String, dynamic>{
        'a': 1,
      }),
      'nested': <String, dynamic>{
        'ok': <dynamic>[1],
        'inner': <dynamic>[
          <int>[1].cast<dynamic>(),
        ],
      },
    };
    for (final MapEntry(:key, :value) in cases.entries) {
      test(key, () async {
        expect(ProcessStore.isJsonShaped(value), isFalse);
        final store = ProcessStore(channel);
        await store.put(key, value);
        expect(channel.sent[key], same(value));
        expect((await store.get(key)).runtimeType, value.runtimeType);
      });
    }

    test('the identity map keeps both keys', () async {
      final store = ProcessStore(channel);
      await store.put('identity', cases['identity']);
      expect((await store.get('identity'))! as Map, hasLength(2));
    });
  });

  test('NaN and infinity are not JSON: they cross as the object', () {
    for (final value in <Object>[
      double.nan,
      double.infinity,
      <String, dynamic>{'x': double.nan},
      <dynamic>[double.negativeInfinity],
    ]) {
      expect(ProcessStore.isJsonShaped(value), isFalse, reason: '$value');
      expect(ProcessStore.encodeWire(value), same(value), reason: '$value');
    }
    expect(ProcessStore.isJsonShaped(<dynamic>[1.5, -0.0]), isTrue);
  });

  test('a collection reached twice crosses as the object: the two places '
      'stay one object', () {
    final shared = <String, dynamic>{'plan': 'pro'};
    final twice = <String, dynamic>{'owner': shared, 'billing': shared};
    final list = <dynamic>[1];
    final listed = <dynamic>[list, list];
    for (final value in <Object>[twice, listed]) {
      expect(ProcessStore.isJsonShaped(value), isFalse, reason: '$value');
      expect(ProcessStore.encodeWire(value), same(value), reason: '$value');
    }
    // Equal but distinct collections are JSON.
    expect(
      ProcessStore.isJsonShaped(<String, dynamic>{
        'owner': <String, dynamic>{'plan': 'pro'},
        'billing': <String, dynamic>{'plan': 'pro'},
      }),
      isTrue,
    );
  });

  test('a small graph that doubles at each level is told at once', () {
    Object value = <dynamic>[1];
    for (var i = 0; i < 30; i++) {
      value = <dynamic>[value, value];
    }
    final watch = Stopwatch()..start();
    expect(ProcessStore.isJsonShaped(value), isFalse);
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
  });

  test('a tree of more values than the walk visits crosses as the object', () {
    final big = List<dynamic>.filled(ProcessStore.jsonShapedValues, 0).toList();
    expect(ProcessStore.isJsonShaped(big), isFalse);
    expect(ProcessStore.encodeWire(big), same(big));
    expect(ProcessStore.isJsonShaped(big.sublist(1)), isTrue);
  });

  test('numbers, booleans and null cross as they are', () async {
    final store = ProcessStore(channel);
    await store.put('int', 7);
    await store.put('double', 1.5);
    await store.put('bool', true);
    await store.putMany({'a': 1, 'b': 'x'});
    expect(channel.sent['int'], 7);
    expect(channel.sent['double'], 1.5);
    expect(channel.sent['bool'], true);
    expect(channel.sent['a'], 1);
    expect(channel.sent['b'], '"x"');
    // The coordinator holds the wire form, nothing decoded.
    final service =
        coordinator.service(ProcessCacheService.serviceName)!
            as ProcessCacheService;
    expect(await service.store.get('b'), '"x"');
    expect(await service.store.get('int'), 7);
  });

  test('every value kind round-trips through get, many and add', () async {
    final store = ProcessStore(channel);
    final values = <String, Object?>{
      'int': 7,
      'double': 1.5,
      'bool': false,
      'text': 'hello "quoted"',
      'map': {
        'nested': {'k': 'v'},
        'list': [1, 2.5, 'x', true, null],
      },
      'list': ['a', 1, null],
      'empty': '',
    };
    await store.putMany(values);
    for (final MapEntry(:key, :value) in values.entries) {
      expect(await store.get(key), value, reason: key);
    }
    expect(await store.many(['int', 'map', 'none']), {
      'int': 7,
      'map': values['map'],
      'none': null,
    });
    expect(await store.add('map', 'other'), isFalse);
    expect(await store.add('fresh', {'a': 1}), isTrue);
    expect(await store.get('fresh'), {'a': 1});
  });

  test('increment works on a stored number and a counter', () async {
    final store = ProcessStore(channel);
    await store.put('hits', 1);
    expect(await store.increment('hits'), 2);
    expect(await store.increment('new', 5), 5);
    expect(await store.get('hits'), 2);
  });

  test('a value JSON cannot encode still crosses, copied', () async {
    final store = ProcessStore(channel);
    final when = DateTime.utc(2026, 11, 5);
    await store.put('when', when);
    expect(channel.sent['when'], when);
    expect(await store.get('when'), when);
  });

  test('callers never share a decoded object with the near cache', () async {
    final store = ProcessStore(channel, l1Ttl: const Duration(seconds: 5));
    await store.put('settings', <String, dynamic>{
      'theme': 'dark',
      'tags': <dynamic>['a'],
    });
    final first = (await store.get('settings'))! as Map<Object?, Object?>;
    first['theme'] = 'changed';
    (first['tags']! as List<Object?>).add('b');
    final second = await store.get('settings');
    expect(second, {
      'theme': 'dark',
      'tags': ['a'],
    });
    expect(identical(first, second), isFalse);
    expect(channel.ops, ['put'], reason: 'both reads came from L1');
  });

  test('the wire codec is explicit', () {
    expect(ProcessStore.encodeWire(null), isNull);
    expect(ProcessStore.encodeWire(3), 3);
    expect(ProcessStore.encodeWire('s'), '"s"');
    expect(ProcessStore.encodeWire(<String, dynamic>{'a': 1}), '{"a":1}');
    expect(ProcessStore.encodeWire(<dynamic>['a']), '["a"]');
    final typed = <String, int>{'a': 1};
    expect(ProcessStore.encodeWire(typed), same(typed));
    // A cycle (or a tree deeper than 512) is not JSON-shaped: it crosses
    // as the object, which the VM copies, cycle and all.
    final cycle = <String, dynamic>{};
    cycle['self'] = cycle;
    expect(ProcessStore.isJsonShaped(cycle), isFalse);
    expect(ProcessStore.encodeWire(cycle), same(cycle));
    expect(ProcessStore.decodeWire('{"a":1}'), {'a': 1});
    expect(ProcessStore.decodeWire(3), 3);
    expect(ProcessStore.decodeWire(null), isNull);
  });

  group('touch is one coordinator call', () {
    test('a new expiry, the value kept', () async {
      final store = ProcessStore(channel);
      await store.put('k', 'v', ttl: const Duration(seconds: 1));
      expect(await store.touch('k', const Duration(minutes: 5)), isTrue);
      expect(channel.ops, ['put', 'touch']);
      Clock.fake(DateTime.now().add(const Duration(minutes: 1)));
      addTearDown(Clock.restore);
      expect(await store.get('k'), 'v');
    });

    test('false when the key is missing', () async {
      final store = ProcessStore(channel);
      expect(await store.touch('none', const Duration(minutes: 5)), isFalse);
    });

    test('drops the near copy: a shorter expiry is never outlived', () async {
      final store = ProcessStore(channel, l1Ttl: const Duration(minutes: 5));
      await store.put('k', 'v');
      expect(await store.touch('k', const Duration(seconds: 1)), isTrue);
      Clock.fake(DateTime.now().add(const Duration(seconds: 2)));
      addTearDown(Clock.restore);
      expect(await store.get('k'), isNull);
    });

    test('the repository uses it', () async {
      final cache = CacheRepository(ProcessStore(channel));
      await cache.put('k', <String, int>{'a': 1});
      expect(await cache.touch('k', const Duration(minutes: 5)), isTrue);
      expect(channel.ops, ['put', 'touch']);
    });
  });
}

/// Records the wire value of every `put`, `putMany` and `add`.
final class _WireChannel implements CoordinatorChannel {
  _WireChannel(this.inner);

  final CoordinatorChannel inner;
  final Map<String, Object?> sent = <String, Object?>{};
  final List<String> ops = <String>[];

  @override
  StateScope get scope => inner.scope;

  @override
  bool get isRemote => inner.isRemote;

  @override
  Future<Object?> call(
    String service,
    String op,
    Map<String, Object?> args, {
    Duration timeout = const Duration(seconds: 1),
  }) {
    ops.add(op);
    switch (op) {
      case 'put' || 'add':
        sent[args['key']! as String] = args['value'];
      case 'putMany':
        sent.addAll(args['values']! as Map<String, Object?>);
    }
    return inner.call(service, op, args, timeout: timeout);
  }
}
