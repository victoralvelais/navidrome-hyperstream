//! Connect the app's provider requests to the installed Mornye backend.
use mornye_extensions::backend::Backend;
use serde_json::{Value, json};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Arc;

const METADATA_TIMEOUT_MS: u64 = 60_000;

pub(crate) fn dispatch(
    backend: &Backend,
    id: &str,
    request: &Value,
    downloads: &Path,
    reviewed_media: bool,
) -> Result<Value, String> {
    let operation = required_text(request, "op")?;
    let method = required_text(request, "method")?;
    let request_id = required_text(request, "request_id")?;
    let args = request["args"]
        .as_array()
        .ok_or("Missing provider arguments")?;
    let environment = backend.environment();
    let state = environment.download_state();
    let lease = Arc::new(state.acquire(request_id).map_err(message)?);
    let check = || lease.check_active().map_err(message);
    check()?;

    let result = match (operation, method) {
        (
            "call",
            "getTrack" | "getAlbum" | "getArtist" | "getPlaylist" | "handleUrl" | "searchTracks"
            | "customSearch" | "checkAvailability",
        ) => {
            let raw = backend
                .provider_call(
                    id,
                    method,
                    &request["args"].to_string(),
                    Some(Arc::clone(&lease)),
                    METADATA_TIMEOUT_MS,
                )
                .map_err(message)?;
            let mut response: Value = serde_json::from_str(&raw).map_err(message)?;
            if method == "checkAvailability" {
                // Prepared contexts belong to the native downloader, including
                // any connection information the provider uses for transfers.
                if let Some(response) = response.as_object_mut() {
                    response.remove("prepared_context");
                }
            }
            response
        }
        ("call", "hyperstreamResolve") | ("download", "hyperstreamDownload")
            if !supports_staged_media(id, reviewed_media) =>
        {
            unavailable()
        }
        ("call", "hyperstreamResolve") => {
            recording_id(args)?;
            json!({"prepare":true})
        }
        ("download", "hyperstreamDownload") => {
            let track_id = recording_id(args)?;
            let quality = args
                .get(1)
                .and_then(Value::as_str)
                .ok_or("Missing audio quality")?;
            if !matches!(quality, "LOSSLESS" | "HIGH") {
                return Err("Unsupported audio quality".into());
            }
            let (directory, output) = staging_paths(request, args, downloads)?;
            let _grant = environment.grant_temporary_download_directory(&directory)?;
            let native_request = json!({
                "item_id": request_id,
                "source": id,
                "service": id,
                "provider_track_id": track_id,
                "qobuz_id": if id == "qobuz-web" { track_id } else { "" },
                "tidal_id": if id == "tidal-web" { track_id } else { "" },
                "quality": quality,
                "output_dir": directory,
                "output_path": output,
                "output_ext": ".flac",
                "use_extensions": true,
                "use_fallback": false,
            });
            let raw = backend.download_by_strategy(&native_request.to_string(), &check)?;
            let response = serde_json::from_str(&raw).map_err(message)?;
            staged_response(response, id, track_id, &directory)?
        }
        _ => return Err("Unsupported provider operation".into()),
    };
    check()?;
    Ok(result)
}

fn required_text<'a>(request: &'a Value, key: &str) -> Result<&'a str, String> {
    request[key]
        .as_str()
        .filter(|text| !text.is_empty())
        .ok_or_else(|| format!("Missing {key}"))
}

fn message(error: impl std::fmt::Display) -> String {
    error.to_string()
}

fn recording_id(args: &[Value]) -> Result<&str, String> {
    args.first()
        .and_then(Value::as_str)
        .filter(|id| !id.is_empty() && id.len() <= 64 && id.bytes().all(|c| c.is_ascii_digit()))
        .ok_or_else(|| "Missing or invalid provider recording ID".into())
}

fn supports_staged_media(id: &str, reviewed_media: bool) -> bool {
    reviewed_media && matches!(id, "qobuz-web" | "tidal-web")
}

fn unavailable() -> Value {
    json!({
        "success": false,
        "error_code": "track_unavailable",
        "error_message": "This provider does not offer a supported clear audio download for this recording.",
    })
}

