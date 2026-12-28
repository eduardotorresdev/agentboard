//! `release.upload` and `release.submit` (docs/mac-build.md, "Release (host)"): the App Store
//! Connect API over HTTPS, so any host can do them, with the key the vault syncs.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use base64::{engine::general_purpose::URL_SAFE_NO_PAD, engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Map, Value};

use connections::{Reply, ToolDefinition, ToolProvider, ToolResult, Uuid};

use crate::board_protocol::{IntentArgs, IntentError, IntentResult};
use crate::build_sign::{load_key, AppStoreKey};
use crate::orchestrator::{Orchestrator, Turn};

const BASE: &str = "https://api.appstoreconnect.apple.com";
/// Apple caps a token's life at 20 minutes.
const LIFETIME: u64 = 20 * 60;
/// How long processing may take before the upload answers with the state it reached.
const PROCESSING: Duration = Duration::from_secs(60 * 60);

fn failed(message: impl Into<String>) -> IntentError {
    IntentError { code: "failed".into(), message: message.into() }
}

fn invalid(message: impl Into<String>) -> IntentError {
    IntentError { code: "invalid".into(), message: message.into() }
}

/// An ES256 token for the App Store Connect API, signed with the `.p8` (PKCS#8 PEM).
pub fn token(key: &AppStoreKey, now: u64) -> Result<String, String> {
    use ring::signature::{EcdsaKeyPair, ECDSA_P256_SHA256_FIXED_SIGNING};
    let body: String = key.p8.lines().filter(|line| !line.starts_with("-----")).map(str::trim).collect();
    let der = STANDARD.decode(body).map_err(|_| "The App Store Connect key isn't a valid .p8.")?;
    let rng = ring::rand::SystemRandom::new();
    let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &der, &rng).map_err(|_| "The App Store Connect key isn't a valid .p8.")?;
    let header = json!({"alg": "ES256", "kid": key.key_id, "typ": "JWT"});
    let claims = json!({"iss": key.issuer_id, "iat": now, "exp": now + LIFETIME, "aud": "appstoreconnect-v1"});
    let signed = format!("{}.{}", URL_SAFE_NO_PAD.encode(header.to_string()), URL_SAFE_NO_PAD.encode(claims.to_string()));
    let signature = pair.sign(&rng, signed.as_bytes()).map_err(|_| "Could not sign the token.")?;
    Ok(format!("{signed}.{}", URL_SAFE_NO_PAD.encode(signature.as_ref())))
}

pub struct Api {
    pub base: String,
    /// A token for one call: one made at the start would expire while a build processes.
    pub token: Box<dyn Fn() -> Result<String, String>>,
    /// Between two looks at processing.
    pub poll: Duration,
}

impl Api {
    fn call(&self, method: &str, path: &str, body: Option<Value>) -> Result<Value, IntentError> {
        let request = ureq::request(method, &format!("{}{path}", self.base)).set("Authorization", &format!("Bearer {}", (self.token)().map_err(failed)?));
        let answer = match body {
            Some(body) => request.send_json(body),
            None => request.call(),
        };
        match answer {
            Ok(response) => Ok(response.into_json().unwrap_or(Value::Null)),
            Err(ureq::Error::Status(status, response)) => {
                let body: Value = response.into_json().unwrap_or_default();
                let detail = body["errors"][0]["detail"].as_str().or(body["errors"][0]["title"].as_str()).unwrap_or("no detail").to_string();
                Err(failed(format!("App Store Connect answered {status} to {method} {path}: {detail}")))
            }
            Err(error) => Err(failed(format!("Could not reach App Store Connect: {error}"))),
        }
    }
}

fn id(answer: &Value) -> Result<String, IntentError> {
    answer["data"]["id"].as_str().map(String::from).ok_or_else(|| failed("App Store Connect answered without an id."))
}

