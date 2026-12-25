// SPDX-License-Identifier: AGPL-3.0-or-later
//
// concat-ios-engine: the real Concat engine behind the iOS shell.
//
// This crate holds a genuine `concat_doc::Document<Model>` — upstream's
// document model with its tables, typed ids, tick time and checked
// transactions — and edits it only through `concat_doc::commands`
// (AddMedia, AddClip, TrimClip, SplitClips, MoveClips, RemoveClips,
// RenameTimeline), the same command set the desktop and Android shells
// drive. Persistence is the engine's own file format
// (`concat_doc::save`).
//
// The surface exported through UniFFI is deliberately the iOS shell's
// existing EngineBridge protocol — one JSON request in, one JSON reply
// out, the reply carrying the whole project in the shell's small shape
// (one lane of trimmed clips). The projection reads the document: the
// showing sequence's lowest lane, its items in start order, each item's
// media cut window. What the shell does with media bytes (probe,
// thumbnails, preview, export) stays in AVFoundation, exactly as the
// shell was already built; the document is the edit's source of truth.
//
// Media probing is here when the crate is built with the `media`
// feature: concat-media (FFmpeg) answers the shell's {"cmd":"probe"}
// verb. That build needs an FFmpeg for the target (FFMPEG_DIR) and
// happens in the macOS engine workflow; the default build answers
// probe with a refusal and the shell falls back to AVFoundation.
// Not here, because they are host-shaped rather than crate-shaped:
// concat-host sessions/playback and concat-export rendering (the
// export request is assembled by concat-host's consolidation and
// rendered through a GPU session). See ../STATUS.md for the record.

use std::collections::HashMap;
use std::path::PathBuf;
use std::str::FromStr;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};

use concat_doc::commands::{Applied, ClipMove, Command, Edge};
use concat_doc::model::{
    ColorSpace, Content, ItemId, LaneId, Media, MediaId, MediaKind, Model, SequenceId, TimeMap,
};
use concat_doc::time::TICKS_PER_SECOND;
use concat_doc::{Document, Tick, TickDur, TickLen};
use serde_json::{json, Map, Value};

uniffi::setup_scaffolding!();

/// The one way construction can fail, as words the shell can show.
#[derive(Debug, thiserror::Error, uniffi::Error)]
pub enum EngineError {
    /// The engine refused, with its reason.
    #[error("{reason}")]
    Failed {
        /// What happened, in words.
        reason: String,
    },
}

impl From<String> for EngineError {
    fn from(reason: String) -> Self {
        EngineError::Failed { reason }
    }
}

/// Tick <-> second conversions. Ticks are the document's own time
/// (705,600,000 per second); the shell speaks f64 seconds.
fn secs(ticks: i64) -> f64 {
    ticks as f64 / TICKS_PER_SECOND as f64
}

fn dur_of(seconds: f64) -> TickDur {
    TickDur::new((seconds * TICKS_PER_SECOND as f64).round() as i64)
}

fn len_of(seconds: f64) -> Option<TickLen> {
    TickLen::new((seconds * TICKS_PER_SECOND as f64).round() as i64)
}

/// `at + by`, held to the tick range.
fn plus(at: Tick, by: TickDur) -> Tick {
    at.checked_add(by).unwrap_or(at)
}

static UUID_COUNTER: AtomicU64 = AtomicU64::new(0);

/// A new shell-side clip UUID, v4-shaped. Only identity matters — the
/// document's own ids are the real ones — so this is time and a counter
/// through a splitmix64 stir, not a randomness source.
fn new_uuid() -> String {
    let n = UUID_COUNTER.fetch_add(1, Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos() as u64)
        .unwrap_or(0);
    let mut x = nanos ^ n.wrapping_mul(0x9E37_79B9_7F4A_7C15);
    let mut mix = move || {
        x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = x;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        z ^ (z >> 31)
    };
    let a = mix();
    let b = mix();
    format!(
        "{:08X}-{:04X}-4{:03X}-{:04X}-{:012X}",
        (a >> 32) as u32,
        (a >> 16) as u16,
        (a & 0x0FFF) as u16,
        ((b >> 48) as u16 & 0x3FFF) | 0x8000,
        b & 0xFFFF_FFFF_FFFF
    )
}

struct State {
    doc: Document<Model>,
    /// Shell clip UUID (upper-case) -> the document's item.
    item_of: HashMap<String, ItemId>,
    /// The document's item -> shell clip UUID.
    uuid_of: HashMap<ItemId, String>,
}

