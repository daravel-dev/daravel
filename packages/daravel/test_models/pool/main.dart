/// Runs every order of events on the pool; see README.md.
///
///     main.dart <scene|all> [depth] [seconds a scene]
///     main.dart compare [pairs a scene] [scene]
library;

import 'dart:io';

import 'play.dart';
import 'sim.dart';

/// An order of events, from the last one back.
final class Path {
  Path(this.before, this.move);

  final Path? before;
  final String move;

  List<String> get moves {
    final all = <String>[];
    for (Path? at = this; at != null; at = at.before) {
      all.add(at.move);
    }
    return all.reversed.toList();
  }
}

/// 64 bits of FNV-1a.
int _hash(String text) {
  var hash = 0xcbf29ce484222325;
  for (var i = 0; i < text.length; i++) {
    hash = (hash ^ text.codeUnitAt(i)) * 0x100000001b3;
  }
  return hash;
}

Play _replay(Scene scene, List<String> path) {
  final play = Play(scene);
  path.forEach(play.step);
  return play;
}

/// Whether states that look the same are: what can follow from each has to look
/// the same as well. It takes the first [most] pairs of orders that end in one
/// look, and gives how many it compared; a pair that differs throws.
int compare(Scene scene, int most) {
  Set<String> follows(List<String> path) {
    final all = <String>{};
    for (final move in _replay(scene, path).names.toList()) {
      final play = _replay(scene, path);
      if (play.step(move)) {
        all.add(play.look());
      }
    }
    return all;
  }

  final first = <int, List<String>>{_hash(Play(scene).look()): const []};
  var level = <List<String>>[const []];
  var pairs = 0;
  while (level.isNotEmpty) {
    final next = <List<String>>[];
    for (final path in level) {
      for (final move in _replay(scene, path).names.toList()) {
        final play = _replay(scene, path);
        if (!play.step(move)) {
          continue;
        }
        final at = [...path, move];
        final look = _hash(play.look());
        final other = first[look];
        if (other == null) {
          first[look] = at;
          next.add(at);
        } else {
          final (one, two) = (follows(at), follows(other));
          if (one.length != two.length || !one.containsAll(two)) {
            throw Fault(
              'two states look the same and are not:\n'
              '  ${at.join('\n  ')}\nand\n  ${other.join('\n  ')}\n'
              'Only after the first:${one.difference(two).firstOrNull}\n'
              'Only after the second:${two.difference(one).firstOrNull}',
            );
          }
          if (++pairs >= most) {
            return pairs;
          }
        }
      }
    }
    level = next;
  }
  return pairs;
}

/// Level by level, so the first fault found is a shortest one.
bool explore(Scene scene, int depth, Duration limit) {
  final watch = Stopwatch()..start();
  final seen = <int>{_hash(Play(scene).look())};
  var level = <Path?>[null];
  var steps = 0;
  String told(int events, String end) =>
      '${scene.name}: $events events, ${seen.length} states, $steps orders, '
      '${watch.elapsed.inMilliseconds / 1000} s$end';
  for (var events = 0; events <= depth; events++) {
    if (level.isEmpty) {
      stdout.writeln(told(events - 1, ', to the end'));
      return true;
    }
    final next = <Path?>[];
    for (final path in level) {
      if (watch.elapsed > limit) {
        stdout.writeln(told(events - 1, ', stopped by the time'));
        return true;
      }
      final moves = path?.moves ?? const <String>[];
      List<String>? at;
      try {
        final here = _replay(scene, moves);
        final can = here.names.toList();
        here.runOut(byTime: false);
        _replay(scene, moves).runOut(byTime: true);
        if (events == depth) {
          continue;
        }
        for (final move in can) {
          at = [...moves, move];
          steps++;
          final play = _replay(scene, moves);
          if (!play.step(move)) {
            continue;
          }
          if (seen.add(_hash(play.look()))) {
            next.add(Path(path, move));
          }
        }
      } catch (error, stack) {
        final isKnown = error is Fault;
        stdout.writeln(
          '${scene.name}: FOUND after ${(at ?? moves).length} events, '
          '${seen.length} states: $error${isKnown ? '' : '\n$stack'}\n'
          '  ${(at ?? moves).join('\n  ')}${at == null ? '\n  (and then all runs out)' : ''}',
        );
        return false;
      }
    }
    level = next;
  }
  stdout.writeln(told(depth, ', to this depth'));
  return true;
}

void main(List<String> args) {
  final name = args.isEmpty ? 'all' : args[0];
  if (name == 'compare') {
    final only = args.length > 2 ? args[2] : null;
    for (final scene in scenes.where((s) => only == null || s.name == only)) {
      final pairs = compare(
        scene,
        args.length > 1 ? int.parse(args[1]) : 1 << 40,
      );
      stdout.writeln('${scene.name}: $pairs pairs that look the same are');
    }
    return;
  }
  for (final scene in scenes) {
    if (name != 'all' && name != scene.name) {
      continue;
    }
    final isWell = explore(
      scene,
      args.length > 1 ? int.parse(args[1]) : scene.depth,
      Duration(seconds: args.length > 2 ? int.parse(args[2]) : 600),
    );
    if (!isWell) {
      exitCode = 1;
      return;
    }
  }
}