/// Bundle id, version and build number from `Payload/<App>.app/Info.plist`.
pub fn bundle(ipa: &Path) -> Result<(String, String, String), IntentError> {
    let unreadable = || invalid(format!("{} isn't a readable .ipa.", ipa.display()));
    let mut archive = zip::ZipArchive::new(File::open(ipa).map_err(|_| unreadable())?).map_err(|_| unreadable())?;
    let name = archive
        .file_names()
        .find(|name| name.starts_with("Payload/") && name.ends_with(".app/Info.plist") && name.matches('/').count() == 2)
        .map(String::from)
        .ok_or_else(unreadable)?;
    let mut bytes = Vec::new();
    archive.by_name(&name).map_err(|_| unreadable())?.read_to_end(&mut bytes).map_err(|_| unreadable())?;
    let info = plist::Value::from_reader(std::io::Cursor::new(bytes)).map_err(|_| unreadable())?;
    let field = |key: &str| info.as_dictionary().and_then(|dict| dict.get(key)).and_then(|value| value.as_string()).map(String::from).ok_or_else(|| invalid(format!("The .ipa's Info.plist has no {key}.")));
    Ok((field("CFBundleIdentifier")?, field("CFBundleShortVersionString")?, field("CFBundleVersion")?))
}

/// Uploads the `.ipa` through `buildUploads` and waits for processing.
pub fn upload(api: &Api, ipa: &Path) -> Result<IntentResult, IntentError> {
    let (bundle_id, version, build) = bundle(ipa)?;
    let apps = api.call("GET", &format!("/v1/apps?filter[bundleId]={bundle_id}"), None)?;
    let app = apps["data"][0]["id"].as_str().ok_or_else(|| failed(format!("No app with the bundle id {bundle_id} in App Store Connect.")))?;
    // shortcut: iOS only; read the platform from the Info.plist when macOS or tvOS apps ship.
    let upload = id(&api.call("POST", "/v1/buildUploads", Some(json!({"data": {"type": "buildUploads",
        "attributes": {"cfBundleShortVersionString": version, "cfBundleVersion": build, "platform": "IOS"},
        "relationships": {"app": {"data": {"type": "apps", "id": app}}}}})))?)?;
    let size = std::fs::metadata(ipa).map_err(|error| failed(error.to_string()))?.len();
    // Always `.ipa`: without the extension Apple calls the package corrupt (ITMS-90168).
    let file_name = format!("{}.ipa", ipa.file_stem().map(|name| name.to_string_lossy().into_owned()).unwrap_or_else(|| "App".into()));
    let reserved = api.call("POST", "/v1/buildUploadFiles", Some(json!({"data": {"type": "buildUploadFiles",
        "attributes": {"assetType": "ASSET", "fileName": file_name, "fileSize": size, "uti": "com.apple.ipa"},
        "relationships": {"buildUpload": {"data": {"type": "buildUploads", "id": upload}}}}})))?;
    let file_id = id(&reserved)?;
    let mut file = File::open(ipa).map_err(|error| failed(error.to_string()))?;
    let operations = reserved["data"]["attributes"]["uploadOperations"].as_array().filter(|operations| !operations.is_empty()).ok_or_else(|| failed("App Store Connect gave nowhere to upload the .ipa."))?;
    for operation in operations {
        let (offset, length) = (operation["offset"].as_u64().unwrap_or(0), operation["length"].as_u64().unwrap_or(size));
        let mut part = vec![0; length as usize];
        file.seek(SeekFrom::Start(offset)).and_then(|_| file.read_exact(&mut part)).map_err(|error| failed(error.to_string()))?;
        let mut request = ureq::request(operation["method"].as_str().unwrap_or("PUT"), operation["url"].as_str().unwrap_or_default());
        for header in operation["requestHeaders"].as_array().into_iter().flatten() {
            request = request.set(header["name"].as_str().unwrap_or_default(), header["value"].as_str().unwrap_or_default());
        }
        request.send_bytes(&part).map_err(|error| failed(format!("The upload of a part failed: {error}")))?;
    }
    api.call("PATCH", &format!("/v1/buildUploadFiles/{file_id}"), Some(json!({"data": {"type": "buildUploadFiles", "id": file_id, "attributes": {"uploaded": true}}})))?;
    let started = Instant::now();
    loop {
        let answer = api.call("GET", &format!("/v1/buildUploads/{upload}"), None)?;
        let state = &answer["data"]["attributes"]["state"];
        // The state is an object ({state, errors}) in the API's docs; a plain string is read too.
        let name = state["state"].as_str().or(state.as_str()).unwrap_or("UNKNOWN").to_string();
        if name == "FAILED" {
            let errors: Vec<&str> = state["errors"].as_array().into_iter().flatten().filter_map(|error| error["description"].as_str().or(error["code"].as_str())).collect();
            return Err(failed(format!("App Store Connect failed to process build {build}: {}", errors.join("; "))));
        }
        if name == "COMPLETE" || started.elapsed() > PROCESSING {
            return Ok(IntentResult { build_number: Some(build), processing: Some(name.to_lowercase()), ..Default::default() });
        }
        std::thread::sleep(api.poll);
    }
}