/// The engine, as the shell holds it: one project in one folder.
#[derive(uniffi::Object)]
pub struct Engine {
    storage: PathBuf,
    state: Mutex<State>,
}

#[uniffi::export]
impl Engine {
    /// Opens the project in `storage_dir` (the app's project folder),
    /// creating it — one timeline named "Untitled" — the first time.
    /// The document is the engine's own file, `engine-project.concat`;
    /// the shell-UUID <-> item-id mapping lives beside it in
    /// `engine-map.json`.
    #[uniffi::constructor]
    pub fn new(storage_dir: String) -> Result<Arc<Self>, EngineError> {
        let storage = PathBuf::from(&storage_dir);
        std::fs::create_dir_all(&storage)
            .map_err(|e| EngineError::from(format!("cannot create the project folder: {e}")))?;

        let doc_path = storage.join("engine-project.concat");
        let (mut doc, item_of, uuid_of) = match concat_doc::save::open(&doc_path) {
            Ok(opened) => {
                let (item_of, uuid_of) = Self::load_map(&storage);
                (opened.document, item_of, uuid_of)
            }
            Err(_) => (Document::new(), HashMap::new(), HashMap::new()),
        };

        if doc.sequences.iter().next().is_none() {
            let (after, _) = concat_doc::commands::made(&doc, &Command::AddTimeline)
                .map_err(|e| EngineError::from(format!("cannot make a timeline: {e}")))?;
            doc = after;
            if let Some(seq) = doc.view.showing {
                let (after, _) = concat_doc::commands::made(
                    &doc,
                    &Command::RenameTimeline { sequence: seq, name: "Untitled".to_string() },
                )
                .map_err(|e| EngineError::from(format!("cannot name the timeline: {e}")))?;
                doc = after;
            }
        }

        let engine =
            Engine { storage, state: Mutex::new(State { doc, item_of, uuid_of }) };
        // A fresh project is written out at once, so a crash before the
        // first edit still leaves a real engine file behind.
        {
            let mut st = engine.state.lock().unwrap();
            engine.ensure_uuids(&mut st);
            engine.persist(&st);
        }
        Ok(Arc::new(engine))
    }

    /// What engine this is, for the shell's records: the document-model
    /// crate actually linked, and the upstream release it came from.
    pub fn engine_name(&self) -> String {
        #[cfg(feature = "media")]
        {
            "concat-doc + concat-media (upstream Concat 0.2.14) via concat-ios-engine"
                .to_string()
        }
        #[cfg(not(feature = "media"))]
        {
            "concat-doc (upstream Concat 0.2.14) via concat-ios-engine".to_string()
        }
    }

    /// One JSON request in, one JSON reply out — the shell's
    /// EngineBridge protocol. Never fails as a call: refusals come back
    /// as {"ok":false,"error":...} with the project as it stands.
    pub fn call(&self, request: String) -> String {
        let req: Value = match serde_json::from_str(&request) {
            Ok(v) => v,
            Err(_) => {
                let st = self.state.lock().unwrap();
                return Self::reply(false, Some("malformed request"), &st);
            }
        };
        let cmd = req.get("cmd").and_then(Value::as_str).unwrap_or("");
        // Probe is not an edit: it is answered from the file alone,
        // without the document, and its reply carries the media
        // summary instead of the project.
        if cmd == "probe" {
            let path = req.get("path").and_then(Value::as_str).unwrap_or("");
            return match probe_media(path) {
                Ok(info) => serde_json::to_string(&json!({ "ok": true, "probe": info }))
                    .unwrap_or_else(|_| "{\"ok\":false,\"error\":\"encode failed\"}".to_string()),
                Err(why) => serde_json::to_string(&json!({ "ok": false, "error": why }))
                    .unwrap_or_else(|_| "{\"ok\":false,\"error\":\"encode failed\"}".to_string()),
            };
        }
        let mut st = self.state.lock().unwrap();
        let result = match cmd {
            "state" => Ok(()),
            "rename" => self.cmd_rename(&mut st, &req),
            "addClip" => self.cmd_add_clip(&mut st, &req),
            "removeClip" => self.cmd_remove_clip(&mut st, &req),
            "moveClip" => self.cmd_move_clip(&mut st, &req),
            "trimClip" => self.cmd_trim_clip(&mut st, &req),
            "splitClip" => self.cmd_split_clip(&mut st, &req),
            other => Err(format!("unknown command {other}")),
        };
        self.ensure_uuids(&mut st);
        match result {
            Ok(()) => {
                self.persist(&st);
                Self::reply(true, None, &st)
            }
            Err(why) => Self::reply(false, Some(&why), &st),
        }
    }
}

