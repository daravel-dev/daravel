use laravel::Application;
use laravel::foundation::ApplicationBuilder;

use crate::routes;

pub fn configure() -> ApplicationBuilder {
    Application::configure().with_routing(|routing, _| {
        routing
            // Scenario 1: outside any middleware group, as in Daravel.
            .routes(routes::web::routes)
            .api(routes::api::routes)
            .health("/up");
    })
}
