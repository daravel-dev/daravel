import 'dart:math';

/// One request as its client saw it. The times are those of the day, in
/// milliseconds: the disturber, the clients and the application are on one
/// machine. [took] is measured by a clock that nobody sets.
final class Attempt {
  const Attempt({
    required this.op,
    required this.begin,
    required this.end,
    required this.took,
    this.key,
    this.account,
    this.status,
    this.error,
    this.id,
    this.versions = const {},
    this.version,
    this.replayed = false,
    this.undo = false,
  });

  /// `transfer`, `order`, `account` or `up`.
  final String op;
  final int begin, end, took;
  final String? key;
  final int? account;

  /// Null when nothing came; [error] says what happened instead.
  final int? status;
  final String? error;

  /// What a transfer or an order was told.
  final int? id;
  final Map<int, int> versions;

  /// Which version of the balance a read got.
  final int? version;
  final bool replayed, undo;

  bool get told => status == 201;

  /// Nothing, or an answer that says that the server could not serve.
  bool get bad => status == null || status! >= 500;

  /// The client went away by itself before the answer.
  static const String left = 'left';

  /// [bad], and not by the client's own doing.
  bool get failed => bad && error != left;

  Map<String, Object?> toJson() => {
    't': 'request',
    'op': op,
    'begin': begin,
    'end': end,
    'took': took,
    'key': ?key,
    'account': ?account,
    'status': ?status,
    'error': ?error,
    'id': ?id,
    if (versions.isNotEmpty)
      'versions': {for (final e in versions.entries) '${e.key}': e.value},
    'version': ?version,
    if (replayed) 'replayed': true,
    if (undo) 'undo': true,
  };
}

/// What the disturber did, from [begin] until it had undone it itself (a
/// server that was stopped runs again, a frozen one goes on).
final class Act {
  const Act(this.kind, this.begin, this.end, [this.detail = '']);

  final String kind, detail;
  final int begin, end;

  Map<String, Object?> toJson() => {
    't': 'act',
    'kind': kind,
    'begin': begin,
    'end': end,
    'detail': detail,
  };
}

typedef TransferRow = ({
  int id,
  String key,
  int source,
  int target,
  int amount,
});
typedef OrderRow = ({int id, String key});
typedef JobRow = ({int order, int at});

/// What was written down.
final class Tables {
  const Tables({
    required this.balances,
    required this.transfers,
    required this.orders,
    required this.bookings,
    required this.runs,
    required this.mails,
    required this.minutes,
    this.failed = const [],
    this.waiting = 0,
  });

  /// Balance and version by account.
  final Map<int, (int, int)> balances;
  final List<TransferRow> transfers;
  final List<OrderRow> orders;
  final List<JobRow> bookings, runs, mails;

  /// The minute of each row of the scheduled task.
  final List<int> minutes;

  /// The first line of the exception of each failed job.
  final List<String> failed;

  /// Jobs that were still in the queue at the end.
  final int waiting;
}

/// Something that is not as it was promised. With [because] it is what the
/// guide says can happen, and the sentence is named there.
final class Finding {
  const Finding(this.rule, this.text, [this.because]);

  final String rule, text;
  final String? because;

  @override
  String toString() =>
      '${because == null ? 'NO ' : 'may'} $rule: $text'
      '${because == null ? '' : ' [$because]'}';
}

/// What the run promised, and what the guide excepts.
final class Terms {
  const Terms({
    required this.startBalance,
    required this.cacheTtl,
    required this.timeout,
    required this.redisForgets,
    required this.uniqueKey,
    required this.reservedFor,
  });

  final int startBalance, cacheTtl, timeout;

  /// Redis keeps no file: a killed one comes back empty.
  final bool redisForgets;

  /// The key of a transfer is in a unique column, as the guide says for money.
  final bool uniqueKey;

  /// `QUEUE_RETRY_AFTER`.
  final int reservedFor;
}

const _once = 'routing.md "It is not exactly-once"';
const _push =
    'background.md "a process that dies between the commit and the '
    'push loses the job"';
const _again = 'background.md "runs each job at least once"';
const _stale = 'cached for that long, the forget of the write came first';

/// Kinds of acts that end processes which answer requests.
const Set<String> serverEnds = {
  'worker-kill',
  'supervisor-kill',
  'server-kill',
  'server-term',
  'swap',
};