// ---------------------------------------------------------------------
// Probe: the engine reading a media file, when it was built to.

/// concat-media's summary of one file, in the shell's JSON shape:
/// duration in seconds, the first video stream's codec/size/rate, the
/// default audio stream's codec/rate/channels. Streams that are not
/// there come back as null.
#[cfg(feature = "media")]
fn probe_media(path: &str) -> Result<Value, String> {
    if path.is_empty() {
        return Err("bad path".to_string());
    }
    let info = concat_media::probe(path).map_err(|e| e.to_string())?;
    let video = info.video.as_ref().map(|v| {
        json!({
            "codec": v.codec,
            "width": v.width,
            "height": v.height,
            "frameRate": 1.0 / v.frame_rate.frame_duration().as_f64(),
        })
    });
    let audio = info.audio.as_ref().map(|a| {
        json!({
            "codec": a.codec,
            "sampleRate": a.sample_rate,
            "channels": a.channels,
        })
    });
    Ok(json!({
        "duration": info.duration.map(|d| d.as_f64()),
        "video": video,
        "audio": audio,
    }))
}

/// Without the `media` feature there is no FFmpeg in this build, so
/// the honest answer is a refusal — the shell reads it and probes
/// with AVFoundation instead, exactly as it did before this verb
/// existed.
#[cfg(not(feature = "media"))]
fn probe_media(_path: &str) -> Result<Value, String> {
    Err("media probe is not compiled into this engine build".to_string())
}

// ---------------------------------------------------------------------
// Commands: the shell's verbs, said in the document's.

impl Engine {
    fn run(st: &mut State, command: &Command) -> Result<Applied, String> {
        let (after, applied) =
            concat_doc::commands::made(&st.doc, command).map_err(|e| e.to_string())?;
        st.doc = after;
        Ok(applied)
    }

    fn cmd_rename(&self, st: &mut State, req: &Value) -> Result<(), String> {
        let name = req.get("name").and_then(Value::as_str).ok_or("bad rename")?;
        let seq = st.doc.view.showing.ok_or("no timeline")?;
        Self::run(st, &Command::RenameTimeline { sequence: seq, name: name.to_string() })?;
        Ok(())
    }

    fn cmd_add_clip(&self, st: &mut State, req: &Value) -> Result<(), String> {
        let clip = req.get("clip").ok_or("bad clip")?;
        let uuid = clip.get("id").and_then(Value::as_str).ok_or("bad clip")?.to_uppercase();
        let file_name = clip.get("fileName").and_then(Value::as_str).ok_or("bad clip")?;
        // Pen-test M2: the name must already be a bare file name. It is
        // joined onto the media folder below, so anything carrying
        // path parts ("../x", "a/b", "/abs/x", "..") is refused
        // outright instead of being stored pointing outside it.
        if file_name.is_empty()
            || file_name == "."
            || file_name == ".."
            || file_name.contains('/')
            || file_name.contains('\\')
        {
            return Err(format!("bad file name: {file_name}"));
        }
        let display = clip.get("displayName").and_then(Value::as_str).unwrap_or(file_name);
        let src_dur = clip.get("sourceDuration").and_then(Value::as_f64).ok_or("bad clip")?;
        let trim_start = clip.get("trimStart").and_then(Value::as_f64).unwrap_or(0.0);
        let trim_end = clip.get("trimEnd").and_then(Value::as_f64).unwrap_or(src_dur);
        if st.item_of.contains_key(&uuid) {
            return Ok(()); // already placed; the shell asked twice
        }
        let path =
            self.storage.join("media").join(file_name).to_string_lossy().into_owned();

        // The file into the bin, unless a file at that path is there.
        let found = st.doc.media.iter().find(|(_, m)| m.path == path).map(|(id, _)| id);
        let media_id = match found {
            Some(id) => id,
            None => {
                let media = Media {
                    path: path.clone(),
                    name: display.to_string(),
                    kind: MediaKind::Video,
                    length: len_of(src_dur.max(0.1)),
                    rate: None,
                    size: None,
                    has_sound: true,
                    streams: Vec::new(),
                    video_codec: None,
                    audio_codec: None,
                    color: ColorSpace::Sdr,
                    range: None,
                    beats: None,
                    origin: None,
                    placeholder: false,
                    residual: Default::default(),
                };
                let applied = Self::run(st, &Command::AddMedia { media })?;
                applied
                    .created
                    .and_then(|any| any.typed::<MediaId>())
                    .ok_or("addMedia made no file id")?
            }
        };

        let (_, lane) = Self::main_lane(&st.doc).ok_or("no timeline")?;
        let start = Self::lane_end(&st.doc, lane);
        let applied = Self::run(
            st,
            &Command::AddClip { media: media_id, lane, start, ripple: false },
        )?;
        let item = applied
            .created
            .and_then(|any| any.typed::<ItemId>())
            .ok_or("addClip made no clip")?;
        st.item_of.insert(uuid.clone(), item);
        st.uuid_of.insert(item, uuid);
        self.apply_trim(st, item, trim_start, trim_end)
    }

