### Fixed

- `Auth.once` and `Auth.onceUsingId` set the user on the guard that was the active one when they were called, also when `Auth.useForRequest` chooses another before the user is found.
- `Gate.check`, `Gate.any` and `Gate.none` ask for the user once and check every ability for that user, as Laravel does within one call. Before, the user was asked for again with each ability, so one that was changed while an ability was being checked (`Auth.setUser`, `Auth.useForRequest`) counted for the abilities after it.
