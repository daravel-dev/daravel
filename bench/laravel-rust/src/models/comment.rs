use laravel::model::model;

#[model]
pub struct Comment {
    pub id: i64,
    pub post_id: i64,
    pub body: String,
}
