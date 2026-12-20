import 'dart:async';

/// The team of a permission check, read once: none without teams.
typedef CallTeam = ({Object? team});

final Object _gateTeam = Object();

/// Runs [check] with [team] as the team the permission gate hook reads
/// when a check is asked for in it: the permission middleware read the
/// team as they were entered, and decide in it whatever is set while the
/// user is resolved.
Future<T> withGateTeam<T>(Object? team, Future<T> Function() check) =>
    runZoned(check, zoneValues: {_gateTeam: (team: team)});

/// The team [withGateTeam] gave, or null outside it.
CallTeam? gateTeam() => switch (Zone.current[_gateTeam]) {
  final CallTeam pinned => pinned,
  _ => null,
};
