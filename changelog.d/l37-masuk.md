### Upgrade notes

- `TokenGuard.pruneExpired()` also deletes the tokens that are past the global lifetime of the guard (`AUTH_TOKEN_EXPIRATION` or `expiration:`), whatever their `expires_at` says, as `sanctum:prune-expired` does: the guard refuses them already, but their rows stayed. The first run after the upgrade can delete many of them, also of tokens Laravel wrote to a shared table. Where a second guard has the same users and the same table and a longer lifetime, or none, prune with that one: its tokens would go too.

### Fixed

- `Auth.once` and `Auth.onceUsingId` set the user on the guard that was the active one when they were called, also when `Auth.useForRequest` chooses another before the user is found.
- `Gate.check`, `Gate.any` and `Gate.none` ask for the user once and check every ability for that user, as Laravel does within one call. Before, the user was asked for again with each ability, so one that was changed while an ability was being checked (`Auth.setUser`, `Auth.useForRequest`) counted for the abilities after it.
- `dartisan env:encrypt --readable` reads a quoted value to its closing quote, as the `.env` reader does: a quote behind it, in a comment (`A="x" # "`), or an escaped backslash in front of it (`A="C:\\"`) no longer makes the next variable a part of this one, which lost a line of a value that spans several.
- `Crypt.decryptString` gives a text back with the byte order mark (U+FEFF) it began with, as Laravel does; so does the decryption of a whole `.env` file.
- `TokenGuard.pruneExpired()` finds the tokens that ended by the global lifetime, and not only those whose own `expires_at` has passed.
