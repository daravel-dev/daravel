import 'package:test/test.dart';

import '../chaos/judge.dart';

const Terms terms = Terms(
  startBalance: 100,
  cacheTtl: 3000,
  timeout: 12000,
  redisForgets: false,
  uniqueKey: false,
  reservedFor: 10000,
);

Attempt transfer(
  String key,
  int begin, {
  int? status = 201,
  int? id,
  Map<int, int> versions = const {},
  Moved? asked,
  String? error,
}) => Attempt(
  op: 'transfer',
  key: key,
  begin: begin,
  end: begin + 10,
  took: 10,
  status: status,
  id: id,
  versions: versions,
  asked: asked,
  error: error,
);

Attempt order(String key, int begin, {int? status = 201, int? id}) => Attempt(
  op: 'order',
  key: key,
  begin: begin,
  end: begin + 10,
  took: 10,
  status: status,
  id: id,
);

Attempt read(int begin, int version, {int? balance}) => Attempt(
  op: 'account',
  account: 1,
  begin: begin,
  end: begin + 10,
  took: 10,
  status: 200,
  version: version,
  balance: balance,
);

TransferRow moved(int id, String key) =>
    (id: id, key: key, source: 1, target: 2, amount: 5);

/// A run of one transfer and one order, each as it should be, but for what a
/// test puts in its place.
List<String> judged({
  List<Attempt>? history,
  List<Act> acts = const [],
  Map<int, (int, int)> balances = const {1: (95, 2), 2: (105, 2)},
  List<TransferRow>? transfers,
  List<OrderRow> orders = const [(id: 1, key: 'o')],
  List<JobRow> bookings = const [(order: 1, at: 1100)],
  List<JobRow> runs = const [(order: 1, at: 1050)],
  List<JobRow> mails = const [(order: 1, at: 1100)],
  List<int> minutes = const [],
  List<String> failed = const [],
  Terms by = terms,
}) => [
  for (final finding in judge(
    history ??
        [
          transfer('t', 1000, id: 1, versions: {1: 2, 2: 2}),
          order('o', 1000, id: 1),
        ],
    acts,
    Tables(
      balances: balances,
      transfers: transfers ?? [moved(1, 't')],
      orders: orders,
      bookings: bookings,
      runs: runs,
      mails: mails,
      minutes: minutes,
      failed: failed,
    ),
    by,
  ))
    '${finding.because == null ? 'no' : 'may'}: ${finding.rule}',
];

