import 'dart:isolate';

import '../cache/stores.dart' show LockMessage, ProcessCacheService;
import 'broadcast.dart' show BroadcastService;
import 'channels.dart' show ChannelMembershipService;
import 'worker_reports.dart' show WorkerReportService;

// The operations of the built-in coordinator services, one sealed type per
// service, so that a service answers each with an exhaustive switch and a
// client cannot misspell a name or leave out an argument.
//
// What crosses to the coordinator isolate is unchanged: an operation name
// and a map of arguments, which `CoordinatorService.handle`, `ChannelState`
// and channels of other packages take. An operation gives its name ([name])
// and its arguments ([toArgs]); `decode` reads it back from them. Each name
// is spelled once, in its class.
//
// Not exported: this is how the framework talks to its own services.

/// A call to [ProcessCacheService].
sealed class CacheOp {
  const CacheOp();

  /// The name [ProcessCacheService.handle] receives.
  String get name;

  /// The arguments [ProcessCacheService.handle] receives.
  Map<String, Object?> toArgs();

  /// Whether the coordinator does nothing of this call once its caller has
  /// stopped waiting for it. A read is for nobody then. A write was told to
  /// have failed, and its caller goes on, for one by releasing the lock that
  /// was to protect it: lock calls overtake the calls put off, so the write
  /// would come over that of the next owner. What only removes something is
  /// done however late: a value that should be gone is worse than a miss.
  bool get expiresWithCall => switch (this) {
    CacheForget() ||
    CacheFlush() ||
    CacheFlushLocks() ||
    CachePruneExpired() ||
    ReleaseLock() ||
    ForceReleaseLock() => false,
    _ => true,
  };

  /// The call [op] with [args]; null when no call has that name.
  ///
  /// As before, `key` and `ttl` are read for every call, a missing key is
  /// the empty string, `by` is 1 and an acquisition holds for ten seconds
  /// when not given.
  static CacheOp? decode(String op, Map<String, Object?> args) {
    final key = args['key'] as String? ?? '';
    final ttlMs = args['ttl'] as int?;
    return switch (op) {
      CacheGet.op => CacheGet(key),
      CacheGetWithTtl.op => CacheGetWithTtl(key),
      CacheMany.op => CacheMany(_keys(args)),
      CacheManyWithTtl.op => CacheManyWithTtl(_keys(args)),
      CachePut.op => CachePut(key, args['value'], ttlMs: ttlMs),
      CachePutMany.op => CachePutMany(
        args['values']! as Map<String, Object?>,
        ttlMs: ttlMs,
      ),
      CacheAdd.op => CacheAdd(key, args['value'], ttlMs: ttlMs),
      CacheReplace.op => CacheReplace(key, args['value'], ttlMs: ttlMs),
      CacheIncrement.op => CacheIncrement(key, args['by'] as int? ?? 1),
      CacheTouch.op => CacheTouch(key, ttlMs: ttlMs ?? 0),
      CacheForget.op => CacheForget(key),
      CacheFlush.op => const CacheFlush(),
      CacheFlushLocks.op => const CacheFlushLocks(),
      CachePruneExpired.op => const CachePruneExpired(),
      AcquireLock.op => AcquireLock(
        key,
        args['owner']! as String,
        ttlMs: ttlMs ?? 10000,
      ),
      RefreshLock.op => RefreshLock(
        key,
        args['owner']! as String,
        ttlMs: ttlMs ?? 10000,
      ),
      ReleaseLock.op => ReleaseLock(key, args['owner']! as String),
      ForceReleaseLock.op => ForceReleaseLock(key),
      LockOwner.op => LockOwner(key),
      _ => null,
    };
  }

  static List<String> _keys(Map<String, Object?> args) =>
      (args['keys']! as List<Object?>).cast<String>();
}

/// `get`: the value of [key].
final class CacheGet extends CacheOp {
  /// The value of [key].
  const CacheGet(this.key);

  /// Its name.
  static const String op = 'get';

  /// The key read.
  final String key;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key};
}

/// `getWithTtl`: the value of [key] with when it expires.
final class CacheGetWithTtl extends CacheOp {
  /// The value of [key] with its expiry.
  const CacheGetWithTtl(this.key);

  /// Its name.
  static const String op = 'getWithTtl';

  /// The key read.
  final String key;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key};
}

/// `many`: the values of [keys].
final class CacheMany extends CacheOp {
  /// The values of [keys].
  const CacheMany(this.keys);

  /// Its name.
  static const String op = 'many';

  /// The keys read.
  final List<String> keys;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'keys': keys};
}

