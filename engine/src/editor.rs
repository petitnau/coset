//! Small, Mac-independent editor adapter. Positions are UTF-16 code units.
//! A handle belongs to one UI thread. Changes are applied locally before IPC.
use super::*;
use serde_json::{json, Value};
use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};

fn string<'a>(v: &'a Value, k: &str) -> Result<&'a str> {
    v[k].as_str().with_context(|| format!("Missing {k}"))
}
fn index(v: &Value, k: &str) -> Result<usize> {
    Ok(v[k].as_u64().with_context(|| format!("Missing {k}"))? as usize)
}

fn splices(request: &Value) -> Result<Vec<(usize, usize, &str)>> {
    request["edits"]
        .as_array()
        .context("Missing edits")?
        .iter()
        .map(|edit| {
            Ok((
                index(edit, "start")?,
                index(edit, "delete")?,
                string(edit, "text")?,
            ))
        })
        .collect()
}

/// The editor journals a multi-file change atomically so a peer never sees
/// an intermediate version with a dangling reference or partial replacement.
fn paired_edit(replica: &mut Replica, request: &Value, tracked: bool) -> Result<Value> {
    let groups = request["files"]
        .as_array()
        .context("Missing source files")?;
    ensure!(
        (1..=512).contains(&groups.len()),
        "Choose between 1 and 512 source files"
    );
    let entries = replica.entries()?;
    let mut ids = BTreeSet::new();
    let mut files = Vec::new();
    for group in groups {
        let id = string(group, "id")?;
        ensure!(
            ids.insert(id) && entries.iter().any(|f| f.id == id && f.is_text()),
            "Source file unavailable"
        );
        files.push((id, replica.object(id)?, group));
    }
    if tracked {
        return replica.track_files(&files);
    }
    let changes = files
        .iter()
        .map(|(id, _, group)| Ok((*id, splices(group)?)))
        .collect::<Result<Vec<_>>>()?;
    let base = replica.version();
    for (id, edits) in changes {
        if let Err(e) = replica.splice_many(id, &edits) {
            // A later invalid range must also roll back earlier files.
            replica.doc.rollback();
            return Err(e);
        }
    }
    let bytes = replica.delta(&base)?;
    Ok(json!({"data":encode(&bytes),"token":digest(&bytes)}))
}

/// Validate an inverse edit against the current replicated text. Qt keeps
/// two cursors. AppKit restores displaced start cursors and the exact UTF-16
/// length. A single cursor must still refer to the original insertion.
pub fn undo_range(
    replica: &Replica,
    id: &str,
    current: &[u16],
    anchor: &str,
    end: Option<&str>,
    expected: &str,
) -> Result<std::ops::Range<usize>> {
    let start = replica.resolve(id, anchor)?;
    let limit = if let Some(end) = end {
        replica.resolve(id, end)?
    } else {
        ensure!(
            expected.is_empty() || replica.mark(id, start)? == anchor,
            "The original edit moved."
        );
        start
            .checked_add(expected.encode_utf16().count())
            .context("Invalid edit range")?
    };
    ensure!(
        current
            .get(start..limit)
            .is_some_and(|s| s.iter().copied().eq(expected.encode_utf16())),
        "That passage changed since your edit. Undo stopped to preserve it."
    );
    Ok(start..limit)
}

fn undo_ranges(replica: &Replica, request: &Value) -> Result<Value> {
    let parts = request["parts"].as_array().context("Missing edits")?;
    let mut ranges = Vec::with_capacity(parts.len());
    let mut previous = None;
    let mut text = vec![];
    for part in parts {
        let id = string(part, "id")?;
        if previous != Some(id) {
            text = replica.text(id)?.encode_utf16().collect();
            previous = Some(id);
        }
        let range = undo_range(
            replica,
            id,
            &text,
            string(part, "a")?,
            part["b"].as_str(),
            string(part, "expected")?,
        )?;
        ranges.push(json!({"start":range.start, "length":range.len()}));
    }
    Ok(json!({"ranges":ranges}))
}