/// Judges what the clients were told by what was written down.
List<Finding> judge(
  List<Attempt> history,
  List<Act> acts,
  Tables tables,
  Terms terms,
) => [
  ..._transfers(history, acts, tables, terms),
  ..._orders(history, acts, tables, terms),
  ..._reads(history, acts, terms),
  ..._minutes(history, acts, tables),
  for (final attempt in history)
    if (attempt.took > terms.timeout)
      Finding(
        'answer in time',
        '${attempt.op} ${attempt.key ?? attempt.account ?? ''} took '
            '${attempt.took} ms (${attempt.status ?? attempt.error})',
      ),
];

Act? _during(List<Act> acts, int from, int to, bool Function(Act) test) => acts
    .where((act) => act.begin <= to && act.end >= from && test(act))
    .firstOrNull;

Map<String, List<Attempt>> _byKey(List<Attempt> history, String op) {
  final keys = <String, List<Attempt>>{};
  for (final attempt in history) {
    if (attempt.op == op) {
      (keys[attempt.key!] ??= []).add(attempt);
    }
  }
  return keys;
}

/// Server processes without their supervisor take requests until they have
/// noticed, and are ended with them: an act reaches this far past its end.
const int _dying = 1000;

/// Why one key may have run twice: a process that ended with a request of it,
/// or a store that forgot or was away.
String? _twice(List<Attempt> tries, List<Act> acts, Terms terms) {
  final act = _during(
    acts,
    tries.first.begin - _dying,
    tries.last.end,
    (act) =>
        serverEnds.contains(act.kind) ||
        act.kind.startsWith('redis') ||
        act.kind.startsWith('pg'),
  );
  return act == null || !tries.any((attempt) => attempt.bad)
      ? null
      : '$_once; ${act.kind}';
}

Iterable<Finding> _transfers(
  List<Attempt> history,
  List<Act> acts,
  Tables tables,
  Terms terms,
) sync* {
  final sent = _byKey(history, 'transfer');
  final rows = {for (final row in tables.transfers) row.id: row};
  final perKey = <String, int>{};
  final balances = {
    for (final id in tables.balances.keys) id: (terms.startBalance, 1),
  };
  for (final row in tables.transfers) {
    perKey.update(row.key, (n) => n + 1, ifAbsent: () => 1);
    final (source, a) = balances[row.source]!;
    balances[row.source] = (source - row.amount, a + 1);
    final (target, b) = balances[row.target]!;
    balances[row.target] = (target + row.amount, b + 1);
  }
  for (final MapEntry(:key, value: tries) in sent.entries) {
    for (final attempt in tries.where((attempt) => attempt.told)) {
      if (rows[attempt.id]?.key != key) {
        yield Finding(
          'told transfers are there',
          '$key was told ${attempt.id}',
        );
      }
    }
  }
  for (final MapEntry(:key, value: count) in perKey.entries) {
    final tries = sent[key];
    if (tries == null) {
      yield Finding('only sent transfers are there', key);
    } else if (count > 1) {
      yield Finding(
        'one transfer for a key',
        '$key is there $count times',
        terms.uniqueKey ? null : _twice(tries, acts, terms),
      );
    }
  }
  for (final MapEntry(key: id, value: wanted) in balances.entries) {
    if (tables.balances[id] != wanted) {
      yield Finding(
        'the balances are those of the transfers',
        'account $id has ${tables.balances[id]}, not $wanted',
      );
    }
  }
}

