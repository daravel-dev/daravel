import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

// #region sse-state-channel
final session = SseStateChannel(
  throttle: {'leaderboard': const Duration(seconds: 10)},
);

// The game loop, every tick: the whole state.
void tick(String leaderboardHtml, String phase) => session.publish([
  SseEvent(leaderboardHtml, event: 'leaderboard'),
  SseEvent({'phase': phase}, event: 'state'),
]);

void sessionRoutes(Router router) {
  router.get(
    '/sessions/42/events',
    (request) => Response.sse(session.subscribe(), endStreamWith: null),
  );
}
// #endregion sse-state-channel

/// State channels (#457): a late subscriber gets the last frame of each
/// event name at once, then only what changed, with a per-event throttle.
void main() {
  tearDown(Clock.restore);

  /// The data of each event [stream] gives until now, as `name=data`.
  List<String> collect(Stream<SseEvent> stream) {
    final seen = <String>[];
    stream.listen((event) => seen.add('${event.event}=${event.data}'));
    return seen;
  }

  test('a late subscriber gets the last frame of each name, in the order '
      'the names came, then only the changes', () async {
    final channel = SseStateChannel();
    addTearDown(channel.close);
    channel.publish([
      const SseEvent('a1', event: 'leaderboard'),
      const SseEvent('s1', event: 'state'),
    ]);
    channel.publish([
      const SseEvent('a2', event: 'leaderboard'),
      const SseEvent('s1', event: 'state'),
    ]);
    final early = collect(channel.subscribe());
    // The snapshot comes in the next microtask, before anything published
    // after it.
    await pumpEventQueue();
    expect(early, ['leaderboard=a2', 'state=s1']);

    channel.publish([
      const SseEvent('a2', event: 'leaderboard'),
      const SseEvent('s2', event: 'state'),
      const SseEvent('p1', event: 'players'),
    ]);
    expect(early, ['leaderboard=a2', 'state=s1', 'state=s2', 'players=p1']);

    final late = collect(channel.subscribe());
    await pumpEventQueue();
    expect(late, ['leaderboard=a2', 'state=s2', 'players=p1']);
    expect(channel.subscribers, 2);
    expect(channel.snapshot.map((e) => e.data), ['a2', 's2', 'p1']);

    // Unchanged: nothing goes out.
    channel.publish([
      const SseEvent('a2', event: 'leaderboard'),
      const SseEvent('s2', event: 'state'),
    ]);
    expect(early, hasLength(4));
    expect(late, hasLength(3));
  });

  test('a name given twice in one publish keeps the last', () {
    final channel = SseStateChannel();
    addTearDown(channel.close);
    final seen = collect(channel.subscribe());
    channel.publish([
      const SseEvent('x', event: 'state'),
      const SseEvent('y', event: 'state'),
    ]);
    // Only the last: the first was never the state.
    expect(seen, ['state=y']);
    expect(channel.snapshot.single.data, 'y');
  });

  test('changeKey decides what is a change, so a volatile field is not '
      'one', () {
    final channel = SseStateChannel(
      changeKey: (event) => switch (event.data) {
        {'phase': final Object? phase} => (event.event, phase),
        final other => other,
      },
    );
    addTearDown(channel.close);
    final seen = collect(channel.subscribe());
    channel.publish([
      const SseEvent({'phase': 'lobby', 'at': 1}, event: 'state'),
    ]);
    channel.publish([
      const SseEvent({'phase': 'lobby', 'at': 2}, event: 'state'),
    ]);
    expect(seen, ['state={phase: lobby, at: 1}']);
    channel.publish([
      const SseEvent({'phase': 'play', 'at': 3}, event: 'state'),
    ]);
    expect(seen, hasLength(2));
    expect(seen.last, 'state={phase: play, at: 3}');
  });

  test('by default an event is a change when its frame differs: its id '
      'counts', () {
    final channel = SseStateChannel();
    addTearDown(channel.close);
    final seen = collect(channel.subscribe());
    channel.publish([const SseEvent('same', event: 'state', id: '1')]);
    channel.publish([const SseEvent('same', event: 'state', id: '1')]);
    channel.publish([const SseEvent('same', event: 'state', id: '2')]);
    expect(seen, hasLength(2));
  });

  group('throttle', () {
    test('a throttled name goes out at most once per period, the latest '
        'change at the end of it, read from Clock', () async {
      Clock.fake(DateTime.utc(2026, 12, 21));
      final channel = SseStateChannel(
        throttle: {'leaderboard': const Duration(seconds: 10)},
      );
      addTearDown(channel.close);
      final seen = collect(channel.subscribe());
      channel.publish([
        const SseEvent('top-1', event: 'leaderboard'),
        const SseEvent('s1', event: 'state'),
      ]);
      expect(seen, ['leaderboard=top-1', 'state=s1']);

      Clock.travel(const Duration(seconds: 3));
      channel.publish([
        const SseEvent('top-2', event: 'leaderboard'),
        const SseEvent('s2', event: 'state'),
      ]);
      // The cheap event at once; the throttled one waits.
      expect(seen, ['leaderboard=top-1', 'state=s1', 'state=s2']);
      Clock.travel(const Duration(seconds: 3));
      channel.publish([const SseEvent('top-3', event: 'leaderboard')]);
      expect(seen, hasLength(3));
      // A new subscriber gets what the others have.
      final late = collect(channel.subscribe());
      await pumpEventQueue();
      expect(late, ['leaderboard=top-1', 'state=s2']);

      Clock.travel(const Duration(seconds: 4));
      channel.publish([const SseEvent('top-4', event: 'leaderboard')]);
      expect(seen.last, 'leaderboard=top-4', reason: 'top-2 and 3 skipped');
      expect(seen.where((e) => e.startsWith('leaderboard')), hasLength(2));
    });

    test(
      'what waits goes out at the end of the period without another '
      'publish',
      () => _byHand((pass) async {
        final channel = SseStateChannel(
          throttle: {'leaderboard': const Duration(milliseconds: 80)},
        );
        addTearDown(channel.close);
        final seen = collect(channel.subscribe());
        channel.publish([const SseEvent('v1', event: 'leaderboard')]);
        channel.publish([const SseEvent('v2', event: 'leaderboard')]);
        channel.publish([const SseEvent('v3', event: 'leaderboard')]);
        expect(seen, ['leaderboard=v1']);
        pass(const Duration(milliseconds: 200));
        await pumpEventQueue();
        expect(seen, ['leaderboard=v1', 'leaderboard=v3']);
      }),
    );

    test(
      'a change that goes back to what was sent before the period ends '
      'is not sent',
      () => _byHand((pass) async {
        final channel = SseStateChannel(
          throttle: {'leaderboard': const Duration(milliseconds: 80)},
        );
        addTearDown(channel.close);
        final seen = collect(channel.subscribe());
        channel.publish([const SseEvent('v1', event: 'leaderboard')]);
        channel.publish([const SseEvent('v2', event: 'leaderboard')]);
        channel.publish([const SseEvent('v1', event: 'leaderboard')]);
        pass(const Duration(milliseconds: 200));
        await pumpEventQueue();
        expect(seen, ['leaderboard=v1']);
      }),
    );

    test('without subscribers nothing is throttled, and the throttle starts '
        'afresh when the last subscriber leaves', () async {
      Clock.fake(DateTime.utc(2026, 12, 21));
      final channel = SseStateChannel(
        throttle: {'leaderboard': const Duration(seconds: 10)},
      );
      addTearDown(channel.close);
      channel.publish([const SseEvent('v1', event: 'leaderboard')]);
      channel.publish([const SseEvent('v2', event: 'leaderboard')]);
      expect(channel.snapshot.single.data, 'v2');

      final first = channel.subscribe().listen((_) {});
      channel.publish([const SseEvent('v3', event: 'leaderboard')]);
      channel.publish([const SseEvent('v4', event: 'leaderboard')]);
      expect(channel.snapshot.single.data, 'v3', reason: 'v4 waits');
      await first.cancel();
      expect(channel.subscribers, 0);
      // What waited is the state now, at once.
      expect(channel.snapshot.single.data, 'v4');
      final seen = collect(channel.subscribe());
      channel.publish([const SseEvent('v5', event: 'leaderboard')]);
      await pumpEventQueue();
      expect(seen, ['leaderboard=v4', 'leaderboard=v5']);
    });
  });

  test('a comment is refused, publish after close throws, and close ends '
      'every stream', () async {
    final channel = SseStateChannel();
    expect(
      () => channel.publish([const SseEvent.comment('hi')]),
      throwsArgumentError,
    );
    final done = Completer<void>();
    channel.subscribe().listen((_) {}, onDone: done.complete);
    await channel.close();
    await done.future;
    expect(channel.subscribers, 0);
    expect(
      () => channel.publish([const SseEvent('x', event: 'state')]),
      throwsStateError,
    );
    expect(await channel.subscribe().toList(), isEmpty);
  });

  group('a subscriber that does not read', () {
    test('holds the latest frame of each name, not every publish, and gets '
        'them when it reads on', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final seen = <String>[];
      final stalled = channel.subscribe().listen(
        (event) => seen.add('${event.event}=${event.data}'),
      )..pause();
      for (var i = 0; i < 1000; i++) {
        channel.publish([
          SseEvent('top-$i', event: 'leaderboard'),
          SseEvent('$i', event: 'countdown'),
          if (i == 0) const SseEvent('lobby', event: 'state'),
        ]);
      }
      await pumpEventQueue();
      expect(seen, isEmpty);
      stalled.resume();
      await pumpEventQueue();
      // One frame per name: the latest, in the order the names last
      // changed.
      expect(seen, ['state=lobby', 'leaderboard=top-999', 'countdown=999']);
      channel.publish([const SseEvent('1000', event: 'countdown')]);
      expect(seen.last, 'countdown=1000');
      await stalled.cancel();
    });

    test('a listener that pauses again while it is handed what was held '
        'keeps the rest held, and coalesced', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final seen = <String>[];
      late final StreamSubscription<SseEvent> subscription;
      subscription = channel.subscribe().listen((event) {
        seen.add('${event.event}=${event.data}');
        if (event.event == 'a') {
          subscription.pause(); // busy with the first one
        }
      })..pause();
      channel.publish([
        const SseEvent('1', event: 'a'),
        const SseEvent('1', event: 'b'),
      ]);
      subscription.resume();
      await pumpEventQueue();
      expect(seen, ['a=1']);
      // b changes while the listener is paused again: only the latest.
      channel.publish([const SseEvent('2', event: 'b')]);
      subscription.resume();
      await pumpEventQueue();
      expect(seen, ['a=1', 'b=2']);
      await subscription.cancel();
    });

    test('a change published as the listener reads on is not overtaken by '
        'the older frame of its name', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final seen = <String>[];
      final subscription = channel.subscribe().listen(
        (event) => seen.add('${event.event}=${event.data}'),
      )..pause();
      channel.publish([const SseEvent('1', event: 'a')]);
      subscription.resume();
      // Before what was held is handed on.
      channel.publish([const SseEvent('2', event: 'a')]);
      await pumpEventQueue();
      expect(seen, ['a=2']);
      await subscription.cancel();
    });

    test('a channel closed while a subscriber is handed what was held '
        'ends its stream without an error', () async {
      final channel = SseStateChannel();
      final done = Completer<void>();
      final seen = <String>[];
      final subscription = channel.subscribe().listen(
        (event) => seen.add('${event.event}=${event.data}'),
        onDone: done.complete,
      )..pause();
      channel.publish([const SseEvent('1', event: 'a')]);
      subscription.resume();
      await channel.close();
      await done.future;
      // Handed on before the end, not dropped.
      expect(seen, ['a=1']);
      await subscription.cancel();
    });

    test('behind Response.sse without a byte limit: a stalled client costs '
        'one frame per name', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final chunks = <String>[];
      final client = sseStream(
        channel.subscribe(),
        heartbeat: null,
        endStreamWith: null,
        maxBufferedBytes: null,
      ).listen((chunk) => chunks.add(utf8.decode(chunk)));
      await pumpEventQueue();
      client.pause();
      for (var i = 0; i < 1000; i++) {
        channel.publish([
          SseEvent('top-$i', event: 'leaderboard'),
          SseEvent('$i', event: 'countdown'),
        ]);
      }
      client.resume();
      await pumpEventQueue();
      expect(chunks, [
        ':\n\n',
        'event: leaderboard\ndata: top-999\n\n',
        'event: countdown\ndata: 999\n\n',
      ]);
      await client.cancel();
    });
  });

  test('a clock that goes back holds a throttled change one period at '
      'most', () async {
    Clock.fake(DateTime.utc(2026, 12, 21, 12));
    final channel = SseStateChannel(
      throttle: {'leaderboard': const Duration(milliseconds: 80)},
    );
    addTearDown(channel.close);
    final seen = collect(channel.subscribe());
    channel.publish([const SseEvent('v1', event: 'leaderboard')]);
    Clock.travel(const Duration(hours: -1));
    channel.publish([const SseEvent('v2', event: 'leaderboard')]);
    expect(seen, ['leaderboard=v1']);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(seen, ['leaderboard=v1', 'leaderboard=v2']);
  });

  test('close() sends a throttled change whose period has ended before its '
      'timer ran, and drops one within its period', () async {
    Clock.fake(DateTime.utc(2026, 12, 30, 12));
    final channel = SseStateChannel(
      throttle: {
        'score': const Duration(seconds: 1),
        'board': const Duration(seconds: 10),
      },
    );
    final seen = collect(channel.subscribe());
    channel.publish([
      const SseEvent('10', event: 'score'),
      const SseEvent('a', event: 'board'),
    ]);
    channel.publish([
      const SseEvent('20', event: 'score'),
      const SseEvent('b', event: 'board'),
    ]);
    // The isolate was busy: the time is over, and no timer ran.
    Clock.travel(const Duration(milliseconds: 1200));
    await channel.close();
    expect(seen, ['score=10', 'board=a', 'score=20']);
  });

  test('a changeKey that returns a collection, which == compares by '
      'identity, is refused', () {
    final channel = SseStateChannel(changeKey: (event) => {'x': event.data});
    addTearDown(channel.close);
    expect(
      () => channel.publish([const SseEvent('a', event: 'state')]),
      throwsA(isA<AssertionError>()),
    );
  });

  group('as Response.sse', () {
    test('every subscriber gets the same frames, encoded once', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      channel.publish([
        const SseEvent({'score': 3}, event: 'state'),
      ]);
      final chunks = [<List<int>>[], <List<int>>[]];
      final subscriptions = [
        for (final into in chunks)
          sseStream(
            channel.subscribe(),
            heartbeat: null,
            endStreamWith: null,
          ).listen(into.add),
      ];
      await pumpEventQueue();
      channel.publish([const SseEvent('line one\nline two', event: 'news')]);
      await pumpEventQueue();
      String text(List<List<int>> into) => into.map(utf8.decode).join();
      for (final into in chunks) {
        expect(
          text(into),
          ':\n\n'
          'event: state\ndata: {"score":3}\n\n'
          'event: news\ndata: line one\ndata: line two\n\n',
        );
      }
      // One buffer per frame, shared by every stream.
      expect(identical(chunks[0][1], chunks[1][1]), isTrue);
      expect(identical(chunks[0][2], chunks[1][2]), isTrue);
      // Which no stream may change.
      expect(() => chunks[0][1][0] = 0, throwsUnsupportedError);
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
      expect(channel.subscribers, 0);
    });

    test('a slow client leaves the channel, also when the snapshot alone is '
        'past its limit', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      // Once it has been behind for a while.
      Future<void> left() async {
        final watch = Stopwatch()..start();
        while (channel.subscribers > 0 && watch.elapsed.inSeconds < 10) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(channel.subscribers, 0);
      }

      channel.publish([SseEvent('x' * 2000, event: 'big')]);
      // Paused: nothing is taken, so the snapshot is queued.
      final early = sseStream(
        channel.subscribe(),
        heartbeat: null,
        maxBufferedBytes: 1000,
      ).listen((_) {})..pause();
      await left();
      await early.cancel();

      final reading = sseStream(
        channel.subscribe(),
        heartbeat: null,
        maxBufferedBytes: 3000,
      ).listen((_) {})..pause();
      await pumpEventQueue();
      expect(channel.subscribers, 1);
      channel.publish([SseEvent('y' * 2000, event: 'big')]);
      await left();
      await reading.cancel();
    });
  });

  test('over a real socket, the guide\'s route: a late client gets the '
      'state at once, then only what changed', () async {
    final app = Application.configure(basePath: Directory.systemTemp.path)
        .withEnv(const {'APP_ENV': 'testing', 'DB_DATABASE': ':memory:'})
        // api: no session or CSRF in the way; the path gains /api.
        .withRouting(api: sessionRoutes)
        .create();
    await app.boot();
    final engine = ServerEngine(
      app,
      const ServeOptions(host: '127.0.0.1', port: 0, handleSignals: false),
      kernel: app.kernel,
      logger: Logger(minimumLevel: LogLevel.critical),
    );
    await engine.start();
    final client = HttpClient();
    addTearDown(() async {
      await session.close();
      client.close(force: true);
      await engine.stop();
      await app.shutdown();
    });

    Future<StreamIterator<String>> open() async {
      final request = await client.getUrl(
        Uri.parse('http://127.0.0.1:${engine.port}/api/sessions/42/events'),
      );
      final response = await request.close();
      expect(response.headers.contentType?.mimeType, 'text/event-stream');
      return StreamIterator(response.transform(utf8.decoder));
    }

    Future<String> readUntil(StreamIterator<String> chunks, String end) async {
      final text = StringBuffer();
      while (!text.toString().endsWith(end) && await chunks.moveNext()) {
        text.write(chunks.current);
      }
      return '$text';
    }

    tick('<ol><li>ana</li></ol>', 'lobby');
    final early = await open();
    expect(
      await readUntil(early, '{"phase":"lobby"}\n\n'),
      ':\n\n'
      'event: leaderboard\ndata: <ol><li>ana</li></ol>\n\n'
      'event: state\ndata: {"phase":"lobby"}\n\n',
    );
    // The first change of the leaderboard since someone subscribed goes
    // out at once and starts its throttle.
    tick('<ol><li>budi</li></ol>', 'play');
    expect(
      await readUntil(early, '{"phase":"play"}\n\n'),
      'event: leaderboard\ndata: <ol><li>budi</li></ol>\n\n'
      'event: state\ndata: {"phase":"play"}\n\n',
    );
    // Within its 10 seconds the leaderboard waits; the phase goes out.
    tick('<ol><li>cici</li></ol>', 'end');
    expect(
      await readUntil(early, '{"phase":"end"}\n\n'),
      'event: state\ndata: {"phase":"end"}\n\n',
    );
    final late = await open();
    expect(
      await readUntil(late, '{"phase":"end"}\n\n'),
      ':\n\n'
      'event: leaderboard\ndata: <ol><li>budi</li></ol>\n\n'
      'event: state\ndata: {"phase":"end"}\n\n',
    );
    expect(session.subscribers, 2);
  });

  group('publishing again', () {
    test('from a listener goes out after the current publish, so every '
        'subscriber sees the same order', () {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final a = <Object?>[];
      final b = <Object?>[];
      channel.subscribe().listen((event) {
        a.add(event.data);
        if (event.data == '1') {
          channel.publish([const SseEvent('2', event: 'n')]);
        }
      });
      channel.subscribe().listen((event) => b.add(event.data));
      channel.publish([const SseEvent('1', event: 'n')]);
      expect(a, ['1', '2']);
      expect(b, ['1', '2']);
      expect(channel.snapshot.single.data, '2');
    });

    test(
      'a listener that closes the channel: the fan-out under way '
      'reaches every subscriber, without an error for the publisher',
      () async {
        final channel = SseStateChannel();
        final a = <Object?>[];
        final b = <Object?>[];
        channel.subscribe().listen((event) {
          a.add(event.data);
          unawaited(channel.close());
        });
        channel.subscribe().listen((event) => b.add(event.data));
        channel.publish([
          const SseEvent('1', event: 'n'),
          const SseEvent('1', event: 'm'),
        ]);
        // Cut, the others would miss what a publish from outside after it
        // builds on.
        expect(a, ['1', '1']);
        expect(b, ['1', '1']);
        await channel.close();
      },
    );

    test('a refused batch changes nothing: its valid events are not the '
        'state', () {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final seen = collect(channel.subscribe());
      expect(
        () => channel.publish([
          const SseEvent('1', event: 'n'),
          const SseEvent.comment('not state'),
        ]),
        throwsArgumentError,
      );
      expect(channel.snapshot, isEmpty);
      expect(seen, isEmpty);
      channel.publish([const SseEvent('1', event: 'n')]);
      expect(seen, ['n=1']);
    });

    test(
      'an event that cannot be encoded is refused by publish, also when '
      'it would wait for its throttle',
      () => _byHand((pass) async {
        final channel = SseStateChannel(
          throttle: {'board': const Duration(milliseconds: 40)},
          changeKey: (event) => identityHashCode(event.data),
        );
        addTearDown(channel.close);
        final seen = collect(channel.subscribe());
        channel.publish([const SseEvent('ok', event: 'board')]);
        expect(
          () => channel.publish([SseEvent(Object(), event: 'board')]),
          throwsA(isA<JsonUnsupportedObjectError>()),
        );
        // Nothing waits: no timer to throw later.
        pass(const Duration(milliseconds: 120));
        await pumpEventQueue();
        expect(seen, ['board=ok']);
      }),
    );

    test(
      'a throttled change is encoded when published: changing its data '
      'after changes nothing',
      () => _byHand((pass) async {
        final channel = SseStateChannel(
          throttle: {'board': const Duration(milliseconds: 40)},
        );
        addTearDown(channel.close);
        final chunks = <String>[];
        final client = sseStream(
          channel.subscribe(),
          heartbeat: null,
          endStreamWith: null,
        ).listen((chunk) => chunks.add(utf8.decode(chunk)));
        addTearDown(client.cancel);
        await pumpEventQueue();
        channel.publish([
          SseEvent([1], event: 'board'),
        ]);
        final data = [2];
        channel.publish([SseEvent(data, event: 'board')]);
        data.add(3);
        pass(const Duration(milliseconds: 120));
        await pumpEventQueue();
        expect(chunks.last, 'event: board\ndata: [2]\n\n');
      }),
    );

    test('an Iterable that closes the channel while it is read: what comes '
        'after is dropped, and no timer starts', () {
      final channel = SseStateChannel(
        throttle: {'board': const Duration(milliseconds: 40)},
      );
      final seen = collect(channel.subscribe());
      channel.publish([const SseEvent('1', event: 'board')]);
      Iterable<SseEvent> events() sync* {
        yield const SseEvent('x', event: 'other');
        unawaited(channel.close());
        yield const SseEvent('2', event: 'board');
      }

      var timers = 0;
      runZoned(
        () => channel.publish(events()),
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            timers++;
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
      expect(timers, 0);
      expect(seen, ['board=1']);
      expect([for (final e in channel.snapshot) e.data], ['1']);
    });

    test('an Iterable that closes the channel after its last event, or '
        'before an event it would refuse: nothing changes, nothing throws', () {
      for (final refused in [false, true]) {
        final channel = SseStateChannel();
        final seen = collect(channel.subscribe());
        channel.publish([const SseEvent('1', event: 'board')]);
        Iterable<SseEvent> events() sync* {
          yield const SseEvent('2', event: 'board');
          unawaited(channel.close());
          if (refused) {
            // Not read: the channel is closed.
            yield const SseEvent.comment('never read');
          }
        }

        channel.publish(events());
        expect(seen, ['board=1'], reason: 'refused: $refused');
        expect([for (final e in channel.snapshot) e.data], ['1']);
      }
    });
  });

  test(
    'behind Response.sse without a byte limit, a paused client does not '
    'pile up heartbeats',
    () => _byHand((pass) async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final chunks = <String>[];
      final client = sseStream(
        channel.subscribe(),
        heartbeat: const Duration(milliseconds: 20),
        endStreamWith: null,
        maxBufferedBytes: null,
      ).listen((chunk) => chunks.add(utf8.decode(chunk)));
      await pumpEventQueue();
      int beats() => chunks.where((c) => c.contains('keep-alive')).length;
      // One each 20 ms to a client that reads: it would be fifteen below.
      for (var i = 1; i <= 3; i++) {
        pass(const Duration(milliseconds: 20));
        await pumpEventQueue();
        expect(beats(), i);
      }
      client.pause();
      channel.publish([const SseEvent('1', event: 'n')]);
      pass(const Duration(milliseconds: 300));
      await pumpEventQueue();
      chunks.clear();
      client.resume();
      await pumpEventQueue();
      expect(beats(), lessThanOrEqualTo(1));
      expect(chunks, contains('event: n\ndata: 1\n\n'));
      await client.cancel();
    }),
  );

  group('round 4', () {
    test('a queued batch that cannot be encoded throws to its own '
        'publisher and records nothing', () async {
      final channel = SseStateChannel(changeKey: (event) => event.id);
      addTearDown(channel.close);
      channel.publish([const SseEvent('ok', event: 'a', id: '1')]);
      final errors = <Object>[];
      final seen = collect(channel.subscribe());
      channel.subscribe().listen((event) {
        if (event.event != 'm') {
          return;
        }
        // Queued behind the publish running: the first changes a, the
        // second holds a valid change of n and a change of a that cannot
        // be encoded.
        channel.publish([const SseEvent('nine', event: 'a', id: '9')]);
        try {
          channel.publish([
            const SseEvent('x', event: 'n', id: '2'),
            SseEvent(Object(), event: 'a', id: '1'),
          ]);
        } on Object catch (error) {
          errors.add(error);
        }
      });
      // The snapshot first, in a microtask: m is then handed on inside the
      // publish.
      await pumpEventQueue();
      channel.publish([const SseEvent('go', event: 'm', id: 'm')]);
      expect(errors.single, isA<JsonUnsupportedObjectError>());
      expect(seen, ['a=ok', 'm=go', 'a=nine']);
      expect([for (final e in channel.snapshot) e.event], ['a', 'm']);
    });

    test('a queued publish that throws does not hold back the ones after '
        'it, and throws only to its own publisher', () async {
      final channel = SseStateChannel(
        changeKey: (event) => event.id == 'touchy' ? const _Touchy() : event.id,
      );
      addTearDown(channel.close);
      channel.publish([const SseEvent('0', event: 'n', id: 'touchy')]);
      final seen = collect(channel.subscribe());
      final own = <Object>[];
      runZonedGuarded(
        () => channel.subscribe().listen((event) {
          if (event.event == 'm') {
            // Its key is compared with the one n has, which throws.
            channel
              ..publish([const SseEvent('1', event: 'n', id: 'x')])
              ..publish([const SseEvent('ok', event: 'o', id: 'o')]);
          }
        }),
        (error, _) => own.add(error),
      );
      await pumpEventQueue();
      final errors = <Object>[];
      var threw = false;
      runZonedGuarded(() {
        try {
          channel.publish([const SseEvent('go', event: 'm', id: 'm')]);
        } on Object {
          threw = true;
        }
      }, (error, _) => errors.add(error));
      // Not this publisher's error: to the zone of the listener.
      expect(threw, isFalse);
      expect(errors, isEmpty);
      expect(own.single, isA<StateError>());
      expect(seen, ['n=0', 'm=go', 'o=ok']);
      // Its own item: to the caller.
      expect(
        () => channel.publish([const SseEvent('2', event: 'n', id: 'y')]),
        throwsStateError,
      );
    });

    test(
      'a listener that always publishes again does not hold the isolate',
      () async {
        final channel = SseStateChannel();
        addTearDown(channel.close);
        var delivered = 0;
        var lastN = -1;
        int? otherAfter;
        channel.subscribe().listen((event) {
          delivered++;
          if (event.event != 'n') {
            otherAfter = lastN;
            return;
          }
          lastN = int.parse(event.data! as String);
          if (lastN + 1 < 5000) {
            channel.publish([SseEvent('${lastN + 1}', event: 'n')]);
          }
        });
        // A timer due before the drain is cut: it runs in between.
        int? tickedAt;
        Timer.run(() => tickedAt = delivered);
        channel.publish([const SseEvent('0', event: 'n')]);
        expect(delivered, lessThan(2000));
        expect(tickedAt, isNull);
        // A publish from outside waits behind what was published before it,
        // the n queued when the drain was cut, and goes before the n published
        // after it.
        final before = delivered;
        channel.publish([const SseEvent('x', event: 'other')]);
        expect(delivered, before);
        while (delivered < 5001) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(tickedAt, lessThan(5000));
        expect(otherAfter, before);
        expect(channel.snapshot.first.data, '4999');
      },
    );

    test('what subscribers and the snapshot get is the data as published, '
        'which cannot be changed', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      final got = <Object?>[];
      channel.subscribe().listen((event) => got.add(event.data));
      final data = <String, Object?>{
        'a': [1],
      };
      channel.publish([SseEvent(data, event: 's')]);
      (data['a']! as List).add(2);
      data['b'] = true;
      expect(got.single, {
        'a': [1],
      });
      expect(channel.snapshot.single.data, {
        'a': [1],
      });
      final frozen = channel.snapshot.single.data! as Map;
      expect(() => frozen['b'] = 1, throwsUnsupportedError);
      expect(() => (frozen['a'] as List).add(3), throwsUnsupportedError);
    });

    test('a heartbeat missed while the response was paused goes out when '
        'it reads on', () async {
      // An hour, so that it beats when the test says so and not before.
      const heartbeat = Duration(hours: 1);
      late void Function() beat;
      await runZoned(
        () async {
          final source = StreamController<Object?>();
          addTearDown(source.close);
          final chunks = <String>[];
          final client = sseStream(
            source.stream,
            heartbeat: heartbeat,
            endStreamWith: null,
            maxBufferedBytes: null,
          ).listen((chunk) => chunks.add(utf8.decode(chunk)));
          addTearDown(client.cancel);
          await pumpEventQueue();
          client.pause();
          chunks.clear();
          beat();
          beat();
          await pumpEventQueue();
          expect(chunks, isEmpty);
          client.resume();
          await pumpEventQueue();
          expect(chunks, [': keep-alive\n\n']);
          // Sent: a pause with no beat missed sends nothing on resume.
          chunks.clear();
          client.pause();
          await pumpEventQueue();
          client.resume();
          await pumpEventQueue();
          expect(chunks, isEmpty);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (duration == heartbeat) {
              beat = callback;
            }
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
    });

    test('a publish made while a cut drain waits is encoded at once, even '
        'when it looks unchanged', () async {
      final channel = SseStateChannel(changeKey: (event) => event.id);
      addTearDown(channel.close);
      channel.publish([const SseEvent('1', event: 'a', id: 'a1')]);
      var last = -1;
      channel.subscribe().listen((event) {
        if (event.event != 'n') {
          return;
        }
        last = int.parse(event.data! as String);
        if (last + 1 < 1500) {
          channel.publish([SseEvent('${last + 1}', event: 'n', id: '$last')]);
        }
        if (last == 999) {
          // Queued with n 1000 when the drain is cut after 1,000.
          channel.publish([const SseEvent('2', event: 'a', id: 'a2')]);
        }
      });
      await pumpEventQueue();
      final errors = <Object>[];
      await runZonedGuarded(() async {
        channel.publish([const SseEvent('0', event: 'n', id: 'start')]);
        expect(last, 999);
        // a1 is what was sent, but a2 goes before it: it is a change.
        expect(
          () => channel.publish([SseEvent(Object(), event: 'a', id: 'a1')]),
          throwsA(isA<JsonUnsupportedObjectError>()),
        );
        while (last < 1499) {
          await Future<void>.delayed(Duration.zero);
        }
      }, (error, _) => errors.add(error));
      expect(errors, isEmpty);
      expect(channel.snapshot.first.data, '2');
    });

    test('with a changeKey, an event that did not change is not encoded', () {
      final channel = SseStateChannel(changeKey: (event) => event.id);
      addTearDown(channel.close);
      final counted = _Counted();
      channel
        ..publish([SseEvent(counted, event: 'x', id: '1')])
        ..publish([SseEvent(counted, event: 'x', id: '1')])
        ..publish([SseEvent(counted, event: 'x', id: '1')]);
      expect(counted.encoded, 1);
    });

    test('a batch whose Iterable closes the channel is not encoded', () {
      final channel = SseStateChannel();
      final counted = _Counted();
      Iterable<SseEvent> events() sync* {
        yield SseEvent(counted, event: 'x');
        unawaited(channel.close());
      }

      channel.publish(events());
      expect(counted.encoded, 0);
    });
  });

  group('round 5', () {
    /// A channel whose changeKey, for an event named `z`, publishes once a
    /// change of `a` and starts a listener's chain of `n` long enough for
    /// the drain to be cut: the batch of that `z` is queued behind it.
    (SseStateChannel, Future<void> Function()) cutWhilePrepared() {
      late final SseStateChannel channel;
      var started = false;
      var last = -1;
      channel = SseStateChannel(
        changeKey: (event) {
          if (event.event == 'z' && !started) {
            started = true;
            channel.publish([
              const SseEvent('two', event: 'a', id: '2'),
              const SseEvent('0', event: 'n', id: 'n0'),
            ]);
          }
          return event.id;
        },
      );
      channel.subscribe().listen((event) {
        if (event.event == 'n') {
          last = int.parse(event.data! as String);
          if (last + 1 < 1500) {
            channel.publish([
              SseEvent('${last + 1}', event: 'n', id: 'n${last + 1}'),
            ]);
          }
        }
      });
      Future<void> drained() async {
        while (last < 1499) {
          await Future<void>.delayed(Duration.zero);
        }
        await pumpEventQueue();
      }

      return (channel, drained);
    }

    test('a batch queued while it was prepared is encoded before publish '
        'returns: changing its data after changes nothing', () async {
      final (channel, drained) = cutWhilePrepared();
      addTearDown(channel.close);
      channel.publish([const SseEvent('one', event: 'a', id: '1')]);
      await pumpEventQueue();
      final got = <Object?>[];
      channel.subscribe().listen((event) {
        if (event.event == 'a') {
          got.add(event.data);
        }
      });
      await pumpEventQueue();
      final data = [1];
      // a at id 1 looks unchanged when prepared; z's changeKey then changes
      // a to id 2 and cuts the drain, so this batch is queued.
      channel.publish([
        SseEvent(data, event: 'a', id: '1'),
        const SseEvent('z', event: 'z', id: 'z'),
      ]);
      data.add(2);
      await drained();
      expect(got.last, [1]);
      expect(channel.snapshot.firstWhere((e) => e.event == 'a').data, [1]);
    });

    test('a batch queued while it was prepared that cannot be encoded '
        'throws to its own publisher', () async {
      final (channel, drained) = cutWhilePrepared();
      addTearDown(channel.close);
      channel.publish([const SseEvent('one', event: 'a', id: '1')]);
      final errors = <Object>[];
      Object? thrown;
      runZonedGuarded(() {
        try {
          channel.publish([
            SseEvent(Object(), event: 'a', id: '1'),
            const SseEvent('z', event: 'z', id: 'z'),
          ]);
        } on Object catch (error) {
          thrown = error;
        }
      }, (error, _) => errors.add(error));
      await drained();
      expect(thrown, isA<JsonUnsupportedObjectError>());
      expect(errors, isEmpty);
      expect(channel.snapshot.firstWhere((e) => e.event == 'a').data, 'two');
      expect(channel.snapshot.where((e) => e.event == 'z'), isEmpty);
    });

    test('a queued batch that fails records none of its events: the '
        'snapshot and subscribers agree, and a retry goes out', () async {
      final channel = SseStateChannel(
        changeKey: (event) => event.id == 'touchy' ? const _Touchy() : event.id,
      );
      addTearDown(channel.close);
      channel.publish([const SseEvent('0', event: 'x', id: 'touchy')]);
      final seen = collect(channel.subscribe());
      final errors = <Object>[];
      runZonedGuarded(
        () => channel.subscribe().listen((event) {
          if (event.event == 'go') {
            // Queued: b is valid, x's key is compared with touchy's, which
            // throws.
            channel.publish([
              const SseEvent('good', event: 'b', id: 'b1'),
              const SseEvent('1', event: 'x', id: 'y'),
            ]);
          }
        }),
        (error, _) => errors.add(error),
      );
      await pumpEventQueue();
      channel.publish([const SseEvent('go', event: 'go', id: 'g')]);
      expect(errors.single, isA<StateError>());
      expect(seen, ['x=0', 'go=go']);
      expect([for (final e in channel.snapshot) e.event], ['x', 'go']);
      channel.publish([const SseEvent('good', event: 'b', id: 'b1')]);
      expect(seen, ['x=0', 'go=go', 'b=good']);
    });

    test('close() delivers a publish accepted from outside while a cut '
        'drain waits, then ends; a listener\'s work that waits is dropped, '
        'and a publish after close() starts throws', () async {
      final channel = SseStateChannel();
      final seen = <String>[];
      var done = false;
      channel.subscribe().listen((event) {
        seen.add('${event.data}');
        final n = int.parse(event.data! as String);
        if (n < 1000) {
          channel.publish([SseEvent('${n + 1}', event: 'n')]);
        }
      }, onDone: () => done = true);
      await pumpEventQueue();
      channel.publish([const SseEvent('0', event: 'n')]);
      // Cut after 1,000: 1000 waits, published by a listener.
      expect(seen.last, '999');
      channel.publish([const SseEvent('1001', event: 'n')]);
      final closing = channel.close();
      expect(
        () => channel.publish([const SseEvent('1002', event: 'n')]),
        throwsStateError,
      );
      await closing;
      expect(seen.last, '1001');
      expect(seen, isNot(contains('1000')));
      expect(done, isTrue);
      expect(channel.snapshot.single.data, '1001');
    });

    test('close() delivers every publish from outside that waits, also '
        'past 1,000', () async {
      final channel = SseStateChannel();
      final seen = <String>[];
      channel.subscribe().listen((event) {
        seen.add('${event.event}=${event.data}');
        if (event.event == 'n') {
          final n = int.parse(event.data! as String);
          if (n < 1000) {
            channel.publish([SseEvent('${n + 1}', event: 'n')]);
          }
        }
      });
      await pumpEventQueue();
      channel.publish([const SseEvent('0', event: 'n')]);
      for (var i = 0; i < 1500; i++) {
        // A name each: none takes the place of another.
        channel.publish([SseEvent('$i', event: 'o$i')]);
      }
      await channel.close();
      expect(seen.where((e) => e.startsWith('o')), [
        for (var i = 0; i < 1500; i++) 'o$i=$i',
      ]);
    });

    test(
      'close() from a listener lets its fan-out end, and still delivers what '
      'was accepted from outside before it',
      () async {
        final channel = SseStateChannel();
        final seen = <String>[];
        Future<void>? closing;
        channel.subscribe().listen((event) {
          seen.add('${event.event}=${event.data}');
          if (event.event != 'n') {
            return;
          }
          final n = int.parse(event.data! as String);
          if (n == 1000) {
            // Waiting behind it: other, from outside.
            closing = channel.close();
            channel.publish([const SseEvent('dropped', event: 'n')]);
            return;
          }
          channel.publish([SseEvent('${n + 1}', event: 'n')]);
        });
        await pumpEventQueue();
        channel.publish([const SseEvent('0', event: 'n')]);
        channel.publish([const SseEvent('x', event: 'other')]);
        while (closing == null) {
          await Future<void>.delayed(Duration.zero);
        }
        await closing;
        expect(seen.sublist(seen.length - 2), ['n=1000', 'other=x']);
      },
    );
  });

  group('round 6', () {
    test('a publish from outside of a value a queued batch holds is not '
        'lost when a listener closes the channel during that batch', () async {
      final channel = SseStateChannel();
      final seen = <String>[];
      Future<void>? closing;
      channel.subscribe().listen((event) {
        seen.add('${event.event}=${event.data}');
        if (event.event != 'n') {
          return;
        }
        final n = int.parse(event.data! as String);
        if (n < 999) {
          channel.publish([SseEvent('${n + 1}', event: 'n')]);
        } else if (n == 999) {
          // Queued when the drain is cut after 1,000.
          channel.publish([
            const SseEvent('1000', event: 'n'),
            const SseEvent('X', event: 'x'),
          ]);
        } else {
          closing = channel.close();
        }
      });
      await pumpEventQueue();
      channel.publish([const SseEvent('0', event: 'n')]);
      expect(seen.last, 'n=999');
      // Accepted: it must reach the subscriber before close completes.
      channel.publish([const SseEvent('X', event: 'x')]);
      while (closing == null) {
        await Future<void>.delayed(Duration.zero);
      }
      await closing;
      expect(seen, contains('x=X'));
      expect(channel.snapshot.firstWhere((e) => e.event == 'x').data, 'X');
    });

    test('a listener that publishes two changes per event keeps the queue '
        'bounded, and every subscriber ends on the snapshot', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      var events = 0;
      var most = 0;
      final views = [<String, Object?>{}, <String, Object?>{}];
      channel.subscribe().listen((event) {
        views[0][event.event!] = event.data;
        events++;
        if (events < 6000) {
          channel
            ..publish([
              SseEvent('$events', event: 'a'),
              SseEvent('$events', event: 'b'),
            ])
            ..publish([
              SseEvent('$events', event: 'b'),
              SseEvent('$events', event: 'c'),
            ]);
        }
        most = max(most, channel.queued);
      });
      channel.subscribe().listen(
        (event) => views[1][event.event!] = event.data,
      );
      await pumpEventQueue();
      channel.publish([const SseEvent('0', event: 'a')]);
      while (events < 6000) {
        await Future<void>.delayed(Duration.zero);
      }
      await pumpEventQueue();
      // Pending batches share no name: at most one per name.
      expect(most, lessThanOrEqualTo(3));
      expect(channel.queued, 0);
      final snapshot = {for (final e in channel.snapshot) e.event!: e.data};
      expect(views, everyElement(snapshot));
    });

    test('a batch running is no longer waiting: a change its keys publish '
        'as it runs waits after it', () async {
      late final SseStateChannel channel;
      var published = false;
      channel = SseStateChannel(
        changeKey: (event) => event.id == 'loud'
            ? _Loud(() {
                if (!published) {
                  published = true;
                  channel.publish([const SseEvent('2', event: 'k', id: 'k2')]);
                }
              })
            : event.id,
      );
      addTearDown(channel.close);
      // k's key is then loud: comparing it publishes k again, once.
      channel.publish([const SseEvent('0', event: 'k', id: 'loud')]);
      final seen = collect(channel.subscribe());
      channel.subscribe().listen((event) {
        if (event.event == 'go') {
          // Queued; comparing its key with k's publishes k again.
          channel.publish([
            const SseEvent('1', event: 'k', id: 'k1'),
            const SseEvent('y', event: 'y', id: 'y'),
          ]);
        }
      });
      await pumpEventQueue();
      final errors = <Object>[];
      runZonedGuarded(
        () => channel.publish([const SseEvent('go', event: 'go', id: 'g')]),
        (error, _) => errors.add(error),
      );
      expect(errors, isEmpty);
      expect(seen, ['k=0', 'go=go', 'k=1', 'y=y', 'k=2']);
    });

    test(
      'a later change from a listener takes the place of a publish from '
      'outside that waits, as the latest of its name: close() sends it',
      () async {
        final channel = SseStateChannel();
        final seen = <String>[];
        Future<void>? closing;
        channel.subscribe().listen((event) {
          seen.add('${event.event}=${event.data}');
          if (event.event != 'n') {
            return;
          }
          final n = int.parse(event.data! as String);
          if (n < 1000) {
            channel.publish([SseEvent('${n + 1}', event: 'n')]);
          }
          if (n == 1000) {
            // Queued behind the outside x=out, for the same name.
            channel.publish([const SseEvent('in', event: 'x')]);
            closing = channel.close();
          }
        });
        await pumpEventQueue();
        channel.publish([const SseEvent('0', event: 'n')]);
        channel.publish([const SseEvent('out', event: 'x')]);
        while (closing == null) {
          await Future<void>.delayed(Duration.zero);
        }
        await closing;
        expect(seen, contains('x=in'));
        expect(seen, isNot(contains('x=out')));
      },
    );
  });

  group('round 7: what waits is collapsed, never split', () {
    String key(Map<String, Object?> state) =>
        (state.keys.toList()..sort()).map((k) => '$k=${state[k]}').join(',');

    /// [observed] is [real] with states left out, in order.
    void expectInOrder(
      List<Map<String, Object?>> observed,
      List<Map<String, Object?>> real, {
      String reason = '',
    }) {
      final keys = [for (final state in real) key(state)];
      var at = 0;
      for (final state in observed) {
        final found = keys.indexOf(key(state), at);
        expect(
          found,
          isNonNegative,
          reason:
              '$reason: ${key(state)} never was, or came out of order, '
              'in ${keys.sublist(at)}',
        );
        at = found;
      }
    }

    /// The states of [channel] a subscriber is shown between batches: the
    /// snapshot as each frame arrives, recorded once the subscriber's own
    /// view has caught up with it.
    List<Map<String, Object?>> boundaries(
      SseStateChannel channel, {
      void Function(SseEvent event)? then,
    }) {
      final seen = <Map<String, Object?>>[];
      final view = <String, Object?>{};
      channel.subscribe().listen((event) {
        view[event.event!] = event.data;
        final state = {
          for (final e in channel.snapshot)
            if (e.event != 'go') e.event!: e.data,
        };
        final mine = {...view}..remove('go');
        if (key(mine) == key(state) &&
            (seen.isEmpty || key(seen.last) != key(state))) {
          seen.add(state);
        }
        then?.call(event);
      });
      return seen;
    }

    Future<List<Map<String, Object?>>> queuedFromListener(
      List<List<SseEvent>> batches,
    ) async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      channel.publish([
        for (final name in ['a', 'b', 'c']) SseEvent('0', event: name),
      ]);
      final seen = boundaries(
        channel,
        then: (event) {
          if (event.event == 'go') {
            batches.forEach(channel.publish);
          }
        },
      );
      await pumpEventQueue();
      channel.publish([const SseEvent('go', event: 'go')]);
      await pumpEventQueue();
      return seen;
    }

    Map<String, Object?> state(String a, String b, String c) => {
      'a': a,
      'b': b,
      'c': c,
    };

    test('[a1 b1] then [a2]: never b1 without a1', () async {
      final seen = await queuedFromListener([
        [const SseEvent('1', event: 'a'), const SseEvent('1', event: 'b')],
        [const SseEvent('2', event: 'a')],
      ]);
      expectInOrder(seen, [
        state('0', '0', '0'),
        state('1', '1', '0'),
        state('2', '1', '0'),
      ]);
      expect(seen.last, state('2', '1', '0'));
    });

    test('[a1 b1], [b2], [a2]: never b2 without a1', () async {
      final seen = await queuedFromListener([
        [const SseEvent('1', event: 'a'), const SseEvent('1', event: 'b')],
        [const SseEvent('2', event: 'b')],
        [const SseEvent('2', event: 'a')],
      ]);
      expectInOrder(seen, [
        state('0', '0', '0'),
        state('1', '1', '0'),
        state('1', '2', '0'),
        state('2', '2', '0'),
      ]);
      expect(seen.last, state('2', '2', '0'));
    });

    test('[a1 b1], [c5], [a2]: a batch of other names between them does '
        'not go out before what came first', () async {
      final seen = await queuedFromListener([
        [const SseEvent('1', event: 'a'), const SseEvent('1', event: 'b')],
        [const SseEvent('5', event: 'c')],
        [const SseEvent('2', event: 'a')],
      ]);
      expectInOrder(seen, [
        state('0', '0', '0'),
        state('1', '1', '0'),
        state('1', '1', '5'),
        state('2', '1', '5'),
      ]);
      expect(seen.last, state('2', '1', '5'));
    });

    test('a publish that shares names with two waiting batches joins them '
        'from the first: what waits keeps no name twice', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      int? waiting;
      final seen = boundaries(
        channel,
        then: (event) {
          if (event.event != 'go') {
            return;
          }
          channel
            ..publish([const SseEvent('1', event: 'c')])
            ..publish([const SseEvent('1', event: 'a')])
            ..publish([const SseEvent('1', event: 'b')])
            ..publish([const SseEvent('2', event: 'b')])
            ..publish([
              const SseEvent('3', event: 'b'),
              const SseEvent('2', event: 'a'),
            ]);
          waiting = channel.queued;
        },
      );
      await pumpEventQueue();
      channel.publish([const SseEvent('go', event: 'go')]);
      await pumpEventQueue();
      // [c1], then [a1], [b1], [b2] and [b3 a2] as one.
      expect(waiting, 2);
      expectInOrder(seen, [
        {},
        {'c': '1'},
        {'c': '1', 'a': '1'},
        {'c': '1', 'a': '1', 'b': '1'},
        {'c': '1', 'a': '1', 'b': '2'},
        {'c': '1', 'a': '2', 'b': '3'},
      ]);
      expect(seen.last, {'c': '1', 'a': '2', 'b': '3'});
    });

    test(
      'a throttled change waiting among what is joined still goes out',
      () async {
        final channel = SseStateChannel(
          throttle: {'t': const Duration(milliseconds: 1)},
        );
        addTearDown(channel.close);
        final seen = <String>[];
        var last = 0;
        channel.subscribe().listen((event) {
          seen.add('${event.event}=${event.data}');
          if (event.event == 'n') {
            last = int.parse(event.data! as String);
            if (last < 3000) {
              channel
                ..publish([SseEvent('${last + 1}', event: 'n')])
                ..publish([SseEvent('$last', event: 'm')]);
            }
          }
        });
        await pumpEventQueue();
        channel
          ..publish([const SseEvent('1', event: 't')])
          // Waits for its period, which ends while the chain below runs: it
          // is queued behind the cut drain.
          ..publish([const SseEvent('2', event: 't')]);
        // Due after the period, before the cut drain goes on: it joins what
        // waits before the throttled change with itself, a newer t with it.
        Timer(
          const Duration(milliseconds: 1),
          () => channel.publish([
            const SseEvent('x', event: 'm'),
            const SseEvent('9', event: 't'),
          ]),
        );
        channel.publish([const SseEvent('0', event: 'n')]);
        while (last < 3000) {
          await Future<void>.delayed(Duration.zero);
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
        // t=2 goes out as it waited, before the batch it was queued among:
        // t=9 is shown only with what was published with it.
        expect(
          seen.indexOf('m=x'),
          lessThan(seen.indexOf('t=9')),
          reason: 't=9 shown before the state it was published with',
        );
        final ts = [
          for (final s in seen)
            if (s.startsWith('t=')) s,
        ];
        expect(ts, ['t=1', 't=2', 't=9']);
        channel.publish([const SseEvent('3', event: 't')]);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(seen, contains('t=3'));
      },
    );

    /// A run of [seed]: publishes of several names from outside and from a
    /// listener, long enough for drains to be cut, a throttled name, and a
    /// close from outside or, for some seeds, from a listener.
    /// Whether each subscriber of the run of [seed] was shown states.
    Future<List<bool>> model(int seed) async {
      final random = Random(seed);
      const names = ['a', 'b', 'c', 'd'];
      final channel = SseStateChannel(
        throttle: {'t': const Duration(milliseconds: 3)},
      );
      final current = <String, Object?>{};
      final real = <Map<String, Object?>>[{}];
      // The real state at which each value of the throttled t was
      // published, in the order they were.
      final tPublishedAt = <Object?, int>{};
      final tPublished = <Object?>[];
      var serial = 0;
      final serialOf = <String, int>{};
      final lastOutside = <String, int>{};
      var closing = false;
      Future<void>? closed;
      var budget = 2500;

      List<SseEvent> batch() {
        serial++;
        final picked = <String>{
          for (var i = 0; i <= random.nextInt(3); i++)
            random.nextInt(8) == 0 ? 't' : names[random.nextInt(names.length)],
        };
        return [for (final name in picked) SseEvent('$serial', event: name)];
      }

      void accept(List<SseEvent> events, {required bool outside}) {
        for (final event in events) {
          final name = event.event!;
          serialOf['$name=${event.data}'] = int.parse(event.data! as String);
          if (outside) {
            lastOutside[name] = int.parse(event.data! as String);
          }
          if (name != 't') {
            current[name] = event.data;
          }
        }
        real.add({...current});
        for (final event in events) {
          if (event.event == 't') {
            tPublishedAt[event.data] = real.length - 1;
            tPublished.add(event.data);
          }
        }
      }

      void publish({required bool outside}) {
        final events = batch();
        if (outside) {
          // Recorded first: what listeners publish inside it comes after.
          accept(events, outside: true);
          try {
            channel.publish(events);
          } on StateError {
            real.removeLast();
            for (final event in events) {
              if (event.event == 't') {
                tPublishedAt.remove(event.data);
                tPublished.removeLast();
              }
            }
            closing = true;
          }
          return;
        }
        if (!closing) {
          accept(events, outside: false);
        }
        channel.publish(events);
      }

      final views = <Map<String, Object?>>[];
      final shown = <List<Map<String, Object?>>>[];
      // Each t a subscriber is shown, with the state of the other names as
      // it is.
      final tShown = <List<(Object?, Map<String, Object?>)>>[];
      for (var i = 0; i < 2; i++) {
        final view = <String, Object?>{};
        final seen = <Map<String, Object?>>[];
        final ts = <(Object?, Map<String, Object?>)>[];
        views.add(view);
        shown.add(seen);
        tShown.add(ts);
        channel.subscribe().listen((event) {
          view[event.event!] = event.data;
          final state = {
            for (final e in channel.snapshot)
              if (e.event != 't') e.event!: e.data,
          };
          if (event.event == 't') {
            ts.add((event.data, state));
          }
          final mine = {...view}..remove('t');
          if (key(mine) == key(state)) {
            seen.add(state);
          }
          if (i != 0) {
            return;
          }
          // The first subscriber's listener publishes again, often enough
          // for long runs, and may close the channel.
          if (!closing && seed.isOdd && random.nextInt(3000) == 0) {
            closing = true;
            closed = channel.close();
            return;
          }
          for (var n = random.nextInt(3); n > 0 && budget > 0; n--) {
            budget--;
            publish(outside: false);
          }
        });
      }
      await pumpEventQueue();
      for (var step = 0; step < 60 && !closing; step++) {
        switch (random.nextInt(10)) {
          case < 6:
            publish(outside: true);
          case < 9:
            await Future<void>.delayed(Duration.zero);
          default:
            await Future<void>.delayed(const Duration(milliseconds: 4));
        }
      }
      closing = true;
      await (closed ?? channel.close());
      await pumpEventQueue();

      final snapshot = {for (final e in channel.snapshot) e.event!: e.data};
      // The newest change of each name, a listener's too, is the state.
      expect({...snapshot}..remove('t'), current, reason: 'seed $seed');
      final realKeys = [for (final state in real) key(state)];
      for (var i = 0; i < 2; i++) {
        final reason = 'seed $seed, subscriber $i';
        expectInOrder(shown[i], real, reason: reason);
        expect(views[i], snapshot, reason: reason);
        // Each t shown was published, in order, and goes with a state of
        // the other names at or after the one it was published at.
        var at = 0;
        for (final (t, others) in tShown[i]) {
          final found = tPublished.indexOf(t, at);
          expect(found, isNonNegative, reason: '$reason: t=$t out of order');
          at = found;
          expect(
            realKeys.indexOf(key(others), tPublishedAt[t]!),
            isNonNegative,
            reason:
                '$reason: t=$t shown with ${key(others)}, before it was '
                'published',
          );
        }
      }
      // Every publish from outside that returned went out, or a later
      // value of its name did.
      for (final MapEntry(key: name, value: last) in lastOutside.entries) {
        if (name == 't') {
          continue; // a change waiting for its period is dropped by close
        }
        expect(
          serialOf['$name=${snapshot[name]}'],
          greaterThanOrEqualTo(last),
          reason: 'seed $seed: $name',
        );
      }
      return [for (final seen in shown) seen.isNotEmpty];
    }

    test('model: subscribers see states in the order they were published, '
        'and end on the snapshot', () async {
      final recorded = [0, 0];
      for (var seed = 0; seed < 80; seed++) {
        final shown = await model(seed);
        for (var i = 0; i < 2; i++) {
          if (shown[i]) {
            recorded[i]++;
          }
        }
      }
      // Not empty, which any order would pass.
      expect(recorded, everyElement(greaterThanOrEqualTo(72)));
    });
  });

  group('follow-ups (#966)', () {
    /// Counts the turns of the event loop from now on, until the test ends.
    int Function() countTurns() {
      var turns = 0;
      Timer? next;
      void turn() => next = Timer(Duration.zero, () {
        turns++;
        turn();
      });
      turn();
      addTearDown(() => next?.cancel());
      return () => turns;
    }

    test('a subscriber that pauses at once is held the latest frame of each '
        'name, not the snapshot beside it', () async {
      final channel = SseStateChannel();
      addTearDown(channel.close);
      channel.publish([
        const SseEvent('1', event: 'a'),
        const SseEvent('1', event: 'b'),
      ]);
      final seen = <String>[];
      final stalled = channel.subscribe().listen(
        (event) => seen.add('${event.event}=${event.data}'),
      )..pause();
      await pumpEventQueue();
      channel.publish([const SseEvent('2', event: 'a')]);
      stalled.resume();
      await pumpEventQueue();
      expect(seen, ['b=1', 'a=2']);
      await stalled.cancel();
    });

    test('a throttle\'s timer that comes late does not send the change that '
        'waits for the next one', () async {
      Clock.fake(DateTime.utc(2026, 12, 29));
      const period = Duration(seconds: 10);
      // The callbacks of the timers, called by hand: as a zone may that
      // hands them on later, also when the timer was cancelled meanwhile.
      final due = <void Function()>[];
      late final SseStateChannel channel;
      final seen = <String>[];
      runZoned(
        () {
          channel = SseStateChannel(throttle: {'a': period});
          channel.subscribe().listen((event) => seen.add('${event.data}'));
          channel
            ..publish([const SseEvent('1', event: 'a')])
            ..publish([const SseEvent('2', event: 'a')]);
          Clock.travel(period);
          // Its period is over: 3 goes out at once, and 4 waits for the next.
          channel
            ..publish([const SseEvent('3', event: 'a')])
            ..publish([const SseEvent('4', event: 'a')]);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            due.add(callback);
            return parent.createTimer(zone, const Duration(days: 1), () {});
          },
        ),
      );
      addTearDown(channel.close);
      expect(seen, ['1', '3']);
      expect(due, hasLength(2));
      due.first();
      expect(seen, ['1', '3'], reason: 'the timer of 2');
      due.last();
      expect(seen, ['1', '3', '4']);
    });

    group('errors of queued work go to the zone it was published in', () {
      Object? key(SseEvent event) =>
          event.id == 'touchy' ? const _Touchy() : event.id;

      /// Publishes [events] in a zone whose errors go to [errors].
      void publishIn(
        List<Object> errors,
        SseStateChannel channel,
        List<SseEvent> events,
      ) => runZonedGuarded(
        () => channel.publish(events),
        (error, _) => errors.add(error),
      );

      test('not to the one whose publish was running', () async {
        final channel = SseStateChannel(changeKey: key);
        addTearDown(channel.close);
        channel.publish([const SseEvent('0', event: 'x', id: 'touchy')]);
        final a = <Object>[], b = <Object>[];
        channel.subscribe().listen((event) {
          if (event.event == 'go') {
            // Compared with touchy's key when it runs, which throws.
            publishIn(a, channel, [const SseEvent('1', event: 'x', id: '1')]);
          }
        });
        await pumpEventQueue();
        publishIn(b, channel, [const SseEvent('go', event: 'go', id: 'go')]);
        expect((a: a.length, b: b.length), (a: 1, b: 0));
      });

      test('and of joined batches to the one whose change failed', () async {
        final channel = SseStateChannel(changeKey: key);
        addTearDown(channel.close);
        channel.publish([const SseEvent('0', event: 'x', id: 'touchy')]);
        final a = <Object>[], b = <Object>[], c = <Object>[];
        channel.subscribe().listen((event) {
          if (event.event == 'go') {
            publishIn(a, channel, [
              const SseEvent('1', event: 'x', id: '1'),
              const SseEvent('1', event: 'y', id: '1'),
            ]);
            publishIn(c, channel, [const SseEvent('2', event: 'y', id: '2')]);
          }
        });
        await pumpEventQueue();
        publishIn(b, channel, [const SseEvent('go', event: 'go', id: 'go')]);
        expect((a: a.length, b: b.length, c: c.length), (a: 1, b: 0, c: 0));
      });
    });

    group('in a zone that cannot make a timer', () {
      T withoutTimers<T>(T Function() body) => runZoned(
        body,
        zoneSpecification: ZoneSpecification(
          createTimer: (_, _, _, _, _) => throw StateError('no timers'),
        ),
      );

      test('a publish that needs one for its throttle fails as a whole, and '
          'can be repeated', () async {
        Clock.fake(DateTime.utc(2026, 12, 29));
        final channel = SseStateChannel(
          throttle: {'t': const Duration(seconds: 10)},
        );
        addTearDown(channel.close);
        final seen = collect(channel.subscribe());
        List<SseEvent> state(int n) => [
          SseEvent('$n', event: 'a'),
          SseEvent('$n', event: 't'),
          SseEvent('$n', event: 'z'),
        ];
        channel.publish(state(1));
        expect(
          () => withoutTimers(() => channel.publish(state(2))),
          throwsStateError,
        );
        expect(seen, ['a=1', 't=1', 'z=1']);
        expect([for (final e in channel.snapshot) e.data], ['1', '1', '1']);
        // Nothing of it was kept: the next one sends all that changed.
        channel.publish(state(2));
        expect(seen.skip(3), ['a=2', 'z=2']);
      });

      test('a timer made for a batch that then fails is cancelled', () async {
        Clock.fake(DateTime.utc(2026, 12, 29));
        const period = Duration(milliseconds: 20);
        final channel = SseStateChannel(throttle: {'t': period, 'u': period});
        addTearDown(channel.close);
        final seen = collect(channel.subscribe());
        List<SseEvent> state(int n) => [
          SseEvent('$n', event: 't'),
          SseEvent('$n', event: 'u'),
        ];
        channel.publish(state(1));
        final made = <Timer>[];
        runZoned(
          () => expect(() => channel.publish(state(2)), throwsStateError),
          zoneSpecification: ZoneSpecification(
            createTimer: (self, parent, zone, duration, callback) {
              if (made.isNotEmpty) {
                throw StateError('no second timer');
              }
              final timer = parent.createTimer(zone, duration, callback);
              made.add(timer);
              return timer;
            },
          ),
        );
        expect(made.single.isActive, isFalse);
        expect(seen, ['t=1', 'u=1']);
      });

      test(
        'a drain that is cut goes on, and the channel still delivers',
        () async {
          final channel = SseStateChannel();
          addTearDown(channel.close);
          var n = -1;
          final others = <Object?>[];
          channel.subscribe().listen((event) {
            if (event.event != 'n') {
              others.add(event.data);
              return;
            }
            n = event.data! as int;
            if (n < 2500) {
              channel.publish([SseEvent(n + 1, event: 'n')]);
            }
          });
          withoutTimers(() => channel.publish([const SseEvent(0, event: 'n')]));
          for (var i = 0; i < 20; i++) {
            await Future<void>.delayed(Duration.zero);
          }
          channel.publish([const SseEvent('x', event: 'other')]);
          expect(n, 2500);
          expect(others, ['x']);
        },
      );

      test('what is held is handed on', () async {
        final channel = SseStateChannel();
        addTearDown(channel.close);
        channel.publish([const SseEvent(0, event: 'n')]);
        var n = 0;
        Future<void> read() async {
          await for (final event in channel.subscribe()) {
            n = event.data! as int;
            await null;
            channel.publish([SseEvent(n + 1, event: 'n')]);
            if (n == 2500) {
              return;
            }
          }
        }

        final reading = withoutTimers(read);
        for (var i = 0; i < 20; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(n, 2500);
        await reading;
      });
    });

    group('the event loop turns while a listener publishes on each event', () {
      const last = 5000;

      /// Waits until [n] has reached [last], and expects the event loop to
      /// have turned about once per 1,000 on the way there.
      Future<void> expectTurns(int Function() n) async {
        final turns = countTurns();
        int? reachedAt;
        for (var i = 0; i < 100 && reachedAt == null; i++) {
          await Future<void>.delayed(Duration.zero);
          if (n() >= last) {
            reachedAt = turns();
          }
        }
        expect(reachedAt, greaterThanOrEqualTo(4));
      }

      test('begun by the snapshot', () async {
        final channel = SseStateChannel();
        addTearDown(channel.close);
        channel.publish([const SseEvent(0, event: 'n')]);
        var n = 0;
        channel.subscribe().listen((event) {
          n = event.data! as int;
          if (n < last) {
            channel.publish([SseEvent(n + 1, event: 'n')]);
          }
        });
        await expectTurns(() => n);
      });

      test('by await for, paused while its body waits', () async {
        final channel = SseStateChannel();
        addTearDown(channel.close);
        channel.publish([const SseEvent(0, event: 'n')]);
        var n = 0;
        Future<void> read() async {
          await for (final event in channel.subscribe()) {
            n = event.data! as int;
            if (n == last) {
              return;
            }
            await null;
            channel.publish([SseEvent(n + 1, event: 'n')]);
          }
        }

        final reading = read();
        await expectTurns(() => n);
        await reading;
      });

      test('by subscribing anew on each snapshot', () async {
        final channel = SseStateChannel();
        addTearDown(channel.close);
        channel.publish([const SseEvent(0, event: 'n')]);
        var n = 0;
        void follow() {
          late final StreamSubscription<SseEvent> subscription;
          subscription = channel.subscribe().listen((_) {
            unawaited(subscription.cancel());
            if (++n < last) {
              follow();
            }
          });
        }

        follow();
        await expectTurns(() => n);
      });
    });
  });
}

