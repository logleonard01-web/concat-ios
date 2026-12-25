// SPDX-License-Identifier: AGPL-3.0-or-later
//
// The shell's protocol, driven end to end against the real document:
// add two clips, trim one, split it, reorder, remove, rename — and a
// reopen, proving the engine's own file format carries the edit.

use concat_ios_engine::Engine;
use serde_json::Value;

fn reply(engine: &Engine, request: &str) -> Value {
    serde_json::from_str(&engine.call(request.to_string())).expect("reply is JSON")
}

fn clips(reply: &Value) -> Vec<Value> {
    reply["project"]["clips"].as_array().expect("clips array").clone()
}

#[test]
fn the_shell_protocol_against_the_real_document() {
    let dir = std::env::temp_dir().join(format!("concat-ios-engine-test-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("media")).unwrap();
    let storage = dir.to_string_lossy().into_owned();

    let engine = Engine::new(storage.clone()).expect("engine opens");

    // Fresh project: no clips, the timeline the engine made.
    let r = reply(&engine, r#"{"cmd":"state"}"#);
    assert_eq!(r["ok"], true);
    assert_eq!(r["project"]["name"], "Untitled");
    assert_eq!(clips(&r).len(), 0);

    // Add a 10-second clip, already trimmed to [2, 8] by the shell.
    let r = reply(
        &engine,
        r#"{"cmd":"addClip","clip":{"id":"11111111-2222-3333-4444-555555555555","fileName":"a.mp4","displayName":"A","sourceDuration":10.0,"trimStart":2.0,"trimEnd":8.0}}"#,
    );
    assert_eq!(r["ok"], true, "addClip: {r}");
    let cs = clips(&r);
    assert_eq!(cs.len(), 1);
    assert_eq!(cs[0]["fileName"], "a.mp4");
    assert!((cs[0]["trimStart"].as_f64().unwrap() - 2.0).abs() < 0.001);
    assert!((cs[0]["trimEnd"].as_f64().unwrap() - 8.0).abs() < 0.001);
    assert!((cs[0]["sourceDuration"].as_f64().unwrap() - 10.0).abs() < 0.001);

    // A second clip lands after it, full length.
    let r = reply(
        &engine,
        r#"{"cmd":"addClip","clip":{"id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee","fileName":"b.mp4","displayName":"B","sourceDuration":5.0,"trimStart":0.0,"trimEnd":5.0}}"#,
    );
    assert_eq!(r["ok"], true, "addClip 2: {r}");
    assert_eq!(clips(&r).len(), 2);

    // Split the first clip at source 5.0: [2,5] and [5,8].
    let r = reply(
        &engine,
        r#"{"cmd":"splitClip","id":"11111111-2222-3333-4444-555555555555","at":5.0,"newId":"99999999-8888-7777-6666-555555555555"}"#,
    );
    assert_eq!(r["ok"], true, "splitClip: {r}");
    let cs = clips(&r);
    assert_eq!(cs.len(), 3);
    assert!((cs[0]["trimEnd"].as_f64().unwrap() - 5.0).abs() < 0.001);
    assert!((cs[1]["trimStart"].as_f64().unwrap() - 5.0).abs() < 0.001);
    assert_eq!(cs[1]["id"], "99999999-8888-7777-6666-555555555555");

    // Move the last clip to the front.
    let r = reply(
        &engine,
        r#"{"cmd":"moveClip","id":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE","to":0}"#,
    );
    assert_eq!(r["ok"], true, "moveClip: {r}");
    let cs = clips(&r);
    assert_eq!(cs[0]["fileName"], "b.mp4");
    assert_eq!(cs.len(), 3);

    // Trim the split tail's head out to source 6.5.
    let r = reply(
        &engine,
        r#"{"cmd":"trimClip","id":"99999999-8888-7777-6666-555555555555","start":6.5,"end":8.0}"#,
    );
    assert_eq!(r["ok"], true, "trimClip: {r}");
    let cs = clips(&r);
    let tail = cs.iter().find(|c| c["id"] == "99999999-8888-7777-6666-555555555555").expect("tail");
    assert!((tail["trimStart"].as_f64().unwrap() - 6.5).abs() < 0.001);

    // Grow it back — the head extension path that must make room.
    let r = reply(
        &engine,
        r#"{"cmd":"trimClip","id":"99999999-8888-7777-6666-555555555555","start":5.25,"end":8.0}"#,
    );
    assert_eq!(r["ok"], true, "trimClip grow: {r}");
    let cs = clips(&r);
    let tail = cs.iter().find(|c| c["id"] == "99999999-8888-7777-6666-555555555555").expect("tail");
    assert!((tail["trimStart"].as_f64().unwrap() - 5.25).abs() < 0.001);

    // Rename, remove, and check the shape of an error.
    let r = reply(&engine, r#"{"cmd":"rename","name":"My Edit"}"#);
    assert_eq!(r["project"]["name"], "My Edit");
    let r = reply(
        &engine,
        r#"{"cmd":"removeClip","id":"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE"}"#,
    );
    assert_eq!(r["ok"], true, "removeClip: {r}");
    assert_eq!(clips(&r).len(), 2);
    let r = reply(&engine, r#"{"cmd":"bogus"}"#);
    assert_eq!(r["ok"], false);

    // The document file is really there, in the engine's own format,
    // and a fresh Engine over the same folder reads the same edit.
    let doc_file = dir.join("engine-project.concat");
    let text = std::fs::read_to_string(&doc_file).expect("engine document file");
    assert!(text.contains("My Edit"), "document file holds the edit: {}", &text[..text.len().min(200)]);

    drop(engine);
    let engine = Engine::new(storage).expect("engine reopens");
    let r = reply(&engine, r#"{"cmd":"state"}"#);
    assert_eq!(r["project"]["name"], "My Edit");
    let cs = clips(&r);
    assert_eq!(cs.len(), 2);
    assert!((cs[0]["trimStart"].as_f64().unwrap() - 2.0).abs() < 0.001);

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn probe_of_a_missing_file_is_a_clean_refusal() {
    // Holds in both builds of the crate: without the `media` feature
    // the verb is not compiled in; with it, FFmpeg cannot open a file
    // that is not there. Either way the reply is a refusal with a
    // reason, never a panic and never a project-shaped reply.
    let dir = std::env::temp_dir().join(format!("concat-ios-engine-probe-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("media")).unwrap();
    let storage = dir.to_string_lossy().into_owned();

    let engine = Engine::new(storage).expect("engine opens");
    let r = reply(&engine, r#"{"cmd":"probe","path":"/nonexistent/nope.mp4"}"#);
    assert_eq!(r["ok"], false, "probe reply: {r}");
    let error = r["error"].as_str().expect("refusal carries a reason");
    assert!(!error.is_empty());
    #[cfg(not(feature = "media"))]
    assert!(error.contains("not compiled"), "unexpected refusal: {error}");

    let _ = std::fs::remove_dir_all(&dir);
}

#[test]
fn add_clip_refuses_names_with_path_parts() {
    // Pen-test M2: a fileName carrying path parts must never be
    // stored — it would place the clip's media outside the media
    // folder. Every such name is refused and nothing is placed; a
    // plain name passes unchanged.
    let dir = std::env::temp_dir()
        .join(format!("concat-ios-engine-test-paths-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&dir);
    std::fs::create_dir_all(dir.join("media")).unwrap();
    let storage = dir.to_string_lossy().into_owned();

    let engine = Engine::new(storage).expect("engine opens");

    for (i, bad) in ["../x.mp4", "a/b.mp4", "/abs/x.mp4", "..", ".", "", "a\\b.mp4"]
        .iter()
        .enumerate()
    {
        let req = format!(
            r#"{{"cmd":"addClip","clip":{{"id":"00000000-0000-0000-0000-{:012}","fileName":{},"displayName":"X","sourceDuration":5.0,"trimStart":0.0,"trimEnd":5.0}}}}"#,
            i,
            serde_json::to_string(bad).unwrap(),
        );
        let r = reply(&engine, &req);
        assert_eq!(r["ok"], false, "name {bad:?} must be refused: {r}");
    }
    let r = reply(&engine, r#"{"cmd":"state"}"#);
    assert_eq!(clips(&r).len(), 0, "a refused name must place no clip");

    let r = reply(
        &engine,
        r#"{"cmd":"addClip","clip":{"id":"12345678-1234-1234-1234-123456789012","fileName":"plain.mp4","displayName":"P","sourceDuration":5.0,"trimStart":0.0,"trimEnd":5.0}}"#,
    );
    assert_eq!(r["ok"], true, "plain name: {r}");
    let cs = clips(&r);
    assert_eq!(cs.len(), 1);
    assert_eq!(cs[0]["fileName"], "plain.mp4");

    let _ = std::fs::remove_dir_all(&dir);
}
