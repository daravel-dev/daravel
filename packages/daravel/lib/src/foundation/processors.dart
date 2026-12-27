import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// The processors this process may use: those of the machine, or fewer when
/// the process is held to less.
///
/// `Platform.numberOfProcessors` counts the machine's: until Dart 3.15 it
/// is 48 in a container with `--cpus=2` on a machine with 48. On Linux this
/// also reads the processors the process may run on (`taskset`,
/// `--cpuset-cpus`) and its CPU quota (`docker run --cpus`, a Kubernetes CPU
/// limit, systemd's `CPUQuota=`; cgroup v2 and v1). A part of a processor
/// does not count: 1.5 is 1, and less than one is 1.
///
/// Not seen: a quota the container cannot see itself (one set on its pod
/// only), and a CPU request or weight, which limits nothing.
/// Read once per isolate.
final int usableProcessors = readUsableProcessors();

/// Reads [usableProcessors]; the arguments are for tests. A file that is
/// missing or has another form than expected limits nothing.
int readUsableProcessors({int? processors, String root = '', bool? linux}) {
  final machine = processors ?? Platform.numberOfProcessors;
  if (!(linux ?? Platform.isLinux)) {
    return machine;
  }
  return math.max(
    1,
    [
      machine,
      ?_affinity(root),
      ?_tightest(root, 'cpu', unified: _quota, legacy: _legacyQuota),
    ].reduce(math.min),
  );
}

/// The memory this process may use in bytes: on Linux its memory limit
/// (`docker run --memory`, a Kubernetes memory limit, systemd's
/// `MemoryMax=`; cgroup v2 and v1), or the memory of the machine when there
/// is no limit or a larger one; null on other systems, and when nothing can
/// be read. A limit the container cannot see itself is not seen, as for
/// [usableProcessors]. Read once per isolate.
final int? usableMemory = readUsableMemory();

/// Reads [usableMemory]; the arguments are for tests. A file that is
/// missing or has another form than expected limits nothing.
int? readUsableMemory({String root = '', bool? linux}) {
  if (!(linux ?? Platform.isLinux)) {
    return null;
  }
  final limit = readMemoryLimit(root: root, linux: true);
  final machine = _machineMemory(root);
  return limit == null || machine == null
      ? limit ?? machine
      : math.min(limit, machine);
}

/// The memory limit of this process in bytes, the size at which it is
/// killed: the tightest of its cgroup and of the groups around it; null
/// without one, whatever the machine has ([usableMemory]).
final int? memoryLimit = readMemoryLimit();

/// Reads [memoryLimit]; the arguments are for tests.
int? readMemoryLimit({String root = '', bool? linux}) =>
    (linux ?? Platform.isLinux)
    ? _tightest(
        root,
        'memory',
        unified: (group) => _bytes('$group/memory.max'),
        legacy: _legacyBytes,
      )
    : null;

/// The memory in use in a group of processes that has a limit, and that
/// limit, in bytes.
typedef MemoryUse = ({int used, int limit});

/// How close this process is to being killed for memory: of its cgroup and
/// the groups around it, the one that has used the largest part of its
/// limit; null without a limit, or with one the machine cannot reach.
///
/// The memory used is what the kernel cannot take back. It counts the page
/// cache too, which a server that reads or logs a lot fills up to the limit,
/// and drops it before it kills anything: all of it is left out, also the
/// `active_file` part, which the working set of Kubernetes counts.
MemoryUse? readMemoryUse({String root = '', bool? linux}) {
  if (!(linux ?? Platform.isLinux)) {
    return null;
  }
  final machine = _machineMemory(root);
  MemoryUse? closest;
  for (final use in _perGroup(
    root,
    'memory',
    unified: (group) => _memoryUse(
      group,
      limit: _bytes('$group/memory.max'),
      used: 'memory.current',
      droppable: const {'active_file', 'inactive_file', 'slab_reclaimable'},
    ),
    legacy: (group) => _memoryUse(
      group,
      limit: _legacyBytes(group),
      used: 'memory.usage_in_bytes',
      droppable: const {'total_active_file', 'total_inactive_file'},
    ),
  )) {
    if (machine != null && use.limit >= machine) {
      continue;
    }
    if (closest == null ||
        use.used / use.limit > closest.used / closest.limit) {
      closest = use;
    }
  }
  return closest;
}

MemoryUse? _memoryUse(
  String group, {
  required int? limit,
  required String used,
  required Set<String> droppable,
}) {
  final counted = _bytes('$group/$used');
  if (limit == null || limit == 0 || counted == null) {
    return null;
  }
  var cached = 0;
  for (final line in _lines('$group/memory.stat')) {
    if (line.split(' ') case [final name, final value]
        when droppable.contains(name)) {
      cached += int.tryParse(value) ?? 0;
    }
  }
  return (used: math.max(0, counted - cached), limit: limit);
}

