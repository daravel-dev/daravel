use laravel::hash;
use laravel::prelude::*;
use serde_json::json;

use crate::models::User;

/// As Daravel's `Auth.retrieveByCredentials`: find the user, verify bcrypt.
/// `Auth::validate` does both in one call, but only with a session guard,
/// which a route of the `api` group does not have.
pub async fn store() -> laravel::Result<Response> {
    let user = User::first_where(User::email.eq("user1@bench.test")).await?;
    let valid = match &user {
        Some(user) => hash::check("bench-password", &user.password).await,
        None => false,
    };

    Ok(if valid {
        Json(json!({ "ok": true })).into_response()
    } else {
        (
            StatusCode::UNPROCESSABLE_ENTITY,
            Json(json!({ "message": "Invalid credentials." })),
        )
            .into_response()
    })
}
