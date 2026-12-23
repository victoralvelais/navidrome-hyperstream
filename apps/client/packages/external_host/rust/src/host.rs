use mornye_extensions::environment::ExtensionEnvironment;
use mornye_extensions::ffmpeg::CommandResult;
use mornye_extensions::package::ExtensionPackage;
use mornye_extensions::{ExtensionRuntime, RuntimeLimits};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::HashMap;
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

type Slot = Arc<Mutex<Option<Arc<ExtensionRuntime>>>>;
pub struct Host {
    environment: ExtensionEnvironment,
    packages: PathBuf,
    downloads: PathBuf,
    runtimes: Mutex<HashMap<String, Slot>>,
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture() -> (tempfile::TempDir, Host) {
        let root = tempfile::tempdir().unwrap();
        let host = Host::new(
            &json!({"root":root.path(),"key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}),
        )
        .unwrap();
        let dir = host.directory("tidal-web").unwrap();
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("manifest.json"), json!({
            "name":"tidal-web","version":entry("tidal-web").unwrap()["version"],"displayName":"Test source", "description":"Synthetic test provider", "author":"Hyperstream tests",
            "type":["metadata_provider","download_provider"],"minAppVersion":"5.3.0",
            "permissions":{"network":["example.test"],"storage":true,"file":true}
        }).to_string()).unwrap();
        fs::write(dir.join("index.js"), r#"
            function fetchDownloadInfo(id, quality) {
                return {kind:'direct',directURL:'https://example.test/'+id+'.flac'};
            }
            function inferOutputExtension() { return '.flac'; }
            registerExtension({
                getTrack:function(id) { if(id === 'loop') { while(true) {} } return {id:id,name:'Song'}; },
                download:function(id,q,p,progress) { progress(50); var write=file.write(p,id); return write.success ? {success:true,file_path:p} : write; }
            });
        "#).unwrap();
        host.environment
            .set_setting("tidal-web", "_hyperstream_enabled", json!(true))
            .unwrap();
        (root, host)
    }
    fn call(method: &str, args: Value, id: &str) -> Value {
        json!({"op":"call","id":"tidal-web","method":method,"args":args,"request_id":id})
    }

    #[test]
    fn bandcamp_streams_only_the_configured_fan_collection() {
        let (_root, host) = fixture();
        let dir = host.directory("bandcamp").unwrap();
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("manifest.json"),
            include_str!("../../extensions/bandcamp/manifest.json"),
        )
        .unwrap();
        let mock = r#"
            function fixtureSong(id, title, isrc) {
                return {id, title, isrc, artist: 'Sewerslvt', albumId: 'album-1',
                    album: 'Skitzofrenia Simulation', duration: 231,
                    coverArt: 'https://bandcamp.com/api/subsonic/rest/getCoverArt.view?t=synthetic'};
            }
            const firstSong = fixtureSong('song-1', 'My Fvcked Up Head', ['USAAA2100001']);
            const secondSong = fixtureSong('song-2', 'I Break My Heart & Yours', ['USAAA2100002']);
            fetch = function (url) {
                const fields = Object.fromEntries(url.split('?')[1].split('&').map(pair =>
                    pair.split('=').map(decodeURIComponent)));
                if (!url.startsWith('https://bandcamp.com/api/subsonic/rest/') ||
                    fields.u !== 'fixture-fan' || fields.t !== utils.md5('fixture-secret' + fields.s) ||
                    url.includes('fixture-secret')) throw new Error('Incorrect request');
                const album = {id: 'album-1', name: 'Skitzofrenia Simulation', artist: 'Sewerslvt', songCount: 2};
                let result;
                if (url.includes('/search3.view?')) {
                    const artist = {id: 'artist-1', name: 'Sewerslvt'};
                    result = {searchResult3: {song: [firstSong, secondSong], album: [album], artist: [artist]}};
                } else if (url.includes('/getSong.view?') && fields.id === 'song-1') {
                    result = {song: firstSong};
                } else if (url.includes('/getAlbum.view?') && fields.id === 'album-1') {
                    result = {album: {...album, song: [secondSong, firstSong]}};
                } else if (url.includes('/getArtist.view?') && fields.id === 'artist-1') {
                    result = {artist: {id: fields.id, album: [album]}};
                } else {
                    throw new Error('Unexpected request');
                }
                return {ok: true, status: 200, json: () => ({'subsonic-response': {status: 'ok', ...result}})};
            };
        "#;
        fs::write(
            dir.join("index.js"),
            format!(
                "{}\n{}",
                mock,
                include_str!("../../extensions/bandcamp/index.js")
            ),
        )
        .unwrap();
        host.call(&json!({"op":"enable","id":"bandcamp","enabled":true}))
            .unwrap();
        let call = |method: &str, args: Value| {
            host.call(&json!({"op":"call","id":"bandcamp","method":method,"args":args,"request_id":"bandcamp-fixture"}))
                .unwrap()
        };
        let save = |username: &str| {
            host.call(&json!({"op":"save_settings","id":"bandcamp","values":{"username":username,"password":"fixture-secret"}}))
                .unwrap();
        };
        assert_eq!(
            call("customSearch", json!(["Sewerslvt", {}]))["error_code"],
            "bandcamp_credentials_required"
        );
        save("fixture-fan");
        let results = call("customSearch", json!(["Sewerslvt", {}]));
        assert_eq!(results["artists"][0]["name"], "Sewerslvt");
        assert_eq!(results["tracks"][0]["name"], "My Fvcked Up Head");
        assert!(results["tracks"][0]["cover_url"].is_null());
        assert!(!results.to_string().contains("fixture-fan"));
        let song_id = &results["tracks"][0]["id"];
        let album_id = &results["albums"][0]["id"];
        let artist_id = &results["artists"][0]["id"];
        assert_eq!(
            call("getArtist", json!([artist_id]))["albums"][0]["id"],
            *album_id
        );
        let album = call("getAlbum", json!([album_id]));
        assert_eq!(album["tracks"][0]["id"], results["tracks"][1]["id"]);
        assert_eq!(album["tracks"][1]["id"], *song_id);
        assert_eq!(
            call(
                "checkAvailability",
                json!(["USAAA2100099", "My Fvcked Up Head"])
            )["available"],
            false
        );
        assert_eq!(
            call(
                "checkAvailability",
                json!(["US-AAA-21-00001", "My Fvcked Up Head"])
            )["track_id"],
            *song_id
        );
        let resolved = call("hyperstreamResolve", json!([song_id]));
        let url = resolved["url"].as_str().unwrap();
        assert!(url.starts_with("https://bandcamp.com/api/subsonic/rest/stream.view?"));
        assert!(url.contains("&t=") && url.contains("&s=") && url.ends_with("&id=song-1"));
        assert!(!url.contains("fixture-secret"));
        assert_eq!(
            call("hyperstreamDownload", json!([song_id]))["error_code"],
            "bandcamp_stream_only"
        );
        save("other-fan");
        assert_eq!(
            call("hyperstreamResolve", json!([song_id]))["error_code"],
            "recording_unavailable"
        );
    }

    fn soundcloud_fixture() -> (tempfile::TempDir, Host) {
        let (root, host) = fixture();
        let dir = host.directory("soundcloud").unwrap();
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("manifest.json"),
            json!({
                "name":"soundcloud","version":"1.0.15","displayName":"SoundCloud test",
                "description":"Synthetic test provider", "author":"Hyperstream tests",
                "type":["metadata_provider","download_provider"],"minAppVersion":"4.9.1",
                "permissions":{"network":["example.test"],"storage":true,"file":true}
            })
            .to_string(),
        )
        .unwrap();
        fs::write(
            dir.join("index.js"),
            include_str!("../tests/fixtures/soundcloud.js"),
        )
        .unwrap();
        host.environment
            .set_setting("soundcloud", "_hyperstream_enabled", json!(true))
            .unwrap();
        (root, host)
    }
    fn sc_call(method: &str, args: Value) -> Value {
        json!({"op":"call","id":"soundcloud","method":method,"args":args,"request_id":"soundcloud-test"})
    }
    #[test]
    fn soundcloud_preserves_interleaved_playlist_positions_and_repeated_uploads() {
        let (_root, host) = soundcloud_fixture();
        let result = host
            .call(&sc_call("getPlaylist", json!(["complete"])))
            .unwrap();
        let tracks = result["tracks"].as_array().unwrap();
        assert_eq!(result["total_tracks"], 4);
        assert_eq!(
            tracks
                .iter()
                .map(|t| t["id"].as_str().unwrap())
                .collect::<Vec<_>>(),
            vec!["102", "101", "102", "103"]
        );
        assert_eq!(
            tracks
                .iter()
                .map(|t| t["track_number"].as_u64().unwrap())
                .collect::<Vec<_>>(),
            vec![1, 2, 3, 4]
        );
        for id in ["missing", "failed", "count"] {
            assert!(host.call(&sc_call("getPlaylist", json!([id]))).is_err());
        }
    }
    #[test]
    fn soundcloud_streams_progressive_audio_or_prepares_hls_and_rejects_previews() {
        let (_root, host) = soundcloud_fixture();
        let direct = host
            .call(&sc_call("hyperstreamResolve", json!(["1", "aac_160"])))
            .unwrap();
        assert_eq!(direct["url"], "https://example.test/audio");
        assert_eq!(direct["format"], "mp3");
        assert_eq!(direct["prepareOnFailure"], true);
        assert!(direct.get("bitrate_kbps").is_none());
        let with_bitrate = host
            .call(&sc_call("hyperstreamResolve", json!(["6", "aac_160"])))
            .unwrap();
        assert_eq!(with_bitrate["bitrate_kbps"], 128);
        assert_eq!(
            host.call(&sc_call("hyperstreamResolve", json!(["2", "aac_160"])))
                .unwrap(),
            json!({"prepare":true})
        );
        for id in ["3", "4", "5"] {
            let track = host.call(&sc_call("getTrack", json!([id]))).unwrap();
            assert_eq!(track["is_playable"], false);
            let audio = host
                .call(&sc_call("hyperstreamResolve", json!([id, "aac_160"])))
                .unwrap();
            assert_eq!(audio["error_code"], "track_unavailable");
        }
    }
    #[test]
    fn soundcloud_download_uses_existing_private_file_grant() {
        let (root, host) = soundcloud_fixture();
        let dir = root.path().join("downloads").join("soundcloud");
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("source.m4a");
        let result = host
            .call(
                &json!({"op":"download", "id":"soundcloud", "method":"hyperstreamDownload",
            "args":["2", "aac_160", path], "directory":dir,"request_id":"soundcloud-download"}),
            )
            .unwrap();
        assert_eq!(result["success"], true);
        assert_eq!(fs::read_to_string(path).unwrap(), "synthetic audio 2");
        assert_eq!(
            host.call(&sc_call(
                "hyperstreamDownload",
                json!(["3", "aac_160", "unused"])
            ))
            .unwrap()["error_code"],
            "track_unavailable"
        );
    }
    fn qobuz_fixture() -> (tempfile::TempDir, Host) {
        let (root, host) = fixture();
        let dir = host.directory("qobuz-web").unwrap();
        fs::create_dir_all(&dir).unwrap();
        fs::write(
            dir.join("manifest.json"),
            json!({
                "name":"qobuz-web","version":"1.2.27","displayName":"Qobuz test",
                "description":"Synthetic test provider","author":"Hyperstream tests",
                "type":["metadata_provider","download_provider"],"minAppVersion":"5.3.0",
                "permissions":{"network":["example.test"],"storage":true,"file":true}
            })
            .to_string(),
        )
        .unwrap();
        fs::write(
            dir.join("index.js"),
            include_str!("../tests/fixtures/qobuz.js"),
        )
        .unwrap();
        host.environment
            .set_setting("qobuz-web", "_hyperstream_enabled", json!(true))
            .unwrap();
        (root, host)
    }
    fn qobuz_call(method: &str, args: Value) -> Value {
        json!({"op":"call","id":"qobuz-web","method":method,"args":args,"request_id":"qobuz-test"})
    }
    #[test]
    fn qobuz_reports_each_failed_candidate_and_restores_fetch() {
        let (_root, host) = qobuz_fixture();
        let failed = host
            .call(&qobuz_call(
                "hyperstreamResolve",
                json!(["unavailable", "27"]),
            ))
            .unwrap();
        assert_eq!(failed["success"], false);
        assert_eq!(
            failed["error_message"],
            "All audio providers failed: Candidate timed out"
        );
        assert_eq!(
            failed["provider_failures"],
            json!([
                {"candidate":1,"quality":"27","message":"Candidate unavailable","code":"fixture_unavailable","retry_mode":"none"},
                {"candidate":2,"quality":"27","message":"Candidate timed out","code":"fixture_timeout","retry_mode":"retry"}
            ])
        );
        let state = host
            .call(&qobuz_call("getTrack", json!(["state"])))
            .unwrap();
        assert_eq!(state["fetchRestored"], true);
        assert_eq!(
            state["attempts"],
            json!([
                {"provider":"first","id":"unavailable","quality":"27"},
                {"provider":"second","id":"unavailable","quality":"27"}
            ])
        );

        let audio = host
            .call(&qobuz_call("hyperstreamResolve", json!(["selected", "6"])))
            .unwrap();
        assert_eq!(
            audio,
            json!({"url":"https://example.test/selected.flac","format":"flac"})
        );
        let state = host
            .call(&qobuz_call("getTrack", json!(["state"])))
            .unwrap();
        assert_eq!(state["fetchRestored"], true);
        assert_eq!(
            &state["attempts"].as_array().unwrap()[2..],
            &[
                json!({"provider":"first","id":"selected","quality":"6"}),
                json!({"provider":"second","id":"selected","quality":"6"})
            ]
        );
    }
    #[test]
    fn qobuz_propagates_verification_and_resolves_on_the_next_call() {
        let (_root, host) = qobuz_fixture();
        let verification = host
            .call(&qobuz_call("hyperstreamResolve", json!(["verify", "7"])))
            .unwrap_err();
        assert!(verification.contains("E_SESSION_VERIFICATION_REQUIRED"));
        let audio = host
            .call(&qobuz_call("hyperstreamResolve", json!(["selected", "7"])))
            .unwrap();
        assert_eq!(
            audio,
            json!({"url":"https://example.test/selected.flac","format":"flac"})
        );
    }
    fn youtube_fixture() -> (tempfile::TempDir, Host) {
        let (root, host) = fixture();
        let dir = host.directory("ytmusic-spotiflac").unwrap();
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("manifest.json"), json!({
            "name":"ytmusic-spotiflac","version":"2.4.7","displayName":"YouTube test", "description":"Synthetic test provider", "author":"Hyperstream tests",
            "type":["metadata_provider","download_provider"],"minAppVersion":"4.5.1",
            "permissions":{"network":["example.test"],"storage":true,"file":true}
        }).to_string()).unwrap();
        fs::write(dir.join("index.js"), r#"
            function requestInnerTubeAudioDownload(id) {
                if (id === 'failed') throw new Error('provider unavailable');
                return {extension:'.opus', mimeType:'audio/webm', url:'https://example.test/opus', bitrate:160000, alternatives:
                    id === 'opus' ? [] : [{extension:'.m4a', url:'https://example.test/'+id,
                        mimeType:id === 'video-only' ? 'video/mp4' : 'audio/mp4', ua:'Synthetic client', bitrate:id === 'invalid-bitrate' ? 10000001 : 127600}]};
            }
            function waitUntilAvailable() { return true; }
            function fetchVideoMetadataSync(id) { return {id:id, title:'User upload', duration:150}; }
            function sanitizeTrackBeforeReturn(t) { return {id:t.id, name:t.title || 'Upload', duration_ms:(t.duration || 0)*1000}; }
            var CONFIG = {clientVersion:'synthetic'}, MAX_CONTINUATION_PAGES = 2;
            var fixtureMode = '';
            function getRandomUserAgent() { return 'Synthetic client'; }
            function fetchJSONSync(url, options) { fixtureMode = JSON.parse(options.body).browseId; return {}; }
            function parseBrowseResponse() { return {name:'Practice', album:{total_tracks:4}, tracks:[{id:'a'},{id:'b'}], _continuationToken:'page2'}; }
            function fetchContinuationSync() { return fixtureMode === 'VLbroken' ? null : {}; }
            function parseContinuationResponse() { return {tracks:[{id:'a'},{id:'c'}], continuationToken:fixtureMode === 'VLloop' ? 'page2' : null}; }
            function parseItemExtended(t) { return t; }
            function applyBrowseCollectionMetadata() {}
            function searchFixture(query, options) {
                var videos = options && options.filter === 'videos';
                if (query === 'both-fail' || (query === 'general-fails' && !videos) || (query === 'videos-fail' && videos))
                    throw new Error('Synthetic category failure');
                return videos ? [
                    {id:'creator-upload', name:'First Artist x Second Artist Mashup', artists:'Independent Creator', item_type:'track'},
                    {id:'shared', name:'Same upload', item_type:'track'},
                    {id:'different-upload', name:'First Artist x Second Artist Mashup', item_type:'track'}
                ] : [
                    {id:'studio', name:'Catalog song', artists:'First Artist', item_type:'track'},
                    {id:'shared', name:'Same upload', item_type:'track'},
                    {id:'album', name:'Catalog album', item_type:'album'}
                ];
            }
            registerExtension({getTrack:function() { return {title:'Loading...'}; }, customSearch:searchFixture});
        "#).unwrap();
        host.environment
            .set_setting("ytmusic-spotiflac", "_hyperstream_enabled", json!(true))
            .unwrap();
        (root, host)
    }
    #[test]
    fn youtube_search_merges_creator_videos_with_catalog_results_without_duplicate_uploads() {
        let (_root, host) = youtube_fixture();
        let request = |query, options| json!({"op":"call","id":"ytmusic-spotiflac","method":"customSearch", "args":[query, options],"request_id":"search"});
        let results = host
            .call(&request("mashup", json!({"type":"all","limit":30})))
            .unwrap();
        let rows = results.as_array().unwrap();
        let ids: Vec<_> = rows.iter().map(|t| t["id"].as_str().unwrap()).collect();
        assert_eq!(
            ids,
            vec![
                "studio",
                "creator-upload",
                "shared",
                "album",
                "different-upload"
            ]
        );
        assert_eq!(rows[1]["artists"], "Independent Creator");
        assert_eq!(rows[3]["item_type"], "album");
        let bounded = host.call(&request("mashup", json!({"limit":2}))).unwrap();
        assert_eq!(bounded.as_array().unwrap().len(), 2);
        assert_eq!(bounded[1]["id"], "creator-upload");
        let filtered = host
            .call(&request("mashup", json!({"filter":"videos"})))
            .unwrap();
        assert_eq!(filtered.as_array().unwrap().len(), 3);
        assert_eq!(filtered[0]["id"], "creator-upload");
    }
    #[test]
    fn youtube_search_keeps_the_successful_category_when_the_other_fails() {
        let (_root, host) = youtube_fixture();
        let request = |query| json!({"op":"call","id":"ytmusic-spotiflac","method":"customSearch", "args":[query, {"limit":30}],"request_id":"search"});
        assert_eq!(
            host.call(&request("general-fails")).unwrap()[0]["id"],
            "creator-upload"
        );
        assert_eq!(
            host.call(&request("videos-fail")).unwrap()[0]["id"],
            "studio"
        );
        let error = host.call(&request("both-fail")).unwrap_err();
        assert!(
            error.contains("Synthetic category failure"),
            "The pinned runtime should preserve the thrown JavaScript message"
        );
    }
    #[test]
    fn youtube_stream_uses_m4a_with_request_context_or_prepares_audio() {
        let (_root, host) = youtube_fixture();
        let resolve = |id| {
            host.call(&json!({"op":"call","id":"ytmusic-spotiflac","method":"hyperstreamResolve", "args":[id,"best"],"request_id":id})).unwrap()
        };
        let direct = resolve("exact-upload");
        assert_eq!(direct["url"], "https://example.test/exact-upload");
        assert_eq!(direct["headers"]["User-Agent"], "Synthetic client");
        assert_eq!(direct["prepareOnFailure"], true);
        assert_eq!(direct["bitrate_kbps"], 128);
        assert!(resolve("invalid-bitrate").get("bitrate_kbps").is_none());
        assert_eq!(resolve("video-only"), json!({"prepare":true}));
        assert_eq!(resolve("opus"), json!({"prepare":true}));
        assert_eq!(resolve("failed"), json!({"prepare":true}));
    }
    #[test]
    fn youtube_pasted_upload_returns_metadata_without_placeholder_or_matching() {
        let (_root, host) = youtube_fixture();
        let track = host.call(&json!({"op":"call","id":"ytmusic-spotiflac","method":"getTrack", "args":["abcdefghijk"],"request_id":"track"})).unwrap();
        assert_eq!(
            track,
            json!({"id":"abcdefghijk", "name":"User upload", "duration_ms":150000})
        );
    }
    #[test]
    fn youtube_playlist_pagination_preserves_repeats_and_rejects_partial_pages() {
        let (_root, host) = youtube_fixture();
        let request = |id| json!({"op":"call","id":"ytmusic-spotiflac","method":"getPlaylist", "args":[id],"request_id":id});
        let playlist = host.call(&request("practice")).unwrap();
        assert_eq!(playlist["total_tracks"], 4);
        let ids: Vec<_> = playlist["tracks"]
            .as_array()
            .unwrap()
            .iter()
            .map(|t| t["id"].as_str().unwrap())
            .collect();
        assert_eq!(ids, vec!["a", "b", "a", "c"]);
        assert!(host.call(&request("broken")).is_err());
        assert!(host.call(&request("loop")).is_err());
    }
    #[test]
    fn real_js_adapter_resolves_and_preserves_identity() {
        let (_root, host) = fixture();
        assert_eq!(
            host.call(&call("getTrack", json!(["123"]), "one")).unwrap()["id"],
            "123"
        );
        assert_eq!(
            host.call(&call("hyperstreamResolve", json!(["123", "HIGH"]), "two"))
                .unwrap()["url"],
            "https://example.test/123.flac"
        );
    }
    #[test]
    fn tidal_keeps_old_package_until_verified_upgrade_is_activated() {
        let (_root, host) = fixture();
        let old = host.packages.join("tidal-web-1.2.14");
        let current = host.directory("tidal-web").unwrap();
        fs::rename(&current, &old).unwrap();
        let manifest_path = old.join("manifest.json");
        let manifest = fs::read_to_string(&manifest_path).unwrap();
        fs::write(
            &manifest_path,
            manifest.replace(
                entry("tidal-web").unwrap()["version"].as_str().unwrap(),
                "1.2.14",
            ),
        )
        .unwrap();
        let version = || {
            host.call(&json!({"op":"list"}))
                .unwrap()
                .as_array()
                .unwrap()
                .iter()
                .find(|provider| provider["id"] == "tidal-web")
                .unwrap()["installed_version"]
                .clone()
        };
        assert_eq!(version(), "1.2.14");
        assert_eq!(
            host.call(&call("getTrack", json!(["old"]), "old")).unwrap()["id"],
            "old"
        );
        host.call(&json!({"op":"save_settings","id":"tidal-web","values":{"countryCode":"GB"}}))
            .unwrap();
        host.call(&json!({"op":"enable","id":"tidal-web","enabled":false}))
            .unwrap();
        let staging = tempfile::tempdir_in(&host.packages).unwrap();
        fs::write(staging.path().join("manifest.json"), &manifest).unwrap();
        fs::write(staging.path().join("index.js"), "invalid syntax !!!").unwrap();
        let registration = host.slot("tidal-web");
        let mut slot = registration.lock().unwrap();
        let expected = entry("tidal-web").unwrap();
        assert!(
            host.activate_package("tidal-web", &expected, staging.path(), &mut slot)
                .is_err()
        );
        assert_eq!(version(), "1.2.14");
        fs::write(
            staging.path().join("index.js"),
            "function fetchDownloadInfo() {} function inferOutputExtension() {} registerExtension({download:function(){},getTrack: id => ({id, name:'Updated'})});",
        )
        .unwrap();
        host.activate_package("tidal-web", &expected, staging.path(), &mut slot)
            .unwrap();
        drop(slot);
        assert_eq!(version(), expected["version"]);
        assert!(!host.enabled("tidal-web").unwrap());
        assert!(old.join("index.js").is_file());
        assert_eq!(
            host.call(&json!({"op":"settings","id":"tidal-web"}))
                .unwrap()["values"]["countryCode"],
            "GB"
        );
        host.call(&json!({"op":"enable","id":"tidal-web","enabled":true}))
            .unwrap();
        assert_eq!(
            host.call(&call("getTrack", json!(["updated"]), "updated"))
                .unwrap()["name"],
            "Updated"
        );
    }

