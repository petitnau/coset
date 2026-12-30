//! The relay orders encrypted Git records independently of the paper. One
//! successor per opaque tag gives writers a compare-and-swap, even when two
//! authorizations race or a receipt is lost. No Git process runs here.
use super::*;
use crate::wire::GitRequest;
use coset_core::records::ASSET;
use tokio_tungstenite::tungstenite::protocol::{frame::coding::CloseCode, CloseFrame};
use tokio_tungstenite::WebSocketStream;

pub(super) fn initialize(db: &Connection) -> Result<()> {
    db.execute_batch(
        "CREATE TABLE IF NOT EXISTS git_history(
            seq INTEGER PRIMARY KEY,
            room TEXT NOT NULL REFERENCES projects(room) ON DELETE CASCADE,
            parent TEXT NOT NULL, tag TEXT NOT NULL, data BLOB NOT NULL,
            uploader TEXT NOT NULL, received INTEGER NOT NULL,
            UNIQUE(room,parent), UNIQUE(room,tag));
         CREATE INDEX IF NOT EXISTS git_by_room ON git_history(room,seq);",
    )?;
    Ok(())
}

fn latest(db: &Connection, room: &str) -> Result<String> {
    Ok(db
        .query_row(
            "SELECT tag FROM git_history WHERE room=? ORDER BY seq DESC LIMIT 1",
            [room],
            |r| r.get(0),
        )
        .optional()?
        .unwrap_or_default())
}

// Each pack uses a short-lived socket. Complete the WebSocket exchange
// explicitly so a TLS proxy can distinguish success from a dropped transfer.
async fn finish(mut ws: WebSocketStream<TcpStream>, reply: Message, seconds: u64) -> Result<()> {
    timeout(Duration::from_secs(seconds), ws.send(reply)).await??;
    let close = CloseFrame {
        code: CloseCode::Normal,
        reason: "".into(),
    };
    let _ = timeout(Duration::from_secs(3), ws.close(Some(close))).await;
    Ok(())
}

fn authorize(db: &Connection, req: &GitRequest) -> Result<()> {
    ensure!(
        req.protocol == "git-v1"
            && (req.base.is_empty()
                || (req.base.len() == 43 && coset_core::decode(&req.base)?.len() == 32)),
        "Invalid Git request."
    );
    ensure!(
        directory::permitted(db, &req.room, &req.member)?,
        "Project access has ended."
    );
    if req.upload {
        ensure!(
            !directory::reviewer(db, &req.room, &req.member.username)?,
            "Only editors can publish Git commits."
        );
        ensure!(
            !db.query_row(
                "SELECT EXISTS(SELECT 1 FROM initial_upload WHERE room=?)",
                [&req.room],
                |r| r.get::<_, bool>(0)
            )?,
            "Finish sharing this paper first."
        );
    }
    Ok(())
}

impl Relay {
    pub(super) fn git_tag(&self, room: &str) -> Result<String> {
        latest(&self.db.lock().unwrap(), room)
    }

    fn git_next(&self, req: &GitRequest) -> Result<Option<Vec<u8>>> {
        let db = self.db.lock().unwrap();
        authorize(&db, req)?;
        let packet = db
            .query_row(
                "SELECT data FROM git_history WHERE room=? AND parent=?",
                params![req.room, req.base],
                |r| r.get(0),
            )
            .optional()?;
        ensure!(
            packet.is_some() || latest(&db, &req.room)? == req.base,
            "The shared Git history changed. Review the local repository before reconnecting."
        );
        Ok(packet)
    }