/// Puts build `build` on App Store version `version` and sends that version to review.
pub fn submit(api: &Api, version: &str, build: &str) -> Result<IntentResult, IntentError> {
    let builds = api.call("GET", &format!("/v1/builds?filter[version]={build}&filter[preReleaseVersion.version]={version}&include=app"), None)?;
    let found = &builds["data"][0];
    let build_id = found["id"].as_str().ok_or_else(|| failed(format!("No build {build} of version {version} in App Store Connect.")))?;
    let app = found["relationships"]["app"]["data"]["id"].as_str().ok_or_else(|| failed("App Store Connect didn't say which app the build is of."))?;
    let versions = api.call("GET", &format!("/v1/apps/{app}/appStoreVersions?filter[versionString]={version}"), None)?;
    let version_id = versions["data"][0]["id"].as_str().ok_or_else(|| failed(format!("No App Store version {version}: create it in App Store Connect first.")))?;
    api.call("PATCH", &format!("/v1/appStoreVersions/{version_id}/relationships/build"), Some(json!({"data": {"type": "builds", "id": build_id}})))?;
    let submission = id(&api.call("POST", "/v1/reviewSubmissions", Some(json!({"data": {"type": "reviewSubmissions",
        "attributes": {"platform": "IOS"}, "relationships": {"app": {"data": {"type": "apps", "id": app}}}}})))?)?;
    api.call("POST", "/v1/reviewSubmissionItems", Some(json!({"data": {"type": "reviewSubmissionItems", "relationships": {
        "reviewSubmission": {"data": {"type": "reviewSubmissions", "id": submission}},
        "appStoreVersion": {"data": {"type": "appStoreVersions", "id": version_id}}}}})))?;
    let sent = api.call("PATCH", &format!("/v1/reviewSubmissions/{submission}"), Some(json!({"data": {"type": "reviewSubmissions", "id": submission, "attributes": {"submitted": true}}})))?;
    let state = sent["data"]["attributes"]["state"].as_str().unwrap_or("WAITING_FOR_REVIEW").to_lowercase();
    Ok(IntentResult { review: Some(state), ..Default::default() })
}

/// The `.ipa` an argument names: an id under `<data>/build-outputs` (signed on this machine) or
/// `<worktree>/.build-mac` (fetched from the Mac by the board), or a path inside `worktree`.
fn ipa_path(ipa: &str, worktree: Option<&str>, data_folder: &Path) -> Result<PathBuf, IntentError> {
    let plain_id = !ipa.is_empty() && ipa.chars().all(|c| c.is_ascii_alphanumeric() || c == '-' || c == '_');
    let fetched = worktree.map(|worktree| Path::new(worktree).join(".build-mac").join(ipa));
    let outputs = Some(data_folder.join("build-outputs").join(ipa)).into_iter().chain(fetched).find(|folder| folder.is_dir());
    if let (true, Some(outputs)) = (plain_id, outputs) {
        let found = std::fs::read_dir(&outputs).into_iter().flatten().flatten().map(|entry| entry.path()).find(|path| path.extension().is_some_and(|ext| ext == "ipa"));
        return found.ok_or_else(|| invalid(format!("The build {ipa} has no .ipa.")));
    }
    let worktree = worktree.ok_or_else(|| invalid(format!("No .ipa with the id {ipa}.")))?;
    let root = Path::new(worktree).canonicalize().map_err(|_| invalid("The worktree isn't on this machine."))?;
    let path = root.join(ipa).canonicalize().map_err(|_| invalid(format!("No file at {ipa}.")))?;
    (path.starts_with(&root) && path.is_file()).then_some(path).ok_or_else(|| invalid(format!("{ipa} isn't a file in the worktree.")))
}

