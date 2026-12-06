// The endpoints of bench/lib/bench_app.dart, as bench/laravel/overlay/routes/api.php
// has them (scenarios 2-6 and 14).

use laravel::auth::Authenticate;
use laravel::http::middleware::Throttle;
use laravel::prelude::*;

use crate::http::guards::ApiTokens;
use crate::http::handlers::{login, posts, session, users};

pub fn routes(route: &mut Router) {
    route.get("/users/{id}", users::show);
    route.post("/users", users::store);

    route.get("/posts", posts::index);

    route.get("/throttled", async || "ok").middleware(bench_throttle());

    route.post("/login", login::store);

    // Scenario 14: a Sanctum token (the personal_access_tokens row Daravel
    // seeds), the rate limiter and a cache read per request.
    route
        .get("/session", session::show)
        .middleware(Authenticate::via::<ApiTokens>())
        .middleware(bench_throttle());
}

/// Scenario 5: a limit high enough never to trigger, as in Daravel.
fn bench_throttle() -> Throttle {
    Throttle::per_minute(1 << 30).bucket("bench")
}