/// `manyWithTtl`: the values of [keys] with when they expire.
final class CacheManyWithTtl extends CacheOp {
  /// The values of [keys] with their expiries.
  const CacheManyWithTtl(this.keys);

  /// Its name.
  static const String op = 'manyWithTtl';

  /// The keys read.
  final List<String> keys;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'keys': keys};
}

/// `put`: [value] under [key], for [ttlMs] or for ever.
final class CachePut extends CacheOp {
  /// Stores [value] under [key].
  const CachePut(this.key, this.value, {this.ttlMs});

  /// Its name.
  static const String op = 'put';

  /// The key written.
  final String key;

  /// The value, as it crosses ([ProcessCacheService]'s wire form).
  final Object? value;

  /// How long it is kept, in milliseconds; null for ever.
  final int? ttlMs;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key, 'value': value, 'ttl': ttlMs};
}

/// `putMany`: every entry of [values], for [ttlMs] or for ever.
final class CachePutMany extends CacheOp {
  /// Stores [values].
  const CachePutMany(this.values, {this.ttlMs});

  /// Its name.
  static const String op = 'putMany';

  /// The values by key, as they cross.
  final Map<String, Object?> values;

  /// How long they are kept, in milliseconds; null for ever.
  final int? ttlMs;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'values': values, 'ttl': ttlMs};
}

/// `add`: [value] under [key] unless the key holds one.
final class CacheAdd extends CacheOp {
  /// Stores [value] under [key] if it is free.
  const CacheAdd(this.key, this.value, {this.ttlMs});

  /// Its name.
  static const String op = 'add';

  /// The key written.
  final String key;

  /// The value, as it crosses.
  final Object? value;

  /// How long it is kept, in milliseconds; null for ever.
  final int? ttlMs;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key, 'value': value, 'ttl': ttlMs};
}

/// `replace`: [value] under [key] if the key holds one.
final class CacheReplace extends CacheOp {
  /// Stores [value] under [key] if it is taken.
  const CacheReplace(this.key, this.value, {this.ttlMs});

  /// Its name.
  static const String op = 'replace';

  /// The key written.
  final String key;

  /// The value, as it crosses.
  final Object? value;

  /// How long it is kept, in milliseconds; null for ever.
  final int? ttlMs;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key, 'value': value, 'ttl': ttlMs};
}

/// `increment`: adds [by] to the number under [key].
final class CacheIncrement extends CacheOp {
  /// Adds [by] to [key].
  const CacheIncrement(this.key, this.by);

  /// Its name.
  static const String op = 'increment';

  /// The key counted.
  final String key;

  /// What is added (negative to decrement).
  final int by;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key, 'by': by};
}

/// `touch`: gives the value under [key] a new time to live.
final class CacheTouch extends CacheOp {
  /// Gives [key] [ttlMs] milliseconds from now.
  const CacheTouch(this.key, {required this.ttlMs});

  /// Its name.
  static const String op = 'touch';

  /// The key touched.
  final String key;

  /// Its new time to live, in milliseconds; 0 when not given, which
  /// expires the value.
  final int ttlMs;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key, 'ttl': ttlMs};
}

/// `forget`: removes [key].
final class CacheForget extends CacheOp {
  /// Removes [key].
  const CacheForget(this.key);

  /// Its name.
  static const String op = 'forget';

  /// The key removed.
  final String key;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key};
}

/// `flush`: removes every value.
final class CacheFlush extends CacheOp {
  /// Removes every value.
  const CacheFlush();

  /// Its name.
  static const String op = 'flush';

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => const {};
}

/// `flushLocks`: releases every lock.
final class CacheFlushLocks extends CacheOp {
  /// Releases every lock.
  const CacheFlushLocks();

  /// Its name.
  static const String op = 'flushLocks';

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => const {};
}

/// `pruneExpired`: removes the expired values.
final class CachePruneExpired extends CacheOp {
  /// Removes the expired values.
  const CachePruneExpired();

  /// Its name.
  static const String op = 'pruneExpired';

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => const {};
}

/// A lock call: critical for the coordinator, and what [LockMessage]
/// carries through a typed channel.
sealed class LockOp extends CacheOp {
  const LockOp(this.key);

  /// The lock's name.
  final String key;

  /// The names of the lock calls.
  static const Set<String> names = {
    AcquireLock.op,
    RefreshLock.op,
    ReleaseLock.op,
    ForceReleaseLock.op,
    LockOwner.op,
  };

