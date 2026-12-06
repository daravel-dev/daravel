use laravel::prelude::*;

use crate::models::Post;

pub async fn index() -> laravel::Result<Json<Vec<Post>>> {
    let posts = Post::query()
        .with((Post::author, Post::comments))
        .order_by(Post::id)
        .limit(20)
        .get()
        .await?;

    Ok(Json(posts))
}