    fn cmd_remove_clip(&self, st: &mut State, req: &Value) -> Result<(), String> {
        let uuid = req.get("id").and_then(Value::as_str).ok_or("bad id")?.to_uppercase();
        let item = st.item_of.get(&uuid).copied().ok_or("unknown clip")?;
        Self::run(st, &Command::RemoveClips { items: vec![item], ripple: true })?;
        st.item_of.remove(&uuid);
        st.uuid_of.remove(&item);
        Ok(())
    }

    fn cmd_move_clip(&self, st: &mut State, req: &Value) -> Result<(), String> {
        let uuid = req.get("id").and_then(Value::as_str).ok_or("bad move")?.to_uppercase();
        let to = req.get("to").and_then(Value::as_i64).ok_or("bad move")? as usize;
        let item = st.item_of.get(&uuid).copied().ok_or("unknown clip")?;
        let (_, lane) = Self::main_lane(&st.doc).ok_or("no timeline")?;
        let mut order: Vec<ItemId> =
            Self::lane_items(&st.doc, lane).into_iter().map(|(id, _)| id).collect();
        let from = order.iter().position(|id| *id == item).ok_or("clip not on the lane")?;
        order.remove(from);
        let to = to.min(order.len());
        order.insert(to, item);
        Self::reflow(st, &order)
    }

    fn cmd_trim_clip(&self, st: &mut State, req: &Value) -> Result<(), String> {
        let uuid = req.get("id").and_then(Value::as_str).ok_or("bad trim")?.to_uppercase();
        let start = req.get("start").and_then(Value::as_f64).ok_or("bad trim")?;
        let end = req.get("end").and_then(Value::as_f64).ok_or("bad trim")?;
        let item = st.item_of.get(&uuid).copied().ok_or("unknown clip")?;
        self.apply_trim(st, item, start, end)?;
        // The shell's list is gapless; close the lane back up.
        let (_, lane) = Self::main_lane(&st.doc).ok_or("no timeline")?;
        let order: Vec<ItemId> =
            Self::lane_items(&st.doc, lane).into_iter().map(|(id, _)| id).collect();
        Self::reflow(st, &order)
    }

    fn cmd_split_clip(&self, st: &mut State, req: &Value) -> Result<(), String> {
        let uuid = req.get("id").and_then(Value::as_str).ok_or("bad split")?.to_uppercase();
        let new_uuid =
            req.get("newId").and_then(Value::as_str).ok_or("bad split")?.to_uppercase();
        let at = req.get("at").and_then(Value::as_f64).ok_or("bad split")?;
        let item = st.item_of.get(&uuid).copied().ok_or("unknown clip")?;
        let (win_start, _) = Self::window(&st.doc, item).ok_or("clip has no window")?;
        let row = st.doc.items.get(item).ok_or("unknown clip")?;
        let at_tick = plus(row.start, dur_of(at - win_start));
        let applied =
            Self::run(st, &Command::SplitClips { items: vec![item], at: at_tick })?;
        let tail = applied
            .created
            .and_then(|any| any.typed::<ItemId>())
            .ok_or("split made no tail clip")?;
        st.item_of.insert(new_uuid.clone(), tail);
        st.uuid_of.insert(tail, new_uuid);
        Ok(())
    }

