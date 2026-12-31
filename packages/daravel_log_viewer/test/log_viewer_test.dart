import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:daravel/daravel.dart';
import 'package:daravel_log_viewer/daravel_log_viewer.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

String jsonLine(
  int i, {
  String level = 'info',
  Map<String, Object?>? context,
}) => jsonEncode({
  'time': '2026-10-28T08:00:${(i % 60).toString().padLeft(2, '0')}.000Z',
  'level': level,
  'channel': 'app',
  'message': 'message $i',
  'context': ?context,
});

const String laravelLog =
    '''[2026-10-28 08:00:00] local.INFO: started {"user":1}
[2026-10-28 08:00:01] local.ERROR: Division by zero {"exception":"[object] (DivisionByZeroError(code: 0): Division by zero at /app/Http/Calc.php:12)"}
[stacktrace]
#0 /app/Http/Calc.php(12): divide()
#1 {main}
"}
[2026-10-28 08:00:02] local.WARNING: slow query
''';

void main() {
  late Directory dir;

  setUp(() => dir = Directory.systemTemp.createTempSync('daravel_logs_'));
  tearDown(() => dir.deleteSync(recursive: true));

  File write(String name, String content) =>
      File(p.join(dir.path, name))..writeAsStringSync(content);

  group('entries', () {
    test('a Laravel JSON level number has its name for filtering', () {
      const text = '{"level":400,"level_name":"ERROR","message":"two"}';
      final entry = LogEntry.parse(text, 0, text.length);
      expect(entry.level, 'error');
      expect(const LogFilter(levels: {'error'}).matches(entry), isTrue);
    });

    test('a Daravel JSON line', () {
      final entry = LogEntry.parse(
        jsonLine(1, level: 'error', context: {'request_id': 'r-1'}),
        10,
        5,
      );
      expect(entry.level, 'error');
      expect(entry.message, 'message 1');
      expect(entry.channel, 'app');
      expect(entry.context, {'request_id': 'r-1'});
      expect(entry.offset, 10);
    });

    test('a Laravel (Monolog) entry with its stack trace', () {
      final entry = LogEntry.parse(
        '[2026-10-28 08:00:01] production.ERROR: Boom {"x":1}\n#0 /app/a.php(1): f()\n#1 {main}',
        0,
        1,
      );
      expect(entry.level, 'error');
      expect(entry.channel, 'production');
      expect(entry.time, '2026-10-28 08:00:01');
      expect(entry.message, 'Boom {"x":1}');
      expect(entry.trace, '#0 /app/a.php(1): f()\n#1 {main}');
      expect(LogEntry.parse('plain text', 0, 1).level, 'unknown');
    });
  });

  group('reading from the end', () {
    test(
      'every entry once, newest first, across pages and tiny blocks',
      () async {
        final lines = [for (var i = 1; i <= 120; i++) jsonLine(i)];
        final file = write('daravel-2026-10-28.log', '${lines.join('\n')}\n');
        for (final block in [7, 64, 4096]) {
          final reader = ReverseLogReader(file.path, blockSize: block);
          final seen = <String>[];
          int? before;
          do {
            final page = await reader.page(before: before, limit: 25);
            seen.addAll(page.entries.map((e) => e.message));
            before = page.next;
          } while (before != null);
          expect(seen, [
            for (var i = 120; i >= 1; i--) 'message $i',
          ], reason: 'block $block');
        }
      },
    );

    test('a long Laravel channel still starts a separate entry', () async {
      final prefix = '[2026-01-01 00:00:00] ${'x' * 35}';
      final file = write(
        'laravel.log',
        '$prefix.INFO: one\n$prefix.ERROR: two',
      );
      final page = await ReverseLogReader(file.path, blockSize: 7).page();
      expect(page.entries.map((e) => e.message), ['two', 'one']);
    });

    test('multi-line Laravel entries, CRLF, no final newline', () async {
      final file = write(
        'laravel.log',
        laravelLog.replaceAll('\n', '\r\n').trimRight(),
      );
      final page = await ReverseLogReader(
        file.path,
        blockSize: 16,
      ).page(limit: 10);
      expect(
        [for (final e in page.entries) e.level],
        ['warning', 'error', 'info'],
      );
      final error = page.entries[1];
      expect(error.trace, contains('#0 /app/Http/Calc.php(12): divide()'));
      expect(error.trace, isNot(contains('\r')));
      expect(page.next, isNull);
    });

    test('levels and search filter; a scan limit pages on', () async {
      final file = write(
        'daravel-2026-10-27.log',
        [
          for (var i = 1; i <= 300; i++)
            jsonLine(i, level: i % 50 == 0 ? 'error' : 'info'),
        ].join('\n'),
      );
      final reader = ReverseLogReader(file.path, blockSize: 512);
      final errors = await reader.page(
        filter: const LogFilter(levels: {'error'}),
      );
      expect(
        [for (final e in errors.entries) e.message],
        [for (var i = 300; i >= 50; i -= 50) 'message $i'],
      );
      expect(errors.next, isNull);
      final found = await reader.page(
        filter: const LogFilter(search: 'MESSAGE 7'),
      );
      expect(found.entries.map((e) => e.message), contains('message 7'));
      final limited = await reader.page(
        filter: const LogFilter(levels: {'error'}),
        maxScanBytes: 2000,
      );
      expect(limited.entries, hasLength(lessThan(6)));
      expect(limited.next, isNotNull, reason: 'stopped by the scan limit');
    });

    test('the last entries of a file: only its end is read, however large '
        'it is', () async {
      // All of one length, whichever number they have.
      String line(int i) =>
          '${jsonLine(100000 + i, context: {'pad': 'x' * 400})}\n';
      Future<int> bytesRead(int lines) async {
        final file = write(
          'big.log',
          [for (var i = 1; i <= lines; i++) line(i)].join(),
        );
        final counted = _CountedFile(file);
        final page = await IOOverrides.runZoned(
          () => ReverseLogReader(file.path).page(limit: 50),
          createFile: (_) => counted,
        );
        expect(page.entries.map((entry) => entry.message), [
          for (var i = lines; i > lines - 50; i--) 'message ${100000 + i}',
        ]);
        return counted.bytesRead;
      }

      const block = 64 * 1024;
      final small = await bytesRead(500);
      expect(small, inInclusiveRange(50 * line(1).length, 2 * block));
      expect(await bytesRead(20000), small);
    });

    test('a file without entries is read in parts, up to the scan '
        'limit', () async {
      final file = write(
        'plain.log',
        [for (var i = 0; i < 60000; i++) 'plain line $i ${'x' * 40}\n'].join(),
      );
      final size = file.lengthSync();
      expect(size, greaterThan(3 * ReverseLogReader.maxEntryBytes));
      final reader = ReverseLogReader(file.path);
      final first = await reader.page(
        maxScanBytes: ReverseLogReader.maxEntryBytes,
      );
      expect(first.scannedBytes, lessThan(size ~/ 2));
      expect(first.next, isNotNull);

      final lines = <String>[];
      int? before;
      do {
        final page = await reader.page(before: before, limit: 2);
        for (final entry in page.entries) {
          expect(
            entry.raw.length,
            lessThanOrEqualTo(ReverseLogReader.maxEntryBytes + 100),
          );
          lines.insertAll(0, entry.raw.split('\n'));
        }
        before = page.next;
      } while (before != null);
      expect(
        [for (final line in lines) line.split(' ')[2]],
        [for (var i = 0; i < 60000; i++) '$i'],
        reason: 'every line once, in order',
      );
    });

    test('a line longer than the scan limit is passed over, then shown cut '
        'from its start', () async {
      final file = write(
        'long.log',
        '${jsonLine(1)}\nSTART${'y' * (9 * 1024 * 1024)}\n${jsonLine(2)}\n',
      );
      final reader = ReverseLogReader(file.path);
      final shown = <LogEntry>[];
      var pages = 0;
      int? before;
      do {
        final page = await reader.page(
          before: before,
          maxScanBytes: 5 * 1024 * 1024,
        );
        expect(page.scannedBytes, lessThan(6 * 1024 * 1024));
        shown.addAll(page.entries);
        before = page.next;
        pages++;
      } while (before != null);
      expect(pages, 2);
      expect(shown, hasLength(3));
      expect(shown.first.message, 'message 2');
      expect(shown[1].raw, startsWith('STARTyyy'));
      expect(shown[1].raw, hasLength(ReverseLogReader.maxLineBytes));
      expect(shown.last.message, 'message 1');
    });

    test('blank lines count towards the scan limit', () async {
      final file = write('blank.log', '${jsonLine(1)}\n${'\n' * 100000}');
      final reader = ReverseLogReader(file.path, blockSize: 1024);
      final page = await reader.page(maxScanBytes: 10000);
      expect(page.scannedBytes, lessThan(20000));
      expect(page.entries, isEmpty);
      final rest = await reader.page(before: page.next);
      expect(rest.entries.single.message, 'message 1');
    });

    test('no line is lost where the scan limit falls', () async {
      final file = write(
        'lines.log',
        [for (var i = 1; i <= 9; i++) '${jsonLine(i)}\r\n\r\n'].join(),
      );
      for (var block = 1; block < 90; block++) {
        final reader = ReverseLogReader(file.path, blockSize: block);
        final seen = <String>[];
        int? before;
        do {
          final page = await reader.page(before: before, maxScanBytes: 40);
          expect(page.next ?? 0, lessThan(before ?? file.lengthSync()));
          seen.addAll(page.entries.map((entry) => entry.message));
          before = page.next;
        } while (before != null);
        expect(seen, [
          for (var i = 9; i >= 1; i--) 'message $i',
        ], reason: 'block $block');
      }
    });

    test('a stack trace over the scan limit stays with its entry', () async {
      final file = write(
        'laravel.log',
        '[2026-10-28 08:00:01] local.ERROR: Boom\n'
            '${[for (var i = 0; i < 500; i++) '#$i /app/a.php'].join('\n')}\n',
      );
      final page = await ReverseLogReader(
        file.path,
        blockSize: 256,
      ).page(maxScanBytes: 1000);
      expect(page.entries.single.level, 'error');
      expect(page.entries.single.trace, endsWith('#499 /app/a.php'));
      expect(page.next, isNull);
    });

    test('an offset within a line means the end of that line', () async {
      final first = jsonLine(1);
      final file = write('a.log', '$first\n${jsonLine(2)}\n${jsonLine(3)}\n');
      final page = await ReverseLogReader(file.path)
          .page(before: first.length + 20);
      expect(
        [for (final entry in page.entries) entry.message],
        ['message 2', 'message 1'],
      );
    });

    test(
      'tail: ends when it is cancelled, in a file nobody writes to',
      () async {
        final file = write('idle.log', '');
        await ReverseLogReader(file.path)
            .tail(from: 0, interval: const Duration(milliseconds: 10))
            .listen((_) {})
            .cancel()
            .timeout(const Duration(seconds: 10));
        // Nothing opens it any more: a reader would hand on this line.
        final subscription = ReverseLogReader(file.path)
            .tail(from: 0, interval: const Duration(milliseconds: 10))
            .listen((_) => fail('cancelled'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        await subscription.cancel().timeout(const Duration(seconds: 10));
        file.writeAsStringSync('${jsonLine(1)}\n');
        await Future<void>.delayed(const Duration(milliseconds: 50));
      },
    );

    test('the level "unknown" finds the lines that have none', () async {
      final file = write('plain.log', 'Fatal boot failure\n${jsonLine(1)}\n');
      final page = await ReverseLogReader(file.path)
          .page(filter: const LogFilter(levels: {'unknown'}));
      expect(page.entries.map((e) => e.message), ['Fatal boot failure']);
    });

    test('tail: a line that is written in parts comes once, whole', () async {
      final file = write('parts.log', '');
      final entries = StreamIterator(
        ReverseLogReader(file.path)
            .tail(from: 0, interval: const Duration(milliseconds: 10)),
      );
      final line = jsonLine(1);
      final next = entries.moveNext();
      file.writeAsStringSync(line.substring(0, 20), mode: FileMode.append);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      file.writeAsStringSync('${line.substring(20)}\n', mode: FileMode.append);
      expect(await next, isTrue);
      expect(entries.current.raw, line);
      expect(entries.current.length, line.length + 1);
      await entries.cancel();
    });

    test('tail: a stack trace whose line is written in parts stays with its '
        'entry', () async {
      const interval = Duration(milliseconds: 400);
      // Read at 0, 400, 800 ms, …; written to half-way between.
      final file = write(
        'trace.log',
        '[2026-10-28 08:00:00] local.ERROR: boom\n',
      );
      final got = <LogEntry>[];
      final subscription = ReverseLogReader(file.path)
          .tail(from: 0, interval: interval)
          .listen(got.add);
      await Future<void>.delayed(interval ~/ 2);
      file.writeAsStringSync('#0 /app/a.php', mode: FileMode.append);
      await Future<void>.delayed(interval);
      file.writeAsStringSync('(10): main\n', mode: FileMode.append);
      await Future<void>.delayed(interval * 3);
      await subscription.cancel();
      expect(got, hasLength(1));
      expect(got.single.level, 'error');
      expect(got.single.raw, endsWith('#0 /app/a.php(10): main'));
    });

    test('tail: a line that stays half written holds its entry back for a few '
        'looks, not for ever', () async {
      const interval = Duration(milliseconds: 200);
      final file = write(
        'half.log',
        '[2026-10-28 08:00:00] local.ERROR: boom\n#0 /app/a.php',
      );
      final got = <LogEntry>[];
      final subscription = ReverseLogReader(file.path)
          .tail(from: 0, interval: interval)
          .listen(got.add);
      // Looks with nothing new, at 200 and 400 ms.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(got, isEmpty, reason: 'its trace is being written');
      file.writeAsStringSync('(10): main\n#1 /app/b', mode: FileMode.append);
      // Counted, not timed: the machine may stand still for seconds.
      for (var looks = 0; got.isEmpty && looks < 40; looks++) {
        await Future<void>.delayed(interval);
      }
      await subscription.cancel();
      expect(got.single.raw, endsWith('boom\n#0 /app/a.php(10): main'));
    });

    test('tail: a file that is replaced between two looks at it is read from '
        'its start', () async {
      final file = write('rotated.log', '${jsonLine(1)}\nhalf a li');
      final got = <String>[];
      final rotating = _Rotating(
        file,
        '${jsonLine(2)}\n${jsonLine(3)}\n${jsonLine(4)}\n',
      );
      final subscription = IOOverrides.runZoned(
        () =>
            ReverseLogReader(file.path)
                .tail(from: 0, interval: const Duration(milliseconds: 10))
                .listen((entry) => got.add(entry.message)),
        createFile: (_) => rotating,
      );
      Future<void> until(int entries) async {
        for (var looks = 0; got.length < entries && looks < 1000; looks++) {
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
      }

      await until(1);
      rotating.armed = true;
      file.writeAsStringSync('ne\n', mode: FileMode.append);
      await until(4);
      await subscription.cancel();
      expect(rotating.armed, isFalse);
      expect(got, ['message 1', 'message 2', 'message 3', 'message 4']);
    });

    test('tail: a file that another one took the place of, longer already, is '
        'read from its start', () async {
      for (final (what, between) in [
        ('before the look at its length', false),
        ('between that and the opening', true),
      ]) {
        final file = write('replaced.log', '${jsonLine(1)}\nhalf a li');
        final next =
            '${jsonLine(2)}\n${jsonLine(3)}\n${jsonLine(4)}\n'
            '${jsonLine(5)}\n';
        final got = <String>[];
        final rotating = _Rotating(file, next, opens: true);
        final subscription = IOOverrides.runZoned(
          () =>
              ReverseLogReader(file.path)
                  .tail(from: 0, interval: const Duration(milliseconds: 10))
                  .listen((entry) => got.add(entry.message)),
          createFile: (_) => rotating,
        );
        Future<void> until(int entries) async {
          for (var looks = 0; got.length < entries && looks < 1000; looks++) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        }

        await until(1);
        if (between) {
          rotating.armed = true;
          file.writeAsStringSync('ne\n', mode: FileMode.append);
        } else {
          file.writeAsStringSync(next);
        }
        await until(5);
        // Nor does it begin anew with what is written to it later.
        file.writeAsStringSync('${jsonLine(6)}\n', mode: FileMode.append);
        await until(6);
        await subscription.cancel();
        expect(got, [for (var i = 1; i < 7; i++) 'message $i'], reason: what);
      }
    });

    test('tail: a line longer than one read is cut, and the next one '
        'follows', () async {
      final long = 'z' * (9 * 1024 * 1024);
      final file = write('long.log', 'START$long\n${jsonLine(2)}\n');
      final entries = await ReverseLogReader(file.path)
          .tail(from: 0, interval: const Duration(milliseconds: 5))
          .take(2)
          .toList()
          .timeout(const Duration(seconds: 20));
      expect(entries.first.raw, startsWith('STARTzzz'));
      expect(entries.first.raw, hasLength(ReverseLogReader.maxLineBytes));
      expect(entries.first.length, file.lengthSync() - jsonLine(2).length - 1);
      expect(entries.last.message, 'message 2');
    });

    test(
      'tail: an offset within a line means the start of that line',
      () async {
        final first = jsonLine(1);
        final file = write('a.log', '$first\n${jsonLine(2)}\n');
        final entry = await ReverseLogReader(file.path)
            .tail(
              from: first.length + 20,
              interval: const Duration(milliseconds: 5),
            )
            .first;
        expect(entry.message, 'message 2');
        expect(entry.offset, first.length + 1);
      },
    );

    test('tail: lines without an entry come in parts', () async {
      final file = write(
        'plain.log',
        [for (var i = 0; i < 40000; i++) 'plain line $i ${'x' * 40}\n'].join(),
      );
      final entries = await ReverseLogReader(file.path)
          .tail(from: 0, interval: const Duration(milliseconds: 5))
          .take(2)
          .toList();
      expect(entries.first.raw, startsWith('plain line 0 '));
      expect(
        entries.first.raw.length,
        lessThanOrEqualTo(ReverseLogReader.maxEntryBytes + 100),
      );
      expect(entries.last.offset, entries.first.offset + entries.first.length);
    });

    test('tail: a file that is gone, empty before, is waited for', () async {
      final file = write('gone.log', '')..deleteSync();
      final looking = _Rotating(file, '');
      final entries = StreamIterator(
        ReverseLogReader(file.path)
            .tail(from: 0, interval: const Duration(milliseconds: 10)),
      );
      final next = IOOverrides.runZoned(
        entries.moveNext,
        createFile: (_) => looking,
      );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(looking.opened, inInclusiveRange(1, 20), reason: 'with a pause');
      file.writeAsStringSync('${jsonLine(1)}\n');
      expect(await next, isTrue);
      expect(entries.current.message, 'message 1');
      await entries.cancel();
    });

    test('tail: appended entries, then a cleared file', () async {
      final file = write('daravel-2026-10-28.log', '${jsonLine(1)}\n');
      final entries = StreamIterator(
        ReverseLogReader(file.path).tail(
          from: file.lengthSync(),
          interval: const Duration(milliseconds: 20),
        ),
      );
      file.writeAsStringSync(
        '${jsonLine(2)}\n${jsonLine(3, level: 'error')}\n',
        mode: FileMode.append,
      );
      expect(await entries.moveNext(), isTrue);
      expect(entries.current.message, 'message 2');
      expect(await entries.moveNext(), isTrue);
      expect(entries.current.level, 'error');
      file.writeAsStringSync('${jsonLine(4)}\n');
      expect(await entries.moveNext(), isTrue);
      expect(entries.current.message, 'message 4');
      await entries.cancel();
    });
  });

  group('security', () {
    test('only .log files directly in the folder', () {
      write('daravel-2026-10-28.log', 'x');
      write('.env', 'APP_KEY=secret');
      final guard = PathGuard(dir.path);
      expect(guard.resolve('daravel-2026-10-28.log').existsSync(), isTrue);
      for (final name in [
        '../daravel-2026-10-28.log',
        '..\\x.log',
        'sub/x.log',
        '.env',
        '.hidden.log',
        'x.log\u0000.txt',
        '/etc/passwd',
        'C:\\Windows\\win.ini',
        'missing.log',
        '..log',
      ]) {
        expect(
          () => guard.resolve(name),
          throwsA(isA<LogFileRefused>()),
          reason: name,
        );
      }
      expect(
        [for (final f in guard.files()) p.basename(f.path)],
        ['daravel-2026-10-28.log'],
      );
    });

    test('each listing uses the latest timestamps, newest first', () {
      final guard = PathGuard(dir.path);
      List<String> names() => [
        for (final file in guard.files()) p.basename(file.path),
      ];

      expect(names(), isEmpty);
      final oldest = write('b.log', 'old')
        ..setLastModifiedSync(DateTime.utc(2025, 1, 1));
      write('c.log', 'new').setLastModifiedSync(DateTime.utc(2025, 1, 3));
      write('a.log', 'middle').setLastModifiedSync(DateTime.utc(2025, 1, 2));
      write('ignore.txt', 'other');
      expect(names(), ['c.log', 'a.log', 'b.log']);

      oldest.setLastModifiedSync(DateTime.utc(2025, 1, 4));
      expect(names(), ['b.log', 'c.log', 'a.log']);
    });

    test('secrets masked in context and text', () {
      final masker = Masker(LogViewerConfig.defaultMaskKeys);
      expect(
        masker.json({
          'user': 'ana',
          'Password': 'p',
          'nested': {
            'api_key': 'k',
            'list': [
              {'access_token': 't'},
            ],
          },
        }),
        {
          'user': 'ana',
          'Password': '********',
          'nested': {
            'api_key': '********',
            'list': [
              {'access_token': '********'},
            ],
          },
        },
      );
      expect(
        masker.text(
          'login password=hunter2&user=ana "token":"abc\\"d" Authorization: Bearer xyz',
        ),
        'login password=********&user=ana "token":"********" Authorization: ********',
      );
    });

    group('the text around a masked value stays:', () {
      final masker = Masker(LogViewerConfig.defaultMaskKeys);
      for (final (text, shown) in [
        // Authorization.
        (
          'Authorization: Bearer abc.def-g failed for user 7',
          'Authorization: ******** failed for user 7',
        ),
        (
          'authorization: Basic YTpi== status=401',
          'authorization: ******** status=401',
        ),
        (
          'Proxy-Authorization: Custom abc123, x',
          'Proxy-Authorization: ********, x',
        ),
        (
          'Authorization: Digest username="a b", realm="x", uri=/y, '
              'response="c, d"\nHost: h',
          'Authorization: ********\nHost: h',
        ),
        (
          'Authorization: AWS4-HMAC-SHA256 Credential=AK/2026/s3/aws4_request, '
              'SignedHeaders=host;x-amz-date, Signature=fe5f\nHost: h',
          'Authorization: ********\nHost: h',
        ),
        (
          'Authorization: Bearer\r\n abc\r\nHost: h',
          'Authorization: ********\r\nHost: h',
        ),
        (
          'Authorization: Basic abc, Bearer def; x',
          'Authorization: ********; x',
        ),
        (
          '{authorization: Bearer abc, user: 7}',
          '{authorization: ********, user: 7}',
        ),
        (
          '{authorization: [Bearer abc, Basic d], id: 7}',
          '{authorization: ********, id: 7}',
        ),
        ('access_token=Bearer abc next', 'access_token=******** next'),
        ('token: expired yesterday', 'token: ******** yesterday'),
        // Cookies.
        ('Cookie: a=1; b=2; c="x y" from h', 'Cookie: ******** from h'),
        (
          'Set-Cookie: a=1; Expires=Wed, 21 Oct 2026 07:28:00 GMT; Path=/, '
              'b=2; HttpOnly\nHost: h',
          'Set-Cookie: ********\nHost: h',
        ),
        ('cookie=abc&user=ana', 'cookie=********&user=ana'),
        ('"cookie":true,"url":"/?a=1"', '"cookie":********,"url":"/?a=1"'),
        // Quotes.
        (
          r'{\"password\":\"a \\\"b\\\" c\",\"id\":7}',
          r'{\"password\":\"********\",\"id\":7}',
        ),
        (
          r'{\\\"token\\\":\\\"a b\\\",\\\"id\\\":7}',
          r'{\\\"token\\\":\\\"********\\\",\\\"id\\\":7}',
        ),
        (r'"password":"ends with \\","id":7', '"password":"********","id":7'),
        ("password = 'it''s me' and", "password = '********' and"),
        ('"password":"cut in the mid', '"password":"********'),
        (
          r'"body":"{\"password\":\"cut","id":"7"',
          r'"body":"{\"password\":\"********\"","id":"7"',
        ),
        (
          "['password' => 'a b', 'id' => 7]",
          "['password' => '********', 'id' => 7]",
        ),
        // Lists, objects, forms.
        ('"tokens":["a","b ]"],"id":7', '"tokens":********,"id":7'),
        ('{secret: {a: b, c: [d]}, id: 7}', '{secret: ********, id: 7}'),
        ('user[password]=a&id=7', 'user[password]=********&id=7'),
        // Several lines.
        ('"password": "line 1\nline 2", id', '"password": "********", id'),
        (
          'secret: -----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\nx',
          'secret: ********\nx',
        ),
        // URLs.
        (
          'open pgsql://app:p@ss@db/shop: refused',
          'open pgsql://app:***@db/shop: refused',
        ),
        (
          'GET https://h/x?token=a&page=2',
          'GET https://h/x?token=********&page=2',
        ),
        // As PHP prints it.
        (
          '[authorization] => Array\n(\n  [0] => Bearer abc\n)\n[id] => 7',
          '[authorization] => ********\n[id] => 7',
        ),
        (
          '["password"]=>\n  string(7) "a b" ["id"]=> int(7)',
          '["password"]=>\n  ******** ["id"]=> int(7)',
        ),
        ("{'tokens': ['a]b', 'c'], 'id': 7}", "{'tokens': ********, 'id': 7}"),
        ("{tokens: [don't, b], id: 7}", '{tokens: ********, id: 7}'),
        // A key without a value, then one with it.
        ('Password:\nToken: abc x', 'Password:\n******** x'),
        ('Cookie:\nAuthorization: Bearer abc', 'Cookie:\n********'),
        ('[password] => \n[token] => abc\n)', '[password] => \n********\n)'),
        (
          '${[for (var i = 0; i < 9; i++) 'TOKEN_$i=\n'].join()}TOKEN_9="a b"\nC=1',
          'TOKEN_0=\n********TOKEN_8=\n********\nC=1',
        ),
        (
          r'password='
              '\n'
              r'$token = "a b"',
          'password=\n********',
        ),
        ('A_TOKEN=\nB_TOKEN="a b"\nC=1', 'A_TOKEN=\n********\nC=1'),
        ("'token' =>\n'secret' => 'a b', x", "'token' =>\n********, x"),
        ('"password":"token","id":7', '"password":"********","id":7'),
        ('cookies: 3, status=200', 'cookies: ********, status=200'),
        ('Cookie: a="b; c=d\nsay "x"', 'Cookie: ********\nsay "x"'),
        // Nothing to hide.
        ('password=&user=ana', 'password=&user=ana'),
        ('the token was refused', 'the token was refused'),
        ('https://h/x?page=2', 'https://h/x?page=2'),
      ]) {
        test(jsonEncode(text), () => expect(masker.text(text), shown));
      }
    });

    test('keys are compared without case, - and _, as LOG_REDACT does', () {
      final masker = Masker(const ['api_key', 'user-id', '_']);
      expect(
        masker.json({
          'X-Api-Key': 'a',
          'apiKey': 'b',
          'USER_ID': 7,
          'api': 'c',
          'my_id': 8,
        }),
        {
          'X-Api-Key': Masker.mask,
          'apiKey': Masker.mask,
          'USER_ID': Masker.mask,
          'api': 'c',
          'my_id': 8,
        },
      );
      expect(
        masker.text('X-Api-Key: a, apiKey=b userId: 7 my_id: 8'),
        'X-Api-Key: ********, apiKey=******** userId: ******** my_id: 8',
      );
    });

    test('without keys to mask, a text stays as it is', () {
      const text = 'password=a pgsql://u:p@h/db';
      expect(Masker(const []).text(text), text);
    });

    test('a value over the lines of one Laravel entry', () {
      final entry = LogEntry.parse(
        '[2026-10-28 08:00:01] local.ERROR: {"password":"one\ntwo","id":7}\n'
        '#0 {main}',
        0,
        1,
      );
      final shown = Masker(LogViewerConfig.defaultMaskKeys).entry(entry);
      expect(shown['message'], '{"password":"********","id":7}');
      expect(shown['trace'], '#0 {main}');
      expect(shown['level'], 'error');
    });

    test('an error that is an object is shown as JSON, masked', () {
      final entry = LogEntry.parse(
        '{"level":"error","message":"m","error":{"password":"a b","code":7}}',
        0,
        1,
      );
      expect(
        Masker(LogViewerConfig.defaultMaskKeys).entry(entry)['error'],
        '{"password":"********","code":7}',
      );
    });

    test('masking takes time linear in the text', () {
      final masker = Masker(LogViewerConfig.defaultMaskKeys);
      final watch = Stopwatch()..start();
      for (final text in [
        'a' * 4000000,
        'password' * 50000,
        'cookie=a="' * 400000,
        'token=' * 200000,
        'token:\n' * 200000,
        'authorization:a="' * 250000,
        'Cookie:a="b"' * 300000,
        "token: ['a " * 40000,
        'password: ' * 50000,
        r'password=\"' * 50000,
        'Authorization: Bearer ' * 25000,
        'Cookie: a=1; ' * 35000,
        "password='a\\' " * 35000,
      ]) {
        masker.text(text);
      }
      expect(watch.elapsed, lessThan(const Duration(seconds: 30)));
    });
  });

  group('HTTP', () {
    late Application app;
    late String logs;

    Future<Application> boot({
      Map<String, String> env = const {},
      List<Object>? middleware,
    }) async {
      logs = p.join(dir.path, 'storage', 'logs');
      Directory(logs).createSync(recursive: true);
      final application = Application.configure(basePath: dir.path)
          .withEnv({'APP_ENV': 'testing', 'LOG_LEVEL': 'error', ...env})
          .withLogViewer(middleware: middleware)
          .withMiddleware((m) => m.alias('allow', _Allow()))
          .withRouting(api: (_) {})
          .create();
      await application.boot();
      return application;
    }

    // APP_ENV=testing opens nothing: these tests let every request in
    // unless they say otherwise.
    setUp(() => LogViewer.auth((_) => true));
    tearDown(() async {
      LogViewer.auth(null);
      await app.shutdown();
    });

    Future<(int, Map<String, String>, String)> get(
      String path, {
      String method = 'GET',
    }) async {
      final response = await app.handle(
        Request.fake(method: method, path: path),
      );
      return (
        response.status,
        {
          for (final name in [
            'content-type',
            'content-security-policy',
            'content-disposition',
          ])
            name: response.headers.first(name) ?? '',
        },
        await response.bodyText(),
      );
    }

    const htmx = {'HX-Request': 'true', 'HX-Boosted': 'true'};

    test('an htmx request for the page loads it as a whole page '
        '(#670)', () async {
      app = await boot();
      final boosted = await app.handle(
        Request.fake(path: '/log-viewer', headers: htmx),
      );
      expect(boosted.status, 204);
      expect(boosted.headers.first('hx-redirect'), '/log-viewer');
      expect(await boosted.bodyText(), isNot(contains('<script')));
      final api = await app.handle(
        Request.fake(path: '/log-viewer/api/files', headers: htmx),
      );
      expect(api.status, 200);
      expect(api.headers.first('hx-redirect'), isNull);
    });

    test('an htmx request for a closed page is refused, not redirected '
        '(#670)', () async {
      app = await boot();
      LogViewer.auth((_) => false);
      final closed = await app.handle(
        Request.fake(path: '/log-viewer', headers: htmx),
      );
      expect(closed.status, 403);
      expect(closed.headers.first('hx-redirect'), isNull);
    });

    test('an htmx request for a disabled page is a 404, not a redirect '
        '(#670)', () async {
      app = await boot(env: {'LOG_VIEWER_ENABLED': 'false'});
      final off = await app.handle(
        Request.fake(path: '/log-viewer', headers: htmx),
      );
      expect(off.status, 404);
      expect(off.headers.first('hx-redirect'), isNull);
    });

    test('the page, files and entries, masked', () async {
      app = await boot();
      File(p.join(logs, 'daravel-2026-10-27.log'))
          .writeAsStringSync('${jsonLine(1)}\n');
      File(p.join(logs, 'daravel-2026-10-28.log')).writeAsStringSync(
        '${jsonLine(1)}\n${jsonLine(2, level: 'error', context: {'password': 'p', 'id': 7})}\n',
      );
      final (status, headers, html) = await get('/log-viewer');
      expect(status, 200);
      expect(headers['content-type'], startsWith('text/html'));
      final nonce = RegExp("'nonce-([^']+)'")
          .firstMatch(headers['content-security-policy']!)![1];
      expect(html, contains('<script nonce="$nonce">'));
      expect(html, isNot(contains('http://')), reason: 'no external assets');

      final files = jsonDecode(
        (await get('/log-viewer/api/files')).$3,
      ) as Map<String, Object?>;
      expect((files['files']! as List).length, 2);
      expect(files['allow_delete'], false);

      final entries = jsonDecode(
        (await get(
          '/log-viewer/api/entries?file=daravel-2026-10-28.log&levels=error',
        )).$3,
      ) as Map<String, Object?>;
      final [entry] = entries['entries']! as List<Object?>;
      expect((entry! as Map)['context'], {'password': '********', 'id': 7});
      expect((await get('/log-viewer/api/entries?file=../../.env')).$1, 404);
      expect((await get('/log-viewer/api/entries?file=nope.log')).$1, 404);
    });

    test('a search looks at what the page shows', () async {
      app = await boot();
      File(p.join(logs, 'a.log')).writeAsStringSync(
        '${jsonLine(1, context: {'password': 'hunter2', 'user_id': 7, 'name': 'Zoë'})}\n'
        '${jsonEncode({'level': 'info', 'message': 'sent Authorization: Bearer abcdef to "h"', 'extra': 'req-9'})}\n'
        r'{"level":"info","message":"caf\u00e9 pgsql:\/\/app:s3cret@db","n":2}'
        '\n[2026-10-28 08:00:01] local.ERROR: token=qwerty failed\n#0 {main}\n'
        '{"level": "info", "message": {"order": 9, "token:zxcvb": 1}}\n'
        '{"level":"info","message":"GET https://x/cb?secret%3Dasdfg 200"}\n',
      );
      Future<int> hits(String search) async {
        final (status, _, body) = await get(
          '/log-viewer/api/entries?file=a.log'
          '&search=${Uri.encodeQueryComponent(search)}',
        );
        expect(status, 200);
        return ((jsonDecode(body) as Map)['entries'] as List).length;
      }

      for (final shown in [
        'message 1',
        '"user_id":7',
        '"user_id": 7',
        'ZOË',
        'Authorization: ****',
        'to "h"',
        'req-9',
        'café',
        'local.error: token=',
        '#0 {main}',
        '"level":"info","message":"sent',
        '{"order":9',
        'cb?secret=',
      ]) {
        expect(await hits(shown), 1, reason: shown);
      }
      expect(await hits('********'), 5);
      for (final masked in [
        'hunter2',
        'hun',
        'Bearer',
        'abcdef',
        's3cret',
        'qwerty',
        'zxcvb',
        'asdfg',
      ]) {
        expect(await hits(masked), 0, reason: masked);
      }
    });

    test('a live search looks at what the page shows', () async {
      app = await boot();
      File(p.join(logs, 'a.log')).writeAsStringSync(
        '${jsonLine(1, context: {'password': 'needle'})}\n'
        '${jsonLine(2, context: {'note': 'needle'})}\n',
      );
      final response = await app.handle(
        Request.fake(
          path: '/log-viewer/api/tail?file=a.log&from=0&search=needle',
        ),
      );
      final data = await (response.body as StreamBody).stream
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .firstWhere((line) => line.startsWith('data: '));
      expect(data, contains('message 2'));
    });

    test('a download of a file that is written to is what it was when it '
        'began', () async {
      app = await boot();
      final before = '${jsonLine(1)}\n';
      final file = File(p.join(logs, 'a.log'))..writeAsStringSync(before);
      final response = await app.handle(
        Request.fake(path: '/log-viewer/api/download?file=a.log'),
      );
      file.writeAsStringSync('${jsonLine(2)}\n', mode: FileMode.append);
      expect(await response.bodyText(), before);
      expect((response.body as StreamBody).contentLength, before.length);
    });

    test('a download is the file that was there, also when another takes its '
        'place before it is sent', () async {
      app = await boot();
      final before = '${jsonLine(1)}\n';
      final file = File(p.join(logs, 'a.log'))..writeAsStringSync(before);
      final response = await app.handle(
        Request.fake(path: '/log-viewer/api/download?file=a.log'),
      );
      try {
        file
          ..renameSync(p.join(logs, 'a.log.1'))
          ..writeAsStringSync('${jsonLine(2)}\n${jsonLine(3)}\n');
      } on FileSystemException {
        // Windows does not move a file that is open.
      }
      expect(await response.bodyText(), before);
      // Its file is closed again, and after a HEAD, too.
      final head = await app.handle(
        Request.fake(
          method: 'HEAD',
          path: '/log-viewer/api/download?file=a.log',
        ),
      );
      expect(head.status, 200);
      expect(head.contentLengthOverride, file.lengthSync());
      file.renameSync(p.join(logs, 'a.log.2'));
    });

    test('a download that nobody reads leaves no file open', () async {
      app = await boot(middleware: [_Instead()]);
      final file = File(p.join(logs, 'a.log'))
        ..writeAsStringSync('${jsonLine(1)}\n');
      final started = Completer<ServerEngine>();
      final serving = app.serve(
        options: const ServeOptions(
          host: '127.0.0.1',
          port: 0,
          handleSignals: false,
        ),
        onStarted: started.complete,
      );
      final engine = await started.future;
      final client = HttpClient();
      final answer = await (await client.get(
        '127.0.0.1',
        engine.port!,
        '/log-viewer/api/download?file=a.log',
      )).close();
      expect(await utf8.decodeStream(answer), 'instead');
      client.close(force: true);

      // Windows does not move a file that is open; Linux lists it.
      bool open() {
        if (Platform.isLinux) {
          return Directory('/proc/self/fd')
              .listSync(followLinks: false)
              .any((link) {
                try {
                  return Link(link.path).targetSync() ==
                      file.resolveSymbolicLinksSync();
                } on FileSystemException {
                  return false;
                }
              });
        }
        try {
          file.renameSync('${file.path}.1');
          return false;
        } on FileSystemException {
          return true;
        }
      }

      final deadline = DateTime.now().add(const Duration(seconds: 3));
      var left = open();
      while (left && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
        left = open();
      }
      expect(left, isFalse);
      await app.shutdown();
      await serving;
    });

    test('the live tail goes on after the last event the browser '
        'had', () async {
      app = await boot();
      final first = '${jsonLine(1)}\n';
      File(p.join(logs, 'a.log'))
          .writeAsStringSync('$first${jsonLine(2)}\n${jsonLine(3)}\n');
      Future<String> firstEvent(Map<String, String> headers) async {
        final response = await app.handle(
          Request.fake(
            path: '/log-viewer/api/tail?file=a.log&from=0',
            headers: headers,
          ),
        );
        return (response.body as StreamBody).stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .firstWhere((line) => line.startsWith('data: '))
            .timeout(const Duration(seconds: 5));
      }

      expect(await firstEvent({}), contains('message 1'));
      // An EventSource opens the same URL again, with this header.
      expect(
        await firstEvent({'Last-Event-ID': '${first.length}'}),
        contains('message 2'),
      );
    });

    test(
      'files that vanish while they are listed or read are no error',
      () async {
        app = await boot(env: {'LOG_LEVEL': 'critical'});
        File(p.join(logs, 'stays.log')).writeAsStringSync('${jsonLine(1)}\n');
        final ended = ReceivePort();
        await Isolate.spawn(
          _churn,
          p.join(logs, 'churn.log'),
          onExit: ended.sendPort,
        );
        addTearDown(() async {
          File(p.join(logs, 'churn.log.stop')).createSync();
          await ended.first;
        });
        final answers = <int>{};
        final watch = Stopwatch()..start();
        while (watch.elapsed < const Duration(seconds: 2)) {
          final (listed, _, body) = await get('/log-viewer/api/files');
          expect(listed, 200, reason: body);
          expect(body, contains('stays.log'));
          for (final route in ['entries', 'tail', 'download']) {
            final response = await app.handle(
              Request.fake(path: '/log-viewer/api/$route?file=churn.log'),
            );
            answers.add(response.status);
            if (route == 'download') {
              await response.bodyText();
            }
          }
        }
        expect(answers.difference({200, 404}), isEmpty);
      },
      // Windows refuses a file while another opens or deletes it (32, 5): that
      // is a 500, and not what is meant here.
      testOn: '!windows',
    );

    test('the page: Live goes on where its first page ended', () async {
      app = await boot();
      final (_, _, page) = await get('/log-viewer');
      // Older pages leave it, and each event moves it on.
      expect(page, contains('if (before == null) state.size = data.size;'));
      expect(page, contains('from: state.size, levels:'));
      // Read only, not run: an answer for an earlier choice (file, filter)
      // is thrown away, an error too, and the tail of that choice is closed
      // before the next page is asked for.
      String body(String name) {
        final start = page.indexOf('async function $name() {');
        return page.substring(start, page.indexOf('\n}\n', start));
      }

      expect(
        body('page'),
        stringContainsInOrder([
          'const asked = ++state.asked;',
          "await api('/api/entries?'",
          'if (asked !== state.asked) return false;',
          "byId('list')",
          'catch (e) {',
          'if (asked !== state.asked) return false;',
          'status(e.message);',
        ]),
      );
      expect(
        body('reload'),
        stringContainsInOrder([
          'state.source?.close(); state.source = null;',
          'state.loading = true;',
          'if (!await page()) return;',
          'state.loading = false;',
          'setLive(true)',
        ]),
      );
      // Turned on while the first page is on its way, it waits for that: its
      // end is where the tail begins.
      expect(
        page.substring(page.indexOf('function setLive(on) {')),
        stringContainsInOrder([
          "setAttribute('aria-pressed', String(on));",
          'if (!on || !state.file || state.loading) return;',
          'new EventSource(',
        ]),
      );
      expect(
        page,
        contains('state.size = Number(e.lastEventId) || state.size;'),
      );
    });

    test('downloads, deletes, the live tail', () async {
      app = await boot(env: {'LOG_VIEWER_ALLOW_DELETE': 'true'});
      final file = File(p.join(logs, 'daravel-2026-10-28.log'))
        ..writeAsStringSync('${jsonLine(1)}\n');
      final (status, headers, body) = await get(
        '/log-viewer/api/download?file=daravel-2026-10-28.log',
      );
      expect(status, 200);
      expect(
        headers['content-disposition'],
        contains('daravel-2026-10-28.log'),
      );
      expect(body, contains('message 1'));

      final response = await app.handle(
        Request.fake(
          path: '/log-viewer/api/tail?file=daravel-2026-10-28.log&levels=error',
        ),
      );
      expect(response.headers.first('content-type'), 'text/event-stream');
      final lines = StreamIterator(
        (response.body as StreamBody).stream
            .transform(utf8.decoder)
            .transform(const LineSplitter()),
      );
      file.writeAsStringSync(
        '${jsonLine(2)}\n${jsonLine(3, level: 'error')}\n',
        mode: FileMode.append,
      );
      var event = '';
      while (await lines.moveNext()) {
        if (lines.current.startsWith('data: ')) {
          event = lines.current;
          break;
        }
      }
      await lines.cancel();
      expect(event, contains('message 3'));

      expect(
        (await get(
          '/log-viewer/api/files?file=daravel-2026-10-28.log',
          method: 'DELETE',
        )).$1,
        204,
      );
      expect(file.existsSync(), isFalse);
    });

    test('a delete without a file name deletes nothing', () async {
      app = await boot(env: {'LOG_VIEWER_ALLOW_DELETE': 'true'});
      final file = File(p.join(logs, 'daravel-2026-10-28.log'))
        ..writeAsStringSync('${jsonLine(1)}\n');
      for (final query in ['', '?file=', '?name=old.log']) {
        final (status, _, _) = await get(
          '/log-viewer/api/files$query',
          method: 'DELETE',
        );
        expect(status, 404, reason: query);
        expect(file.existsSync(), isTrue, reason: query);
      }
    });

    test(
      'the page sends the CSRF token of the session with a delete',
      () async {
        app = await boot(env: {'LOG_VIEWER_ALLOW_DELETE': 'true'});
        final (_, _, page) = await get('/log-viewer');
        expect(page, contains("{method: 'DELETE', headers: xsrf()}"));
        expect(page, contains("{'X-XSRF-TOKEN': decodeURIComponent(m[1])}"));
      },
    );

    test('closed outside local, every route, middleware or not; the '
        'options still apply once allowed', () async {
      LogViewer.auth(null);
      for (final middleware in [
        <Object>[],
        <Object>['allow'],
      ]) {
        app = await boot(
          env: {
            'APP_ENV': 'production',
            'APP_KEY':
                'base64:${base64Encode(List.generate(32, (i) => i + 7))}',
            'LOG_VIEWER_ALLOW_DELETE': 'true',
          },
          middleware: middleware,
        );
        final file = File(p.join(logs, 'app.log'))
          ..writeAsStringSync('${jsonLine(1)}\n');
        final routes = [
          for (final route in app.router.routes)
            if (route.path.startsWith('/log-viewer'))
              (route.methods.first, route.path),
        ];
        expect(routes, hasLength(6));
        for (final (method, path) in routes) {
          final query = path.endsWith('/log-viewer') ? '' : '?file=app.log';
          expect(
            (await get('$path$query', method: method)).$1,
            403,
            reason: '$middleware $method $path',
          );
        }
        expect(file.existsSync(), isTrue);
        await app.shutdown();
      }
      LogViewer.auth((_) => true);
      app = await boot(
        env: {
          'APP_ENV': 'production',
          'APP_KEY': 'base64:${base64Encode(List.generate(32, (i) => i + 7))}',
          'LOG_VIEWER_ALLOW_DOWNLOAD': 'false',
        },
        middleware: ['allow'],
      );
      File(p.join(logs, 'daravel-2026-10-28.log'))
          .writeAsStringSync('${jsonLine(1)}\n');
      expect((await get('/log-viewer')).$1, 200);
      expect((await get('/log-viewer/api/download')).$1, 403);
      expect(
        (await get(
          '/log-viewer/api/files?file=daravel-2026-10-28.log',
          method: 'DELETE',
        )).$1,
        403,
      );
      await app.shutdown();
      app = await boot(env: {'LOG_VIEWER_ENABLED': 'false'});
      expect((await get('/log-viewer')).$1, 404);
    });
  });
}

final class _Allow implements Middleware {
  @override
  Future<Response> handle(Request request, Next next) => next(request);
}

/// [file], which is gone as it is opened while [armed], with [next] in its
/// place right after, or already then, so that it [opens].
final class _Rotating implements File {
  _Rotating(this.file, this.next, {this.opens = false});

  final bool opens;

  final File file;
  final String next;
  bool armed = false;
  int opened = 0;

  @override
  Future<int> length() => file.length();

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    opened++;
    if (!armed) {
      return file.open(mode: mode);
    }
    armed = false;
    file.writeAsStringSync(next);
    if (opens) {
      return file.open(mode: mode);
    }
    throw PathNotFoundException(file.path, const OSError('No such file', 2));
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Answers something else than the route did.
final class _Instead implements Middleware {
  @override
  Future<Response> handle(Request request, Next next) async {
    await next(request);
    return Response.text('instead');
  }
}

/// Writes the log file at [path] and deletes it, over and over, until there
/// is a file beside it that ends in `.stop`: killed, it could leave the log
/// open.
void _churn(String path) {
  final file = File(path);
  final stop = File('$path.stop');
  while (!stop.existsSync()) {
    try {
      file
        ..writeAsStringSync('${jsonLine(2)}\n')
        ..deleteSync();
    } on FileSystemException {
      // Open in the other isolate (Windows).
    }
  }
}

/// A file that counts the bytes read from it. It is only opened and read:
/// what else is asked of it fails.
final class _CountedFile implements File {
  _CountedFile(this._file);

  final File _file;
  int bytesRead = 0;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      _CountedAccess(await _file.open(mode: mode), this);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _CountedAccess implements RandomAccessFile {
  _CountedAccess(this._access, this._counted);

  final RandomAccessFile _access;
  final _CountedFile _counted;

  @override
  Future<int> length() => _access.length();

  @override
  Future<RandomAccessFile> setPosition(int position) async {
    await _access.setPosition(position);
    return this;
  }

  @override
  Future<Uint8List> read(int count) async {
    final bytes = await _access.read(count);
    _counted.bytesRead += bytes.length;
    return bytes;
  }

  @override
  Future<void> close() => _access.close();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
