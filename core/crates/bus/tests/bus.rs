use std::path::PathBuf;
use std::time::Duration;

use bus::*;

fn encode_all(frames: &[Frame]) -> Vec<u8> {
    let mut out = Vec::new();
    frames.iter().for_each(|frame| encode(frame, &mut out));
    out
}

fn decode_all(mut buf: &[u8]) -> Vec<Option<Frame>> {
    let mut frames = Vec::new();
    while !buf.is_empty() {
        let (frame, used) = decode(buf).expect("valid line").expect("whole frame");
        frames.push(frame);
        buf = &buf[used..];
    }
    frames
}

fn unhex(text: &str) -> Vec<u8> {
    (0..text.len()).step_by(2).map(|i| u8::from_str_radix(&text[i..i + 2], 16).unwrap()).collect()
}

/// Every core/fixtures/bus/*.json lists frames (`lane` name or number, `flags`, payload as
/// `payloadHex`, `payloadBase64` or `payloadUtf8`); its .bin must be exactly those frames.
#[test]
fn fixtures_match_their_bytes() {
    use base64::Engine;
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/bus");
    let mut checked = 0;
    for entry in std::fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        if path.extension().is_none_or(|ext| ext != "json") {
            continue;
        }
        let description: serde_json::Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        // Fixtures that describe no frames (e.g. the session proof) are checked by their own test.
        let Some(listed) = description["frames"].as_array() else { continue };
        let frames: Vec<Frame> = listed
            .iter()
            .map(|frame| {
                let lane = match &frame["lane"] {
                    serde_json::Value::String(name) => Lane::from_name(name),
                    number => number.as_u64().and_then(|n| Lane::from_u8(n as u8)),
                }
                .unwrap_or_else(|| panic!("{path:?}: bad lane"));
                let payload = if let Some(hex) = frame["payloadHex"].as_str().or(frame["payload_hex"].as_str()) {
                    unhex(hex)
                } else if let Some(b64) = frame["payloadBase64"].as_str().or(frame["payload_base64"].as_str()) {
                    base64::engine::general_purpose::STANDARD.decode(b64).unwrap()
                } else {
                    frame["payloadUtf8"].as_str().unwrap_or_else(|| panic!("{path:?}: no payload")).as_bytes().to_vec()
                };
                Frame::new(lane, frame["flags"].as_u64().unwrap_or(0) as u8, payload)
            })
            .collect();
        let binary = std::fs::read(path.with_extension("bin")).unwrap();
        let decoded = decode_all(&binary);
        // A fixture with unknown lanes or flags lists only the frames that survive decoding.
        // Compressed fixtures list the payload after decompressing, so only decoding is compared.
        let compressed = decoded.iter().flatten().any(|f| f.flags & flags::COMPRESSED != 0);
        if decoded.iter().all(Option::is_some) && !compressed {
            assert_eq!(encode_all(&frames), binary, "{path:?}: encoding differs");
        }
        let mut codec = LaneCodec::default();
        let opened: Vec<Frame> = decoded.into_iter().flatten().map(|f| codec.open(f).unwrap()).collect();
        assert_eq!(opened, frames, "{path:?}: decoding differs");
        checked += 1;
    }
    assert!(checked >= 5, "fixtures missing in {dir:?}");
}

#[test]
fn round_trip_across_lengths_and_partial_reads() {
    for size in [0, 1, 127, 128, 16_383, 16_384, MAX_PAYLOAD] {
        let frame = Frame::new(Lane::Bulk, flags::LAST_CHUNK, vec![7; size]);
        let bytes = encode_all(std::slice::from_ref(&frame));
        assert_eq!(decode(&bytes[..bytes.len() - 1]).unwrap(), None, "a partial frame waits for more bytes");
        assert_eq!(decode(&bytes).unwrap(), Some((Some(frame), bytes.len())));
    }
    let seq = Frame::with_sequence(Lane::Control, 42, b"{}");
    assert_eq!(seq.sequence(), Some((42, &b"{}"[..])));
}

#[test]
fn unknown_lane_or_flag_drops_the_frame_but_keeps_the_line() {
    let mut line = vec![0x09, 0, 2, b'h', b'i', 0x03, 0x80, 1, b'x'];
    encode(&Frame::new(Lane::Control, 0, b"ok".to_vec()), &mut line);
    let frames = decode_all(&line);
    assert_eq!(frames, vec![None, None, Some(Frame::new(Lane::Control, 0, b"ok".to_vec()))]);
}