    /// Makes an item's shown window [start, end] in source seconds,
    /// with the document's own TrimClip. Growing an edge first makes
    /// room, as the command set requires: neighbours are moved, never
    /// overlapped. Shrinking is direct. All at speed 1, the only speed
    /// the shell's clips have.
    fn apply_trim(
        &self,
        st: &mut State,
        item: ItemId,
        want_start: f64,
        want_end: f64,
    ) -> Result<(), String> {
        let (have_start, have_end) = Self::window(&st.doc, item).ok_or("clip has no window")?;
        let media_len = Self::media_len(&st.doc, item).unwrap_or(have_end);
        let ns = want_start.clamp(0.0, media_len);
        let ne = want_end.clamp(ns + 0.1, media_len.max(ns + 0.1));
        let head = ns - have_start;
        let tail = ne - have_end;
        let (_, lane) = Self::main_lane(&st.doc).ok_or("no timeline")?;

        if head < -0.000_5 {
            // Growing the head: move this clip and everything after it
            // right by the growth, opening the room the head then fills.
            let grow = -head;
            let items = Self::lane_items(&st.doc, lane);
            let pos =
                items.iter().position(|(id, _)| *id == item).ok_or("clip not on the lane")?;
            let moves: Vec<ClipMove> = items[pos..]
                .iter()
                .map(|(id, row)| ClipMove {
                    item: *id,
                    start: plus(row.start, dur_of(grow)),
                    lane: None,
                })
                .collect();
            if !moves.is_empty() {
                Self::run(st, &Command::MoveClips { moves })?;
            }
        }
        if head.abs() > 0.000_5 {
            Self::run(
                st,
                &Command::TrimClip {
                    item,
                    edge: Edge::Head,
                    delta: dur_of(head),
                    ripple: false,
                },
            )?;
        }
        if tail > 0.000_5 {
            // Growing the tail: everything after this clip moves right.
            let items = Self::lane_items(&st.doc, lane);
            let pos =
                items.iter().position(|(id, _)| *id == item).ok_or("clip not on the lane")?;
            let moves: Vec<ClipMove> = items[pos + 1..]
                .iter()
                .map(|(id, row)| ClipMove {
                    item: *id,
                    start: plus(row.start, dur_of(tail)),
                    lane: None,
                })
                .collect();
            if !moves.is_empty() {
                Self::run(st, &Command::MoveClips { moves })?;
            }
        }
        if tail.abs() > 0.000_5 {
            Self::run(
                st,
                &Command::TrimClip {
                    item,
                    edge: Edge::Tail,
                    delta: dur_of(tail),
                    ripple: false,
                },
            )?;
        }
        Ok(())
    }

    /// Packs the lane's items end to end in the given order — the
    /// shell's one list, in the document's absolute starts.
    fn reflow(st: &mut State, order: &[ItemId]) -> Result<(), String> {
        let mut at = Tick::ZERO;
        let mut moves = Vec::new();
        for id in order {
            let row = st.doc.items.get(*id).ok_or("clip not on the lane")?;
            if row.start != at {
                moves.push(ClipMove { item: *id, start: at, lane: None });
            }
            at = plus(at, row.len.dur());
        }
        if !moves.is_empty() {
            Self::run(st, &Command::MoveClips { moves })?;
        }
        Ok(())
    }
}

// ---------------------------------------------------------------------
// Reading the document: lanes, windows, the shell's project shape.

impl Engine {
    fn main_lane(doc: &Document<Model>) -> Option<(SequenceId, LaneId)> {
        let seq = doc.view.showing?;
        let mut keyed: Vec<(LaneId, concat_doc::model::OrderKey)> = doc
            .lanes
            .iter()
            .filter(|(_, lane)| lane.sequence == seq)
            .map(|(id, lane)| (id, lane.order.clone()))
            .collect();
        keyed.sort_by(|a, b| a.1.cmp(&b.1));
        keyed.first().map(|(lane, _)| (seq, *lane))
    }

    fn lane_items(doc: &Document<Model>, lane: LaneId) -> Vec<(ItemId, ItemSnapshot)> {
        let mut items: Vec<(ItemId, ItemSnapshot)> = doc
            .items
            .iter()
            .filter(|(_, row)| row.lane == lane)
            .map(|(id, row)| {
                (
                    id,
                    ItemSnapshot { start: row.start, len: row.len },
                )
            })
            .collect();
        items.sort_by_key(|(_, row)| row.start);
        items
    }

    fn lane_end(doc: &Document<Model>, lane: LaneId) -> Tick {
        Self::lane_items(doc, lane)
            .iter()
            .map(|(_, row)| plus(row.start, row.len.dur()))
            .max()
            .unwrap_or(Tick::ZERO)
    }