  /// The call [message] carries; null when it names none.
  static LockOp? of(LockMessage message) => switch (message.op) {
    AcquireLock.op => AcquireLock(
      message.key,
      message.owner!,
      ttlMs: message.ttlMs,
    ),
    RefreshLock.op => RefreshLock(
      message.key,
      message.owner!,
      ttlMs: message.ttlMs,
    ),
    ReleaseLock.op => ReleaseLock(message.key, message.owner!),
    ForceReleaseLock.op => ForceReleaseLock(message.key),
    LockOwner.op => LockOwner(message.key),
    _ => null,
  };
}

/// `acquireLock`: takes [key] for [owner] for [ttlMs] if it is free.
final class AcquireLock extends LockOp {
  /// Takes [key] for [owner].
  const AcquireLock(super.key, this.owner, {required this.ttlMs});

  /// Its name.
  static const String op = 'acquireLock';

  /// Who takes the lock.
  final String owner;

  /// How long it is held, in milliseconds.
  final int ttlMs;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key, 'owner': owner, 'ttl': ttlMs};
}

/// `refreshLock`: holds [key] for [ttlMs] more if [owner] holds it.
final class RefreshLock extends LockOp {
  /// Extends [owner]'s hold on [key].
  const RefreshLock(super.key, this.owner, {required this.ttlMs});

  /// Its name.
  static const String op = 'refreshLock';

  /// Who holds the lock.
  final String owner;

  /// How long it is held from now, in milliseconds.
  final int ttlMs;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key, 'owner': owner, 'ttl': ttlMs};
}

/// `releaseLock`: releases [key] if [owner] holds it.
final class ReleaseLock extends LockOp {
  /// Releases [key] held by [owner].
  const ReleaseLock(super.key, this.owner);

  /// Its name.
  static const String op = 'releaseLock';

  /// Who releases the lock.
  final String owner;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key, 'owner': owner};
}

/// `forceReleaseLock`: releases [key] whoever holds it.
final class ForceReleaseLock extends LockOp {
  /// Releases [key].
  const ForceReleaseLock(super.key);

  /// Its name.
  static const String op = 'forceReleaseLock';

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key};
}

/// `lockOwner`: who holds [key].
final class LockOwner extends LockOp {
  /// Who holds [key].
  const LockOwner(super.key);

  /// Its name.
  static const String op = 'lockOwner';

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'key': key};
}

/// A call to [ChannelMembershipService], or to another channel state of
/// the Pusher server (the database's).
sealed class ChannelsOp {
  const ChannelsOp();

  /// The name the channel state receives.
  String get name;

  /// The arguments the channel state receives.
  Map<String, Object?> toArgs();

  /// The call [op] with [args]; null when no call has that name.
  static ChannelsOp? decode(String op, Map<String, Object?> args) =>
      switch (op) {
        JoinChannel.op => JoinChannel(
          channel: args['channel']! as String,
          socket: args['socket']! as String,
          userId: args['user_id'] as String?,
          userInfo: args['user_info'],
          worker: args['worker'] as String?,
          maxMembers: (args['max_members'] as num?)?.toInt(),
          announce: args['announce'] as String?,
        ),
        LeaveChannel.op => LeaveChannel(
          channel: args['channel']! as String,
          socket: args['socket']! as String,
          announce: args['announce'] == true,
        ),
        DescribeChannel.op => DescribeChannel(args['channel']! as String),
        ListChannels.op => ListChannels(args['prefix'] as String? ?? ''),
        ListUsers.op => ListUsers(args['channel']! as String),
        ListMembers.op => ListMembers(
          (args['channels']! as List).cast<String>(),
        ),
        CountConnections.op => CountConnections(app: args['app'] as String?),
        OpenConnection.op => OpenConnection(
          socket: args['socket']! as String,
          max: (args['max'] as num?)?.toInt() ?? 0,
          app: args['app'] as String?,
          worker: args['worker'] as String?,
        ),
        CloseConnection.op => CloseConnection(args['socket']! as String),
        CacheFrame.op => CacheFrame(
          channel: args['channel']! as String,
          frame: args['frame']! as String,
        ),
        CachedFrame.op => CachedFrame(args['channel']! as String),
        _ => null,
      };
}

/// `join`: [socket] subscribes to [channel], as [userId] on a presence
/// channel.
final class JoinChannel extends ChannelsOp {
  /// [socket] subscribes to [channel].
  const JoinChannel({
    required this.channel,
    required this.socket,
    this.userId,
    this.userInfo,
    this.worker,
    this.maxMembers,
    this.announce,
  });

  /// Its name.
  static const String op = 'join';

