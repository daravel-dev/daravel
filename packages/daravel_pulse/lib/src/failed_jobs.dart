import 'dart:convert';
import 'dart:math' as math;

import 'package:daravel/daravel.dart';

/// What the dashboard's card of the failed jobs shows.
abstract final class FailedJobsCard {
  /// How many the card shows.
  static const int _shown = 5;

  /// The most that are counted, where the store can page.
  static const int _counted = 500;

  /// How many ids are read at once, with the payloads of their jobs.
  static const int _page = 50;

  /// Reads the failed jobs of [store] since [from].
  static Future<Map<String, Object?>> read(
    FailedJobProvider store, {
    required DateTime from,
  }) async {
    if (store is FailedJobPages) {
      return _paged(store as FailedJobPages, from);
    }
    final failed = _since(await store.all(), from);
    return _card(failed, failed.length);
  }

  /// Goes down from the newest id, a range at a time, to the first job before
  /// [from] or past [_counted] jobs. Only the jobs that the card shows and
  /// those around [from] are read; the ranges between are counted, and grow,
  /// as ids can be far apart. One that reaches too far is halved.
  ///
  /// Newest is by id, the order in which the failures were stored. Where that
  /// is not the order of their times (workers whose clocks differ), a job near
  /// [from] can be missed or be one too many, and the card can show others
  /// than those that failed last. Nor is it one snapshot: what is deleted
  /// meanwhile can still be counted, until the next load.
  static Future<Map<String, Object?>> _paged(
    FailedJobPages store,
    DateTime from,
  ) async {
    var newest = <FailedJob>[];
    var count = 0;
    var upTo = await store.lastId() ?? 0;
    var width = _page;
    var halving = false;
    while (upTo > 0 && count <= _counted) {
      final after = math.max(0, upTo - width);
      final shows = newest.length < _shown;
      var jobs = const <FailedJob>[];
      final bool tooFar;
      if (width <= _page) {
        jobs = await store.page(after: after, upTo: upTo, limit: _page);
        tooFar = false;
      } else if (shows) {
        final there = await _count(store, after, upTo, _page + 1);
        tooFar = there > _page;
        if (there > 0 && !tooFar) {
          jobs = await store.page(after: after, upTo: upTo, limit: _page);
        }
      } else {
        final lowest = await store.page(after: after, upTo: upTo, limit: 1);
        tooFar = lowest.isNotEmpty && _since(lowest, from).isEmpty;
        if (lowest.isNotEmpty && !tooFar) {
          count += await _count(store, after, upTo, _counted + 1 - count);
        }
      }
      final since = _since(jobs, from);
      count += since.length;
      newest = _newest([...newest, ...since.reversed]);
      if (since.length < jobs.length) {
        break;
      }
      if (!tooFar) {
        upTo = after;
      }
      // What made a range too full for the card is behind once it has its
      // jobs; [from] is not.
      halving = tooFar || (halving && (shows == newest.length < _shown));
      if (halving) {
        width = math.max(_page, width ~/ 2);
      } else {
        // Not past 64 bits.
        width = width > upTo ~/ 4 ? math.max(_page, upTo) : width * 4;
      }
    }
    return _card(newest, math.min(count, _counted), more: count > _counted);
  }

  /// How many jobs have an id above [after] and at most [upTo], [most] at the
  /// most: the database stops there. (A store of the application's own
  /// counts them all.)
  static Future<int> _count(
    FailedJobPages store,
    int after,
    int upTo,
    int most,
  ) {
    if (store is! DatabaseFailedJobProvider) {
      return store.countBetween(after: after, upTo: upTo);
    }
    QueryBuilder table() =>
        store.db.table(store.table, connection: store.connection);
    final first = table()
        .select(['id'])
        .where('id', '>', after)
        .where('id', '<=', upTo)
        .limit(most);
    return table().fromSub(first, 'first_jobs').count();
  }

  static List<FailedJob> _since(List<FailedJob> jobs, DateTime from) => [
    for (final job in jobs)
      if (job.failedAt.isAfter(from)) job,
  ];

  /// The card with the newest of [jobs], and [count] jobs in all.
  static Map<String, Object?> _card(
    List<FailedJob> jobs,
    int count, {
    bool more = false,
  }) => {
    'count': count,
    'more': more,
    'recent': [
      for (final job in _newest(jobs))
        {
          'job': _name(job.payload),
          'queue': job.queue,
          'failed_at': job.failedAt.millisecondsSinceEpoch,
          'exception': job.exception.split('\n').first,
        },
    ],
  };

  /// The newest of [jobs], which come with the highest id first: that order
  /// decides between those of the same second.
  static List<FailedJob> _newest(List<FailedJob> jobs) {
    final byTime = jobs.indexed.toList()
      ..sort((a, b) {
        final order = b.$2.failedAt.compareTo(a.$2.failedAt);
        return order != 0 ? order : a.$1.compareTo(b.$1);
      });
    return [for (final (_, job) in byTime.take(_shown)) job];
  }

  static String _name(String payload) {
    try {
      final decoded = jsonDecode(payload);
      if (decoded is Map<String, Object?>) {
        return '${decoded['displayName'] ?? decoded['job'] ?? '?'}';
      }
    } on FormatException {
      // Not JSON: fall through.
    }
    return '?';
  }
}