fn staging_paths(
    request: &Value,
    args: &[Value],
    downloads: &Path,
) -> Result<(PathBuf, PathBuf), String> {
    let requested = Path::new(required_text(request, "directory")?);
    let directory = fs::canonicalize(requested).map_err(message)?;
    if directory.parent() != Some(downloads) {
        return Err("Download directory is outside the private staging area".into());
    }
    let output = args
        .get(2)
        .and_then(Value::as_str)
        .map(Path::new)
        .ok_or("Missing audio output path")?;
    if output != requested.join("source.flac") {
        return Err("Invalid private audio output path".into());
    }
    let output = directory.join("source.flac");
    Ok((directory, output))
}

fn staged_response(
    response: Value,
    id: &str,
    track_id: &str,
    directory: &Path,
) -> Result<Value, String> {
    if response["success"] != true {
        let mut failure = match response["error_type"].as_str() {
            Some("verification_required") => json!({"needs_verification":true}),
            Some("timeout" | "network" | "server_busy" | "rate_limited" | "transfer_pending") => {
                json!({
                    "success": false,
                    "error_code": response["error_type"],
                })
            }
            _ => unavailable(),
        };
        if response["skip_fallback"] == true
            || response["error"]
                .as_str()
                .is_some_and(|e| e.starts_with(&format!("Fallback stopped by {id}: ")))
        {
            failure["skip_fallback"] = json!(true);
        }
        return Ok(failure);
    }
    if response["service"] != id
        || response["provider_track_id"] != track_id
        || response["already_exists"] == true
        || !response["decryption"].is_null()
        || !response["decryption_key"].is_null()
    {
        return Ok(unavailable());
    }
    let reported = Path::new(required_text(&response, "file_path")?);
    let path = fs::canonicalize(reported).map_err(message)?;
    let info = fs::symlink_metadata(reported).map_err(message)?;
    if path.parent() != Some(directory) || !info.is_file() || info.len() == 0 {
        return Err("Provider returned an invalid private audio file".into());
    }
    // Avoid leaking native metadata or transfer details through the FFI.
    Ok(json!({"success":true,"file_path":path}))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stopped_transfer_retains_fallback_policy_without_exposing_reason() {
        for response in [
            json!({"skip_fallback":true, "error":"private"}),
            json!({"error_type":"network","error":"Fallback stopped by tidal-web: private"}),
            json!({"error_type":"verification_required","skip_fallback":true}),
        ] {
            let result =
                staged_response(response.clone(), "tidal-web", "track", Path::new(".")).unwrap();
            assert_eq!(result["skip_fallback"], true);
            if response["error_type"] == "verification_required" {
                assert_eq!(result["needs_verification"], true);
            }
            assert!(!result.to_string().contains("private"));
        }
    }

    #[test]
    fn only_reviewed_qobuz_and_tidal_enable_staged_media() {
        for id in ["qobuz-web", "tidal-web"] {
            assert!(supports_staged_media(id, true));
            assert!(!supports_staged_media(id, false));
        }
        for id in ["amazon", "deezer", "other"] {
            assert!(!supports_staged_media(id, true));
        }
    }

    #[test]
    fn managed_dispatch_stages_synthetic_audio_and_honors_cancellation() {
        let storage = tempfile::tempdir().unwrap();
        let root = storage.path();
        let source = root.join("sources/qobuz-web");
        fs::create_dir_all(&source).unwrap();
        fs::write(
            source.join("manifest.json"),
            json!({
                "name": "qobuz-web",
                "version": "1.0.0",
                "description": "Synthetic native download fixture",
                "type": ["metadata_provider", "download_provider"],
                "permissions": {"file": true},
                "skipMetadataEnrichment": true,
            })
            .to_string(),
        )
        .unwrap();
        fs::write(source.join("index.js"), r#"
            registerExtension({
              getTrack(id) { return {id:id, name:"Synthetic track"}; },
              checkAvailability() { return {available:true, track_id:"123", prepared_context:{private:"fixture"}}; },
              download(id, quality, output) {
                if (id !== "123" || quality !== "LOSSLESS") throw Error("unexpected request");
                const path = output.replace(/\.flac$/, ".mp3");
                file.writeBytes(path, "SUQzZXhhbXBsZSBhdWRpbw==");
                return {success:true, file_path:path};
              }
            });
        "#).unwrap();
        let backend = Backend::new(
            &root.join("sources"),
            &root.join("data"),
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "1",
            mornye_extensions::RuntimeLimits::default(),
        )
        .unwrap();
        backend.load_all().unwrap();
        backend.set_enabled("qobuz-web", true).unwrap();
        let downloads = root.join("downloads");
        let directory = downloads.join("audio-test");
        fs::create_dir_all(&directory).unwrap();
        let downloads = downloads.canonicalize().unwrap();
        let invoke = |request: Value, reviewed_media| {
            dispatch(&backend, "qobuz-web", &request, &downloads, reviewed_media)
        };
        let metadata = invoke(
            json!({
                "op":"call", "method":"getTrack", "request_id":"meta", "args":["123"],
            }),
            false,
        )
        .unwrap();
        assert_eq!(metadata["provider_id"], "qobuz-web");
        assert_eq!(metadata["name"], "Synthetic track");
        let availability = invoke(
            json!({
                "op":"call", "method":"checkAvailability", "request_id":"available",
                "args":["", "Synthetic track", "", {}],
            }),
            false,
        )
        .unwrap();
        assert_eq!(availability["available"], true);
        assert!(availability.get("prepared_context").is_none());
        let request = json!({
            "op":"download", "method":"hyperstreamDownload", "request_id":"download",
            "args":["123", "LOSSLESS", directory.join("source.flac")],
            "directory": directory,
        });
        assert_eq!(
            invoke(request.clone(), false).unwrap()["error_code"],
            "track_unavailable"
        );
        backend
            .environment()
            .download_state()
            .cancel("download")
            .unwrap();
        assert_eq!(
            invoke(request.clone(), true).unwrap_err(),
            "download cancelled"
        );
        assert_eq!(fs::read_dir(&directory).unwrap().count(), 0);
        let mut request = request;
        request["request_id"] = "retry".into();
        let result = invoke(request, true).unwrap();
        assert_eq!(result["success"], true, "{result}");
        assert_eq!(
            fs::read(result["file_path"].as_str().unwrap()).unwrap(),
            b"ID3example audio"
        );
        backend.shutdown();
    }

    #[test]
    fn staging_rejects_root_and_path_overrides() {
        let root = tempfile::tempdir().unwrap();
        let root = root.path().canonicalize().unwrap();
        let job = root.join("audio-test");
        fs::create_dir(&job).unwrap();
        let args = |file: PathBuf| vec![json!("123"), json!("LOSSLESS"), json!(file)];
        assert!(
            staging_paths(
                &json!({"directory":job}),
                &args(job.join("source.flac")),
                &root
            )
            .is_ok()
        );
        assert!(
            staging_paths(
                &json!({"directory":job}),
                &args(root.join("source.flac")),
                &root
            )
            .is_err()
        );
        assert!(
            staging_paths(
                &json!({"directory":root}),
                &args(root.join("source.flac")),
                &root
            )
            .is_err()
        );
    }

    #[test]
    fn staged_audio_must_be_clear_and_preserve_provider_track_and_directory() {
        let staging = tempfile::tempdir().unwrap();
        let directory = staging.path().canonicalize().unwrap();
        let path = directory.join("source.flac");
        fs::write(&path, b"synthetic fixture").unwrap();
        let result = json!({"success":true,"service":"qobuz-web","provider_track_id":"123","file_path":path});
        assert_eq!(
            staged_response(result.clone(), "qobuz-web", "123", &directory).unwrap()["success"],
            true
        );
        assert_eq!(
            staged_response(result.clone(), "tidal-web", "123", &directory).unwrap()["error_code"],
            "track_unavailable"
        );
        assert_eq!(
            staged_response(result.clone(), "qobuz-web", "456", &directory).unwrap()["error_code"],
            "track_unavailable"
        );
        let mut encrypted = result;
        encrypted["decryption"] = json!({});
        assert_eq!(
            staged_response(encrypted, "qobuz-web", "123", &directory).unwrap()["error_code"],
            "track_unavailable"
        );
    }
}