/// A change key whose == throws.
final class _Touchy {
  const _Touchy();

  @override
  bool operator ==(Object other) => throw StateError('touchy');

  @override
  int get hashCode => 0;
}

/// A change key whose == calls [onCompare], then compares by identity.
final class _Loud {
  _Loud(this.onCompare);

  final void Function() onCompare;

  @override
  bool operator ==(Object other) {
    onCompare();
    return identical(this, other);
  }

  @override
  int get hashCode => 0;
}

/// Data that counts how often it is encoded.
final class _Counted implements JsonSerializable {
  int encoded = 0;

  @override
  Object? toJson() {
    encoded++;
    return 1;
  }
}

/// Runs [body] with a clock that stands: it goes on by what `pass` is given,
/// and the timers that were set meanwhile run then, each at its own time.
/// Those of no time at all are left to the event loop.
Future<void> _byHand(
  Future<void> Function(void Function(Duration time) pass) body,
) {
  Clock.fake(DateTime.utc(2026, 12, 31));
  final timers = <_HandTimer>[];
  void pass(Duration time) {
    final end = Clock.now().add(time);
    while (true) {
      timers
        ..removeWhere((timer) => !timer.isActive)
        ..sort((a, b) => a.due.compareTo(b.due));
      final next = timers.firstOrNull;
      if (next == null || next.due.isAfter(end)) {
        break;
      }
      Clock.travel(next.due.difference(Clock.now()));
      next.ring();
    }
    Clock.travel(end.difference(Clock.now()));
  }

  return runZoned(
    () => body(pass),
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) {
        if (duration == Duration.zero) {
          return parent.createTimer(zone, duration, callback);
        }
        final timer = _HandTimer(Clock.now().add(duration), (_) => callback());
        timers.add(timer);
        return timer;
      },
      createPeriodicTimer: (self, parent, zone, period, callback) {
        final timer = _HandTimer(Clock.now().add(period), callback, period);
        timers.add(timer);
        return timer;
      },
    ),
  );
}

final class _HandTimer implements Timer {
  _HandTimer(this.due, this._callback, [this._period]);

  DateTime due;
  final void Function(Timer timer) _callback;

  /// Of a periodic timer.
  final Duration? _period;

  @override
  bool isActive = true;

  @override
  int tick = 0;

  @override
  void cancel() => isActive = false;

  void ring() {
    tick++;
    if (_period case final period?) {
      due = due.add(period);
    } else {
      isActive = false;
    }
    _callback(this);
  }
}