#[test]
fn oversized_length_closes_the_line() {
    let mut line = vec![0x03, 0];
    let mut big = Vec::new();
    encode(&Frame::new(Lane::Control, 0, vec![0; MAX_PAYLOAD + 1]), &mut big);
    line.extend_from_slice(&big[2..5]);
    assert_eq!(decode(&line), Err(FrameError::TooLarge));
    assert_eq!(decode(&[0x03, 0, 0xff, 0xff, 0xff, 0xff, 0x01]), Err(FrameError::BadLength));
}

#[test]
fn interactive_goes_first_lower_lane_first() {
    let mut scheduler = Scheduler::default();
    scheduler.push(chunk_stream(Lane::Sync, 3, b"s", 16 * 1024).remove(0));
    scheduler.push(chunk_stream(Lane::Bulk, 2, b"b", 16 * 1024).remove(0));
    scheduler.push(Frame::new(Lane::Control, 0, b"c".to_vec()));
    scheduler.push(Frame::new(Lane::Terminal, 0, b"t".to_vec()));
    scheduler.push(Frame::new(Lane::Status, 0, b"s".to_vec()));
    let order: Vec<Lane> = std::iter::from_fn(|| scheduler.next_frame()).map(|frame| frame.lane).collect();
    assert_eq!(order, [Lane::Terminal, Lane::Status, Lane::Control, Lane::Bulk, Lane::Sync]);
}

#[test]
fn background_yields_while_round_trip_is_high() {
    let mut scheduler = Scheduler::default();
    scheduler.push(chunk_stream(Lane::Bulk, 1, b"x", 16 * 1024).remove(0));
    scheduler.record_rtt(Duration::from_millis(20));
    scheduler.record_rtt(Duration::from_millis(50));
    scheduler.push(Frame::new(Lane::Terminal, 0, b"k".to_vec()));
    assert_eq!(scheduler.next_frame().unwrap().lane, Lane::Terminal);
    assert!(scheduler.next_frame().is_none(), "background must wait");
    scheduler.record_rtt(Duration::from_millis(44));
    assert_eq!(scheduler.next_frame().unwrap().lane, Lane::Bulk);
}

#[test]
fn flow_control_stops_at_credit_and_resumes_on_grant() {
    let data = vec![1u8; 512 * 1024];
    let mut scheduler = Scheduler::default();
    chunk_stream(Lane::Bulk, 9, &data, 64 * 1024).into_iter().for_each(|frame| scheduler.push(frame));
    let sent: Vec<Frame> = std::iter::from_fn(|| scheduler.next_frame()).collect();
    assert_eq!(sent.len(), 4, "256 KiB initial credit is four 64 KiB chunks");
    assert_eq!(credit_message(9, 128 * 1024), serde_json::json!({"credit":{"stream":9,"bytes":131072}}));
    scheduler.credits.grant(9, 128 * 1024);
    assert_eq!(std::iter::from_fn(|| scheduler.next_frame()).count(), 2);
    assert!(scheduler.next_frame().is_none());
}

#[test]
fn chunked_transfer_is_whole_or_nothing() {
    let data: Vec<u8> = (0..200_000u32).map(|i| i as u8).collect();
    let frames = chunk_stream(Lane::Bulk, 5, &data, 16 * 1024);
    assert!(frames.iter().all(|frame| frame.payload.len() <= 16 * 1024 + 12));
    assert_eq!(frames.iter().filter(|frame| frame.has(flags::LAST_CHUNK)).count(), 1);

    let mut whole = Reassembler::new(64 << 20);
    whole.open(5, Some(data.len() as u64));
    let (last, rest) = frames.split_last().unwrap();
    rest.iter().for_each(|frame| assert_eq!(whole.push(frame), Ok(None)));
    assert_eq!(whole.push(last), Ok(Some((5, data.clone()))));
    assert!(!whole.is_open(5));

    let mut gap = Reassembler::new(64 << 20);
    gap.open(5, None);
    assert_eq!(gap.push(&frames[0]), Ok(None));
    assert_eq!(gap.push(&frames[2]), Err(ChunkError::Broken(5)));
    assert_eq!(gap.push(last), Err(ChunkError::UnknownStream(5)), "nothing partial is kept");

    let mut short = Reassembler::new(64 << 20);
    short.open(5, Some(data.len() as u64 + 1));
    rest.iter().for_each(|frame| assert_eq!(short.push(frame), Ok(None)));
    assert_eq!(short.push(last), Err(ChunkError::Broken(5)));

    let mut limited = Reassembler::new(1000);
    limited.open(5, None);
    assert_eq!(limited.push(&frames[0]), Err(ChunkError::Broken(5)));
}

