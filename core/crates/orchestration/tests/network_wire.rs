//! What the project network intents look like on the wire (docs/project-network.md,
//! "Implementation (v1)"): the exact JSON keys the Swift client reads and writes, the golden
//! files in `core/fixtures/orchestration`, and that no log of an intent carries a secret.
//! Nothing here reaches the network engine.

use std::path::PathBuf;

use connections::Uuid;
use orchestration::project_network::{NetworkMode, NetworkState, NetworkStatus, ProjectNetwork, VpnAuth, VpnProfile, VpnSecret};
use orchestration::*;
use serde::{de::DeserializeOwned, Serialize};
use serde_json::{json, Value};

fn golden(name: &str) -> Value {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/orchestration").join(format!("{name}.json"));
    serde_json::from_str(&std::fs::read_to_string(&path).unwrap_or_else(|error| panic!("{}: {error}", path.display()))).unwrap()
}

/// Decodes the fixture and encodes it again: nothing lost, nothing added.
fn round_trip<T: DeserializeOwned + Serialize>(name: &str) -> T {
    let golden = golden(name);
    let decoded: T = serde_json::from_value(golden.clone()).unwrap_or_else(|error| panic!("{name}: {error}"));
    assert_eq!(serde_json::to_value(&decoded).unwrap(), golden, "{name}");
    decoded
}

fn id() -> Uuid {
    Uuid::parse("00000008-ABCD-4EF0-8A1B-000000000008").unwrap()
}

fn profile() -> VpnProfile {
    VpnProfile { id: "work".into(), name: "Work".into(), server: "vpn.example.com".into(), protocol: "anyconnect".into(), username: Some("me".into()), auth: VpnAuth::Totp }
}

#[test]
fn the_new_arguments_are_snake_case_on_the_wire_among_camel_case_ones() {
    let args = IntentArgs {
        network: Some(ProjectNetwork { mode: NetworkMode::Vpn, profile: Some("work".into()) }),
        vpn_profile: Some(profile()),
        vpn_secret: Some(VpnSecret { secret: Some("pw".into()), totp: Some("JBSWY3DP".into()) , config: None }),
        profile_id: Some("work".into()),
        app_store_key: None,
        ..Default::default()
    };
    assert_eq!(
        serde_json::to_value(&args).unwrap(),
        json!({
            "network": {"mode": "vpn", "profile": "work"},
            "vpn_profile": {"id": "work", "name": "Work", "server": "vpn.example.com", "protocol": "anyconnect", "username": "me", "auth": "totp"},
            "vpn_secret": {"secret": "pw", "totp": "JBSWY3DP"},
            "profile_id": "work",
        })
    );
    // None of them is written when unset, and all of them are optional on the way in.
    assert_eq!(serde_json::to_value(IntentArgs::default()).unwrap(), json!({}));
    let back: IntentArgs = serde_json::from_value(json!({"project": "/p", "network": {"mode": "isolated"}})).unwrap();
    assert_eq!(back.network, Some(ProjectNetwork { mode: NetworkMode::Isolated, profile: None }));
    assert_eq!(back.vpn_profile, None);
}

#[test]
fn the_camel_case_names_of_the_other_arguments_did_not_change() {
    let args = IntentArgs { app_store_key: None, ..Default::default() };
    assert_eq!(serde_json::to_value(args).unwrap(), json!({}));
    let result = IntentResult { changed_files: Some(1), networks: Some(vec![]), ..Default::default() };
    assert_eq!(serde_json::to_value(result).unwrap(), json!({"networks": [], "changedFiles": 1}));
}

#[test]
fn the_workspace_fields_go_on_the_wire_by_these_names() {
    let args = IntentArgs { organization: Some("O".into()), name: Some("T".into()), ..Default::default() };
    assert_eq!(serde_json::to_value(args).unwrap(), json!({"organization": "O", "name": "T"}));
    let workspace = IntentWorkspace { path: "/w".into(), organization: "O".into(), title: None };
    let result = IntentResult { workspaces: Some(vec![workspace]), ..Default::default() };
    assert_eq!(serde_json::to_value(result).unwrap(), json!({"workspaces": [{"path": "/w", "organization": "O"}]}));
}

#[test]
fn the_network_intents_match_their_golden_files() {
    let request = |name: &str| match round_trip::<BoardRequest>(&format!("request_intent_{name}")) {
        BoardRequest::Intent { id: asked, intent, args } => {
            assert_eq!((asked, intent.as_str()), (id(), name));
            args
        }
        other => panic!("not an intent: {other:?}"),
    };
    assert_eq!(
        request("network.set"),
        IntentArgs {
            project: Some("/Users/me/shop".into()),
            origin: Some("git@github.com:me/shop.git".into()),
            network: Some(ProjectNetwork { mode: NetworkMode::Vpn, profile: Some("work".into()) }),
            ..Default::default()
        }
    );
    let set = request("network.profile.set");
    assert_eq!(set.vpn_profile, Some(profile()));
    assert_eq!(set.vpn_secret, Some(VpnSecret { secret: Some("not-a-real-password".into()), totp: Some("JBSWY3DPEHPK3PXP".into()) , config: None }));
    assert_eq!(request("network.profile.remove").profile_id.as_deref(), Some("work"));
    assert_eq!(request("network.status"), IntentArgs::default());

    let BoardEvent::Answer { id: answered, ok: Some(result), error: None } = round_trip::<BoardEvent>("event_answer_networks") else { panic!("not an answer") };
    assert_eq!(answered, id());
    let networks = result.networks.unwrap();
    assert_eq!(networks.len(), 2);
    assert_eq!(
        networks[0],
        NetworkStatus {
            project: "github.com/me/shop".into(),
            mode: NetworkMode::Vpn,
            profile: Some("work".into()),
            state: NetworkState::NeedsAuth,
            since: 1_760_000_000,
            error: Some("Sign in to the VPN “work”.".into()),
        }
    );
    assert_eq!((networks[1].mode, networks[1].state, networks[1].profile.clone()), (NetworkMode::Isolated, NetworkState::Up, None));
}

#[test]
fn a_secret_never_shows_in_a_debug_print_of_the_arguments() {
    let args = IntentArgs {
        vpn_profile: Some(profile()),
        vpn_secret: Some(VpnSecret { secret: Some("hunter2-password".into()), totp: Some("SEEDSEEDSEED".into()) , config: None }),
        ..Default::default()
    };
    let shown = format!("{args:?} {args:#?}");
    for secret in ["hunter2-password", "SEEDSEEDSEED"] {
        assert!(!shown.contains(secret), "{shown}");
    }
    assert!(shown.contains("(redacted)"));
    // The rest is still there for a log to read.
    assert!(shown.contains("vpn.example.com"));
    // A request holding them prints without them too.
    let request = BoardRequest::Intent { id: id(), intent: "network.profile.set".into(), args };
    assert!(!format!("{request:?}").contains("hunter2-password"));
}