/// The bytes process [pid] holds itself, without the files it maps, which
/// the kernel can drop; 0 when that cannot be read.
int readHeldMemory(int pid, {String root = ''}) {
  var kib = 0;
  for (final line in _lines('$root/proc/$pid/status')) {
    kib += int.tryParse(_held.firstMatch(line)?[1] ?? '') ?? 0;
  }
  return kib * 1024;
}

final RegExp _held = RegExp(r'^Rss(?:Anon|Shmem):\s+([0-9]{1,15}) kB');

/// `MemTotal` of `/proc/meminfo`, in bytes.
int? _machineMemory(String root) {
  for (final line in _lines('$root/proc/meminfo')) {
    final kib = int.tryParse(_memTotal.firstMatch(line)?[1] ?? '');
    if (kib != null && kib > 0) {
      return kib * 1024;
    }
  }
  return null;
}

final RegExp _memTotal = RegExp(r'^MemTotal:\s+([0-9]{1,15}) kB');

/// How many processors `Cpus_allowed_list` names, such as `0-1,4`.
int? _affinity(String root) {
  const name = 'Cpus_allowed_list:';
  for (final line in _lines('$root/proc/self/status')) {
    if (line.startsWith(name)) {
      return _count(line.substring(name.length).trim());
    }
  }
  return null;
}

/// Whether `SIGHUP` (the terminal is gone, or somebody sent it) is to stop a
/// server as `SIGTERM` does, instead of ending it at once. Not where the
/// process was started to outlive its terminal (`nohup`): the signal is
/// ignored then, and listening to it would undo that. Only Linux tells
/// (`SigIgn` in `/proc/self/status`), so elsewhere it stays as it is.
bool hangupStops({String root = ''}) {
  const name = 'SigIgn:';
  for (final line in _lines('$root/proc/self/status')) {
    if (line.startsWith(name)) {
      final mask = line.trimRight();
      // SIGHUP is signal 1, the lowest bit of the mask.
      final last = int.tryParse(mask.substring(mask.length - 1), radix: 16);
      return last != null && last.isEven;
    }
  }
  return false;
}

int? _count(String list) {
  final ranges = <(int, int)>[];
  for (final part in list.split(',')) {
    final match = _range.firstMatch(part);
    final first = int.tryParse(match?[1] ?? '');
    final last = match?[2] == null ? first : int.tryParse(match![2]!);
    if (first == null || last == null || last < first) {
      return null;
    }
    ranges.add((first, last));
  }
  ranges.sort((a, b) => a.$1.compareTo(b.$1));
  var count = 0;
  var next = 0;
  for (final (first, last) in ranges) {
    if (last >= next) {
      count += last - math.max<int>(first, next) + 1;
      next = last + 1;
    }
  }
  return count;
}

final RegExp _range = RegExp(r'^([0-9]{1,9})(?:-([0-9]{1,9}))?$');

/// The smallest limit of [controller] (`cpu`, `memory`) that [_perGroup]
/// finds.
int? _tightest(
  String root,
  String controller, {
  required int? Function(String group) unified,
  required int? Function(String group) legacy,
}) => _perGroup(
  root,
  controller,
  unified: unified,
  legacy: legacy,
).fold(null, (tightest, limit) => math.min(tightest ?? limit, limit));

/// What is read of [controller] (`cpu`, `memory`) in the process's group
/// and the groups around it, as far as they are mounted:
/// [unified] reads the directory of a group in the hierarchy of cgroup v2,
/// [legacy] one in the controller's own hierarchy of cgroup v1. A machine
/// can have both (systemd's hybrid mode); a controller is in one of them.
Iterable<T> _perGroup<T extends Object>(
  String root,
  String controller, {
  required T? Function(String group) unified,
  required T? Function(String group) legacy,
}) sync* {
  String? unifiedGroup;
  String? legacyGroup;
  for (final line in _lines('$root/proc/self/cgroup')) {
    // `0::/group` for v2, `4:cpu,cpuacct:/group` for v1.
    final match = _membership.firstMatch(line);
    if (match == null) {
      continue;
    }
    if (match[1] == '0' && match[2]!.isEmpty) {
      unifiedGroup = match[3];
    } else if (match[2]!.split(',').contains(controller)) {
      legacyGroup = match[3];
    }
  }
  for (final line in _lines('$root/proc/self/mountinfo')) {
    final fields = line.split(' ');
    final separator = fields.indexOf('-');
    if (separator < 6) {
      continue;
    }
    // After the separator: the type, the source and the options of the
    // file system, which for v1 name the controllers of the hierarchy.
    final (group, read) = switch (fields.elementAtOrNull(separator + 1)) {
      'cgroup2' => (unifiedGroup, unified),
      'cgroup'
          when (fields.elementAtOrNull(separator + 3) ?? '')
              .split(',')
              .contains(controller) =>
        (legacyGroup, legacy),
      _ => (null, unified),
    };
    final below = group == null ? null : _below(_unescape(fields[3]), group);
    if (below == null) {
      continue;
    }
    for (final path in _upwards(below)) {
      if (read('$root${_unescape(fields[4])}$path') case final found?) {
        yield found;
      }
    }
  }
}

