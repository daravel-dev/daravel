### Upgrade notes

- Breaking: `daravel_permission`: a team model that was not saved (its key is null) throws an `ArgumentError` where a team is given: `Role.create`, `Role.findByName` and `Role.findById` with `team:`, the checks (`hasRole(..., team:)` and its siblings) and `setPermissionsTeamId`. It was read as no team, so `Role.create('auditor', team: Team())` made a role of the current team, or a global one when none was set. Save the team first. For no team pass `null` to a check or to `setPermissionsTeamId`, and `global: true` to `Role.create` (part of #963).
