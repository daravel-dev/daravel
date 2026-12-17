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
/// limit, systemd's `CPUQuota=`; cgroup v2). A part of a processor does not
/// count: 1.5 is 1, and less than one is 1.
///
/// Not seen: a quota the container cannot see itself (one set on its pod
/// only), a CPU request or weight, which limits nothing, and a quota of
/// cgroup v1.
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
      ?_tightest(root, 'cpu.max', _limit),
    ].reduce(math.min),
  );
}

/// The memory this process may use in bytes: the tightest `memory.max` of
/// its cgroup (v2) and of the groups around it on Linux (`docker run
/// --memory`, a Kubernetes memory limit, systemd's `MemoryMax=`); null
/// without one, on other systems, and when nothing can be read. A limit
/// the container cannot see itself is not seen, as for
/// [usableProcessors]. Read once per isolate.
final int? usableMemory = readMemoryLimit();

/// Reads [usableMemory]; the arguments are for tests. A file that is
/// missing or has another form than expected limits nothing.
int? readMemoryLimit({String root = '', bool? linux}) =>
    (linux ?? Platform.isLinux) ? _tightest(root, 'memory.max', _bytes) : null;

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

/// The smallest value [read] finds in the file [name] of the process's
/// group and of the groups around it, as far as they are mounted.
int? _tightest(String root, String name, int? Function(String path) read) {
  String? group;
  for (final line in _lines('$root/proc/self/cgroup')) {
    if (line.startsWith('0::/')) {
      group = line.substring(3);
    }
  }
  if (group == null) {
    return null;
  }
  int? tightest;
  for (final line in _lines('$root/proc/self/mountinfo')) {
    final fields = line.split(' ');
    final separator = fields.indexOf('-');
    if (separator < 6 || fields.elementAtOrNull(separator + 1) != 'cgroup2') {
      continue;
    }
    final below = _below(_unescape(fields[3]), group);
    if (below == null) {
      continue;
    }
    for (final path in _upwards(below)) {
      final limit = read('$root${_unescape(fields[4])}$path/$name');
      if (limit != null) {
        tightest = math.min(tightest ?? limit, limit);
      }
    }
  }
  return tightest;
}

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

/// `<quota> <period>` in microseconds as whole processors; `max` is none.
int? _limit(String path) {
  final line = _lines(path).firstOrNull;
  if (line == null) {
    return null;
  }
  final [quota, ...rest] = line.trim().split(' ');
  final used = int.tryParse(quota);
  final period = rest.isEmpty ? 100000 : int.tryParse(rest.first);
  if (used == null || period == null || used <= 0 || period <= 0) {
    return null;
  }
  return used ~/ period;
}

/// A `memory.max` in bytes (0 is a limit too); `max` is none.
int? _bytes(String path) {
  final bytes = int.tryParse(_lines(path).firstOrNull?.trim() ?? '');
  return bytes == null || bytes < 0 ? null : bytes;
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
