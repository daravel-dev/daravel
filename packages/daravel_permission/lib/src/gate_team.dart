import 'dart:async';

import 'package:daravel/daravel.dart';

/// The team of a permission check, read once: none without teams.
typedef CallTeam = ({Object? team});

final Object _gateTeam = Object();

/// Runs [check] with [team] as the team the permission gate hook reads
/// when a check is asked for in it: the permission middleware read the
/// team as they were entered, and decide in it whatever is set while the
/// user is resolved.
///
/// It holds in the scope [check] was started in only: a scope opened
/// inside it (a job run from a policy, `Container.runScoped`) has a team
/// of its own, and its checks read that one. And it holds while [check]
/// runs only: a continuation it left behind (a callback of a future
/// completed later) inherits the zone, but reads the team of then once
/// [check] has ended, failed included.
Future<T> withGateTeam<T>(Object? team, Future<T> Function() check) {
  final pin = _GatePin(team, Container.currentOrNull?.currentScope);
  return runZoned(() async {
    try {
      return await check();
    } finally {
      pin.active = false;
    }
  }, zoneValues: {_gateTeam: pin});
}

/// The team [withGateTeam] gave, or null outside it, in another scope, or
/// once it has ended.
CallTeam? gateTeam() => switch (Zone.current[_gateTeam]) {
  final _GatePin pin
      when pin.active &&
          identical(pin.scope, Container.currentOrNull?.currentScope) =>
    (team: pin.team),
  _ => null,
};

/// A team [withGateTeam] pinned: for the scope it was pinned in, until
/// its check ends.
final class _GatePin {
  _GatePin(this.team, this.scope);

  final Object? team;
  final Object? scope;

  /// Cleared when the check ends.
  bool active = true;
}