Iterable<Finding> _orders(
  List<Attempt> history,
  List<Act> acts,
  Tables tables,
  Terms terms,
) sync* {
  final sent = _byKey(history, 'order');
  final rows = {for (final row in tables.orders) row.id: row};
  final perKey = <String, int>{};
  for (final row in tables.orders) {
    perKey.update(row.key, (n) => n + 1, ifAbsent: () => 1);
  }
  final told = <int>{};
  for (final MapEntry(:key, value: tries) in sent.entries) {
    for (final attempt in tries.where((attempt) => attempt.told)) {
      told.add(attempt.id!);
      if (rows[attempt.id]?.key != key) {
        yield Finding('told orders are there', '$key was told ${attempt.id}');
      }
    }
    if (tries.first.undo && perKey.containsKey(key)) {
      yield Finding('an undone order is not there', key);
    }
  }
  for (final MapEntry(:key, value: count) in perKey.entries) {
    final tries = sent[key];
    if (tries == null) {
      yield Finding('only sent orders are there', key);
    } else if (count > 1) {
      yield Finding(
        'one order for a key',
        '$key is there $count times',
        _twice(tries, acts, terms),
      );
    }
  }
  final bookings = _perOrder(tables.bookings);
  final runs = _perOrder(tables.runs);
  final mails = _perOrder(tables.mails);
  for (final (name, jobs) in [
    ('booking', bookings),
    ('run of a booking', runs),
    ('mail', mails),
  ]) {
    for (final order in jobs.keys.where((id) => !rows.containsKey(id))) {
      yield Finding('no job without an order', 'a $name of order $order');
    }
  }
  for (final row in tables.orders) {
    final tries = sent[row.key];
    if (tries == null) {
      continue;
    }
    final booked = bookings[row.id]?.length ?? 0;
    if (booked != 1) {
      yield Finding(
        'one booking for an order',
        'order ${row.id} (${row.key}) has $booked',
      );
    }
    final ran = runs[row.id];
    if (ran != null && ran.length > 1) {
      // A job that a dead worker had waits for the end of its reservation. One
      // that is asked to stop ends its job first: that is no reason.
      final act = _during(
        acts,
        min(tries.first.begin, ran[0]) - terms.reservedFor,
        ran[1],
        (act) =>
            act.kind == 'queue-kill' ||
            act.kind.startsWith('redis') ||
            act.kind.startsWith('pg'),
      );
      yield Finding(
        'a unique job runs once',
        'that of order ${row.id} ran ${ran.length} times, '
            '${ran[1] - ran[0]} ms apart',
        act == null ? null : '$_again; ${act.kind}',
      );
    }
    if (!mails.containsKey(row.id)) {
      final forgot = terms.redisForgets
          ? _during(
              acts,
              tries.first.begin,
              1 << 62,
              (act) => act.kind == 'redis-kill',
            )
          : null;
      final cut = told.contains(row.id) && !tries.any((a) => a.bad)
          ? null
          : _during(
              acts,
              tries.first.begin - _dying,
              tries.last.end,
              (_) => true,
            );
      yield Finding(
        'a mail for an order',
        'order ${row.id} (${row.key}) has none, '
            '${told.contains(row.id) ? 'and was told' : 'and was not told'}',
        forgot != null
            ? 'Redis without its file'
            : cut != null
            ? '$_push; ${cut.kind}'
            : null,
      );
    }
  }
  if (tables.waiting > 0) {
    yield Finding('the queue runs empty', '${tables.waiting} jobs wait');
  }
  for (final error in tables.failed) {
    yield Finding('no failed job', error);
  }
}

Map<int, List<int>> _perOrder(List<JobRow> rows) {
  final orders = <int, List<int>>{};
  for (final row in rows) {
    (orders[row.order] ??= []).add(row.at);
  }
  for (final times in orders.values) {
    times.sort();
  }
  return orders;
}

/// A read must show every write that was told before the read began.
Iterable<Finding> _reads(
  List<Attempt> history,
  List<Act> acts,
  Terms terms,
) sync* {
  // By account: when each version was told for the first time.
  final written = <int, Map<int, int>>{};
  for (final attempt in history.where((attempt) => attempt.told)) {
    for (final MapEntry(key: account, value: version)
        in attempt.versions.entries) {
      (written[account] ??= {}).update(
        version,
        (end) => min(end, attempt.end),
        ifAbsent: () => attempt.end,
      );
    }
  }
  var reads = 0, within = 0, without = 0;
  for (final read in history) {
    final version = read.version;
    if (version == null) {
      continue;
    }
    reads++;
    // The write that made this version the old one: the first told of those
    // after it.
    var since = 1 << 62;
    for (final MapEntry(key: newer, value: end)
        in (written[read.account] ?? const <int, int>{}).entries) {
      if (newer > version && end < since) {
        since = end;
      }
    }
    final age = read.begin - since;
    // A clock of the day that is set forward by half a second is one that the
    // laptops of this project have.
    if (age > terms.cacheTtl + 1000) {
      yield Finding(
        'a read is not older than the cache may be',
        'account ${read.account} was read at version $version, '
            '$age ms after a newer one was told',
      );
    } else if (age > 0) {
      within++;
      // The forget of the write may have failed, or its process have ended.
      if (_during(
            acts,
            read.begin - terms.cacheTtl - 1000,
            read.begin,
            (_) => true,
          ) ==
          null) {
        without++;
      }
    }
  }
  // A reader that stores what it read before the write is rare.
  if (without > 1 + reads / 100) {
    yield Finding(
      'a read shows what was told',
      '$without of $reads reads showed an older balance, and nothing was done',
    );
  }
  if (within > 0) {
    yield Finding(
      'a read shows what was told',
      '$within reads showed an older balance, for up to ${terms.cacheTtl} ms',
      _stale,
    );
  }
}