  /// The channel joined.
  final String channel;

  /// The connection that joins.
  final String socket;

  /// The member, on a presence channel.
  final String? userId;

  /// What the member's other subscribers see of it.
  final Object? userInfo;

  /// The worker isolate holding the connection.
  final String? worker;

  /// The presence channel's member limit, unlimited if omitted or zero.
  final int? maxMembers;

  /// What a state that also publishes sends to [channel] when the user was not
  /// on it, in one step with the join; its answer then has `announced`.
  final String? announce;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {
    'channel': channel,
    'socket': socket,
    'user_id': userId,
    'user_info': userInfo,
    'worker': worker,
    'max_members': ?maxMembers,
    'announce': ?announce,
  };
}

/// `leave`: [socket] unsubscribes from [channel].
final class LeaveChannel extends ChannelsOp {
  /// [socket] unsubscribes from [channel].
  const LeaveChannel({
    required this.channel,
    required this.socket,
    this.announce = false,
  });

  /// Its name.
  static const String op = 'leave';

  /// The channel left.
  final String channel;

  /// The connection that leaves.
  final String socket;

  /// Whether a state that also publishes tells the others in one step with
  /// the leave when the user is gone; its answer then has `announced`.
  final bool announce;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {
    'channel': channel,
    'socket': socket,
    if (announce) 'announce': true,
  };
}

/// `channel`: whether [channel] is occupied, and by how many.
final class DescribeChannel extends ChannelsOp {
  /// Describes [channel].
  const DescribeChannel(this.channel);

  /// Its name.
  static const String op = 'channel';

  /// The channel described.
  final String channel;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'channel': channel};
}

/// `channels`: the occupied channels starting with [prefix], with their
/// subscription counts.
final class ListChannels extends ChannelsOp {
  /// The channels starting with [prefix].
  const ListChannels(this.prefix);

  /// Its name.
  static const String op = 'channels';

  /// What the names start with.
  final String prefix;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'prefix': prefix};
}

/// `users`: the members of the presence [channel].
final class ListUsers extends ChannelsOp {
  /// The members of [channel].
  const ListUsers(this.channel);

  /// Its name.
  static const String op = 'users';

  /// The presence channel.
  final String channel;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'channel': channel};
}

/// `members`: who is on the presence [channels], to compare with what their
/// clients were told. By channel: `members`, user id to user info, and
/// `silent`, the users whose servers are all silent. A new client is not told
/// of these; whether they are there is seen when a server comes back, or is
/// taken for dead. Null when the state cannot tell now who left.
final class ListMembers extends ChannelsOp {
  /// Who is on [channels].
  const ListMembers(this.channels);

  /// Its name.
  static const String op = 'members';

  /// The presence channels.
  final List<String> channels;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'channels': channels};
}

/// `connections`: how many connections are subscribed to something.
final class CountConnections extends ChannelsOp {
  /// The subscribed connections, of one [app] when given.
  const CountConnections({this.app});

  /// The application whose topics count (`<app>:<channel>`): the settings'
  /// for an empty text, whose topics have no `:`, and every one for null.
  final String? app;

  /// Whether a connection on [topic] counts.
  bool counts(String topic) => switch (app) {
    null => true,
    '' => !topic.contains(':'),
    final app => topic.startsWith('$app:'),
  };

  /// Its name.
  static const String op = 'connections';

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'app': ?app};
}

/// `open`: counts [socket] against the connection quota [max] of [app]
/// (none for 0); false when it is full.
final class OpenConnection extends ChannelsOp {
  /// Counts [socket] against [app]'s quota.
  const OpenConnection({
    required this.socket,
    required this.max,
    this.app,
    this.worker,
  });

  /// Its name.
  static const String op = 'open';

  /// The connection opened.
  final String socket;

  /// The application's quota; 0 for none.
  final int max;

  /// The application's id.
  final String? app;

  /// The worker isolate holding the connection.
  final String? worker;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {
    'socket': socket,
    'max': max,
    'app': app,
    'worker': worker,
  };
}

/// `close`: [socket] no longer counts against its quota.
final class CloseConnection extends ChannelsOp {
  /// Releases [socket]'s place in the quota.
  const CloseConnection(this.socket);

  /// Its name.
  static const String op = 'close';

  /// The connection closed.
  final String socket;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'socket': socket};
}

/// `cache_set`: [frame] is the last event of the cache [channel].
final class CacheFrame extends ChannelsOp {
  /// Keeps [frame] for [channel].
  const CacheFrame({required this.channel, required this.frame});

