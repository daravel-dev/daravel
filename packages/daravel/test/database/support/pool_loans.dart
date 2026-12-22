import 'dart:async';

import 'package:daravel/daravel.dart';

/// One request for a pooled connection: a query outside a transaction, or
/// a whole transaction.
final class Loan {
  Loan._(this.id, this.borrower);

  /// The request's number, from 1, in the order the driver got them.
  final int id;

  /// Who asked: the name given to [LoanLedger.borrow].
  final String borrower;

  final Completer<void> _asked = Completer<void>();

  /// How often the driver said that this request got a connection, and
  /// whether the request ended after that. One each when all is well; none
  /// of either for a request that gave up its wait, and for every request
  /// of a ledger that is not [LoanLedger.observed].
  int lent = 0;
  int returned = 0;

  @override
  String toString() => '#$id $borrower (lent $lent, returned $returned)';
}

/// Which request holds the connection of a pool, by an id per loan. The
/// pool's own gauges cannot say it: `db_pool_waiting` is what is in flight
/// less what is lent, so a request that was given up but still stands in
/// the pool's queue shows nowhere.
///
/// It is told by the drivers themselves, through [ConnectionWaits], as the
/// limit of `HTTP_MAX_CONCURRENCY=auto` is, and by a [LedgerDriver] around
/// the driver, which sees when a request is over. It does not see into the
/// pool: a connection given back twice, or never, shows in what the pool
/// does for the next requests.
final class LoanLedger {
  /// With [observed] false the drivers have nobody to report a wait to, as
  /// in a queue worker or a command, and the ledger knows only which
  /// requests were made. `PostgresDriver` runs a query another way then
  /// (`Pool.execute`).
  LoanLedger({this.observed = true});

  /// Whether the drivers report to this ledger.
  final bool observed;

  static final Object _borrower = Object();

  /// Every request so far, in order.
  final List<Loan> loans = <Loan>[];

  /// What happened, in order: `asked A`, `lent A`, `returned A`.
  final List<String> events = <String>[];

  final Map<String, Completer<Loan>> _expected = <String, Completer<Loan>>{};

  /// Runs [body], whose requests for a connection are [borrower]'s.
  Future<T> borrow<T>(String borrower, Future<T> Function() body) =>
      runZoned(body, zoneValues: {_borrower: borrower});

  /// The first request of [borrower], once it stands in the pool's queue.
  Future<Loan> asked(String borrower) async {
    final loan = await _expecting(borrower).future;
    await loan._asked.future;
    return loan;
  }

  Completer<Loan> _expecting(String borrower) =>
      _expected[borrower] ??= Completer<Loan>();

  Future<T> _request<T>(Future<T> Function() run) async {
    final borrower = Zone.current[_borrower] as String? ?? 'nobody';
    final loan = Loan._(loans.length + 1, borrower);
    loans.add(loan);
    final expecting = _expecting(borrower);
    if (!expecting.isCompleted) {
      expecting.complete(loan);
    }
    try {
      if (!observed) {
        final result = run();
        // Asked in the turn that made the request, as below.
        loan._asked.complete();
        return await result;
      }
      return await ConnectionWaits.run(_LoanWaits(this, loan), run);
    } finally {
      // Both drivers complete a request only once its connection is back
      // in the pool.
      if (loan.lent > loan.returned) {
        loan.returned++;
        events.add('returned $borrower');
      }
    }
  }
}

/// Tells one [Loan] what the driver reports of its request.
final class _LoanWaits implements ConnectionWaits {
  _LoanWaits(this._ledger, this._loan);

  final LoanLedger _ledger;
  final Loan _loan;

  @override
  void Function({required bool connected}) begin(Object pool, int connections) {
    _ledger.events.add('asked ${_loan.borrower}');
    if (!_loan._asked.isCompleted) {
      // The driver asks its pool in this same turn of the event loop, so
      // whoever waits for this finds the request in the pool's queue.
      _loan._asked.complete();
    }
    return ({required connected}) {
      if (!connected) {
        return;
      }
      _loan.lent++;
      _ledger.events.add('lent ${_loan.borrower}');
    };
  }
}

/// A real driver whose requests for a connection are written in a
/// [LoanLedger]. A ledger that is [LoanLedger.observed] makes the driver
/// report its waits, as under `HTTP_MAX_CONCURRENCY=auto`; one that is not
/// leaves the driver on the path it takes with no observer.
final class LedgerDriver implements DatabaseDriver {
  LedgerDriver(this._inner, this._ledger);

  final DatabaseDriver _inner;
  final LoanLedger _ledger;

  @override
  SqlDialect get dialect => _inner.dialect;
  @override
  String get name => _inner.name;
  @override
  bool get isConnected => _inner.isConnected;
  @override
  Future<void> connect() => _inner.connect();
  @override
  Future<void> close() => _inner.close();
  @override
  Future<List<Map<String, Object?>>> select(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _ledger._request(() => _inner.select(sql, bindings));
  @override
  Future<int> execute(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _ledger._request(() => _inner.execute(sql, bindings));
  @override
  Future<Object?> insertGetId(
    String sql, [
    List<Object?> bindings = const <Object?>[],
  ]) => _ledger._request(() => _inner.insertGetId(sql, bindings));
  @override
  Future<T> transaction<T>(Future<T> Function(QueryExecutor tx) body) =>
      _ledger._request(() => _inner.transaction(body));
}

/// Opens a [DatabaseManager] on a real server with a pool of one
/// connection, whose driver is a [LedgerDriver] on [ledger]; without one,
/// an ordinary manager that sees the same database from outside that pool.
typedef LedgerOpener = DatabaseManager Function([LoanLedger? ledger]);

/// A [LedgerOpener] for [connection] and its driver [factory]. The pool of
/// the ledger's manager has one connection.
LedgerOpener ledgerOpener(
  String name,
  ConnectionConfig Function(int pool) connection,
  DatabaseDriverFactory factory,
) =>
    ([ledger]) => DatabaseManager(
      DatabaseConfig(
        defaultConnection: name,
        connections: {name: connection(ledger == null ? 2 : 1)},
      ),
      drivers: {
        name: ledger == null
            ? factory
            : (name, config) => LedgerDriver(factory(name, config), ledger),
      },
    );