pub fn handle(replica: &mut Replica, request: &Value) -> Result<Value> {
    let op = string(request, "op")?;
    let id = request["id"].as_str().unwrap_or("");
    match op {
        "prepareProject" => {
            records::seed_by(string(request, "text")?, request["username"].as_str())
        }
        "setWriter" => {
            let username = string(request, "username")?;
            replica.set_writer((!username.is_empty()).then_some(username))?;
            Ok(json!({}))
        }
        // Use a file-shaped map without a live marker. Older readers ignore
        // it, while a fork inherits the selected document by stable file ID.
        "buildSettings" | "setBuildSettings" => {
            const SETTINGS: &str = "CosetProjectSettingsV1";
            let current = replica.doc.get(ROOT, SETTINGS)?.map(|(_, obj)| obj);
            if op == "buildSettings" {
                let Some(obj) = current else {
                    return Ok(json!({}));
                };
                let master = replica
                    .doc
                    .get(&obj, "master")?
                    .and_then(|(v, _)| v.to_str().map(str::to_owned));
                let bibliography = replica
                    .doc
                    .get(&obj, "bibliography")?
                    .and_then(|(v, _)| v.to_bool())
                    .unwrap_or(true);
                return Ok(json!({"master":master,"bibliography":bibliography}));
            }
            ensure!(
                replica.entries()?.iter().any(|f| f.id == id
                    && f.is_text()
                    && matches!(
                        f.path
                            .rsplit('.')
                            .next()
                            .unwrap_or("")
                            .to_ascii_lowercase()
                            .as_str(),
                        "tex" | "ltx"
                    )),
                "Choose a main TeX document."
            );
            let enabled = request["bibliography"]
                .as_bool()
                .context("Choose a BibTeX setting.")?;
            let base = replica.version();
            let obj = match current {
                Some(obj) => obj,
                None => replica.doc.put_object(ROOT, SETTINGS, ObjType::Map)?,
            };
            replica.doc.put(&obj, "master", id)?;
            replica.doc.put(&obj, "bibliography", enabled)?;
            replica.mark_structure();
            let bytes = replica.delta(&base)?;
            Ok(json!({"id":id,"data":encode(&bytes),"token":digest(&bytes)}))
        }
        "roomID" => Ok(json!({"room":records::RecordKey::parse(string(request,"key")?)?.room()})),
        "receive" => {
            let before = replica.version();
            replica.receive(&decode(string(request, "data")?)?)?;
            let changed = replica.version() != before;
            Ok(json!({"changed":changed}))
        }
        "entries" => {
            let mut files = replica.entries()?;
            if let Some(rules) = request["rules"].as_str().filter(|s| !s.is_empty()) {
                let policy = paths::Policy::parse(rules)?;
                files.retain(|f| policy.allowed(&f.path));
            }
            Ok(json!({"files":files}))
        }
        "checkPath" => {
            let path = string(request, "path")?;
            check_path(path)?;
            let asset = request["asset"].as_bool().unwrap_or(false);
            ensure!(
                paths::file_type(path) == Some(asset),
                "Choose a supported {} extension.",
                if asset { "asset" } else { "source" }
            );
            let policy = paths::Policy::parse(request["rules"].as_str().unwrap_or(""))?;
            ensure!(
                policy.allowed(path),
                "That name is excluded by .cosetignore or a reserved folder."
            );
            Ok(json!({}))
        }
        "text" => Ok(json!({"text":replica.text(id)?})),
        "listSuggestions" => {
            let mut rows = vec![];
            for id in request["files"]
                .as_array()
                .context("Missing files")?
                .iter()
                .filter_map(Value::as_str)
            {
                let result = replica.suggestion_request(id, "suggestions", request)?;
                for mut row in result["items"]
                    .as_array()
                    .context("Missing suggestions")?
                    .iter()
                    .cloned()
                {
                    row["file"] = json!(id);
                    rows.push(row);
                }
            }
            Ok(json!({"items": rows}))
        }
        "track" | "suggestions" | "propose" | "replySuggestion" | "acceptSuggestion"
        | "closeSuggestion" | "reopenSuggestion" | "reattachComment" => {
            replica.suggestion_request(id, op, request)
        }
        "undoRanges" => undo_ranges(replica, request),
        "mark" => Ok(json!({"a":replica.mark(id,index(request,"start")?)?,
                          "b":replica.mark(id,index(request,"end")?)?})),
        "resolve" => Ok(json!({"start":replica.resolve(id,string(request,"a")?)?,
                             "end":replica.resolve(id,string(request,"b")?)?})),
        "editFiles" | "trackFiles" => paired_edit(replica, request, op == "trackFiles"),
        "edit" | "batchEdit" | "create" | "rename" | "delete" => {
            let base = replica.version();
            let mut out_id = id.to_owned();
            match op {
                "edit" => replica.splice(
                    id,
                    index(request, "start")?,
                    index(request, "delete")?,
                    string(request, "text")?,
                )?,
                "batchEdit" => {
                    replica.splice_many(id, &splices(request)?)?;
                    if request["restoring"] == true {
                        replica.mark_restore();
                    }
                }
                "create" => {
                    out_id = replica.new_text(
                        string(request, "path")?,
                        request["text"].as_str().unwrap_or(""),
                    )?
                }
                "rename" => replica.rename(id, string(request, "path")?)?,
                "delete" => replica.remove(id)?,
                _ => unreachable!(),
            }
            if matches!(op, "create" | "rename" | "delete") {
                replica.mark_structure();
            }
            let bytes = replica.delta(&base)?;
            Ok(json!({"id":out_id,"data":encode(&bytes),"token":digest(&bytes)}))
        }
        _ => bail!("Unknown operation {op}"),
    }
}