    #[test]
    fn amazon_and_deezer_stage_only_clear_audio() {
        let (_root, host) = fixture();
        for (id, script, quality) in [
            (
                "amazon",
                r#"
                function callZarzMedia(id) {
                    return {decryptionKey:id === 'clear' ? '' : 'protected'};
                }
                function callCustomMedia(id) {return callZarzMedia(id);}
                function inspect(id) { return callZarzMedia(id); }
            "#,
                "best",
            ),
            (
                "deezer",
                r#"
                function parseBoolean(value, fallback) {return typeof value === 'boolean' ? value : fallback;}
                function descriptorRequiresClientDecryption(descriptor) {return descriptor.requires_client_decryption === true;}
                function resolveDownloadDescriptor(id) {
                    return {success:true, direct_downloadable:id !== 'ambiguous',
                      requires_client_decryption:id === 'protected'};
                }
                function inspect(id) {return resolveDownloadDescriptor(id);}
            "#,
                "flac",
            ),
        ] {
            let dir = host.directory(id).unwrap();
            fs::create_dir_all(&dir).unwrap();
            fs::write(
                dir.join("manifest.json"),
                json!({
                    "name":id, "version":entry(id).unwrap()["version"], "displayName":"Test source",
                    "description":"Synthetic test provider", "author":"Hyperstream tests",
                    "type":["metadata_provider","download_provider"], "minAppVersion":"5.3.0",
                    "permissions":{"file":true}
                })
                .to_string(),
            )
            .unwrap();
            fs::write(dir.join("index.js"), format!(r#"
                {script}
                registerExtension({{
                    customSearch: query => [{{id:'clear', name:query}}],
                    checkAvailability: () => ({{available:true, track_id:'clear'}}),
                    download: function(id, quality, path) {{
                        try {{inspect(id);}} catch (e) {{return {{success:false,error_message:e.message}};}}
                        if (quality !== '{quality}') throw new Error('Unexpected quality');
                        var result = file.write(path, id);
                        return result.success ? {{success:true, file_path:path}} : result;
                    }}
                }});
            "#)).unwrap();
            host.call(&json!({"op":"enable","id":id,"enabled":true}))
                .unwrap();
            let call = |method: &str, args: Value| {
                host.call(&json!({"op":"call","id":id,"method":method,"args":args,
                    "request_id":"metadata-fixture"}))
                    .unwrap()
            };
            assert_eq!(call("customSearch", json!(["Song", {}]))[0]["name"], "Song");
            assert_eq!(
                call("checkAvailability", json!(["isrc", "Song", "Artist", {}]))["track_id"],
                "clear"
            );
            assert_eq!(
                call("hyperstreamResolve", json!(["clear"]))["prepare"],
                true
            );
            let staging = tempfile::tempdir_in(&host.downloads).unwrap();
            let output = staging.path().join("audio.flac");
            let download = |track| {
                host.call(&json!({"op":"download","id":id,"method":"hyperstreamDownload",
                    "args":[track,"LOSSLESS",&output],"directory":staging.path(),"request_id":"audio-fixture"}))
                    .unwrap()
            };
            assert_eq!(download("protected")["success"], false);
            if id == "deezer" {
                assert_eq!(download("ambiguous")["success"], false);
            }
            assert!(!output.exists());
            assert_eq!(download("clear")["success"], true);
            assert_eq!(fs::read_to_string(&output).unwrap(), "clear");
        }
    }

    #[test]
    fn retires_only_superseded_managed_generation() {
        let (_root, host) = fixture();
        let retained = json!({"directory":"tidal-web.gen-good"});
        let retired = json!({"directory":"tidal-web.gen-older"});
        for rec in [&retained, &retired] {
            fs::create_dir(host.packages.join(rec["directory"].as_str().unwrap())).unwrap();
        }
        host.retire("tidal-web", &retained, &retained);
        host.retire("tidal-web", &retired, &retained);
        assert!(host.packages.join("tidal-web.gen-good").is_dir());
        assert!(!host.packages.join("tidal-web.gen-older").exists());
        let legacy = host.state(&entry("tidal-web").unwrap()).unwrap();
        host.retire("tidal-web", &legacy["active"], &retained);
        assert!(host.directory("tidal-web").unwrap().exists());
    }
    #[test]
    fn failed_generation_rolls_back_after_restart() {
        let (root, host) = fixture();
        let provider = entry("tidal-web").unwrap();
        let previous = host.state(&provider).unwrap()["active"].clone();
        let name = "tidal-web.gen-broken";
        let failed = host.packages.join(name);
        fs::create_dir(&failed).unwrap();
        fs::write(failed.join("manifest.json"), "{}").unwrap();
        fs::write(failed.join("index.js"), "invalid !!!").unwrap();
        host.save_state(
            "tidal-web",
            &json!({
                "active":{"version":"1.2.999","directory":name},"previous":previous
            }),
        )
        .unwrap();
        drop(host);
        let open = || {
            Host::new(
                &json!({"root":root.path(),"key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}),
            )
            .unwrap()
        };
        let restarted = open();
        assert_eq!(
            restarted
                .call(&call("getTrack", json!(["restored"]), "after-restart"))
                .unwrap()["id"],
            "restored"
        );
        drop(restarted);
        let after = open().state(&provider).unwrap();
        assert_eq!(after["active"], previous);
        assert_eq!(after["rolled_back_from"], "1.2.999");
    }
    #[test]
    fn strictly_newer_patches_only_for_supported_adapters() {
        assert!(patch_allowed("tidal-web", "1.2.9", "1.2.10"));
        for bad in [
            "1.2.9",
            "1.2.8",
            "1.3.0",
            "1.2.010",
            "1.2.10-beta",
            "../1.2.10",
        ] {
            assert!(!patch_allowed("tidal-web", "1.2.9", bad));
        }
        for id in ["amazon", "deezer", "bandcamp", "unknown"] {
            assert!(!patch_allowed(id, "1.2.9", "1.2.10"));
        }
    }
    #[test]
    fn rejects_unverified_package_and_unknown_provider() {
        let (root, host) = fixture();
        let bad = root.path().join("bad.sflx");
        fs::write(&bad, b"not the expected archive").unwrap();
        assert!(
            host.call(&json!({"op":"install","id":"qobuz-web","path":bad}))
                .unwrap_err()
                .contains("checksum")
        );
        assert!(
            host.call(&json!({"op":"enable","id":"../outside","enabled":true}))
                .is_err()
        );
    }
    #[test]
    fn cancellation_before_dispatch_retires_vm_and_retry_works() {
        let (_root, host) = fixture();
        host.call(&json!({"op":"cancel","request_id":"cancelled"}))
            .unwrap();
        assert!(
            host.call(&call("getTrack", json!(["loop"]), "cancelled"))
                .is_err()
        );
        assert_eq!(
            host.call(&call("getTrack", json!(["retry"]), "fresh"))
                .unwrap()["id"],
            "retry"
        );
    }
    #[test]
    fn disabling_provider_blocks_cached_runtime() {
        let (_root, host) = fixture();
        host.call(&call("getTrack", json!(["123"]), "one")).unwrap();
        host.call(&json!({"op":"enable","id":"tidal-web","enabled":false}))
            .unwrap();
        assert!(host.call(&call("getTrack", json!(["123"]), "two")).is_err());
    }
    #[test]
    fn encrypted_settings_survive_restart_without_plaintext_secret() {
        let (root, host) = fixture();
        host.call(&json!({"op":"save_settings","id":"tidal-web","values":{"apiKey":"synthetic-secret-123"}})).unwrap();
        fn inspect(dir: &Path) {
            for file in fs::read_dir(dir).unwrap() {
                let file = file.unwrap();
                if file.file_type().unwrap().is_dir() {
                    inspect(&file.path());
                } else {
                    assert!(
                        !String::from_utf8_lossy(&fs::read(file.path()).unwrap())
                            .contains("synthetic-secret-123")
                    );
                }
            }
        }
        inspect(&root.path().join("data"));
        drop(host);
        let reopened = Host::new(
            &json!({"root":root.path(),"key":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}),
        )
        .unwrap();
        assert_eq!(
            reopened.environment.settings("tidal-web").unwrap()["apiKey"],
            "synthetic-secret-123"
        );
    }
    #[test]
    fn grant_requires_pending_owned_callback() {
        let (_root, host) = fixture();
        assert!(
            host.call(
                &json!({"op":"grant","id":"tidal-web","state":"unowned","grant":"synthetic"})
            )
            .is_err()
        );
    }
    #[test]
    fn download_grants_reject_non_staging_directory() {
        let (root, host) = fixture();
        let request = json!({"op":"download","id":"tidal-web","method":"hyperstreamDownload", "request_id":"one",
            "directory":root.path(), "args":["123","LOSSLESS",root.path().join("outside.flac")]});
        assert!(
            host.call(&request)
                .unwrap_err()
                .contains("outside the private staging")
        );
    }
    #[test]
    fn download_grant_accepts_native_path_alias_and_is_revoked_after_call() {
        let (root, host) = fixture();
        let job = root.path().join("downloads").join("audio-test");
        fs::create_dir_all(&job).unwrap();
        let output = job.join("source.flac");
        let request = json!({"op":"download","id":"tidal-web","method":"hyperstreamDownload","request_id":"one",
            "directory":job,"args":["123","LOSSLESS",output]});
        assert_eq!(host.call(&request).unwrap()["success"], true);
        assert_eq!(fs::read_to_string(&output).unwrap(), "123");
        // An ordinary call has no temporary download grant.
        assert_eq!(
            host.call(&call(
                "hyperstreamDownload",
                json!(["blocked", "LOSSLESS", output]),
                "two"
            ))
            .unwrap()["success"],
            false
        );
        assert_eq!(fs::read_to_string(&output).unwrap(), "123");
    }
}
fn text<'a>(v: &'a Value, key: &str) -> Result<&'a str, String> {
    v[key].as_str().ok_or_else(|| format!("Missing {key}"))
}
fn err(e: impl std::fmt::Display) -> String {
    e.to_string()
}
fn catalog() -> Vec<Value> {
    serde_json::from_str(include_str!("../../assets/catalog.json")).unwrap()
}
fn entry(id: &str) -> Result<Value, String> {
    catalog()
        .into_iter()
        .find(|e| e["id"] == id)
        .ok_or("Unsupported provider".into())
}
fn triplet(s: &str) -> Option<[u32; 3]> {
    let mut parts = s.split('.');
    let mut result = [0; 3];
    for value in &mut result {
        let part = parts.next()?;
        *value = part.parse().ok()?;
        if part != value.to_string() {
            return None;
        }
    }
    parts.next().is_none().then_some(result)
}
fn patch_allowed(id: &str, base: &str, candidate: &str) -> bool {
    matches!(
        id,
        "spotify-web" | "tidal-web" | "soundcloud" | "qobuz-web" | "ytmusic-spotiflac"
    ) && matches!((triplet(base),triplet(candidate)),(Some([a,b,c]),Some([x,y,z])) if a==x && b==y && z>c)
}
fn execution_digest(dir: &Path) -> Result<String, String> {
    let mut digest = Sha256::new();
    for name in ["manifest.json", "index.js"] {
        let bytes = fs::read(dir.join(name)).map_err(err)?;
        digest.update((bytes.len() as u64).to_be_bytes());
        digest.update(bytes);
    }
    Ok(digest
        .finalize()
        .iter()
        .map(|b| format!("{b:02x}"))
        .collect())
}
fn contract(id: &str) -> Result<String, String> {
    let helpers: &[&str] = match id {
        "tidal-web" => &["fetchDownloadInfo", "inferOutputExtension"],
        "qobuz-web" => &["resolveDownloadInfo", "fetchProviderDownloadInfo"],
        "amazon" => &["callZarzMedia", "callCustomMedia"],
        "deezer" => &[
            "resolveDownloadDescriptor",
            "descriptorRequiresClientDecryption",
            "parseBoolean",
        ],
        "ytmusic-spotiflac" => &["requestInnerTubeAudioDownload", "fetchVideoMetadataSync"],
        "soundcloud" => &[
            "isFullPlayableTrack",
            "rankTranscodings",
            "fetchTrackData",
            "scGet",
            "resolveStreamURL",
        ],
        "spotify-web" | "bandcamp" => &[],
        _ => return Err("Unsupported provider".into()),
    };
    let mut checks: Vec<_> = helpers
        .iter()
        .map(|h| format!("typeof {h} === 'function'"))
        .collect();
    checks.push("['getTrack','customSearch','searchTracks','handleUrl'].some(k => typeof e[k] === 'function')".into());
    if id != "spotify-web" && id != "bandcamp" {
        checks.push("typeof e.download === 'function'".into());
    }
    let checks = checks.join(" && ");
    Ok(format!(
        "var hsCheckedRegister = registerExtension; registerExtension = function(e) {{ if (!({checks})) throw new Error('Incompatible provider contract'); return hsCheckedRegister(e); }};"
    ))
}
impl Host {
    pub fn new(request: &Value) -> Result<Self, String> {
        let root = Path::new(text(request, "root")?);
        fs::create_dir_all(root).map_err(err)?;
        let root = fs::canonicalize(root).map_err(err)?;
        let packages = root.join("packages");
        let downloads = root.join("downloads");
        fs::create_dir_all(&packages).map_err(err)?;
        fs::create_dir_all(&downloads).map_err(err)?;
        // Only this host owns these per-attempt directories. A cold start has
        // no live transfers; remove leftovers from a previous interrupted run.
        for item in fs::read_dir(&downloads).map_err(err)? {
            let item = item.map_err(err)?;
            let name = item.file_name().to_string_lossy().into_owned();
            if item.file_type().map_err(err)?.is_dir()
                && (name.starts_with("audio-") || name.starts_with("install-"))
            {
                fs::remove_dir_all(item.path()).map_err(err)?;
            }
        }
        // Compatibility version of the embedded runtime, separate from the app
        // version. Required-feature gates remain active.
        let environment =
            ExtensionEnvironment::new(&root.join("data"), text(request, "key")?, "5.3.1")
                .map_err(err)?;
        Ok(Self {
            environment,
            packages,
            downloads,
            runtimes: Mutex::default(),
        })
    }
    fn directory(&self, id: &str) -> Result<PathBuf, String> {
        let e = entry(id)?;
        Ok(self
            .packages
            .join(format!("{}-{}", id, text(&e, "version")?)))
    }
    fn state(&self, provider: &Value) -> Result<Value, String> {
        let id = text(provider, "id")?;
        match fs::read(self.packages.join(format!("{id}.active.json"))) {
            Ok(bytes) => {
                let state: Value = serde_json::from_slice(&bytes).map_err(err)?;
                for key in ["active", "previous"] {
                    let rec = &state[key];
                    if key == "previous" && rec.is_null() {
                        continue;
                    }
                    let version = text(rec, "version")?;
                    let name = text(rec, "directory")?;
                    if triplet(version).is_none()
                        || !(name == format!("{id}-{version}")
                            || name.strip_prefix(&format!("{id}.gen-")).is_some_and(|s| {
                                !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric())
                            }))
                    {
                        return Err("Invalid provider activation record".into());
                    }
                }
                return Ok(state);
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(err(e)),
        }
        let mut records = std::iter::once(&provider["version"])
            .chain(
                provider["previous_versions"]
                    .as_array()
                    .into_iter()
                    .flatten(),
            )
            .chain(std::iter::once(&provider["previous_version"]))
            .filter_map(Value::as_str)
            .filter_map(|version| {
                let name = format!("{id}-{version}");
                let dir = self.packages.join(&name);
                (dir.join("manifest.json").is_file() && dir.join("index.js").is_file())
                    .then(|| json!({"version":version,"directory":name}))
            });
        let active = records.next();
        let previous = records.find(|r| Some(r) != active.as_ref());
        Ok(json!({"active":active,"previous":previous}))
    }
    fn save_state(&self, id: &str, state: &Value) -> Result<(), String> {
        let mut tmp = tempfile::NamedTempFile::new_in(&self.packages).map_err(err)?;
        serde_json::to_writer(&mut tmp, state).map_err(err)?;
        tmp.as_file().sync_all().map_err(err)?;
        tmp.persist(self.packages.join(format!("{id}.active.json")))
            .map_err(err)?;
        Ok(())
    }
    fn installed_directory(&self, id: &str) -> Result<PathBuf, String> {
        let state = self.state(&entry(id)?)?;
        Ok(self.packages.join(
            state["active"]["directory"]
                .as_str()
                .ok_or("Install this provider in Music sources")?,
        ))
    }
    fn load_runtime(
        &self,
        dir: &Path,
        checked: Option<(&str, &str)>,
    ) -> Result<Arc<ExtensionRuntime>, String> {
        let manifest = fs::read_to_string(dir.join("manifest.json")).map_err(err)?;
        // Preserve the provider's callback protocol. The scoped authentication
        // browser captures it without registering that scheme globally.
        let source = fs::read_to_string(dir.join("index.js")).map_err(err)?;
        let check = if let Some((id, version)) = checked {
            let identity: Value = serde_json::from_str(&manifest).map_err(err)?;
            if identity["name"] != id || identity["version"] != version {
                return Err("Provider package identity did not match".into());
            }
            contract(id)?
        } else {
            String::new()
        };
        let source = format!("{}\n{check}\n{}", include_str!("adapter.js"), source);
        self.environment
            .load(&manifest, &source, RuntimeLimits::default())
            .map_err(err)
    }
    fn activate_package(
        &self,
        id: &str,
        expected: &Value,
        staging: &Path,
        slot: &mut Option<Arc<ExtensionRuntime>>,
    ) -> Result<(), String> {
        let current = self.state(&entry(id)?)?;
        let version = text(expected, "version")?;
        let candidate = self.load_runtime(staging, Some((id, version)))?;
        let generation = tempfile::Builder::new()
            .prefix(&format!("{id}.gen-"))
            .tempdir_in(&self.packages)
            .map_err(err)?;
        for item in fs::read_dir(staging).map_err(err)? {
            let item = item.map_err(err)?;
            fs::rename(item.path(), generation.path().join(item.file_name())).map_err(err)?;
        }
        let name = generation
            .path()
            .file_name()
            .unwrap()
            .to_string_lossy()
            .into_owned();
        if current["active"].is_null() {
            self.environment
                .set_setting(id, "_hyperstream_enabled", json!(true))
                .map_err(err)?;
        }
        let enabled = self.enabled(id)?;
        let checksum = execution_digest(generation.path())?;
        self.save_state(
            id,
            &json!({"active":{"version":version,"directory":name,"checksum":checksum},"previous":current["active"]}),
        )?;
        let _ = generation.keep();
        self.retire(id, &current["previous"], &current["active"]);
        if let Some(runtime) = slot.take() {
            runtime.shutdown();
        }
        if enabled {
            *slot = Some(candidate);
        } else {
            candidate.shutdown();
        }
        Ok(())
    }
    // Only remove a generated directory that the just-replaced pointer owned.
    // Legacy installs may belong to older application versions.
    fn retire(&self, id: &str, retired: &Value, retained: &Value) {
        let Some(name) = retired["directory"].as_str() else {
            return;
        };
        if retained["directory"] == name
            || !name
                .strip_prefix(&format!("{id}.gen-"))
                .is_some_and(|s| !s.is_empty() && s.bytes().all(|b| b.is_ascii_alphanumeric()))
        {
            return;
        }
        let path = self.packages.join(name);
        if fs::symlink_metadata(&path).is_ok_and(|m| m.file_type().is_dir())
            && fs::canonicalize(&path).is_ok_and(|p| p.parent() == Some(self.packages.as_path()))
        {
            let _ = fs::remove_dir_all(path);
        }
    }
    fn slot(&self, id: &str) -> Slot {
        self.runtimes
            .lock()
            .unwrap()
            .entry(id.into())
            .or_default()
            .clone()
    }
    fn runtime(
        &self,
        id: &str,
        slot: &mut Option<Arc<ExtensionRuntime>>,
    ) -> Result<Arc<ExtensionRuntime>, String> {
        if let Some(runtime) = slot {
            return Ok(runtime.clone());
        }
        if !self.enabled(id)? {
            return Err("Enable this provider in Music sources".into());
        }
        let state = self.state(&entry(id)?)?;
        let load = |rec: &Value| {
            let name = text(rec, "directory")?;
            let checked = name
                .starts_with(&format!("{id}.gen-"))
                .then(|| (id, rec["version"].as_str().unwrap()));
            let dir = self.packages.join(name);
            if checked.is_some() && rec["checksum"] != execution_digest(&dir)? {
                return Err("Installed provider checksum did not match".into());
            }
            self.load_runtime(&dir, checked)
        };
        if state["active"].is_null() {
            return Err("Install this provider in Music sources".into());
        }
        let runtime = match load(&state["active"]) {
            Ok(runtime) => runtime,
            Err(error) if !state["previous"].is_null() => {
                let previous = load(&state["previous"])
                    .map_err(|e| format!("{error}; rollback failed: {e}"))?;
                self.save_state(id,&json!({"active":state["previous"],"rolled_back_from":state["active"]["version"]}))?;
                self.retire(id, &state["active"], &state["previous"]);
                previous
            }
            Err(error) => return Err(error),
        };
        *slot = Some(runtime.clone());
        Ok(runtime)
    }
    fn enabled(&self, id: &str) -> Result<bool, String> {
        Ok(self
            .environment
            .settings(id)
            .map_err(err)?
            .get("_hyperstream_enabled")
            == Some(&Value::Bool(true)))
    }
    pub fn call(&self, r: &Value) -> Result<Value, String> {
        match text(r, "op")? {
            "list" => {
                return Ok(Value::Array(
                    catalog()
                        .into_iter()
                        .map(|mut e| {
                            let id = e["id"].as_str().unwrap().to_owned();
                            let state = self.state(&e)?;
                            let version = state["active"]["version"].as_str();
                            e["rolled_back_from"] = state["rolled_back_from"].clone();
                            e["installed"] = json!(version.is_some());
                            e["installed_version"] = json!(version);
                            e["enabled"] = json!(self.enabled(&id).unwrap_or(false));
                            Ok::<Value, String>(e)
                        })
                        .collect::<Result<Vec<_>, _>>()?,
                ));
            }
            "ffmpeg_poll" => {
                return serde_json::from_str(
                    &self
                        .environment
                        .ffmpeg_commands()
                        .wait_pending_json(0)
                        .map_err(err)?,
                )
                .map_err(err);
            }
            "ffmpeg_active" => {
                return Ok(json!(
                    self.environment
                        .ffmpeg_commands()
                        .get(text(r, "command_id")?)
                        .map_err(err)?
                        .is_some()
                ));
            }
            "ffmpeg_complete" => {
                self.environment
                    .ffmpeg_commands()
                    .complete(
                        text(r, "command_id")?,
                        CommandResult {
                            success: r["success"] == true,
                            output: r["output"].as_str().unwrap_or("").into(),
                            error: r["error"].as_str().unwrap_or("").into(),
                        },
                    )
                    .map_err(err)?;
                return Ok(Value::Null);
            }
            "cancel" => {
                self.environment
                    .download_state()
                    .cancellation
                    .cancel(text(r, "request_id")?)
                    .map_err(err)?;
                return Ok(Value::Null);
            }
            _ => {}
        }
        let id = text(r, "id")?;
        let expected = entry(id)?;
        if r["op"] == "pending" {
            return serde_json::to_value(self.environment.pending_auth(id).map_err(err)?)
                .map_err(err);
        }
        let slot = self.slot(id);
        let mut slot = slot.lock().map_err(|_| "Provider lock failed")?;
        match text(r, "op")? {
            "install" => {
                let path = Path::new(text(r, "path")?);
                let selected = if r["update"].is_null() {
                    &expected
                } else {
                    if !patch_allowed(
                        id,
                        text(&expected, "version")?,
                        text(&r["update"], "version")?,
                    ) {
                        return Err("Unsupported provider update".into());
                    }
                    &r["update"]
                };
                let version = text(selected, "version")?;
                let state = self.state(&expected)?;
                if let Some(current) = state["active"]["version"].as_str() {
                    if triplet(version) < triplet(current) {
                        return Err("Provider downgrades are unsupported".into());
                    }
                }
                if state["rolled_back_from"] == version {
                    return Err("This provider version previously failed validation".into());
                }
                let mut bytes = Vec::new();
                fs::File::open(path)
                    .map_err(err)?
                    .take(16 * 1024 * 1024 + 1)
                    .read_to_end(&mut bytes)
                    .map_err(err)?;
                let hash: String = Sha256::digest(&bytes)
                    .iter()
                    .map(|b| format!("{b:02x}"))
                    .collect();
                if bytes.len() > 16 * 1024 * 1024 || hash != text(selected, "sha256")? {
                    return Err("Provider package checksum did not match".into());
                }
                if state["active"]["version"] == version {
                    return Ok(Value::Null);
                }
                // Parse exactly the verified bytes even if the original path changes.
                let mut archive = tempfile::Builder::new()
                    .suffix(".sflx")
                    .tempfile_in(&self.packages)
                    .map_err(err)?;
                archive.write_all(&bytes).map_err(err)?;
                let mut package = ExtensionPackage::open(archive.path()).map_err(err)?;
                if package.manifest.name != id || package.manifest.version != version {
                    return Err("Provider package identity did not match".into());
                }
                let staging = tempfile::tempdir_in(&self.packages).map_err(err)?;
                package.extract(staging.path(), &|| Ok(())).map_err(err)?;
                self.activate_package(id, selected, staging.path(), &mut slot)?;
                Ok(Value::Null)
            }
            "enable" => {
                self.environment
                    .set_setting(id, "_hyperstream_enabled", r["enabled"].clone())
                    .map_err(err)?;
                if let Some(runtime) = slot.take() {
                    runtime.shutdown();
                }
                Ok(Value::Null)
            }
            "settings" => {
                let manifest: Value = serde_json::from_str(
                    &fs::read_to_string(self.installed_directory(id)?.join("manifest.json"))
                        .map_err(err)?,
                )
                .map_err(err)?;
                Ok(
                    json!({"fields":manifest["settings"],"values":self.environment.settings(id).map_err(err)?}),
                )
            }
            "save_settings" => {
                for (key, value) in r["values"].as_object().ok_or("Missing settings")? {
                    if !key.starts_with('_') {
                        self.environment
                            .set_setting(id, key, value.clone())
                            .map_err(err)?;
                    }
                }
                if let Some(runtime) = slot.take() {
                    runtime.shutdown();
                }
                Ok(Value::Null)
            }
            op => {
                let runtime = self.runtime(id, &mut slot)?;
                let result = (|| match op {
                    "verify" => {
                        runtime
                            .preflight_signed_session(None, 60_000)
                            .map_err(err)?;
                        serde_json::to_value(self.environment.pending_auth(id).map_err(err)?)
                            .map_err(err)
                    }
                    "grant" => {
                        let owner = self
                            .environment
                            .resolve_callback_state(text(r, "state")?, false)
                            .map_err(err)?;
                        if owner != id {
                            return Err("Verification belongs to a different provider".into());
                        }
                        self.environment
                            .set_session_grant(id, text(r, "grant")?)
                            .map_err(err)?;
                        let value = runtime
                            .call("hyperstreamCompleteGrant", "[]", None, 60_000)
                            .map_err(err)?;
                        serde_json::from_str(&value).map_err(err)
                    }
                    "call" | "download" => {
                        let request_id = text(r, "request_id")?;
                        let lease = Arc::new(
                            self.environment
                                .download_state()
                                .cancellation
                                .acquire(request_id)
                                .map_err(err)?,
                        );
                        let method = text(r, "method")?;
                        if id == "bandcamp" && (op == "download" || method == "hyperstreamDownload")
                        {
                            return Ok(
                                json!({"success":false,"error_code":"bandcamp_stream_only"}),
                            );
                        }
                        if ![
                            "getTrack",
                            "getAlbum",
                            "getArtist",
                            "getPlaylist",
                            "handleUrl",
                            "searchTracks",
                            "customSearch",
                            "checkAvailability",
                            "hyperstreamResolve",
                            "hyperstreamDownload",
                        ]
                        .contains(&method)
                        {
                            return Err("Unsupported provider operation".into());
                        }
                        if [
                            "checkAvailability",
                            "hyperstreamResolve",
                            "hyperstreamDownload",
                        ]
                        .contains(&method)
                            && runtime
                                .preflight_signed_session(Some(lease.clone()), 60_000)
                                .map_err(|e| format!("signed-session-preflight: {e}"))?
                        {
                            return Ok(json!({"needs_verification":true,"session_preflight":true}));
                        }
                        let args = r["args"].to_string();
                        let value = if op == "download" {
                            let requested_directory = Path::new(text(r, "directory")?);
                            let directory = fs::canonicalize(requested_directory).map_err(err)?;
                            if !directory.starts_with(&self.downloads)
                                || directory == self.downloads
                            {
                                return Err(
                                    "Download directory is outside the private staging area".into(),
                                );
                            }
                            let _grant = self
                                .environment
                                .grant_temporary_download_directory(requested_directory)?;
                            runtime
                                .call_download(method, &args, Some(lease), 120_000)
                                .map_err(err)?
                        } else {
                            runtime
                                .call(method, &args, Some(lease), 60_000)
                                .map_err(err)?
                        };
                        serde_json::from_str(&value).map_err(err)
                    }
                    _ => Err("Unknown operation".into()),
                })();
                if result.is_err() {
                    runtime.shutdown();
                    *slot = None;
                }
                result
            }
        }
    }
}