    fn git_append(&self, req: &GitRequest, packet: &[u8]) -> Result<Value> {
        ensure!(
            req.upload && packet.first() == Some(&ASSET),
            "Expected encrypted Git data."
        );
        validate_packet(packet)?;
        let tag = encode(&packet[1..33]);
        let mut db = self.db.lock().unwrap();
        let tx = db.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)?;
        // Access can change while the body is being uploaded.
        authorize(&tx, req)?;
        let head = latest(&tx, &req.room)?;
        if tx.query_row(
            "SELECT EXISTS(SELECT 1 FROM git_history WHERE room=? AND parent=? AND tag=?)",
            params![req.room, req.base, tag],
            |row| row.get::<_, bool>(0),
        )? {
            return Ok(json!({"ok":true,"tag":tag}));
        }
        if head != req.base {
            return Ok(json!({"conflict":true,"head":head}));
        }
        let limit = self.project_limit.load(Ordering::Relaxed);
        let charged = tx.execute(
            "UPDATE project_usage SET bytes=bytes+?1 WHERE room=?2 AND bytes+?1<=?3",
            params![packet.len(), req.room, limit],
        )?;
        ensure!(
            charged == 1,
            "Not enough project space for Git history. Your draft is unchanged."
        );
        tx.execute(
            "INSERT INTO git_history(room,parent,tag,data,uploader,received)
            VALUES(?,?,?,?,?,?)",
            params![
                req.room,
                req.base,
                tag,
                packet,
                req.member.username,
                crate::store::now_ms()
            ],
        )?;
        tx.execute(
            "UPDATE projects SET updated=unixepoch() WHERE room=?",
            [&req.room],
        )?;
        tx.commit()?;
        let _ = self.events.send(Notice::Git {
            room: req.room.clone(),
        });
        Ok(json!({"ok":true,"tag":tag}))
    }

    pub(super) async fn git_session(
        &self,
        mut ws: WebSocketStream<TcpStream>,
        req: GitRequest,
    ) -> Result<()> {
        let begin = authorize(&self.db.lock().unwrap(), &req);
        let reply: Result<Value> = if let Err(e) = begin {
            Err(e)
        } else if req.upload {
            ws = WebSocketStream::from_raw_socket(
                ws.into_inner(),
                tokio_tungstenite::tungstenite::protocol::Role::Server,
                Some(websocket_config()),
            )
            .await;
            timeout(
                Duration::from_secs(8),
                ws.send(Message::Text(r#"{"ready":true}"#.into())),
            )
            .await??;
            let packet = timeout(Duration::from_secs(35), ws.next())
                .await?
                .context("Missing Git upload")??;
            ensure!(packet.is_binary(), "Expected a Git upload.");
            self.git_append(&req, &packet.into_data())
        } else {
            match self.git_next(&req) {
                Ok(Some(data)) => return finish(ws, Message::Binary(data.into()), 35).await,
                Ok(None) => Ok(json!({"current":true})),
                Err(e) => Err(e),
            }
        };
        let response = reply.unwrap_or_else(|e| {
            if e.is::<rusqlite::Error>() {
                self.refused();
                json!({"error":"Git storage is unavailable. Try again."})
            } else {
                json!({"error":e.to_string()})
            }
        });
        finish(ws, Message::Text(response.to_string().into()), 8).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use coset_core::records::RecordKey;

    #[test]
    fn encrypted_git_is_ordered_metered_and_access_checked() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let path = temp.path().join("relay.sqlite");
        let relay = Relay::open(&path)?;
        let h = super::super::tests::fixture(&relay)?;
        relay.store(&h, &[1; 120])?;
        let mut req = GitRequest {
            protocol: "git-v1".into(),
            room: h.room.clone(),
            member: h.member.clone(),
            base: String::new(),
            upload: true,
        };
        let key = RecordKey::fresh();
        let one = key.seal(ASSET, b"First")?;
        let two = key.seal(ASSET, b"Second")?;
        let tag = encode(&one[1..33]);
        assert_eq!(relay.git_append(&req, &one)?["tag"], tag);
        assert_eq!(relay.git_append(&req, &two)?["conflict"], true);
        assert_eq!(
            relay.git_append(&req, &key.seal(ASSET, b"First")?)?["tag"],
            tag
        );
        assert_eq!(relay.git_next(&req)?, Some(one.clone()));
        assert!(relay.git_append(&req, &[1; 140]).is_err());
        assert!(relay.git_append(&req, &[ASSET; 12]).is_err());
        let usage = |r: &Relay| -> Result<usize> {
            Ok(r.db.lock().unwrap().query_row(
                "SELECT bytes FROM project_usage WHERE room=?",
                [&req.room],
                |v| v.get(0),
            )?)
        };
        assert_eq!(usage(&relay)?, 120 + one.len());
        drop(relay);
        let relay = Relay::open(&path)?;
        assert_eq!(usage(&relay)?, 120 + one.len());
        req.base = tag.clone();
        assert_eq!(relay.git_next(&req)?, None);
        relay.limit_project_mib(1)?;
        assert!(relay.git_append(&req, &[ASSET; 1024 * 1024]).is_err());
        assert_eq!(relay.git_tag(&h.room)?, tag);
        assert_eq!(usage(&relay)?, 120 + one.len());
        relay.db.lock().unwrap().execute(
            "INSERT INTO member_options(room,username,archived,reviewer) VALUES(?,'ada',0,1)",
            [&req.room],
        )?;
        assert!(relay.git_append(&req, &two).is_err());
        req.upload = false;
        req.base.clear();
        assert!(relay.git_next(&req)?.is_some());
        req.member.ticket.clear();
        assert!(relay.git_next(&req).is_err());
        let db = relay.db.lock().unwrap();
        db.execute("DELETE FROM frame_info", [])?;
        db.execute("DELETE FROM frames", [])?;
        db.execute("DELETE FROM members", [])?;
        db.execute("DELETE FROM projects", [])?;
        assert_eq!(
            db.query_row("SELECT count(*) FROM git_history", [], |row| row
                .get::<_, usize>(0))?,
            0
        );
        Ok(())
    }
}