final RegExp _membership = RegExp(r'^([0-9]+):([^:]*):(/.*)$', dotAll: true);

/// The segments of [group] below [mounted], the group at the mount point;
/// `null` when the mount does not hold it: its limits are those of others.
/// A mount further up than the group (`/..` of the namespace) holds it, but
/// the way down is not known: only the mount point counts.
List<String>? _below(String mounted, String group) {
  final outer = _segments(mounted);
  final inner = _segments(group);
  if (outer.every((segment) => segment == '..') &&
      outer.length > inner.takeWhile((segment) => segment == '..').length) {
    return const [];
  }
  if (inner.length < outer.length) {
    return null;
  }
  for (var i = 0; i < outer.length; i++) {
    if (inner[i] != outer[i]) {
      return null;
    }
  }
  final below = inner.sublist(outer.length);
  return below.contains('..') ? null : below;
}

List<String> _segments(String path) => [
  for (final segment in path.split('/'))
    if (segment.isNotEmpty) segment,
];

/// The path of [segments] and of every group around it, down to `''`.
Iterable<String> _upwards(List<String> segments) sync* {
  for (var length = segments.length; length >= 0; length--) {
    yield segments.take(length).map((segment) => '/$segment').join();
  }
}

/// `cpu.max` of [group]: `<quota> <period>`; a quota of `max` is none.
int? _quota(String group) {
  final line = _lines('$group/cpu.max').firstOrNull;
  if (line == null) {
    return null;
  }
  final [quota, ...rest] = line.trim().split(' ');
  return _processors(quota, rest.isEmpty ? '100000' : rest.first);
}

/// The two files of cgroup v1 for the same; a quota of `-1` is none.
int? _legacyQuota(String group) => _processors(
  _lines('$group/cpu.cfs_quota_us').firstOrNull,
  _lines('$group/cpu.cfs_period_us').firstOrNull,
);

/// [quota] in each [period], both in microseconds, as whole processors.
int? _processors(String? quota, String? period) {
  final used = int.tryParse(quota?.trim() ?? '');
  final every = int.tryParse(period?.trim() ?? '');
  if (used == null || every == null || used <= 0 || every <= 0) {
    return null;
  }
  return used ~/ every;
}

/// The number of bytes in the file at [path] (0 is a limit too); `max` is
/// none.
int? _bytes(String path) {
  final bytes = int.tryParse(_lines(path).firstOrNull?.trim() ?? '');
  return bytes == null || bytes < 0 ? null : bytes;
}

/// `memory.limit_in_bytes` of [group] (cgroup v1), or the smaller limit of
/// a group around it, which `hierarchical_memory_limit` of `memory.stat`
/// tells also when that group is not mounted here. Without a limit both
/// hold the most the kernel counts to: 2^63 less a page or so.
int? _legacyBytes(String group) {
  int? tightest;
  for (final bytes in [
    _bytes('$group/memory.limit_in_bytes'),
    for (final line in _lines('$group/memory.stat'))
      if (line.startsWith('hierarchical_memory_limit '))
        int.tryParse(line.split(' ').last.trim()),
  ]) {
    if (bytes != null && bytes >= 0 && bytes < 1 << 62) {
      tightest = math.min(tightest ?? bytes, bytes);
    }
  }
  return tightest;
}

/// `mountinfo` writes a space in a path as `\040`.
String _unescape(String path) => path.replaceAllMapped(
  RegExp(r'\\([0-7]{3})'),
  (match) => String.fromCharCode(int.parse(match[1]!, radix: 8)),
);

List<String> _lines(String path) {
  try {
    // The name of a process need not be UTF-8.
    return utf8
        .decode(File(path).readAsBytesSync(), allowMalformed: true)
        .split('\n');
  } on Object {
    return const [];
  }
}
