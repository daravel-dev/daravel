import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// Deals the test files of the workspace to the shards of CI, and prints
/// those of one shard, a line `<package><TAB><file>` each
/// (tool/ci/run_tests.sh runs them):
///
/// ```bash
/// dart tool/ci/shard_tests.dart --shard=2 --of=4            # of every package
/// dart tool/ci/shard_tests.dart --shard=2 --of=4 <package>...
/// ```
///
/// Every `*_test.dart` goes to one shard. How long the slow ones took stands
/// in `tool/ci/seconds/<system>.txt`, with what each shard has to do besides,
/// so that the shards of a system end together. A file that is new, or is
/// there no more, does no harm. The list is written anew from the logs of the
/// four jobs of a system in one run:
///
/// ```bash
/// gh api repos/daravel-dev/daravel/actions/jobs/<id>/logs > macos-1.log
/// dart tool/ci/shard_tests.dart --measure=macos macos-*.log
/// ```
///
/// With `--socket` only the files that make a `TestClient` are dealt. It is
/// all that `DARAVEL_TEST_TRANSPORT=socket` says anything to: another file
/// would do a second time what it did without it.
void main(List<String> args) {
  final options = <String, String>{};
  final names = <String>[];
  for (final arg in args) {
    if (RegExp(r'^--([a-z]+)(?:=(.*))?$').firstMatch(arg) case final option?) {
      options[option[1]!] = option[2] ?? '';
    } else {
      names.add(arg);
    }
  }
  if (options['measure'] case final system?) {
    final seconds = measured([
      for (final name in names) File(name).readAsLinesSync(),
    ]);
    _list(system).writeAsStringSync(written(seconds));
    stdout.writeln('${_list(system).path}: ${seconds.length} lines measured.');
    return;
  }
  final shard = int.tryParse(options['shard'] ?? '') ?? 0;
  final of = int.tryParse(options['of'] ?? '') ?? 0;
  if (shard < 1 || shard > of) {
    stderr.writeln(
      'Usage: shard_tests.dart --shard=<n> --of=<n> [--socket] [<package>...]',
    );
    exitCode = 64;
    return;
  }
  final packages = names.isEmpty
      ? members(File('pubspec.yaml').readAsStringSync())
      : names;
  final dealt = shardsOf(
    packages,
    of: of,
    isSocket: options.containsKey('socket'),
    system: Platform.operatingSystem,
  )[shard - 1];
  for (final package in packages) {
    for (final (_, file) in dealt.where((it) => it.$1 == package)) {
      stdout.write('$package\t$file\n');
    }
  }
}

/// The test files of [packages] for each shard of [system], with [isSocket]
/// those that make a client: as much for each, for that step is part of what
/// every shard does besides.
List<List<(String, String)>> shardsOf(
  List<String> packages, {
  required int of,
  required bool isSocket,
  required String system,
}) => deal(
  {
    for (final package in packages)
      package: [
        for (final file in testFiles(package))
          if (!isSocket || makesClient('$package/$file')) file,
      ],
  },
  of: of,
  seconds: {...secondsOf(system)}
    ..removeWhere((what, _) => isSocket && what.startsWith('shard ')),
);

/// The packages of the workspace by its [pubspec], but for `bench`, whose
/// tests run in bench-public.yml.
List<String> members(String pubspec) => [
  for (final line
      in const LineSplitter()
          .convert(pubspec)
          .skipWhile((line) => line != 'workspace:')
          .skip(1)
          .takeWhile((line) => line.startsWith('  - ')))
    if (line.substring(4) case final member when member != 'bench') member,
];

