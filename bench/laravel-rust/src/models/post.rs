use laravel::model::{BelongsTo, HasMany, model};

use super::{Comment, User};

/// `posts` row; eager loads `author` and `comments` (scenario 4).
#[model]
pub struct Post {
    pub id: i64,
    pub user_id: i64,
    pub title: String,

    #[belongs_to(foreign_key = "user_id")]
    pub author: BelongsTo<User>,
    #[has_many]
    pub comments: HasMany<Comment>,
}
