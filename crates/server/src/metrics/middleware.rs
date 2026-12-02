use std::sync::Arc;

use crate::server::AppState;
use axum::{
    body::Body,
    extract::{MatchedPath, State},
    http::Request,
    middleware::Next,
    response::IntoResponse,
};

// Axum middleware to track metrics
pub(crate) async fn track_metrics(
    State(app): State<Arc<AppState>>,
    req: Request<Body>,
    next: Next,
) -> impl IntoResponse {
    let axum_route = req
        .extensions()
        .get::<MatchedPath>()
        .map(|p| p.as_str()) // Gets the route name e.g. `/v1/resolution/{*name}`
        .unwrap_or("/UNSUPPORTED")
        .to_string();

    let route_labels = [axum_route.as_str()];

    // check timers too.
    let _guard = app
        .metrics()
        .request_latency
        .with_label_values(&route_labels)
        .start_timer();

    app.metrics()
        .requests_received
        .with_label_values(&route_labels)
        .inc();

    let response = next.run(req).await;
    let status = response.status();

    // save success/failure metrics
    if counts_as_success(status) {
        app.metrics()
            .requests_succeeded
            .with_label_values(&route_labels)
            .inc();
    } else {
        app.metrics()
            .requests_failed
            .with_label_values(&[axum_route.as_str(), status.as_str()])
            .inc();
    }

    response
}

/// Informational responses count as successes: a WebSocket upgrade leaves this
/// middleware as 101 Switching Protocols, which must not feed the error-rate
/// alert.
fn counts_as_success(status: axum::http::StatusCode) -> bool {
    status.is_informational() || status.is_success()
}

#[cfg(test)]
mod tests {
    use axum::http::StatusCode;

    #[test]
    fn websocket_upgrade_is_not_a_failed_request() {
        assert!(super::counts_as_success(StatusCode::SWITCHING_PROTOCOLS));
        assert!(super::counts_as_success(StatusCode::OK));
        assert!(!super::counts_as_success(StatusCode::FORBIDDEN));
        assert!(!super::counts_as_success(StatusCode::INTERNAL_SERVER_ERROR));
    }
}