#[test]
fn zstd_only_when_large_smaller_and_compressible_type() {
    let mut sender = LaneCodec::default();
    let mut receiver = LaneCodec::default();
    let text = Frame::new(Lane::Control, 0, b"{\"cards\":[]}".repeat(100));
    let sealed = sender.seal(text.clone(), None);
    assert!(sealed.has(flags::COMPRESSED) && sealed.payload.len() < text.payload.len());
    assert_eq!(receiver.open(sealed).unwrap(), text);

    let small = Frame::new(Lane::Control, 0, vec![b'a'; 512]);
    assert_eq!(sender.seal(small.clone(), None), small);
    let picture = Frame::new(Lane::Bulk, 0, vec![0; 4096]);
    assert_eq!(sender.seal(picture.clone(), Some("image/png")), picture);
    assert!(receiver.open(Frame::new(Lane::Bulk, flags::COMPRESSED, b"not zstd".to_vec())).is_err());
}

#[test]
fn join_proof_verifies_only_with_the_session_key() {
    let key = session_key(b"channel key bytes");
    let id = "0b6b1b9e-1c4f-4a43-9d0e-6c3e1f6c9a10";
    let proof = join_proof(&key, id);
    assert!(verify_join_proof(&key, id, &proof));
    assert!(!verify_join_proof(&key, "another-session", &proof));
    assert!(!verify_join_proof(&session_key(b"other channel"), id, &proof));
    assert!(!verify_join_proof(&key, id, "not base64!"));
    assert_eq!(join_message(id, &proof)["join"]["proof"], proof.as_str());
    assert_eq!(session_message(id, None), serde_json::json!({"session":{"id":id,"resume":null}}));
}

/// RFC 5869 test case 3 (no salt, no info) pins the HKDF construction; ours adds only the info.
#[test]
fn session_key_is_hkdf_sha256_without_salt() {
    use hmac::{Hmac, Mac};
    let ikm = [0x0bu8; 22];
    let prk = Hmac::<sha2::Sha256>::new_from_slice(&[0u8; 32]).unwrap().chain_update(ikm).finalize().into_bytes();
    let mut t1 = Hmac::<sha2::Sha256>::new_from_slice(&prk).unwrap();
    t1.update(b"agentboard bus session\x01");
    assert_eq!(session_key(&ikm), <[u8; 32]>::from(t1.finalize().into_bytes()));
}

#[test]
fn session_proof_matches_the_swift_fixture() {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../fixtures/bus");
    let fixture: serde_json::Value = serde_json::from_slice(&std::fs::read(dir.join("session.json")).unwrap()).unwrap();
    let key = session_key(&unhex(fixture["channel_key_hex"].as_str().unwrap()));
    assert_eq!(key.to_vec(), unhex(fixture["session_key_hex"].as_str().unwrap()));
    assert_eq!(join_proof(&key, fixture["session"].as_str().unwrap()), fixture["proof"].as_str().unwrap());
}

#[test]
fn chunk_size_follows_measured_bandwidth_within_16_and_64_kib() {
    assert_eq!(chunk_size_for(None), chunk::MIN_CHUNK);
    assert_eq!(chunk_size_for(Some(100_000.0)), chunk::MIN_CHUNK);
    assert_eq!(chunk_size_for(Some(3_000_000.0)), 30_000);
    assert_eq!(chunk_size_for(Some(1e9)), chunk::MAX_CHUNK);

    let mut scheduler = Scheduler::default();
    let start = std::time::Instant::now();
    scheduler.note_granted(1, start);
    scheduler.note_granted(40_000, start + Duration::from_millis(10));
    assert_eq!(scheduler.chunk_size(), 40_000);
}
