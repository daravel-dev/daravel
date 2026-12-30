### Upgrade notes

- A middleware of your own that has to run before `auth`, such as one that chooses the tenant or the connection whose users are looked up, may run after it now. That is so where a `throttle` stands before both: with `throttle:api` on the group and `[ChooseTenant(), 'auth']` on the route, `auth` goes ahead of the throttle, as in Laravel, and so ahead of what stands between them. The user is then looked up before the tenant is known. `dartisan route:list` shows the order that runs. To keep yours before `auth`, name its type in `m.priority([ChooseTenant])`, or let it implement `PrioritizedMiddleware` with `MiddlewarePriority.authenticate` and write it before `auth`. A global middleware (`m.use`) runs before all of these, as it did.
- `daravel_permission`: `syncRoles` and `syncPermissions` of a model whose row was deleted since it was read throw a `ModelNotFoundException`, a `404` for a request. They gave the roles to nobody, or to the next model with that key.

### Fixed

- `daravel_permission`: `AddPermissionTeamFields` keeps a `model_id` that the application made a text also on SQLite. The new tables had a column of whole numbers there, which made the key `007` a `7`.
- `daravel_permission`: `assignRole` and `givePermissionTo` with several give all of them or, when one is gone meanwhile, none. The ones before it were stored, and a check did not see them until the cached permissions ran out.
- Auth: of two calls of `Auth.user()` that run at once, one that fails no longer takes away the user whom the other one found.
- `daravel_session`: what a request puts under a dotted key and forgets again is freed at once, not at the end of the request.