/// Does `release.upload` or `release.submit` against the real API.
pub fn perform(intent: &str, args: &IntentArgs, data_folder: &Path) -> Result<IntentResult, IntentError> {
    let missing = |name: &str| invalid(format!("Missing “{name}”."));
    // Arguments first: a bad call fails the same with or without a key.
    let ipa = match intent {
        "release.upload" => Some(ipa_path(args.ipa.as_deref().ok_or_else(|| missing("ipa"))?, args.worktree.as_deref(), data_folder)?),
        _ => None,
    };
    let key = load_key(data_folder)?;
    let token = move || token(&key, SystemTime::now().duration_since(UNIX_EPOCH).map(|since| since.as_secs()).unwrap_or(0));
    let api = Api { base: BASE.into(), token: Box::new(token), poll: Duration::from_secs(30) };
    match ipa {
        Some(ipa) => upload(&api, &ipa),
        None => submit(&api, args.version.as_deref().ok_or_else(|| missing("version"))?, args.build.as_deref().ok_or_else(|| missing("build"))?),
    }
}

/// `app_store_upload` and `app_store_submit`, run by the core the agent is on.
pub(crate) struct AppStoreTools;

impl<'a> ToolProvider<Turn<'a>> for AppStoreTools {
    fn tools(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Vec<ToolDefinition> {
        vec![
            ToolDefinition::with_schema(
                "app_store_upload",
                "Uploads a signed .ipa to App Store Connect (TestFlight) . Answers at once; the build number and the processing state come to you as a message when Apple is done, which takes minutes. Don't upload again meanwhile.",
                json!({"type": "object", "properties": {
                    "ipa": {"type": "string", "description": "The .ipa's id from mac_sign, or its path in your worktree."},
                }, "required": ["ipa"]}),
            ),
            ToolDefinition::with_schema(
                "app_store_submit",
                "Puts an uploaded build on an App Store version and sends that version to review. The result has the review state.",
                json!({"type": "object", "properties": {
                    "version": {"type": "string", "description": "The App Store version, e.g. 1.2.0. It must exist in App Store Connect."},
                    "build": {"type": "string", "description": "The build number app_store_upload gave."},
                }, "required": ["version", "build"]}),
            ),
        ]
    }

    fn call(&mut self, turn: &mut Turn<'a>, name: &str, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        let Some(worktree) = turn.record(caller).map(|agent| agent.worktree.clone()) else {
            return reply.send(ToolResult::error("Only agents on the board can release."));
        };
        let text = |key: &str| arguments.get(key).and_then(Value::as_str).map(String::from);
        let args = IntentArgs { ipa: text("ipa"), version: text("version"), build: text("build"), worktree: Some(worktree), ..Default::default() };
        let intent = if name == "app_store_upload" { "release.upload" } else { "release.submit" };
        let data_folder = turn.data_folder.clone();
        let answer = |done: Result<IntentResult, IntentError>| done.map(|result| serde_json::to_string(&result).unwrap_or_default()).map_err(|error| error.message);
        if intent == "release.submit" {
            std::thread::spawn(move || reply.send(answer(perform(intent, &args, &data_folder)).map_or_else(ToolResult::error, ToolResult::text)));
            return;
        }
        // Uploading and processing outlast any tool call's clock: the result comes as a message.
        let handle = turn.handle.clone();
        std::thread::spawn(move || {
            let ipa = args.ipa.clone().unwrap_or_default();
            reply.send(ToolResult::text(format!("Uploading {ipa}. The result comes to you as a message when App Store Connect is done; don't upload it again meanwhile.")));
            let text = match answer(perform(intent, &args, &data_folder)) {
                Ok(result) => format!("App Store upload of {ipa} ended:\n{result}"),
                Err(error) => format!("App Store upload of {ipa} failed:\n{error}"),
            };
            handle.post(move |orchestrator: &mut Orchestrator, server| orchestrator.turn(server).tell(caller, text, None));
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::{BufRead, BufReader, Write};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};

    fn key() -> AppStoreKey {
        let rng = ring::rand::SystemRandom::new();
        let pkcs8 = ring::signature::EcdsaKeyPair::generate_pkcs8(&ring::signature::ECDSA_P256_SHA256_FIXED_SIGNING, &rng).unwrap();
        let p8 = format!("-----BEGIN PRIVATE KEY-----\n{}\n-----END PRIVATE KEY-----\n", STANDARD.encode(pkcs8.as_ref()));
        AppStoreKey { key_id: "KEY123".into(), issuer_id: "issuer".into(), team_id: "TEAM".into(), p8 }
    }

    #[test]
    fn release_token_shape_and_signature() {
        use ring::signature::{EcdsaKeyPair, KeyPair, UnparsedPublicKey, ECDSA_P256_SHA256_FIXED, ECDSA_P256_SHA256_FIXED_SIGNING};
        let key = key();
        let jwt = token(&key, 1_000).unwrap();
        let parts: Vec<&str> = jwt.split('.').collect();
        let decode = |part: &str| serde_json::from_slice::<Value>(&URL_SAFE_NO_PAD.decode(part).unwrap()).unwrap();
        assert_eq!(decode(parts[0]), json!({"alg": "ES256", "kid": "KEY123", "typ": "JWT"}));
        assert_eq!(decode(parts[1]), json!({"iss": "issuer", "iat": 1_000, "exp": 2_200, "aud": "appstoreconnect-v1"}));
        let der = STANDARD.decode(key.p8.lines().filter(|l| !l.starts_with("-----")).collect::<String>()).unwrap();
        let pair = EcdsaKeyPair::from_pkcs8(&ECDSA_P256_SHA256_FIXED_SIGNING, &der, &ring::rand::SystemRandom::new()).unwrap();
        let signature = URL_SAFE_NO_PAD.decode(parts[2]).unwrap();
        assert_eq!(signature.len(), 64);
        UnparsedPublicKey::new(&ECDSA_P256_SHA256_FIXED, pair.public_key().as_ref()).verify(format!("{}.{}", parts[0], parts[1]).as_bytes(), &signature).unwrap();
    }

    // On macOS the key comes from the user's real Keychain.
    #[cfg(not(target_os = "macos"))]
    #[test]
    fn release_without_key_asks_for_one() {
        let root = std::env::temp_dir().join(format!("release-nokey-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let args = IntentArgs { version: Some("1.0".into()), build: Some("7".into()), ..Default::default() };
        assert_eq!(perform("release.submit", &args, &root).unwrap_err().message, "Add an App Store Connect key in Settings.");
    }

    /// A fake API: answers each request by its "METHOD path" with `routes`, logs them in order.
    fn serve(routes: Vec<(&'static str, Value)>) -> (String, Arc<Mutex<Vec<String>>>) {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}", listener.local_addr().unwrap());
        let log = Arc::new(Mutex::new(Vec::new()));
        let (seen, own) = (log.clone(), base.clone());
        std::thread::spawn(move || {
            for stream in listener.incoming().flatten() {
                let mut reader = BufReader::new(stream.try_clone().unwrap());
                let mut line = String::new();
                reader.read_line(&mut line).unwrap();
                let mut length = 0;
                loop {
                    let mut header = String::new();
                    reader.read_line(&mut header).unwrap();
                    if let Some(value) = header.to_ascii_lowercase().strip_prefix("content-length:") {
                        length = value.trim().parse().unwrap();
                    }
                    if header.trim().is_empty() {
                        break;
                    }
                }
                let mut body = vec![0; length];
                reader.read_exact(&mut body).unwrap();
                let request = line.split_whitespace().take(2).collect::<Vec<_>>().join(" ");
                let answer = routes.iter().find(|(route, _)| request.starts_with(route)).map(|(_, answer)| answer.to_string()).unwrap_or_else(|| "{}".into()).replace("BASE", &own);
                seen.lock().unwrap().push(format!("{request} {}", String::from_utf8_lossy(&body)));
                let mut stream = stream;
                write!(stream, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{answer}", answer.len()).unwrap();
            }
        });
        (base, log)
    }

    fn api(base: &str) -> Api {
        Api { base: base.into(), token: Box::new(|| Ok("t".into())), poll: Duration::ZERO }
    }

    fn ipa(folder: &Path) -> PathBuf {
        let path = folder.join("App.ipa");
        let mut zip = zip::ZipWriter::new(File::create(&path).unwrap());
        zip.start_file("Payload/App.app/Info.plist", zip::write::SimpleFileOptions::default()).unwrap();
        let mut info = plist::Dictionary::new();
        for (key, value) in [("CFBundleIdentifier", "dev.example.app"), ("CFBundleShortVersionString", "1.2.0"), ("CFBundleVersion", "42")] {
            info.insert(key.into(), value.into());
        }
        plist::Value::Dictionary(info).to_writer_binary(&mut zip).unwrap();
        zip.finish().unwrap();
        path
    }

    #[test]
    fn release_ipa_id_fetched_from_the_mac_resolves_in_the_worktree() {
        let root = std::env::temp_dir().join(format!("release-fetched-{}", std::process::id()));
        let (worktree, data) = (root.join("worktree"), root.join("data"));
        let folder = worktree.join(".build-mac/sign-1");
        std::fs::create_dir_all(&folder).unwrap();
        std::fs::create_dir_all(&data).unwrap();
        std::fs::write(folder.join("App.ipa"), b"ipa").unwrap();
        let found = ipa_path("sign-1", worktree.to_str(), &data).unwrap();
        assert_eq!(found, folder.join("App.ipa"));
        assert!(ipa_path("sign-2", worktree.to_str(), &data).is_err());
        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    fn release_upload_request_sequence() {
        let folder = std::env::temp_dir().join(format!("release-upload-{}", std::process::id()));
        std::fs::create_dir_all(&folder).unwrap();
        // As a file with no extension, the way an older app left it on a host.
        let made = ipa(&folder);
        let ipa = folder.join("8c9f3860");
        std::fs::rename(made, &ipa).unwrap();
        let size = std::fs::metadata(&ipa).unwrap().len();
        let (base, log) = serve(vec![
            ("GET /v1/apps", json!({"data": [{"id": "app1"}]})),
            ("POST /v1/buildUploads", json!({"data": {"id": "up1"}})),
            ("POST /v1/buildUploadFiles", json!({"data": {"id": "file1", "attributes": {"uploadOperations": [
                {"method": "PUT", "url": "BASE/part", "offset": 0, "length": size, "requestHeaders": [{"name": "Content-Type", "value": "application/octet-stream"}]}]}}})),
            ("GET /v1/buildUploads/up1", json!({"data": {"attributes": {"state": {"state": "COMPLETE"}}}})),
        ]);
        let result = upload(&api(&base), &ipa).unwrap();
        assert_eq!(result.build_number.as_deref(), Some("42"));
        assert_eq!(result.processing.as_deref(), Some("complete"));
        let requests: Vec<String> = log.lock().unwrap().iter().map(|line| line.split(' ').take(2).collect::<Vec<_>>().join(" ")).collect();
        assert_eq!(requests, [
            "GET /v1/apps?filter[bundleId]=dev.example.app",
            "POST /v1/buildUploads",
            "POST /v1/buildUploadFiles",
            "PUT /part",
            "PATCH /v1/buildUploadFiles/file1",
            "GET /v1/buildUploads/up1",
        ]);
        assert!(log.lock().unwrap()[1].contains(r#""cfBundleVersion":"42""#));
        assert!(log.lock().unwrap()[2].contains(r#""fileName":"8c9f3860.ipa""#));
    }

    #[test]
    fn release_submit_request_sequence() {
        let (base, log) = serve(vec![
            ("GET /v1/builds", json!({"data": [{"id": "b1", "relationships": {"app": {"data": {"type": "apps", "id": "app1"}}}}]})),
            ("GET /v1/apps/app1/appStoreVersions", json!({"data": [{"id": "v1"}]})),
            ("POST /v1/reviewSubmissions", json!({"data": {"id": "s1"}})),
            ("POST /v1/reviewSubmissionItems", json!({"data": {"id": "i1"}})),
            ("PATCH /v1/reviewSubmissions/s1", json!({"data": {"id": "s1", "attributes": {"state": "WAITING_FOR_REVIEW"}}})),
        ]);
        let result = submit(&api(&base), "1.2.0", "42").unwrap();
        assert_eq!(result.review.as_deref(), Some("waiting_for_review"));
        let log = log.lock().unwrap();
        let requests: Vec<String> = log.iter().map(|line| line.split(' ').take(2).collect::<Vec<_>>().join(" ")).collect();
        assert_eq!(requests, [
            "GET /v1/builds?filter[version]=42&filter[preReleaseVersion.version]=1.2.0&include=app",
            "GET /v1/apps/app1/appStoreVersions?filter[versionString]=1.2.0",
            "PATCH /v1/appStoreVersions/v1/relationships/build",
            "POST /v1/reviewSubmissions",
            "POST /v1/reviewSubmissionItems",
            "PATCH /v1/reviewSubmissions/s1",
        ]);
        assert!(log[2].contains(r#"{"data":{"id":"b1","type":"builds"}}"#));
    }
}
