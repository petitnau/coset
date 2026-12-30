//! An authenticated, disposable connection per immutable transfer. The
//! ordinary project socket carries only a small opaque head notification.
use super::{objects, Tips};
use crate::wire::{endpoint, websocket_config, GitRequest, Member};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{
    encode,
    records::{RecordKey, ASSET, MAX_ASSET},
};
use futures_util::{SinkExt, StreamExt};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::io::{Error, ErrorKind};
use std::path::PathBuf;
use tokio::time::{timeout, Duration};
use tokio_tungstenite::{connect_async_with_config, tungstenite::Message};

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Manifest {
    version: u8,
    previous: String,
    changes: Tips,
}

pub(super) enum ResultOfTransfer {
    Record {
        tag: String,
        changes: Tips,
        pack: Vec<u8>,
    },
    Changed(String),
    Refused(String),
}

fn key(project: &RecordKey) -> RecordKey {
    RecordKey {
        key: blake3::derive_key("Coset encrypted Git history v1", &project.key),
    }
}

pub(super) fn manifest(previous: String, changes: Tips, pack_size: usize) -> Result<Vec<u8>> {
    let manifest = serde_json::to_vec(&Manifest {
        version: 1,
        previous,
        changes,
    })?;
    ensure!(
        manifest.len() <= 256 * 1024,
        "Too many Git branches in one publication."
    );
    ensure!(
        4 + manifest.len() + pack_size <= MAX_ASSET,
        "One Git transfer can be at most 24 MiB compressed."
    );
    Ok(manifest)
}

fn seal(key: &RecordKey, previous: String, changes: Tips, pack: &[u8]) -> Result<Vec<u8>> {
    let manifest = manifest(previous, changes, pack.len())?;
    let mut body = (manifest.len() as u32).to_be_bytes().to_vec();
    body.extend_from_slice(&manifest);
    body.extend_from_slice(pack);
    key.seal(ASSET, &body)
}

fn open(key: &RecordKey, previous: &str, packet: &[u8]) -> Result<ResultOfTransfer> {
    let (kind, body) = key.open(packet)?;
    ensure!(
        kind == ASSET && body.len() >= 4,
        "Invalid Git history packet."
    );
    let size = u32::from_be_bytes(body[..4].try_into()?) as usize;
    ensure!(
        size <= 256 * 1024 && size + 4 < body.len(),
        "Invalid Git history header."
    );
    let record: Manifest = serde_json::from_slice(&body[4..4 + size])?;
    ensure!(
        record.version == 1 && record.previous == previous && !record.changes.is_empty(),
        "Git history is out of order. Your files are unchanged."
    );
    super::validate(&record.changes)?;
    Ok(ResultOfTransfer::Record {
        tag: encode(&packet[1..33]),
        changes: record.changes,
        pack: body[4 + size..].to_vec(),
    })
}

pub(super) async fn transfer(
    access: (RecordKey, Member),
    base: String,
    upload: Option<(PathBuf, Tips, Tips)>,
    cache: PathBuf,
) -> Result<ResultOfTransfer> {
    let (project, member) = access;
    let cipher = key(&project);
    let req = GitRequest {
        protocol: "git-v1".into(),
        room: project.room(),
        member,
        base: base.clone(),
        upload: upload.is_some(),
    };
    let outgoing = if let Some((folder, before, changes)) = upload {
        let c = cipher.clone();
        let prior = base.clone();
        // Verify before appending to the immutable log. A repository with
        // missing objects must not leave the next reader unable to catch up.
        let ready = tokio::task::spawn_blocking(move || {
            let bytes = objects::pack(&folder, &before, &changes)?;
            let verified = objects::verify(&cache, &before, &changes, &bytes)?;
            seal(&c, prior, changes, &verified)
        })
        .await?;
        match ready {
            Ok(bytes) => Some(bytes),
            Err(error) => return Ok(ResultOfTransfer::Refused(format!("{error:#}"))),
        }
    } else {
        None
    };
    let (mut socket, _) = timeout(
        Duration::from_secs(12),
        connect_async_with_config(&endpoint(), Some(websocket_config()), true),
    )
    .await??;
    socket
        .send(Message::Text(serde_json::to_string(&req)?.into()))
        .await?;
    let first = timeout(Duration::from_secs(36), socket.next())
        .await?
        .ok_or_else(|| Error::from(ErrorKind::UnexpectedEof))??;
    if first.is_close() {
        return Err(Error::from(ErrorKind::UnexpectedEof).into());
    }
    let response = if let Some(packet) = outgoing {
        let answer: Value = serde_json::from_str(first.to_text()?)?;
        if answer["ready"] != true {
            return Ok(ResultOfTransfer::Refused(
                answer["error"]
                    .as_str()
                    .unwrap_or("Git sharing is unavailable.")
                    .to_owned(),
            ));
        }
        timeout(
            Duration::from_secs(36),
            socket.send(Message::Binary(packet.clone().into())),
        )
        .await??;
        let reply = timeout(Duration::from_secs(36), socket.next())
            .await?
            .ok_or_else(|| Error::from(ErrorKind::UnexpectedEof))??;
        if reply.is_close() {
            return Err(Error::from(ErrorKind::UnexpectedEof).into());
        }
        let ack: Value = serde_json::from_str(reply.to_text()?)?;
        if ack["ok"] == true && ack["tag"] == encode(&packet[1..33]) {
            return open(&cipher, &base, &packet);
        }
        if ack["conflict"] == true {
            return Ok(ResultOfTransfer::Changed(
                ack["head"]
                    .as_str()
                    .context("Invalid Git receipt.")?
                    .to_owned(),
            ));
        }
        ack
    } else if first.is_binary() {
        return open(&cipher, &base, &first.into_data());
    } else {
        serde_json::from_str(first.to_text()?)?
    };
    if !req.upload && response["current"] == true {
        return Ok(ResultOfTransfer::Changed(base));
    }
    if let Some(reason) = response["error"].as_str() {
        return Ok(ResultOfTransfer::Refused(
            reason.chars().take(240).collect(),
        ));
    }
    bail!("The shared Git history changed. Refresh Git.")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn commits_are_scoped_to_the_project_and_previous_record() -> Result<()> {
        let project = RecordKey::fresh();
        let cipher = key(&project);
        let mut tips = Tips::new();
        tips.insert(
            "".into(),
            super::super::Tip {
                name: "main".into(),
                oid: "a".repeat(40),
            },
        );
        let mut packet = seal(&cipher, "previous".into(), tips, b"pack")?;
        assert!(open(&cipher, "previous", &packet).is_ok());
        assert!(open(&cipher, "wrong", &packet).is_err());
        assert!(project.open(&packet).is_err());
        assert!(key(&RecordKey::fresh()).open(&packet).is_err());
        *packet.last_mut().unwrap() ^= 1;
        assert!(open(&cipher, "previous", &packet).is_err());
        Ok(())
    }
}
