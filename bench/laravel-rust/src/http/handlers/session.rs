use laravel::cache;
use laravel::config::Section;
use laravel::prelude::*;
use serde::{Deserialize, Serialize};

use crate::config::Bench;
use crate::models::User;

#[derive(Serialize, Deserialize)]
pub struct Session {
    id: i64,
    name: String,
}

pub async fn show(Authenticated(user): Authenticated<User>, bench: Section<Bench>) -> laravel::Result<Json<Session>> {
    let session = cache::store(&bench.cache_store)?
        .remember(&format!("session:{}", user.id), 60.seconds(), async || {
            Ok(Session {
                id: user.id,
                name: user.name.clone(),
            })
        })
        .await?;

    Ok(Json(session))
}
