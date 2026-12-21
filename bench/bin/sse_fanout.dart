// Fan-out cost of a live view over server-sent events (#457): the whole
// state published every tick to N open streams, sent as it is (`naive`,
// one `Response.sse` stream per connection fed every event) or through an
// `SseStateChannel` (`channel`: only what changed, a throttled leaderboard,
// each frame encoded once).
//
//   dart run bin/sse_fanout.dart [--connections=1800] [--ticks=120]
//       [--modes=naive,changed,channel]
//
// `changed` is the channel without the throttle: what sending only the
// changes and encoding once save on their own.
//
// No sockets: each stream is `sseStream`, the body of `Response.sse`, read
// to the end in this isolate, so the time is the server's work per tick
// (encoding and handing frames on) and the bytes are what would go out.
import 'dart:async';

import 'package:daravel/daravel.dart';

Future<void> main(List<String> args) async {
  String? option(String name) => args
      .where((a) => a.startsWith('--$name='))
      .map((a) => a.substring(name.length + 3))
      .lastOrNull;
  final connections = int.parse(option('connections') ?? '1800');
  final ticks = int.parse(option('ticks') ?? '120');
  final modes = (option('modes') ?? 'naive,changed,channel').split(',');

  for (final mode in modes) {
    // A warm-up run, then the measured one.
    await _run(mode, connections: connections ~/ 10, ticks: 10);
    final result = await _run(mode, connections: connections, ticks: ticks);
    final bytesPerTick = result.bytes / ticks;
    print(
      '${mode.padRight(8)} connections=$connections ticks=$ticks '
      'ms/tick=${(result.elapsed.inMicroseconds / ticks / 1000).toStringAsFixed(2)} '
      'MB/tick=${(bytesPerTick / 1e6).toStringAsFixed(2)} '
      'KB/conn/tick=${(bytesPerTick / connections / 1e3).toStringAsFixed(2)} '
      'frames=${result.frames}',
    );
  }
}

/// The state at [tick]: a 4 KB leaderboard that changes every tick, a
/// countdown every tick, the players every 5th and the phase every 15th.
List<SseEvent> _state(int tick) => [
  SseEvent(
    '<ol>${[for (var i = 0; i < 40; i++) '<li>player-${(i + tick) % 97} ${1000 - i * 7 + tick}</li>'].join()}</ol>',
    event: 'leaderboard',
  ),
  SseEvent({'remaining': 600 - tick}, event: 'countdown'),
  SseEvent({
    'players': [for (var i = 0; i < 30; i++) 'player-${i + tick ~/ 5}'],
  }, event: 'players'),
  SseEvent({'phase': 'round-${tick ~/ 15}', 'open': true}, event: 'state'),
];

Future<({Duration elapsed, int bytes, int frames})> _run(
  String mode, {
  required int connections,
  required int ticks,
}) async {
  Clock.fake(DateTime.utc(2026, 12, 21));
  var bytes = 0;
  var frames = 0;
  final channel = SseStateChannel(
    throttle: {
      if (mode == 'channel') 'leaderboard': const Duration(seconds: 10),
    },
  );
  final feeds = <StreamController<SseEvent>>[];
  final readers = <StreamSubscription<List<int>>>[];
  for (var i = 0; i < connections; i++) {
    final Stream<SseEvent> source;
    if (mode != 'naive') {
      source = channel.subscribe();
    } else {
      final feed = StreamController<SseEvent>();
      feeds.add(feed);
      source = feed.stream;
    }
    readers.add(
      sseStream(source, heartbeat: null, endStreamWith: null).listen((chunk) {
        bytes += chunk.length;
        frames++;
      }),
    );
  }
  await Future<void>.delayed(Duration.zero);
  bytes = 0;
  frames = 0;
  final clock = Stopwatch()..start();
  for (var tick = 0; tick < ticks; tick++) {
    final state = _state(tick);
    if (mode != 'naive') {
      channel.publish(state);
    } else {
      for (final feed in feeds) {
        state.forEach(feed.add);
      }
    }
    await Future<void>.delayed(Duration.zero);
    Clock.travel(const Duration(seconds: 1));
  }
  clock.stop();
  for (final reader in readers) {
    await reader.cancel();
  }
  await channel.close();
  Clock.restore();
  return (elapsed: clock.elapsed, bytes: bytes, frames: frames);
}
