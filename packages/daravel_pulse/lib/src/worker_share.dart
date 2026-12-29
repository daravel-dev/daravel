import 'package:daravel/daravel.dart';

import 'recorder.dart';

/// What the workers of one server tell each other over the coordinator when
/// there is no [PulseStorage]: each sends its own numbers and the ten
/// minutes it recorded in since it last did, every one whole, so that
/// sending one again changes nothing.
///
/// The coordinator keeps the latest report of a worker by topic. The ten
/// minutes take turns on [_slots] topics, a day and a bit: what is over is
/// written over, and nothing has to be deleted. The coordinator forgets
/// every topic of a worker that ended.
final class PulseWorkerShare {
  /// What goes to the workers of [topic] through [channel].
  const PulseWorkerShare(this.channel, this.topic);

  /// The channel to the coordinator.
  final CoordinatorChannel channel;

  /// The topic of the workers' own numbers; those of the ten minutes start
  /// with it.
  final String topic;

  static final int _width = PulseRecorder.bucket.inMilliseconds;

  /// The ten minutes that a day touches, and one to spare.
  static final int _slots =
      PulseRecorder.retention.inMilliseconds ~/ _width + 2;

  String _topicOf(int start) => '$topic:${start ~/ _width % _slots}';

  /// Sends what [recorder] recorded since the last call. False when some of
  /// it did not arrive: the next call sends that again. Never fails.
  Future<bool> publish(PulseRecorder recorder) async {
    final reports = WorkerReports(channel, worker: recorder.worker);
    final (:own, :parts) = recorder.takeParts();
    final sent = await Future.wait([
      for (final part in parts)
        _arrives(
          reports.publish(_topicOf(part['at']! as int), {
            'instance': recorder.instance,
            ...part,
          }),
          orElse: () => recorder.giveBackPart(part),
        ),
      _arrives(reports.publish(topic, own)),
    ]);
    return !sent.contains(false);
  }

  static Future<bool> _arrives(
    Future<void> sent, {
    void Function()? orElse,
  }) async {
    try {
      await sent;
      return true;
    } on Object {
      orElse?.call();
      return false;
    }
  }

  /// The report ([PulseRecorder.report]) of every worker, by name, with the
  /// ten minutes that [window] up to now touches.
  Future<Map<String, Map<String, Object?>>> collect(Duration window) async {
    final reports = WorkerReports(channel);
    final all = <String, Map<String, Object?>>{
      for (final MapEntry(:key, :value) in (await reports.collect(
        topic,
      )).entries)
        key: {
          'minutes': const <Object?>[],
          'buckets': const <Object?>[],
          ...value! as Map<String, Object?>,
        },
    };
    if (all.isEmpty) {
      // A server with one isolate and no embedded worker.
      return all;
    }
    final now = Clock.now().millisecondsSinceEpoch;
    final from = now - window.inMilliseconds;
    // One after the other: decoding a full one takes milliseconds, and the
    // worker serves other requests in between.
    for (var start = from - from % _width; start <= now; start += _width) {
      final parts = await reports.collect(_topicOf(start));
      for (final MapEntry(key: worker, value: part!) in parts.entries) {
        final report = all[worker];
        // Not of a day before, nor of an isolate that had the name before.
        if (part
            case {
              'at': final int at,
              'instance': final String instance,
              'minutes': final List<Object?> minutes,
              'groups': final Map<String, Object?> groups,
            }
            when at == start && report?['instance'] == instance) {
          report!['minutes'] = [
            ...report['minutes']! as List<Object?>,
            ...minutes,
          ];
          if (groups.isNotEmpty) {
            report['buckets'] = [
              ...report['buckets']! as List<Object?>,
              {'at': at, ...groups},
            ];
          }
        }
      }
    }
    return all;
  }
}
