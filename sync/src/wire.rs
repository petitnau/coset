//! The production client always uses the same service. Integration-test builds alone
//! can substitute an ephemeral loopback port. Folder state never selects a URL.
use crate::store::MAX_CHANGE;
use serde::{Deserialize, Serialize};
use tokio_tungstenite::tungstenite::protocol::WebSocketConfig;

#[cfg(not(feature = "loopback-tests"))]
pub fn endpoint() -> String {
    "wss://coset.petitnau.com/sync".to_owned()
}

#[cfg(feature = "loopback-tests")]
pub fn endpoint() -> String {
    let port = std::env::var("COSET_TEST_PORT")
        .ok()
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(0);
    format!("ws://127.0.0.1:{port}/sync")
}

pub fn websocket_config() -> WebSocketConfig {
    WebSocketConfig::default()
        .max_message_size(Some(MAX_CHANGE + 128))
        .max_frame_size(Some(MAX_CHANGE + 128))
}

#[derive(Clone, Serialize, Deserialize)]
pub struct Member {
    pub username: String,
    pub ticket: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub device: Option<String>,
}
#[derive(Serialize, Deserialize)]
pub struct Hello {
    pub version: u8,
    pub room: String,
    pub epoch: String,
    pub after: i64,
    pub member: Member,
    /// Opt in per connection. A v0.4 relay ignores this extra field.
    #[serde(default)]
    pub timeline: bool,
    #[serde(default)]
    pub reviews: bool,
    #[serde(default)]
    pub shared_git: bool,
}
// Use a short-lived connection for the encrypted pack. Its transfer never
// holds up the paper's edit receipts or cursor traffic.
#[derive(Serialize, Deserialize)]
pub(crate) struct GitRequest {
    #[serde(rename = "type")]
    pub protocol: String,
    pub room: String,
    pub member: Member,
    pub base: String,
    pub upload: bool,
}
#[derive(Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Control {
    Welcome {
        epoch: String,
        through: i64,
        #[serde(default)]
        timeline: bool,
        #[serde(default)]
        reviewer: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        git: Option<String>,
    },
    GitHead {
        tag: String,
    },
    Ack {
        tag: String,
    },
    Error {
        message: String,
    },
    AccessRemoved,
}

/// Authenticated uploader and first receipt time. This is separate from the
/// encrypted packet and applies only to negotiated, non-presence records.
/// Old rows have no metadata. 8 + 8 + 1 + 24 + 73 fits the 128-byte overhead.
#[derive(Clone, Debug, Eq, PartialEq)]
pub struct Receipt {
    pub uploaded_by: String,
    pub received: i64,
}

impl Receipt {
    pub fn write(info: Option<&Self>, bytes: &mut Vec<u8>) {
        if let Some(record) = info {
            bytes.extend_from_slice(&record.received.to_be_bytes());
            bytes.push(record.uploaded_by.len() as u8);
            bytes.extend_from_slice(record.uploaded_by.as_bytes());
        } else {
            bytes.extend_from_slice(&[0; 9]);
        }
    }

    pub fn read(bytes: &[u8]) -> anyhow::Result<(Option<Self>, &[u8])> {
        use anyhow::ensure;
        ensure!(bytes.len() >= 9, "Incomplete project receipt");
        let received = i64::from_be_bytes(bytes[..8].try_into()?);
        let len = bytes[8] as usize;
        if received == 0 && len == 0 {
            return Ok((None, &bytes[9..]));
        }
        ensure!(
            received > 0 && (3..=24).contains(&len) && bytes.len() >= 9 + len,
            "Invalid project receipt"
        );
        let name = std::str::from_utf8(&bytes[9..9 + len])?;
        ensure!(
            crate::directory::username(name)? == name,
            "Invalid uploader"
        );
        Ok((
            Some(Self {
                received,
                uploaded_by: name.to_owned(),
            }),
            &bytes[9 + len..],
        ))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn optional_receipts_preserve_ciphertext() -> anyhow::Result<()> {
        for receipt in [
            None,
            Some(Receipt {
                uploaded_by: "a".repeat(24),
                received: 123,
            }),
        ] {
            let mut wire = vec![];
            Receipt::write(receipt.as_ref(), &mut wire);
            for n in 0..wire.len() {
                assert!(Receipt::read(&wire[..n]).is_err());
            }
            wire.extend_from_slice(b"ciphertext");
            let (decoded, packet) = Receipt::read(&wire)?;
            assert_eq!(decoded, receipt);
            assert_eq!(packet, b"ciphertext");
        }
        let old: Control = serde_json::from_str(r#"{"type":"welcome","epoch":"old","through":1}"#)?;
        assert!(matches!(
            old,
            Control::Welcome {
                timeline: false,
                ..
            }
        ));
        Ok(())
    }
}