void main() {
  test('a run in which all is true has no finding', () {
    expect(judged(), isEmpty);
  });

  test('a transfer that was told and is not there', () {
    expect(judged(transfers: [], balances: {1: (100, 1), 2: (100, 1)}), [
      'no: told transfers are there',
    ]);
  });

  test('a transfer twice for one key: a finding, unless a process ended with '
      'a request of that key unanswered', () {
    final twice = [moved(1, 't'), moved(2, 't')];
    const balances = {1: (90, 3), 2: (110, 3)};
    const kill = Act('worker-kill', 1005, 1005);
    final answered = [
      transfer('t', 1000, id: 1),
      transfer('t', 7000, id: 2),
      order('o', 1000, id: 1),
    ];
    final cut = [
      transfer('t', 1000, status: null),
      transfer('t', 7000, id: 2),
      order('o', 1000, id: 1),
    ];
    List<String> on(List<Attempt> history, List<Act> acts, [Terms? by]) =>
        judged(
          history: history,
          acts: acts,
          transfers: twice,
          balances: balances,
          by: by ?? terms,
        );
    expect(on(answered, [kill]), ['no: one transfer for a key']);
    expect(on(cut, []), ['no: one transfer for a key']);
    expect(on(cut, [kill]), ['may: one transfer for a key']);
    const gone = Act('supervisor-kill', 991, 991);
    expect(on(cut, [gone]), ['may: one transfer for a key']);
    const past = Act('supervisor-kill', -50, -50);
    expect(on(cut, [past]), ['no: one transfer for a key']);
    expect(
      on(
        cut,
        [kill],
        const Terms(
          startBalance: 100,
          cacheTtl: 3000,
          timeout: 12000,
          redisForgets: false,
          uniqueKey: true,
          reservedFor: 10000,
        ),
      ),
      ['no: one transfer for a key'],
    );
  });

  test('a transfer nobody sent, and a balance that no transfer explains', () {
    expect(
      judged(
        transfers: [moved(1, 't'), moved(2, 'x')],
        balances: {1: (90, 3), 2: (111, 3)},
      ),
      [
        'no: only sent transfers are there',
        'no: the balances are those of the transfers',
      ],
    );
  });

  test('an order without its booking, with two, and a booking of no order', () {
    expect(judged(bookings: []), ['no: one booking for an order']);
    expect(judged(bookings: [(order: 1, at: 1100), (order: 1, at: 1200)]), [
      'no: one booking for an order',
    ]);
    expect(judged(bookings: [(order: 1, at: 1100), (order: 9, at: 1200)]), [
      'no: no job without an order',
    ]);
  });

  test('a unique job that ran twice, without and with an act before it', () {
    const runs = [(order: 1, at: 1050), (order: 1, at: 1060)];
    expect(judged(runs: runs), ['no: a unique job runs once']);
    expect(judged(runs: runs, acts: const [Act('queue-kill', 1055, 1055)]), [
      'may: a unique job runs once',
    ]);
    expect(judged(runs: runs, acts: const [Act('queue-term', 1055, 1055)]), [
      'no: a unique job runs once',
    ]);
  });

  test('a transfer of another amount than was asked for, and a read of a '
      'balance that its version never had', () {
    List<String> on(Moved asked, int balance) => judged(
      history: [
        transfer('t', 1000, id: 1, versions: {1: 2, 2: 2}, asked: asked),
        order('o', 1000, id: 1),
        read(2000, 2, balance: balance),
      ],
    );
    const asked = (source: 1, target: 2, amount: 5);
    expect(on(asked, 95), isEmpty);
    expect(on((source: 1, target: 2, amount: 50), 95), [
      'no: a transfer is the one that was asked for',
    ]);
    expect(on(asked, 100), ['no: a read shows the balance of its version']);
  });

  test('an act excuses a second row only when it met a try of the key', () {
    List<String> on(Act act, {String? error}) => judged(
      history: [
        transfer('t', 1000, status: error == null ? 503 : null, error: error),
        transfer('t', 1300, id: 2),
        order('o', 1000, id: 1),
      ],
      acts: [act],
      transfers: [moved(1, 't'), moved(2, 't')],
      balances: {1: (90, 3), 2: (110, 3)},
    );
    const no = ['no: one transfer for a key'];
    const may = ['may: one transfer for a key'];
    expect(on(const Act('worker-kill', 1005, 1005)), may);
    expect(on(const Act('worker-kill', 1200, 1200)), no);
    expect(
      on(const Act('worker-kill', 1200, 1200), error: Attempt.left),
      may,
      reason: 'the server works on for a client that went away',
    );
    expect(on(const Act('worker-kill', 1005, 1005), error: 'refused'), no);
  });

  test('an act excuses a second run only when the first could lose its job '
      'by it', () {
    const runs = [(order: 1, at: 8050), (order: 1, at: 18100)];
    List<String> on(Act act) => judged(runs: runs, acts: [act]);
    const no = ['no: a unique job runs once'];
    expect(on(const Act('queue-kill', 8060, 8060)), [
      'may: a unique job runs once',
    ]);
    expect(on(const Act('queue-kill', 4000, 4000)), no);
    expect(on(const Act('pg-kill', 2000, 4000)), no);
    expect(on(const Act('queue-kill', 18080, 18080)), no);
  });

  test('an order that was told at once has its mail whatever was done, but '
      'for a Redis that forgets', () {
    const kill = [Act('redis-kill', 1005, 1500)];
    expect(judged(mails: [], acts: kill), ['no: a mail for an order']);
    expect(
      judged(
        mails: [],
        acts: kill,
        by: const Terms(
          startBalance: 100,
          cacheTtl: 3000,
          timeout: 12000,
          redisForgets: true,
          uniqueKey: false,
          reservedFor: 10000,
        ),
      ),
      ['may: a mail for an order'],
    );
  });

  test('a read that is older than the cache may be', () {
    List<String> at(int begin) => judged(
      history: [
        transfer('t', 1000, id: 1, versions: {1: 2, 2: 2}),
        order('o', 1000, id: 1),
        read(begin, 1),
      ],
    );
    expect(at(1005), isEmpty, reason: 'it began before the write was told');
    expect(at(2000), ['may: a read shows what was told']);
    expect(at(5500), ['no: a read is not older than the cache may be']);
    final often = [
      transfer('t', 1000, id: 1, versions: {1: 2, 2: 2}),
      order('o', 1000, id: 1),
      for (var i = 0; i < 5; i++) read(2000 + i, 1),
    ];
    expect(judged(history: often), [
      'no: a read shows what was told',
      'may: a read shows what was told',
    ]);
  });

  test('two rows for a minute, and a minute without one', () {
    final history = [
      transfer('t', 1000, id: 1, versions: {1: 2, 2: 2}),
      order('o', 1000, id: 1),
      read(250000, 2),
    ];
    expect(judged(history: history, minutes: [1, 2, 2, 3]), [
      'no: one row for a minute',
    ]);
    expect(judged(history: history, minutes: [1, 3]), [
      'no: a row for each minute',
    ]);
    expect(
      judged(
        history: history,
        minutes: [1, 3],
        acts: const [Act('pg-kill', 119000, 121000)],
      ),
      ['may: a row for each minute'],
    );
  });

  test('a failed job, and an answer after the timeout', () {
    expect(judged(failed: ['boom']), ['no: no failed job']);
    expect(
      judged(
        history: [
          transfer('t', 1000, id: 1),
          order('o', 1000, id: 1),
          const Attempt(op: 'up', begin: 0, end: 13000, took: 13000),
        ],
      ),
      ['no: answer in time'],
    );
  });

  test(
    'the log: a hundred lines that differ in their numbers, and a trace',
    () {
      final findings = judgeLog([
        for (var i = 0; i < 100; i++)
          (level: 'warning', text: 'try $i after ${i * 2}.5 ms', trace: false),
        for (var i = 0; i < 99; i++)
          (level: 'warning', text: 'other $i', trace: false),
        for (var i = 0; i < 200; i++)
          (level: 'info', text: 'GET /up $i', trace: false),
        (level: 'error', text: 'boom', trace: true),
        (level: 'error', text: 'Cannot connect to redis', trace: true),
        for (var i = 0; i < 60; i++)
          (
            level: 'error',
            text: 'refused RedisConnectionException: Connection closed.',
            trace: true,
          ),
      ]);
      expect(
        [
          for (final finding in findings)
            '${finding.because == null ? 'no' : 'may'}: ${finding.rule}',
        ],
        [
          'no: no line a hundred times',
          'no: no stack trace',
          'may: no stack trace',
          'no: no stack trace',
        ],
      );
    },
  );

  test('a stack trace is excused only when its line names the store', () {
    List<bool> excused(List<String> texts) => [
      for (final text in texts)
        judgeLog([(level: 'error', text: text, trace: true)]).single.because !=
            null,
    ];
    expect(
      excused(const [
        'Unhandled exception HttpException: Service Unavailable',
        'SocketException: Connection refused',
        'Connection lost',
      ]),
      [false, false, false],
    );
    expect(
      excused(const [
        'DatabaseUnreachableException: Connection refused (Connection: pgsql)',
        'Cannot connect to redis://127.0.0.1:1/0: Connection refused',
        'RedisUnavailableException: LOADING the dataset in memory',
        'FileSystemException: No space left on device, path = a.log',
      ]),
      [true, true, true, true],
    );
  });

  test('how long an act was noticed ends with the last bad or slow answer '
      'before the next act', () {
    final history = [
      transfer('a', 900, status: 500),
      transfer('b', 1200, status: null),
      transfer('c', 1700),
      transfer('d', 5100, status: null),
    ];
    const act = Act('worker-kill', 1000, 1000);
    expect(noticed(history, act, 5000), 210);
    expect(noticed([transfer('c', 1700)], act, 5000), isNull);
  });
}
