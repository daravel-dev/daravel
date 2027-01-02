// Daravel's own: the one timer for the time limits of a connection's commands.
import 'dart:async';
import 'dart:io';

import 'package:daravel_mysql/src/wire/src/mysql_client/time_limit.dart';
import 'package:test/test.dart';

void main() {
  TimeLimit make([Duration decrypting = Duration.zero]) {
    final limit = TimeLimit(decrypting: () => decrypting);
    addTearDown(limit.stop);
    return limit;
  }

  Future<void> wait(int milliseconds) =>
      Future<void>.delayed(Duration(milliseconds: milliseconds));

  test('a command that ends in time is left alone, and the next one has its '
      'own time', () async {
    final limit = make();
    var first = 0;
    var second = 0;
    final watch = Stopwatch()..start();
    final done = Completer<int>();
    void passed() => first++;
    limit.begin(const Duration(milliseconds: 60), passed);
    await wait(30);
    limit.end(passed);
    expect(limit.isRunning, isFalse);
    // Begins before the timer of the first one fires, and ends after it.
    final began = watch.elapsedMilliseconds;
    limit.begin(const Duration(milliseconds: 150), () {
      second++;
      done.complete(watch.elapsedMilliseconds - began);
    });
    expect(await done.future, greaterThanOrEqualTo(150));
    expect((first, second), (0, 1));
    await wait(80);
    expect((first, second), (0, 1), reason: 'once');
    expect(limit.isRunning, isFalse);
  });

  test('a command ends with the method it began with, named once more', () {
    // Two tear-offs of one method are equal, and need not be one object.
    final limit = make();
    final times = <int>[];
    final begun = times.clear;
    final ended = times.clear;
    limit.begin(const Duration(minutes: 5), begun);
    limit.end(ended);
    expect(limit.isRunning, isFalse);
    limit.begin(const Duration(minutes: 5), begun);
    limit.end(() {});
    expect(limit.isRunning, isTrue);
  });

  test('what a command ran in is nobody\'s when it has ended', () async {
    final limit = make();
    final limits = [for (var i = 0; i < 10; i++) make()];
    WeakReference<Object> ran(TimeLimit limit, {bool ends = true}) {
      final request = List<Object?>.filled(1000, 0);
      void passed() {}
      runZoned(() {
        limit.begin(Duration(minutes: ends ? 5 : 0), passed);
        if (ends) {
          limit.end(passed);
        }
      }, zoneValues: {#request: request});
      return WeakReference(request);
    }

    final requests = [
      ran(limit),
      for (final limit in limits) ran(limit, ends: false),
    ];
    // Until the collector has been by, for what is old too: large lists are.
    final garbage = <Object>[];
    for (var i = 0; i < 600; i++) {
      garbage.add(List<int>.filled(1 << 18, i));
      if (garbage.length > 20) {
        garbage.clear();
        await wait(0);
      }
      if (requests.every((request) => request.target == null)) {
        break;
      }
    }
    expect(requests.where((request) => request.target != null), isEmpty);
    expect(limits.where((limit) => limit.isRunning), isEmpty);
  });

  test('a shorter limit than the one before is not late', () async {
    final limit = make();
    void passed() {}
    limit
      ..begin(const Duration(minutes: 5), passed)
      ..end(passed);
    final done = Completer<void>();
    limit.begin(const Duration(milliseconds: 20), done.complete);
    await done.future.timeout(const Duration(seconds: 20));
  });

  test('a command whose answer is there has more time, and is not asked '
      'itself meanwhile', () async {
    final watch = Stopwatch()..start();
    final asked = <int>[];
    final limit = TimeLimit(
      decrypting: () => Duration.zero,
      settling: () => watch.elapsedMilliseconds < 80
          ? const Duration(milliseconds: 50)
          : Duration.zero,
    );
    addTearDown(limit.stop);
    final done = Completer<int>();
    limit.begin(
      const Duration(milliseconds: 40),
      () => done.complete(watch.elapsedMilliseconds),
      () {
        asked.add(watch.elapsedMilliseconds);
        return Duration.zero;
      },
    );
    expect(await done.future, greaterThanOrEqualTo(90));
    expect(asked.single, greaterThanOrEqualTo(90));
  });

  test('asked first, it may take longer, as often as it says so', () async {
    final limit = make();
    final watch = Stopwatch()..start();
    final asked = <int>[];
    final done = Completer<int>();
    limit.begin(
      const Duration(milliseconds: 40),
      () => done.complete(watch.elapsedMilliseconds),
      () {
        asked.add(watch.elapsedMilliseconds);
        return asked.length < 3
            ? const Duration(milliseconds: 50)
            : Duration.zero;
      },
    );
    expect(await done.future, greaterThanOrEqualTo(140));
    expect(asked, hasLength(3));
    expect(limit.isRunning, isFalse);

    // Not asked for the next command, which has none.
    final next = Completer<void>();
    limit.begin(const Duration(milliseconds: 5), next.complete);
    await next.future;
    expect(asked, hasLength(3));
  });

  test('it is called in the zone of its command', () async {
    final limit = make();
    final done = Completer<Object?>();
    runZoned(
      () => limit.begin(
        const Duration(milliseconds: 5),
        () => done.complete(Zone.current[#request]),
      ),
      zoneValues: {#request: 7},
    );
    expect(await done.future, 7);
  });

  test('a busy isolate first reads the answer that has arrived', () async {
    final limit = make();
    final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(server.close);
    final peer = server.first;
    final socket = await RawSocket.connect(server.address, server.port);
    addTearDown(socket.close);
    final sender = await peer;
    addTearDown(sender.destroy);
    var late = false;
    void passed() => late = true;
    final answered = Completer<void>();
    socket.listen((event) {
      if (event == RawSocketEvent.read && socket.read() != null) {
        limit.end(passed);
        answered.complete();
      }
    });
    limit.begin(const Duration(milliseconds: 100), passed);
    sender.add([1]);
    await sender.flush();
    // The answer is there; this isolate has no time to read it.
    sleep(const Duration(milliseconds: 200));
    await answered.future;
    await wait(50);
    expect(late, isFalse);
  });

  test('the end of a command does not end the limit of the next', () async {
    final limit = make();
    void first() {}
    final done = Completer<void>();
    limit
      ..begin(const Duration(milliseconds: 5), first)
      ..begin(const Duration(milliseconds: 10), done.complete)
      ..end(first);
    await done.future.timeout(const Duration(seconds: 20));
  });

  test('nothing is called once it is stopped', () async {
    final limit = make();
    var late = false;
    limit
      ..begin(const Duration(milliseconds: 10), () => late = true)
      ..stop();
    await wait(60);
    expect(late, isFalse);
  });
}
