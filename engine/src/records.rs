//! Encryption shared by the folder service and the in-memory project creator.
//! Only the sealed record and room ID travel to the relay.
use crate::{decode, encode, random, Replica};
use anyhow::{anyhow, ensure, Result};
use chacha20poly1305::{
    aead::{Aead, Payload},
    KeyInit, XChaCha20Poly1305, XNonce,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
pub const CHANGE: u8 = 1;
pub const ASSET: u8 = 2;
pub const PRESENCE: u8 = 3;
// Only upgraded clients can join a room with constrained review records.
// These authenticated kinds can never be interpreted as ordinary edits.
pub const REVIEW: u8 = 4;
pub const BRANCH_REVIEW: u8 = 5;
pub const MAX_ASSET: usize = 24 * 1024 * 1024;
pub const MAX_CHANGE: usize = 32 * 1024 * 1024;

#[derive(Serialize, Deserialize, Clone)]
pub struct RecordKey {
    pub key: [u8; 32],
}
impl RecordKey {
    pub fn fresh() -> Self {
        Self { key: random() }
    }
    pub fn parse(s: &str) -> Result<Self> {
        Ok(Self {
            key: decode(s)?
                .try_into()
                .map_err(|_| anyhow!("Invalid room key"))?,
        })
    }
    pub fn room(&self) -> String {
        blake3::keyed_hash(&self.key, b"Coset v1 room")
            .to_hex()
            .to_string()
    }
    fn tag(&self, kind: u8, body: &[u8]) -> [u8; 32] {
        let mut h = blake3::Hasher::new_keyed(&self.key);
        h.update(b"Coset v1 frame").update(&[kind]).update(body);
        *h.finalize().as_bytes()
    }
    pub fn seal(&self, kind: u8, body: &[u8]) -> Result<Vec<u8>> {
        let mut packet = Vec::with_capacity(body.len() + 73);
        packet.push(kind);
        let tag = if kind == PRESENCE {
            random()
        } else {
            self.tag(kind, body)
        };
        packet.extend_from_slice(&tag);
        let n = random::<24>();
        let cipher = XChaCha20Poly1305::new((&self.key).into());
        let sealed = cipher
            .encrypt(
                XNonce::from_slice(&n),
                Payload {
                    msg: body,
                    aad: &packet,
                },
            )
            .map_err(|_| anyhow!("Encryption failed"))?;
        packet.extend_from_slice(&n);
        packet.extend_from_slice(&sealed);
        validate_packet(&packet)?;
        Ok(packet)
    }
    pub fn open(&self, packet: &[u8]) -> Result<(u8, Vec<u8>)> {
        validate_packet(packet)?;
        let cipher = XChaCha20Poly1305::new((&self.key).into());
        let body = cipher
            .decrypt(
                XNonce::from_slice(&packet[33..57]),
                Payload {
                    msg: &packet[57..],
                    aad: &packet[..33],
                },
            )
            .map_err(|_| anyhow!("Unauthenticated record"))?;
        let kind = packet[0];
        ensure!(
            kind == PRESENCE || self.tag(kind, &body) == packet[1..33],
            "Bad change tag"
        );
        Ok((kind, body))
    }
}
pub fn validate_packet(b: &[u8]) -> Result<()> {
    ensure!(b.len() >= 73, "Truncated packet");
    let max = match b[0] {
        CHANGE | REVIEW => MAX_CHANGE,
        ASSET | BRANCH_REVIEW => MAX_ASSET,
        PRESENCE => 4096,
        _ => return Err(anyhow!("Unknown packet type")),
    };
    ensure!(b.len() <= max + 73, "Oversized packet");
    Ok(())
}

/// Make exactly one initial change. Every replica, including the first Mac,
/// receives this same encrypted document from the server on first open.
pub fn seed(body: &str) -> Result<Value> {
    seed_by(body, None)
}

pub fn seed_by(body: &str, username: Option<&str>) -> Result<Value> {
    ensure!(body.len() <= 16 * 1024, "Starter file too long");
    let key = RecordKey::fresh();
    let mut doc = Replica::new();
    doc.set_writer(username)?;
    let base = doc.version();
    doc.new_text("main.tex", body)?;
    let first = key.seal(CHANGE, &doc.delta(&base)?)?;
    Ok(json!({"key":encode(&key.key),"room":key.room(),"first":encode(&first)}))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn seed_is_encrypted_and_replays_once() -> Result<()> {
        let text = "private draft";
        let value = seed(text)?;
        let key = RecordKey::parse(value["key"].as_str().unwrap())?;
        let mut record = decode(value["first"].as_str().unwrap())?;
        assert!(!record.windows(text.len()).any(|p| p == text.as_bytes()));
        assert_eq!(key.room(), value["room"]);
        assert!(RecordKey::fresh().open(&record).is_err());
        let (kind, bytes) = key.open(&record)?;
        assert_eq!(kind, CHANGE);
        let mut doc = Replica::new();
        doc.receive(&bytes)?;
        doc.receive(&bytes)?;
        let files = doc.entries()?;
        assert_eq!(files.len(), 1);
        assert_eq!(files[0].path, "main.tex");
        assert_eq!(doc.text(&files[0].id)?, text);
        for index in [0, 1, 33, 57] {
            record[index] ^= 1;
            assert!(key.open(&record).is_err());
            record[index] ^= 1;
        }
        Ok(())
    }
}
