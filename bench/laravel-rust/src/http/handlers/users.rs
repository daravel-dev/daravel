use laravel::db;
use laravel::hash::PasswordHash;
use laravel::model::create;
use laravel::prelude::*;

use crate::models::User;

pub async fn show(Params(id): Params<i64>) -> laravel::Result<Json<User>> {
    Ok(Json(User::find_or_fail(id).await?))
}

#[laravel::input(fills = User)]
#[validate(anyone)]
pub struct StoreUser {
    #[validate(required, max_length(255))]
    name: String,
    #[validate(required, email, max_length(255))]
    email: String,
}

pub async fn store(Valid(form): Valid<StoreUser>) -> laravel::Result<Json<User>> {
    // A stored hash is written as it is, so the benchmark inserts 'x' as
    // Daravel does and scenario 3 measures validation and the insert, not
    // bcrypt (a plain password here would be hashed).
    let user = db::transaction(async |_| {
        create!(User {
            password: PasswordHash::from("x"),
            ..form
        })
        .await
    })
    .await?;

    Ok(Json(user))
}