/// The test files of [package], from its folder on, with `/`.
List<String> testFiles(String package) {
  final tests = Directory('$package/test');
  if (!tests.existsSync()) {
    return const [];
  }
  return [
    for (final file in tests.listSync(recursive: true, followLinks: false))
      if (file is File && file.path.endsWith('_test.dart'))
        file.path.replaceAll(r'\', '/').substring(package.length + 1),
  ]..sort();
}

/// Whether the test file at [path], or a file it imports from the tests,
/// names what makes a client.
bool makesClient(String path) {
  final seen = <String>{};
  final open = [path];
  while (open.isNotEmpty) {
    final next = open.removeLast();
    final file = File(next);
    if (!seen.add(next) || !file.existsSync()) {
      continue;
    }
    final text = file.readAsStringSync();
    if (_client.hasMatch(text)) {
      return true;
    }
    for (final directive in _directive.allMatches(text)) {
      open.add('${Uri.parse(next).resolve(directive[1]!)}');
    }
  }
  return false;
}

/// `refreshDatabase` gives a client with its database.
final RegExp _client = RegExp('TestClient|TestTransport|refreshDatabase');

/// An import, an export or a part, of a file of the same package.
final RegExp _directive = RegExp(
  r"^\s*(?:import|export|part)\s+'((?!dart:|package:)[^']+\.dart)'",
  multiLine: true,
);

/// What a file that is not in the list counts for, in seconds.
const double _seconds = 2;

/// What it takes to start the tests of a package.
const double _start = 8;

/// The [files] by package, dealt to so many shards. [seconds] by
/// `<package>/<file>`, and by `shard <n>` what that one has to do besides.
///
/// `dart test` runs two files of a package at once, and the packages follow
/// each other: a long file that is alone in its shard leaves one of the two
/// places empty. So a package stays whole, unless that is too much for a
/// shard, and the files of such a one fill the shards up, the slowest first.
List<List<(String, String)>> deal(
  Map<String, List<String>> files, {
  required int of,
  Map<String, double> seconds = const {},
}) {
  double timeOf(String package, String file) =>
      seconds['$package/$file'] ?? _seconds;
  // The longest first; by the name where that says nothing.
  List<String> byTime(Iterable<String> names, double Function(String) time) =>
      names.toList()..sort((a, b) {
        final byTime = time(b).compareTo(time(a));
        return byTime != 0 ? byTime : a.compareTo(b);
      });

  final slowest = {
    for (final MapEntry(key: package, value: files) in files.entries)
      if (files.isNotEmpty)
        package: byTime(files, (file) => timeOf(package, file)),
  };
  final times = {
    for (final MapEntry(key: package, value: files) in slowest.entries)
      package:
          _start +
          math.max(
            timeOf(package, files.first),
            files.fold(0.0, (sum, file) => sum + timeOf(package, file)) / 2,
          ),
  };

  final shards = List.generate(of, (_) => <(String, String)>[]);
  final loads = [for (var i = 1; i <= of; i++) seconds['shard $i'] ?? 0.0];
  void add(double time, List<(String, String)> files) {
    final shard = loads.indexOf(loads.reduce(math.min));
    loads[shard] += time;
    shards[shard].addAll(files);
  }

  final all = times.values.fold(0.0, (sum, time) => sum + time);
  final packages = byTime(times.keys, (package) => times[package]!);
  bool isWhole(String package) => times[package]! <= all / of / 2;
  for (final package in packages.where(isWhole)) {
    add(times[package]!, [
      for (final file in slowest[package]!) (package, file),
    ]);
  }
  for (final package in packages.reversed) {
    if (!isWhole(package)) {
      for (final file in slowest[package]!) {
        add(timeOf(package, file) / 2, [(package, file)]);
      }
    }
  }
  return shards;
}

File _list(String system) =>
    File('${File.fromUri(Platform.script).parent.path}/seconds/$system.txt');

/// The list of [system], as `Platform.operatingSystem` names it; empty where
/// nobody has measured.
Map<String, double> secondsOf(String system) {
  final list = _list(system);
  return list.existsSync() ? read(list.readAsLinesSync()) : const {};
}

/// The seconds in the [lines] of a list, by what took them.
Map<String, double> read(List<String> lines) => {
  for (final line in lines)
    if (line.split('\t') case [final seconds, final what])
      what: double.parse(seconds),
};

/// The list of [seconds]: who takes less than ten counts as any other.
String written(Map<String, double> seconds) => [
  for (final what in seconds.keys.toList()..sort())
    if (seconds[what]! >= 10) '${seconds[what]!.round()}\t$what\n',
].join();

/// What the [logs] of the shards of one system say, by the lines of each: the
/// seconds of every test file, and of `shard <n>` besides its tests.
///
/// A file takes from its first line to the first one after its last that is of
/// another file. The step that runs the tests of all packages is the first
/// one that runs any.
Map<String, double> measured(Iterable<List<String>> logs) {
  final seconds = <String, double>{};
  for (final log in logs) {
    final lines = [
      for (final line in log)
        if (_line.firstMatch(line) case final match?)
          (at: DateTime.parse(match[1]!), text: match[2]!),
    ];
    double between(int from, int to) =>
        lines[to].at.difference(lines[from].at).inMilliseconds / 1000;
    bool isStep(({DateTime at, String text}) line) =>
        line.text.startsWith('##[group]Run ');
    final first = lines.indexWhere((line) => _package.hasMatch(line.text));
    if (first < 0) {
      continue;
    }
    final last = lines.length - 1;
    final begin = math.max(0, lines.lastIndexWhere(isStep, first));
    final next = lines.indexWhere(isStep, first);
    final end = next < 0 ? last : next;
    final shard = _package.firstMatch(lines[first].text)![2];
    seconds['shard $shard'] = between(0, last) - between(begin, end);

    String? package;
    String? running;
    final begun = <String, int>{};
    for (var i = first; i <= end; i++) {
      final named = _package.firstMatch(lines[i].text)?[1];
      final file = _test.firstMatch(lines[i].text)?[1];
      if (named == null && file == null && i < end) {
        continue;
      }
      if (running != null) {
        seconds[running] = between(begun[running]!, i);
      }
      package = named ?? package;
      running = file == null ? null : '$package/${file.replaceAll(r'\', '/')}';
      if (running != null) {
        begun.putIfAbsent(running, () => i);
      }
    }
  }
  return seconds;
}

/// A line of a log: when, and what.
final RegExp _line = RegExp('^\uFEFF?(\\S+Z) (.*)');

/// `== packages/daravel (shard 1 of 4, 248 files)`.
final RegExp _package = RegExp(r'^== (\S+) \(shard (\d+) ');

/// `00:05 +12 ~1: test/http/foo_test.dart: a name`.
final RegExp _test = RegExp(
  r'^\d+:\d\d \+\d+(?: ~\d+)?(?: -\d+)?: (?:loading )?(?:\S*?[\\/])?'
  r'(test[\\/]\S+_test\.dart)\b',
);
