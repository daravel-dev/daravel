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
  transaction('a transaction'),

  /// The path of a queue worker or a command, where nothing listens to
  /// queries and no handler limit or metric counts the waits.
  unobserved('an ordinary query whose wait nobody observes', observed: false);

  const _Work(this.label, {this.observed = true});

  final String label;

  /// [LoanLedger.observed].
  final bool observed;
}

/// The queue of a pool of one connection: A holds it, B queues, then C.
void poolQueueTests(LedgerOpener open) {
  const table = 'pool_queue_writes';

  late LoanLedger ledger;
  late DatabaseManager db;
  late DatabaseManager outside;

  /// What a test that fails half way leaves behind: the connection held,
  /// and requests in the queue.
  final holds = <void Function()>[];
  final requests = <Future<void>>[];

  Future<void> prepare(_Work kind) async {
    ledger = LoanLedger(observed: kind.observed);
    db = open(ledger);
    outside = open();
    final schema = await freshSchema(outside, const [table]);
    await schema.create(table, (table) {
      table.id();
      table.string('borrower');
    });
  }

  tearDown(() async {
    // Let go first, or the pool's close would wait for it, and the table
    // would stay locked.
    for (final letGo in holds) {
      letGo();
    }
    await Future.wait(requests);
    holds.clear();
    requests.clear();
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

  /// Runs [body] as [borrower]; the teardown waits for its end.
  Future<void> borrow(String borrower, Future<void> Function() body) {
    final request = ledger.borrow(borrower, body);
    requests.add(request.then<void>((_) {}, onError: (Object _) {}));
    return request;
  }

  Future<void> work(_Work kind, String borrower) => borrow(
    borrower,
    () => switch (kind) {
      _Work.query || _Work.unobserved => insert(borrower),
      _Work.transaction => db.transaction(() => insert(borrower)),
    },
  );

  /// [borrower] takes the connection and keeps it until the function
  /// returned is called, which completes once it is given back.
  Future<Future<void> Function()> hold(String borrower) async {
    final has = Completer<void>();
    final release = Completer<void>();
    final held = borrow(
      borrower,
      () => db.transaction(() async {
        await insert(borrower);
        has.complete();
        await release.future;
      }),
    );
    void letGo() {
      if (!release.isCompleted) {
        release.complete();
      }
    }

    holds.add(letGo);
    // Also when it fails before it has the connection.
    await Future.any([has.future, held]);
    return () {
      letGo();
      return held;
    };
  }

  /// None of [requests] ends or is lent a connection while [holder] has the
  /// only one. Watched for a while: a pool that opened a connection too
  /// many would need a few milliseconds for it.
  Future<void> expectWaiting(
    Map<Loan, Future<void>> requests, {
    required String holder,
  }) async {
    final ended = <Loan>{};
    for (final MapEntry(key: loan, value: request) in requests.entries) {
      unawaited(
        request.then<void>(
          (_) => ended.add(loan),
          onError: (Object _) => ended.add(loan),
        ),
      );
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
    for (final loan in requests.keys) {
      expect(
        (loan.lent, ended.contains(loan)),
        (0, false),
        reason: '$holder holds the only connection, and $loan waits',
      );
    }
  }

  /// After the queue: the pool still lends, and one connection at a time. A
  /// connection given back twice would serve both at once, and one never
  /// given back would serve neither.
  Future<void> expectPoolWhole() async {
    final release = await hold('D');
    final after = work(_Work.query, 'E');
    await expectWaiting({await ledger.asked('E'): after}, holder: 'D');
    await release();
    await after;
  }

  void expectOneLoanEach(List<String> borrowers) {
    expect(
      [for (final loan in ledger.loans) loan.borrower],
      borrowers,
      reason: 'one request each',
    );
    if (!ledger.observed) {
      return;
    }
    for (final loan in ledger.loans) {
      expect((loan.lent, loan.returned), (1, 1), reason: '$loan');
    }
  }

  for (final kind in _Work.values) {
    group(kind.label, () {
      setUp(() => prepare(kind));

      test('B and C wait for A, and are served once each, in order', () async {
        final release = await hold('A');
        final b = work(kind, 'B');
        final loanB = await ledger.asked('B');
        final c = work(kind, 'C');
        final loanC = await ledger.asked('C');
        await expectWaiting({loanB: b, loanC: c}, holder: 'A');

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
          [
            if (kind.observed) ...[
              'lent A',
              'lent B',
              'lent C',
              'lent D',
              'lent E',
            ],
          ],
        );
      });

      test('B cancelled while it waits fails at once, never has the '
          'connection, and C is served once', () async {
        final release = await hold('A');
        final token = CancellationToken();
        final b = token.run(() => work(kind, 'B'));
        final outcomeB = b.then<Object?>(
          (_) => 'completed',
          onError: (Object error) => error,
        );
        final loanB = await ledger.asked('B');
        final c = work(kind, 'C');
        final loanC = await ledger.asked('C');

        token.cancel('the caller is gone');
        // Before A lets go: B waits no longer, rather than be refused once
        // its turn comes. Less than the time a wait may take
        // (DB_CONNECT_TIMEOUT, 10 seconds), which ends one too.
        expect(
          await outcomeB.timeout(
            const Duration(seconds: 3),
            onTimeout: () => 'still waiting behind A',
          ),
          _cancelled,
        );
        await expectWaiting({loanC: c}, holder: 'A');

        await release();
        await c;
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