  /// Its name.
  static const String op = 'cache_set';

  /// The cache channel.
  final String channel;

  /// The frame its new subscribers get.
  final String frame;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'channel': channel, 'frame': frame};
}

/// `cache_get`: the last event of the cache [channel], if it is kept.
final class CachedFrame extends ChannelsOp {
  /// The frame kept for [channel].
  const CachedFrame(this.channel);

  /// Its name.
  static const String op = 'cache_get';

  /// The cache channel.
  final String channel;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'channel': channel};
}

/// A call to [BroadcastService].
sealed class BroadcastOp {
  const BroadcastOp(this.channel);

  /// The channel it is about.
  final String channel;

  /// The name [BroadcastService.handle] receives.
  String get name;

  /// The arguments [BroadcastService.handle] receives.
  Map<String, Object?> toArgs();

  /// The call [op] with [args]; null when no call has that name. The
  /// channel is read for every call, as before.
  static BroadcastOp? decode(String op, Map<String, Object?> args) {
    final channel = args['channel']! as String;
    return switch (op) {
      Subscribe.op => Subscribe(
        channel,
        args['port']! as SendPort,
        worker: switch (args['worker']) {
          final String worker => worker,
          _ => null,
        },
      ),
      Unsubscribe.op => Unsubscribe(channel, args['port']! as SendPort),
      Publish.op => Publish(channel, args['message']! as String),
      _ => null,
    };
  }
}

/// `subscribe`: [port] receives the messages of [channel].
final class Subscribe extends BroadcastOp {
  /// [port] receives [channel]'s messages.
  const Subscribe(super.channel, this.port, {this.worker});

  /// Its name.
  static const String op = 'subscribe';

  /// Where the messages go.
  final SendPort port;

  /// The worker isolate of [port], so a crashed worker's ports are
  /// dropped.
  final String? worker;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {
    'channel': channel,
    'port': port,
    'worker': worker,
  };
}

/// `unsubscribe`: [port] no longer receives the messages of [channel].
final class Unsubscribe extends BroadcastOp {
  /// [port] stops receiving [channel]'s messages.
  const Unsubscribe(super.channel, this.port);

  /// Its name.
  static const String op = 'unsubscribe';

  /// The port that stops.
  final SendPort port;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'channel': channel, 'port': port};
}

/// `publish`: sends [message] to every port subscribed to [channel].
final class Publish extends BroadcastOp {
  /// Sends [message] on [channel].
  const Publish(super.channel, this.message);

  /// Its name.
  static const String op = 'publish';

  /// The message, as text.
  final String message;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'channel': channel, 'message': message};
}

/// A call to [WorkerReportService].
sealed class WorkerReportOp {
  const WorkerReportOp(this.topic);

  /// The topic of the reports.
  final String topic;

  /// The name [WorkerReportService.handle] receives.
  String get name;

  /// The arguments [WorkerReportService.handle] receives.
  Map<String, Object?> toArgs();

  /// The call [op] with [args]; null when no call has that name. The topic
  /// is read for every call, as before.
  static WorkerReportOp? decode(String op, Map<String, Object?> args) {
    final topic = args['topic']! as String;
    return switch (op) {
      PublishReport.op => PublishReport(
        topic,
        args['worker']! as String,
        args['report'],
      ),
      CollectReports.op => CollectReports(topic),
      ForgetReport.op => ForgetReport(topic, args['worker']! as String),
      _ => null,
    };
  }
}

/// `publish`: [report] replaces [worker]'s report on [topic].
final class PublishReport extends WorkerReportOp {
  /// Replaces [worker]'s report on [topic].
  const PublishReport(super.topic, this.worker, this.report);

  /// Its name.
  static const String op = 'publish';

  /// The worker reporting.
  final String worker;

  /// The report, as it crosses.
  final Object? report;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {
    'topic': topic,
    'worker': worker,
    'report': report,
  };
}

/// `collect`: every worker's latest report on [topic].
final class CollectReports extends WorkerReportOp {
  /// The reports on [topic].
  const CollectReports(super.topic);

  /// Its name.
  static const String op = 'collect';

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'topic': topic};
}

/// `forget`: drops [worker]'s report on [topic].
final class ForgetReport extends WorkerReportOp {
  /// Drops [worker]'s report on [topic].
  const ForgetReport(super.topic, this.worker);

  /// Its name.
  static const String op = 'forget';

  /// The worker whose report goes.
  final String worker;

  @override
  String get name => op;

  @override
  Map<String, Object?> toArgs() => {'topic': topic, 'worker': worker};
}