#[no_mangle]
pub extern "C" fn coset_create() -> *mut Replica {
    Box::into_raw(Box::new(Replica::new()))
}

/// # Safety
/// Handle is unique, returned by coset_create, and has not been freed.
#[no_mangle]
pub unsafe extern "C" fn coset_destroy(r: *mut Replica) {
    if !r.is_null() {
        drop(Box::from_raw(r))
    }
}

/// # Safety
/// Handle is live and exclusively held. Input is a valid, null-terminated UTF-8
/// string. Caller owns the returned buffer and releases it via coset_release.
#[no_mangle]
pub unsafe extern "C" fn coset_call(r: *mut Replica, input: *const c_char) -> *mut c_char {
    let response = catch_unwind(AssertUnwindSafe(|| -> Result<Value> {
        ensure!(!r.is_null() && !input.is_null(), "Invalid handle");
        let s = CStr::from_ptr(input).to_str()?;
        handle(&mut *r, &serde_json::from_str(s)?)
    }));
    let value = match response {
        Ok(Ok(v)) => v,
        Ok(Err(e)) => json!({"error":format!("{e:#}")}),
        Err(_) => json!({"error":"Replica rejected the operation. Reopen this project."}),
    };
    CString::new(value.to_string()).unwrap().into_raw()
}

/// # Safety
/// Pointer came from coset_call and is released exactly once.
#[no_mangle]
pub unsafe extern "C" fn coset_release(ptr: *mut c_char) {
    if !ptr.is_null() {
        drop(CString::from_raw(ptr))
    }
}

/// # Safety
/// `bytes` is readable for `len` bytes, or is null when len is zero.
/// Release the returned C string with coset_release.
#[no_mangle]
pub unsafe extern "C" fn coset_digest(bytes: *const u8, len: usize) -> *mut c_char {
    let data = if len == 0 || bytes.is_null() {
        &[][..]
    } else {
        std::slice::from_raw_parts(bytes, len)
    };
    CString::new(digest(data))
        .expect("hexadecimal digest")
        .into_raw()
}
