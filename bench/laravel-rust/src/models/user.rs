use laravel::auth::Authenticatable;
use laravel::hash::PasswordHash;
use laravel::model::model;
use laravel::time::Timestamp;

/// `users` row of the benchmark database (seeded by Daravel).
#[model]
pub struct User {
    pub id: i64,
    pub name: String,
    pub email: String,
    #[serde(skip)]
    pub password: PasswordHash,
    pub created_at: Option<Timestamp>,
    pub updated_at: Option<Timestamp>,
}

// Written out, since `#[derive(Authenticatable)]` needs a `remember_token`
// column and the benchmark's table has none.
impl Authenticatable for User {
    type Id = i64;

    fn auth_id(&self) -> i64 {
        self.id
    }

    fn auth_password(&self) -> Option<&PasswordHash> {
        Some(&self.password)
    }

    fn remember_token(&self) -> Option<&str> {
        None
    }
}
