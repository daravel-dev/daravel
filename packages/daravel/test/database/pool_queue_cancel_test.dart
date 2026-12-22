@Tags(['integration', 'resilience'])
library;

import 'dart:async';
import 'dart:io';

import 'package:daravel/daravel.dart';
import 'package:test/test.dart';

import 'support/pool_loans.dart';
import 'support/test_databases.dart';

/// #993: requests that queue for the only connection of a pool, on
/// PostgreSQL. Runs only when `DARAVEL_TEST_PG` is set;
/// `daravel_mysql/test/pool_queue_cancel_test.dart` runs the same suite on
/// MySQL and MariaDB.
void main() {
  final url = Platform.environment['DARAVEL_TEST_PG'];
  if (url == null || url.isEmpty) {
    test('pool queue (skipped: DARAVEL_TEST_PG not set)', () {}, skip: true);
    return;
  }
  poolQueueTests(
    ledgerOpener(
      'pgsql',
      (pool) => postgresFromUrl(url, pool: pool).config.connections['pgsql']!,
      PostgresDriver.fromConfig,
    ),
  );
}

/// Why the cancelled cases do not run: no acquisition path reads the token.
const String _notYet =
    '#157: a request that queues for a connection does not see its '
    'CancellationToken (for a query, the check is in #845)';

/// B's error: the cancellation, or a query's [QueryException] around it.
final Matcher _cancelled = predicate<Object?>(
  (error) => switch (error) {
    QueryException(:final previous) => previous is OperationCancelledException,
    _ => error is OperationCancelledException,
  },
  'an OperationCancelledException, or a QueryException caused by one',
);

/// How B, C and the later requests use the connection.
enum _Work {
  query('an ordinary query'),
  transaction('a transaction');

  const _Work(this.label);

  final String label;
}

/// The queue of a pool of one connection: A holds it, B queues, then C.
void poolQueueTests(LedgerOpener open) {
  const table = 'pool_queue_writes';

  late LoanLedger ledger;
  late DatabaseManager db;
  late DatabaseManager outside;

  setUp(() async {
    ledger = LoanLedger();
    db = open(ledger);
    outside = open();
    final schema = await freshSchema(outside, const [table]);
    await schema.create(table, (table) {
      table.id();
      table.string('borrower');
    });
  });
  tearDown(() async {
    await db.closeAll();
    final schema = SchemaBuilder(await outside.executor());
    await schema.dropIfExists(table);
    await outside.closeAll();
  });

  /// Who wrote, in order, as another connection sees it.
  Future<List<Object?>> writers() async => [
    for (final row in await outside.table(table).orderBy('id').get())
      row['borrower'],
  ];

  Future<void> insert(String borrower) =>
      db.table(table).insert({'borrower': borrower});

  Future<void> work(_Work kind, String borrower) => ledger.borrow(
    borrower,
    () => switch (kind) {
      _Work.query => insert(borrower),
      _Work.transaction => db.transaction(() => insert(borrower)),
    },
  );

  /// [borrower] takes the connection and keeps it until the function
  /// returned is called, which completes once it is given back.
  Future<Future<void> Function()> hold(String borrower) async {
    final release = Completer<void>();
    final held = ledger.borrow(
      borrower,
      () => db.transaction(() async {
        await insert(borrower);
        await release.future;
      }),
    );
    // Also when it fails before it has the connection.
    await Future.any([ledger.lent(borrower), held]);
    return () {
      release.complete();
      return held;
    };
  }

  /// After the queue: the pool still lends, and one connection at a time. A
  /// connection given back twice would serve both at once.
  Future<void> expectPoolWhole() async {
    final release = await hold('D');
    final after = work(_Work.query, 'E');
    final loan = await ledger.asked('E');
    await pumpEventQueue();
    expect(loan.lent, 0, reason: 'D holds the only connection');
    await release();
    await after;
  }

  void expectOneLoanEach(List<String> borrowers) {
    expect(
      [for (final loan in ledger.loans) loan.borrower],
      borrowers,
      reason: 'one request each',
    );
    for (final loan in ledger.loans) {
      expect((loan.lent, loan.returned), (1, 1), reason: '$loan');
    }
  }

  for (final kind in _Work.values) {
    group(kind.label, () {
      test('B and C wait for A, and are served once each, in order', () async {
        final release = await hold('A');
        final b = work(kind, 'B');
        final loanB = await ledger.asked('B');
        final c = work(kind, 'C');
        final loanC = await ledger.asked('C');
        await pumpEventQueue();
        expect((loanB.lent, loanC.lent), (0, 0), reason: 'A holds it');

        await release();
        await Future.wait([b, c]);
        await expectPoolWhole();

        expect(await writers(), ['A', 'B', 'C', 'D', 'E']);
        expectOneLoanEach(['A', 'B', 'C', 'D', 'E']);
        expect(
          [
            for (final event in ledger.events)
              if (event.startsWith('lent')) event,
          ],
          ['lent A', 'lent B', 'lent C', 'lent D', 'lent E'],
        );
      });

      test('B cancelled while it waits never has the connection, and C is '
          'served once', () async {
        final release = await hold('A');
        final token = CancellationToken();
        final b = token.run(() => work(kind, 'B'));
        // Listened to at once: B may give up before A releases.
        final outcomeB = b.then<Object?>(
          (_) => 'completed',
          onError: (Object error) => error,
        );
        final loanB = await ledger.asked('B');
        final c = work(kind, 'C');
        final loanC = await ledger.asked('C');

        token.cancel('the caller is gone');
        await pumpEventQueue();
        expect((loanB.lent, loanC.lent), (0, 0), reason: 'A holds it');

        await release();
        await c;
        expect(await outcomeB, _cancelled);
        await expectPoolWhole();

        expect(await writers(), ['A', 'C', 'D', 'E']);
        // Not even a BEGIN: B is never given the connection.
        expect((loanB.lent, loanB.returned), (0, 0), reason: '$loanB');
        ledger.loans.remove(loanB);
        expectOneLoanEach(['A', 'C', 'D', 'E']);
      }, skip: _notYet);
    });
  }
}