    /// The source window an item shows, in seconds: [start, end].
    fn window(doc: &Document<Model>, item: ItemId) -> Option<(f64, f64)> {
        let row = doc.items.get(item)?;
        let Content::Media(cut) = &row.content else { return None };
        let src_in = match cut.time {
            TimeMap::Linear { src_in, .. } => src_in,
            _ => Tick::ZERO,
        };
        let offset = row.offset.checked_since(Tick::ZERO).unwrap_or(TickDur::ZERO);
        let start = plus(src_in, offset);
        let end = plus(start, row.len.dur());
        Some((secs(start.get()), secs(end.get())))
    }

    fn media_len(doc: &Document<Model>, item: ItemId) -> Option<f64> {
        let row = doc.items.get(item)?;
        let Content::Media(cut) = &row.content else { return None };
        doc.media.get(cut.media)?.length.map(|len| secs(len.get()))
    }

    /// Every item on the main lane has a shell UUID; one that arrived
    /// without one (a document written before the mapping, a lost
    /// mapping file) is given one here, so the projection never invents
    /// an empty id.
    fn ensure_uuids(&self, st: &mut State) {
        let Some((_, lane)) = Self::main_lane(&st.doc) else { return };
        let ids: Vec<ItemId> = Self::lane_items(&st.doc, lane).into_iter().map(|(id, _)| id).collect();
        for id in ids {
            if !st.uuid_of.contains_key(&id) {
                let uuid = new_uuid();
                st.item_of.insert(uuid.clone(), id);
                st.uuid_of.insert(id, uuid);
            }
        }
    }

    /// The shell's project, read off the document: the showing
    /// sequence's name, and its lowest lane's clips in order.
    fn project_json(st: &State) -> Value {
        let doc = &st.doc;
        let name = doc
            .view
            .showing
            .and_then(|seq| doc.sequences.get(seq))
            .map(|seq| seq.name.clone())
            .unwrap_or_else(|| "Untitled".to_string());
        let mut clips = Vec::new();
        if let Some((_, lane)) = Self::main_lane(doc) {
            for (id, _) in Self::lane_items(doc, lane) {
                let Some(row) = doc.items.get(id) else { continue };
                let Content::Media(cut) = &row.content else { continue };
                let Some(media) = doc.media.get(cut.media) else { continue };
                let Some((trim_start, trim_end)) = Self::window(doc, id) else { continue };
                let Some(uuid) = st.uuid_of.get(&id) else { continue };
                let file_name =
                    media.path.rsplit('/').next().unwrap_or(&media.path).to_string();
                clips.push(json!({
                    "id": uuid,
                    "fileName": file_name,
                    "displayName": media.name,
                    "sourceDuration": media.length.map(|len| secs(len.get())).unwrap_or(trim_end),
                    "trimStart": trim_start,
                    "trimEnd": trim_end,
                }));
            }
        }
        json!({ "name": name, "clips": clips })
    }

    fn reply(ok: bool, error: Option<&str>, st: &State) -> String {
        let mut dict = Map::new();
        dict.insert("ok".to_string(), Value::Bool(ok));
        if let Some(error) = error {
            dict.insert("error".to_string(), Value::String(error.to_string()));
        }
        dict.insert("project".to_string(), Self::project_json(st));
        Value::Object(dict).to_string()
    }

    fn persist(&self, st: &State) {
        let _ =
            concat_doc::save::save_document(&self.storage.join("engine-project.concat"), &st.doc);
        let map: Map<String, Value> = st
            .item_of
            .iter()
            .map(|(uuid, item)| (uuid.clone(), Value::String(item.to_string())))
            .collect();
        let _ = std::fs::write(self.storage.join("engine-map.json"), Value::Object(map).to_string());
    }

    fn load_map(storage: &PathBuf) -> (HashMap<String, ItemId>, HashMap<ItemId, String>) {
        let mut item_of = HashMap::new();
        let mut uuid_of = HashMap::new();
        if let Ok(text) = std::fs::read_to_string(storage.join("engine-map.json")) {
            if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&text) {
                for (uuid, value) in map {
                    if let Some(text) = value.as_str() {
                        if let Ok(item) = ItemId::from_str(text) {
                            item_of.insert(uuid.clone(), item);
                            uuid_of.insert(item, uuid);
                        }
                    }
                }
            }
        }
        (item_of, uuid_of)
    }
}

/// A plain copy of the item fields the engine moves around, so a lane's
/// rows can be sorted and shifted without holding the table open.
#[derive(Clone, Copy)]
struct ItemSnapshot {
    start: Tick,
    len: TickLen,
}
