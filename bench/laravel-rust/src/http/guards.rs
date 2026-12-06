use laravel::auth::RequestGuard;
use laravel::container::singleton;
use laravel::model::update;
use laravel::prelude::*;
use sha2::{Digest, Sha256};

use crate::config::Bench;
use crate::models::{PersonalAccessToken, User};

/// The class name Sanctum stores for a user's tokens.
const USER_TYPE: &str = "App\\Models\\User";

/// Bearer tokens of Sanctum's `personal_access_tokens` table, checked the
/// way Sanctum's guard checks them. The framework has no such guard of its
/// own, so this is its documented `RequestGuard` with Sanctum's steps: find
/// the row by the id before the `|`, compare the SHA-256 of the rest with
/// the stored hash, refuse an expired token, load the user, write
/// `last_used_at` when its second has changed.
#[singleton]
pub struct ApiTokens;

impl RequestGuard for ApiTokens {
    type User = User;

    async fn user(&self, request: &Request) -> laravel::Result<Option<User>> {
        let Some((id, secret)) = request.bearer_token().and_then(|token| token.split_once('|')) else {
            return Ok(None);
        };
        let Ok(id) = id.parse::<i64>() else {
            return Ok(None);
        };
        let Some(mut token) = PersonalAccessToken::find(id).await? else {
            return Ok(None);
        };

        let hash = hex::encode(Sha256::digest(secret));
        if !constant_time_eq(hash.as_bytes(), token.token.as_bytes())
            || token
                .expires_at
                .is_some_and(|expires_at| expires_at <= laravel::now().timestamp())
            || token.tokenable_type != USER_TYPE
        {
            return Ok(None);
        }

        let Some(user) = User::find(token.tokenable_id).await? else {
            return Ok(None);
        };

        // Sanctum saves `last_used_at` through Eloquent, which compares dates
        // to the second and sends no UPDATE while the row it read already
        // holds the current second. The same rule here; requests that read
        // the row at the same moment each see the old second and each write.
        let now = laravel::now().timestamp();
        if laravel::config().section::<Bench>().last_used_at
            && token
                .last_used_at
                .is_none_or(|last_used_at| last_used_at.as_second() != now.as_second())
        {
            update!(token { last_used_at: now }).await?;
        }

        Ok(Some(user))
    }
}

/// PHP's `hash_equals`: the time taken does not depend on where the two
/// differ.
fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    a.len() == b.len() && a.iter().zip(b).fold(0, |diff, (x, y)| diff | (x ^ y)) == 0
}
