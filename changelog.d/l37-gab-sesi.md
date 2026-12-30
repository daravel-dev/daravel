### Upgrade notes

- A middleware of your own that has to run before `auth`, such as one that chooses the tenant or the connection whose users are looked up, may run after it now. That is so where a `throttle` stands before both: with `throttle:api` on the group and `[ChooseTenant(), 'auth']` on the route, `auth` goes ahead of the throttle, as in Laravel, and so ahead of what stands between them. The user is then looked up before the tenant is known. `dartisan route:list` shows the order that runs. To keep yours before `auth`, name its type in `m.priority([ChooseTenant])`, or let it implement `PrioritizedMiddleware` with `MiddlewarePriority.authenticate` and write it before `auth`. A global middleware (`m.use`) runs before all of these, as it did.
- `daravel_permission`: `syncRoles` and `syncPermissions` of a model whose row was deleted since it was read throw a `ModelNotFoundException`, a `404` for a request. They gave the roles to nobody, or to the next model with that key.

### Fixed

- Auth: when a user signs in twice at once (a double click) and the sign-in makes their password a new hash, such as the first one after `BCRYPT_ROUNDS` was raised, both sessions and remember cookies fit the hash that is stored. Since 1.36.1 the later of the two was made with the old hash, and `auth.session` signed that browser out again at its next request.
- `daravel_permission`: `AddPermissionTeamFields` keeps a `model_id` that the application made a text also on SQLite. The new tables had a column of whole numbers there, which made the key `007` a `7`.
- Auth, `daravel_permission`: a user whose key is the text `null` is found by a JWT, and named to `permission:assign` and its kin, as any other text is. Since 1.36.1 that was an internal error.
- `daravel_permission`: `assignRole` and `givePermissionTo` with several give all of them or, when one is gone meanwhile, none. The ones before it were stored, and a check did not see them until the cached permissions ran out.
- Auth: of two calls of `Auth.user()` that run at once, one that fails no longer takes away the user whom the other one found.
- `daravel_session`: what a request puts under a dotted key and forgets again is freed at once, not at the end of the request.
- Auth, `daravel_permission`, on SQLite: a model whose key is a text of digits longer than 64 bits hold is refused where the column of the token or the assignment is one of whole numbers, as other texts are. SQLite rounds such a number, and two neighbours were one.
