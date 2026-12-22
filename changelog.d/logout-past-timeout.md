### Fixed

- A logout is finished also when its request ran into its timeout and `HTTP_CANCEL_ON_TIMEOUT=enforce` cancelled the rest of its work: `guard.logout()` and `session.invalidate()`, `Auth.jwtGuard().invalidate()`, and `revokeCurrent()`, `revoke()` and `revokeAll()` of a token guard. The client still gets the 503. Call the logout outside `DB.transaction`: inside one, the cancel rolls it back or stops it halfway.