Iterable<Finding> _minutes(
  List<Attempt> history,
  List<Act> acts,
  Tables tables,
) sync* {
  final counts = <int, int>{};
  for (final minute in tables.minutes) {
    counts.update(minute, (n) => n + 1, ifAbsent: () => 1);
  }
  for (final MapEntry(key: minute, value: count) in counts.entries) {
    if (count > 1) {
      yield Finding('one row for a minute', 'minute $minute has $count');
    }
  }
  if (history.isEmpty) {
    return;
  }
  final first = history.map((a) => a.begin).reduce(min) ~/ 60000 + 1;
  final last = history.map((a) => a.end).reduce(max) ~/ 60000 - 1;
  for (var minute = first; minute <= last; minute++) {
    if (!counts.containsKey(minute)) {
      final begin = minute * 60000;
      final act = _during(
        acts,
        begin - 2000,
        begin + 5000,
        (act) => !serverEnds.contains(act.kind) && act.kind != 'log-full',
      );
      yield Finding(
        'a row for each minute',
        'minute $minute has none',
        act == null ? null : 'at its begin: ${act.kind}',
      );
    }
  }
}

/// The same line in the log again and again, and stack traces. Numbers, ids
/// and addresses make no other line. What is no warning (each request, each
/// dispatch of a unique job that waits already) may come as often as it likes.
List<Finding> judgeLog(
  Iterable<({String level, String text, bool trace})> log,
) {
  final counts = <String, int>{};
  final traces = <String, int>{};
  for (final (:level, :text, :trace) in log) {
    if (const {'debug', 'info', 'notice'}.contains(level)) {
      continue;
    }
    final shape = '$level ${logShape(text)}';
    counts.update(shape, (n) => n + 1, ifAbsent: () => 1);
    if (trace) {
      traces.update(shape, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  return [
    for (final MapEntry(key: shape, value: count) in counts.entries)
      if (count >= 100) Finding('no line a hundred times', '$count x $shape'),
    for (final MapEntry(key: shape, value: count) in traces.entries)
      Finding(
        'no stack trace',
        '$count x $shape',
        // One that says which store is away tells the operator what to do.
        count < 60 && _away.hasMatch(shape) ? 'it names what is away' : null,
      ),
  ];
}

final RegExp _away = RegExp(
  'Unreachable|Cannot connect to|Connection (failed|lost|refused|was lost)|'
  'connection was lost|RedisConnectionException|Service Unavailable|'
  'No space left',
);

/// [text] without what differs from one line to the next.
String logShape(String text) {
  final line = text
      .replaceAll(RegExp(r'\b[0-9a-f]{8,}[0-9a-f-]*\b'), 'X')
      .replaceAll(RegExp(r'\d+(\.\d+)*'), '#')
      .replaceAll(RegExp(r'\s+'), ' ');
  return line.length > 220 ? line.substring(0, 220) : line;
}

/// How long the clients noticed [act]: until the end of the last request that
/// failed or took longer than [slow] and ended before [next] began, which would
/// be the reason for the others. Null when none did.
int? noticed(List<Attempt> history, Act act, int next, {int slow = 500}) {
  int? last;
  for (final attempt in history) {
    if ((attempt.failed || attempt.took > slow) &&
        attempt.end >= act.begin &&
        attempt.end < next &&
        attempt.end > (last ?? 0)) {
      last = attempt.end;
    }
  }
  return last == null ? null : max(0, last - act.begin);
}
