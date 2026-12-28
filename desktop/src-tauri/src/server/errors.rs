use axum::http::StatusCode;
use axum::response::{IntoResponse, Response};
use axum::Json;
use serde::Serialize;
use thiserror::Error;

#[derive(Debug, Error)]
pub enum ApiError {
    #[error("Unauthorized")]
    Unauthorized,

    #[error("Invalid pairing token")]
    InvalidToken,

    #[error("Bad request: {0}")]
    BadRequest(String),

    #[error("Payload too large: {0}")]
    TooLarge(String),

    #[error("Unsupported media type")]
    Unsupported,

    #[error("Rate limit exceeded")]
    RateLimited,

    #[error("Internal server error: {0}")]
    Internal(String),

    #[error("Not found: {0}")]
    NotFound(String),

    #[error("Conflict: {message}")]
    Conflict {
        message: String,
        received_bytes: u64,
    },

    #[error("Insufficient storage: {0}")]
    InsufficientStorage(String),

    #[error("Range not satisfiable")]
    RangeNotSatisfiable(u64),
}

#[derive(Serialize)]
struct ErrorBody {
    error: ErrorDetail,
}

#[derive(Serialize)]
struct ErrorDetail {
    code: &'static str,
    message: String,
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        if let ApiError::Conflict { message, received_bytes } = self {
            let body = serde_json::json!({
                "error": {
                    "code": "offset_mismatch",
                    "message": message,
                },
                "received_bytes": received_bytes,
            });
            return (StatusCode::CONFLICT, Json(body)).into_response();
        }
        if let ApiError::RangeNotSatisfiable(total) = self {
            let mut resp = (StatusCode::RANGE_NOT_SATISFIABLE, Json(ErrorBody {
                error: ErrorDetail { code: "range_not_satisfiable", message: "Range not satisfiable".to_string() },
            })).into_response();
            if let Ok(val) = format!("bytes */{total}").parse() {
                resp.headers_mut().insert(axum::http::header::CONTENT_RANGE, val);
            }
            return resp;
        }

        let (status, code, message) = match self {
            ApiError::Unauthorized => (StatusCode::UNAUTHORIZED, "unauthorized", "Unauthorized".to_string()),
            ApiError::InvalidToken => (StatusCode::UNAUTHORIZED, "invalid_token", "Invalid or expired token".to_string()),
            ApiError::BadRequest(msg) => (StatusCode::BAD_REQUEST, "bad_request", msg),
            ApiError::TooLarge(msg) => (StatusCode::PAYLOAD_TOO_LARGE, "too_large", msg),
            ApiError::Unsupported => (StatusCode::UNSUPPORTED_MEDIA_TYPE, "unsupported", "Unsupported format".to_string()),
            ApiError::RateLimited => (StatusCode::TOO_MANY_REQUESTS, "rate_limited", "Rate limit exceeded".to_string()),
            ApiError::Internal(msg) => (StatusCode::INTERNAL_SERVER_ERROR, "internal", msg),
            ApiError::NotFound(msg) => (StatusCode::NOT_FOUND, "not_found", msg),
            ApiError::InsufficientStorage(msg) => (StatusCode::INSUFFICIENT_STORAGE, "insufficient_storage", msg),
            ApiError::Conflict { .. } | ApiError::RangeNotSatisfiable(_) => unreachable!(),
        };

        let body = Json(ErrorBody {
            error: ErrorDetail { code, message },
        });

        (status, body).into_response()
    }
}
