//! Server-owned registration, project directory and membership.
//! Directory operations use short-lived sessions on the same socket as sync.
//! Each folder agent gets one project credential, never an account credential.
use anyhow::{bail, ensure, Context, Result};
use coset_core::{
    decode, digest, random,
    records::{validate_packet, CHANGE},
    uid,
};
use rusqlite::{params, Connection, OpenFlags, OptionalExtension, TransactionBehavior};
use serde_json::{json, Value};
use std::path::Path;
use std::time::Duration;

use crate::wire::Member;

mod devices;
mod passwords;
mod projects;
pub use devices::{approve_on_server, suspend_on_server};
pub(crate) use devices::{removed, touch};
pub(crate) use passwords::expire_sessions;
pub(crate) use projects::{needs_review_client, reviewer};

pub fn initialize(db: &Connection) -> Result<()> {
    db.execute_batch("PRAGMA foreign_keys=ON;
        PRAGMA secure_delete=ON;
        CREATE TABLE IF NOT EXISTS accounts(
            username TEXT PRIMARY KEY, verifier TEXT NOT NULL UNIQUE,
            public_key TEXT NOT NULL UNIQUE, created INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS activations(verifier TEXT PRIMARY KEY) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS activation_expiry(
            verifier TEXT PRIMARY KEY REFERENCES activations(verifier) ON DELETE CASCADE,
            expires INTEGER NOT NULL) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS projects(
            room TEXT PRIMARY KEY REFERENCES rooms(room), name TEXT NOT NULL,
            owner TEXT NOT NULL REFERENCES accounts(username),
            created INTEGER NOT NULL, updated INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS members(
            room TEXT NOT NULL REFERENCES projects(room), username TEXT NOT NULL REFERENCES accounts(username),
            sealed TEXT NOT NULL, access_hash TEXT, invited INTEGER NOT NULL,
            PRIMARY KEY(room,username));
        CREATE INDEX IF NOT EXISTS inbox ON members(username,invited);
        CREATE TABLE IF NOT EXISTS frame_info(
            seq INTEGER PRIMARY KEY REFERENCES frames(seq), received INTEGER NOT NULL,
            uploader TEXT NOT NULL);")?;
    projects::initialize(db)?;
    devices::initialize(db)?;
    passwords::initialize(db)
}

pub fn username(s: &str) -> Result<String> {
    let s = s
        .trim()
        .strip_prefix('@')
        .unwrap_or(s.trim())
        .to_ascii_lowercase();
    ensure!(
        coset_core::authorship::valid_username(&s),
        "Use 3–24 letters, numbers or underscores. Start with a letter."
    );
    Ok(s)
}
fn room_id(value: &str) -> Result<&str> {
    ensure!(
        value.len() == 64
            && value
                .bytes()
                .all(|c| c.is_ascii_digit() || matches!(c, b'a'..=b'f')),
        "Invalid project ID."
    );
    Ok(value)
}
fn field<'a>(v: &'a Value, name: &str) -> Result<&'a str> {
    v[name]
        .as_str()
        .filter(|s| !s.is_empty())
        .context("Missing request field.")
}
fn fixed<'a>(v: &'a Value, field_name: &str, size: usize) -> Result<&'a str> {
    let s = field(v, field_name)?;
    ensure!(
        s.len() <= 256
            && decode(s).is_ok_and(|val| val.len() == size && val.iter().any(|b| *b != 0)),
        "Invalid credential or encrypted key."
    );
    Ok(s)
}
fn account(v: &Value) -> Result<String> {
    Ok(digest(
        format!("account:{}", fixed(v, "token", 32)?).as_bytes(),
    ))
}
fn access(room: &str, who: &str, ticket: &str) -> String {
    digest(format!("folder:{room}:{who}:{ticket}").as_bytes())
}
fn ticket(v: &Value, room: &str, who: &str) -> Result<String> {
    Ok(access(room, who, fixed(v, "ticket", 32)?))
}
fn activation_hash(code: &str) -> String {
    let code: String = code
        .chars()
        .filter(|c| !c.is_ascii_whitespace() && *c != '-')
        .collect();
    digest(format!("registration:{}", code.to_ascii_uppercase()).as_bytes())
}
#[cfg(test)]
fn new_key(db: &Connection) -> Result<String> {
    issue(db, 168)
}

fn issue(db: &Connection, valid_hours: u32) -> Result<String> {
    ensure!(
        (1..=720).contains(&valid_hours),
        "Choose a lifetime from 1 to 720 hours"
    );
    let tx = db.unchecked_transaction()?;
    tx.execute(
        "DELETE FROM activations WHERE verifier IN
        (SELECT verifier FROM activation_expiry WHERE expires<=unixepoch())",
        [],
    )?;
    // 30 unambiguous base32 digits (150 random bits), grouped for manual entry.
    const ALPHABET: &[u8; 32] = b"ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
    let mut code = String::from("COSET");
    for (i, b) in random::<30>().iter().enumerate() {
        if i % 5 == 0 {
            code.push('-');
        }
        code.push(ALPHABET[(b & 31) as usize] as char);
    }
    let tag = activation_hash(&code);
    tx.execute("INSERT INTO activations(verifier) VALUES(?)", [&tag])?;
    tx.execute(
        "INSERT INTO activation_expiry(verifier,expires) VALUES(?,unixepoch()+?*3600)",
        params![tag, valid_hours],
    )?;
    tx.commit()?;
    Ok(code)
}

/// Local server access only. The network protocol cannot mint or list keys.
pub fn issue_on_server(path: &Path, valid_hours: u32) -> Result<String> {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
    db.busy_timeout(Duration::from_secs(8))?;
    db.execute_batch("PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON;")?;
    issue(&db, valid_hours)
}

fn claim(db: &Connection, v: &Value, who: &str, verifier: &str) -> Result<Value> {
    let code = field(v, "key")?;
    ensure!(code.len() <= 128, "Check the activation key.");
    let public = fixed(v, "public", 32)?;
    // handle() wraps this in one immediate transaction. The delete rolls
    // back if the name is taken or any later part of the signup fails.
    ensure!(
        db.execute(
            "DELETE FROM activations WHERE verifier=? AND NOT EXISTS
             (SELECT 1 FROM activation_expiry e
              WHERE e.verifier=activations.verifier AND e.expires<=unixepoch())",
            [activation_hash(code)]
        )? == 1,
        "This activation key is invalid, expired or already used."
    );
    ensure!(
        !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM accounts WHERE username=?)",
            [who],
            |r| r.get::<_, bool>(0)
        )?,
        "That username is taken. Choose another."
    );
    db.execute(
        "INSERT INTO accounts VALUES(?,?,?,unixepoch())",
        params![who, verifier, public],
    )?;
    Ok(json!({"username":who}))
}

fn list(db: &Connection, who: &str) -> Result<Value> {
    let mut rows = db.prepare(
        "SELECT p.room,p.name,p.owner,p.updated,m.access_hash IS NULL,m.invited,
          coalesce(o.archived,0),coalesce(o.reviewer,0),t.target,t.offer,t.leave_after,u.expected
          FROM members m JOIN projects p ON p.room=m.room
          LEFT JOIN member_options o ON o.username=m.username AND o.room=m.room
          LEFT JOIN owner_offers t ON t.room=m.room
          LEFT JOIN initial_upload u ON u.room=m.room WHERE m.username=?
          ORDER BY p.updated DESC,p.room",
    )?;
    let projects=rows.query_map([who],|r|Ok(json!({
        "id":r.get::<_,String>(0)?,"name":r.get::<_,String>(1)?,"owner":r.get::<_,String>(2)?,
        "updated":r.get::<_,i64>(3)?,"pending":r.get::<_,bool>(4)?,"invited":r.get::<_,i64>(5)?,
        "archived":r.get::<_,bool>(6)?,"reviewer":r.get::<_,bool>(7)?,
        "successor":r.get::<_,Option<String>>(8)?,"offer":r.get::<_,Option<String>>(9)?,
        "leaving":r.get::<_,Option<bool>>(10)?,"uploading":r.get::<_,Option<i64>>(11)?.is_some()
    })))?.collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(json!({"username":who,"projects":projects,"deviceAccess":1,"projectAccess":1}))
}

fn membership_ticket(v: &Value, room: &str, who: &str) -> Result<String> {
    let access = ticket(v, room, who)?;
    Ok(if v.get("device").is_some() {
        devices::MEMBER.to_owned()
    } else {
        access
    })
}

pub(crate) fn project_name(v: &Value) -> Result<&str> {
    let name = field(v, "name")?.trim();
    ensure!(
        !name.is_empty()
            && name.chars().count() <= 80
            && !name.starts_with('.')
            && name.len() <= 220
            && !name.contains(['/', ':', '\\'])
            && !name.chars().any(|c| c.is_control()),
        "Choose a project name of 1–80 characters without slashes or colons."
    );
    Ok(name)
}
fn create(db: &Connection, v: &Value, who: &str, room: &str) -> Result<()> {
    let name = project_name(v)?;
    let sealed = fixed(v, "sealed", 80)?;
    let auth = membership_ticket(v, room, who)?;
    let first = if v["op"] == "publish" {
        ensure!(
            v["events"]
                .as_i64()
                .is_some_and(|n| (1..=100_000_000).contains(&n)),
            "Choose a project with saved files."
        );
        None
    } else {
        let data = decode(field(v, "first")?).context("Check the first document.")?;
        validate_packet(&data)?;
        ensure!(
            data[0] == CHANGE && data.len() <= 32768,
            "Expected a small starter document."
        );
        Some(data)
    };
    let existing: bool = db.query_row(
        "SELECT EXISTS(SELECT 1 FROM rooms WHERE room=?)",
        [room],
        |r| r.get(0),
    )?;
    if existing {
        ensure!(
            db.query_row(
                "SELECT EXISTS(SELECT 1 FROM projects p JOIN members m ON m.room=p.room
            WHERE p.room=? AND p.owner=? AND m.username=? AND m.access_hash=? AND p.name=?)",
                params![room, who, who, auth, name],
                |r| r.get::<_, bool>(0)
            )?,
            "Project ID unavailable."
        );
        return Ok(());
    }
    db.execute(
        "INSERT INTO rooms(room,epoch) VALUES(?,?)",
        params![room, uid()],
    )?;
    db.execute(
        "INSERT INTO projects VALUES(?,?,?,unixepoch(),unixepoch())",
        params![room, name, who],
    )?;
    db.execute(
        "INSERT INTO members VALUES(?,?,?,?,unixepoch())",
        params![room, who, sealed, auth],
    )?;
    if let Some(first) = first {
        db.execute(
            "INSERT INTO frames(room,tag,data) VALUES(?,?,?)",
            params![room, &first[1..33], first],
        )?;
        record_receipt(db, who)?;
    } else {
        db.execute(
            "INSERT INTO initial_upload VALUES(?,?)",
            params![room, v["events"].as_i64()],
        )?;
    }
    Ok(())
}

/// Called only after inserting a new frame, in the same SQLite transaction.
/// A duplicate or a surviving peer's replay must never rewrite a receipt.
pub(crate) fn record_receipt(db: &Connection, username: &str) -> Result<()> {
    let seq = db.last_insert_rowid();
    db.execute(
        "INSERT INTO frame_info(seq,received,uploader) VALUES(?,?,?)",
        params![seq, crate::store::now_ms(), username],
    )?;
    db.execute(
        "INSERT INTO project_usage SELECT room,length(data),1 FROM frames WHERE seq=?
            ON CONFLICT(room) DO UPDATE SET bytes=bytes+excluded.bytes, entries=entries+1",
        [seq],
    )?;
    db.execute(
        "DELETE FROM initial_upload WHERE room=(SELECT room FROM frames WHERE seq=?)
         AND expected <= (SELECT entries FROM project_usage WHERE room=initial_upload.room)",
        [seq],
    )?;
    Ok(())
}

fn owner(db: &Connection, who: &str, room: &str) -> Result<()> {
    ensure!(
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM projects WHERE room=? AND owner=?)",
            params![room, who],
            |r| r.get::<_, bool>(0)
        )?,
        "Only the project owner can manage invitations."
    );
    Ok(())
}

fn open(db: &Connection, who: &str, room: &str) -> Result<Value> {
    let (owner,sealed,public):(String,String,String)=db.query_row(
       "SELECT p.owner,m.sealed,a.public_key FROM members m JOIN projects p ON p.room=m.room
        JOIN accounts a ON p.owner=a.username WHERE m.room=? AND m.username=? AND m.access_hash IS NOT NULL",
       params![room,who],|r|Ok((r.get(0)?,r.get(1)?,r.get(2)?)))
        .optional()?.context("You do not have access to this project.")?;
    let mut query = db.prepare(
        "SELECT m.username,m.access_hash IS NULL,coalesce(o.reviewer,0),
         CASE WHEN t.target=?2 THEN a.public_key ELSE NULL END FROM members m
         LEFT JOIN member_options o ON o.room=m.room AND o.username=m.username
         JOIN accounts a ON m.username=a.username LEFT JOIN owner_offers t ON t.room=m.room
         WHERE m.room=?1 ORDER BY m.username",
    )?;
    let members = query
        .query_map(params![room, who], |r| {
            Ok(
                json!({"username":r.get::<_,String>(0)?,"pending":r.get::<_,bool>(1)?,
                "reviewer":r.get::<_,bool>(2)?,"public":r.get::<_,Option<String>>(3)?}),
            )
        })?
        .collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(json!({"id":room,"owner":owner,"sealed":sealed,"public":public,"members":members}))
}

fn dispatch(db: &Connection, v: &Value) -> Result<Value> {
    ensure!(
        v["type"] == "directory" && v["version"] == 2,
        "A newer version of Coset is required."
    );
    let who = username(field(v, "username")?)?;
    let who = who.as_str();
    let op = field(v, "op")?;
    if op == "activate" {
        return claim(db, v, who, &account(v)?);
    }
    if matches!(
        op,
        "devices"
            | "recoveryDevices"
            | "deviceOperation"
            | "checkSetup"
            | "enableDevices"
            | "enrollDevice"
            | "removeDevice"
    ) {
        return devices::manage(db, who, op, v);
    }
    let public = devices::authenticate(db, who, v)?;
    match op {
        "list" => {
            let mut answer = list(db, who)?;
            if let Some(device) = v["device"].as_str() {
                let temporary: bool = db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM temporary_devices WHERE username=? AND device=?)",
                    params![who, device],
                    |r| r.get(0),
                )?;
                if temporary {
                    answer["temporary"] = json!(true);
                }
            }
            return Ok(answer);
        }
        "identity" => return Ok(json!({"username":who,"public":public})),
        _ => {}
    }
    let room = room_id(field(v, "room")?)?;
    match op {
        "publish" | "create" => {
            create(db, v, who, room)?;
            devices::grant(db, who, v, room)?;
        }
        "open" => {
            let result = open(db, who, room)?;
            if v.get("ticket").is_some() {
                devices::grant(db, who, v, room)?;
            }
            return Ok(result);
        }
        "accept" => {
            if reviewer(db, room, who)? {
                ensure!(
                    v["reviewClient"] == true,
                    "Update Coset to join as a reviewer."
                );
                db.execute("INSERT OR IGNORE INTO review_rooms VALUES(?)", [room])?;
            }
            let access = membership_ticket(v, room, who)?;
            ensure!(db.execute("UPDATE members SET access_hash=? WHERE room=? AND username=? AND (access_hash IS NULL OR access_hash=?)",
                params![access,room,who,access])?==1,"Invitation no longer available.");
            devices::grant(db, who, v, room)?;
        }
        "decline" => {
            ensure!(
                db.execute(
                    "DELETE FROM members WHERE room=? AND username=? AND access_hash IS NULL",
                    params![room, who]
                )? == 1,
                "Invitation no longer available."
            );
        }
        "archive" | "leave" | "renameProject" | "offerOwnership" | "cancelOwnership"
        | "acceptOwnership" | "deleteProject" => {
            projects::manage(db, who, room, op, v)?;
        }
        "lookup" | "invite" | "inviteReviewer" | "remove" => {
            owner(db, who, room)?;
            let target = username(field(v, "target")?)?;
            ensure!(target != who, "You already own this project.");
            if op == "remove" {
                ensure!(
                    db.execute(
                        "DELETE FROM members WHERE room=? AND username=?",
                        params![room, target]
                    )? == 1,
                    "That person is no longer on the project."
                );
            } else {
                projects::require_ready(db, room)?;
                let key: String = db
                    .query_row(
                        "SELECT public_key FROM accounts WHERE username=?",
                        [&target],
                        |r| r.get(0),
                    )
                    .optional()?
                    .context("No account with that username. They need to activate Coset first.")?;
                if op == "lookup" {
                    return Ok(json!({"username":target,"public":key}));
                }
                ensure!(
                    fixed(v, "public", 32)? == key,
                    "The account changed. Look up the username again."
                );
                let sealed = fixed(v, "sealed", 80)?;
                ensure!(
                    db.execute(
                        "INSERT OR IGNORE INTO members VALUES(?,?,?,NULL,unixepoch())",
                        params![room, target, sealed]
                    )? == 1,
                    "This person already has access or a pending invitation."
                );
                projects::invitation(db, v, room, &target)?;
            }
            return open(db, who, room);
        }
        _ => bail!("Unknown account operation."),
    }
    list(db, who)
}

pub fn handle(db: &mut Connection, v: &Value) -> Result<Value> {
    if passwords::handles(v["op"].as_str().unwrap_or_default()) {
        return passwords::handle(db, v);
    }
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let result = dispatch(&tx, v)?;
    tx.commit()?;
    Ok(result)
}

pub fn permitted(db: &Connection, room: &str, m: &Member) -> Result<bool> {
    if room_id(room).is_err()
        || username(&m.username).ok().as_ref() != Some(&m.username)
        || m.ticket.len() != 43
    {
        return Ok(false);
    }
    let auth = access(room, &m.username, &m.ticket);
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM members m WHERE m.room=?1 AND m.username=?2
        AND NOT EXISTS(SELECT 1 FROM account_holds WHERE username=?2)
        AND ((?4 IS NULL AND m.access_hash=?3 AND NOT EXISTS(SELECT 1 FROM device_accounts WHERE username=?2))
          OR (m.access_hash=?5 AND EXISTS(SELECT 1 FROM device_grants g JOIN devices d USING(username,device)
              WHERE g.room=?1 AND g.username=?2 AND g.access_hash=?3 AND g.device=?4 AND d.removed IS NULL))))",
        params![room, m.username, auth, m.device,devices::MEMBER],
        |r| r.get(0),
    )?)
}

#[cfg(test)]
mod tests {
    use super::*;
    use coset_core::encode;

    fn registration(key: &str, who: &str) -> Value {
        json!({"op":"activate","type":"directory","version":2,"username":who,"key":key,
               "public":encode(&random::<32>()),"token":encode(&random::<32>())})
    }
    #[test]
    fn registration_deadline_and_legacy_keys() -> Result<()> {
        let mut c = Connection::open_in_memory()?;
        initialize(&c)?;
        let key = issue(&c, 1)?;
        c.execute("UPDATE activation_expiry SET expires=unixepoch()-1", [])?;
        assert!(handle(&mut c, &registration(&key, "expired")).is_err());
        assert!(issue(&c, 0).is_err());
        assert!(issue(&c, 721).is_err());
        let next = issue(&c, 3)?;
        let remaining: i64 = c.query_row("SELECT count(*) FROM activations", [], |r| r.get(0))?;
        assert_eq!(remaining, 1);
        handle(&mut c, &registration(&next, "francis"))?;
        let count: i64 = c.query_row("SELECT count(*) FROM activation_expiry", [], |r| r.get(0))?;
        assert_eq!(count, 0);
        // A previously issued key has no expiry record.
        c.execute("INSERT INTO activations VALUES(?)", [activation_hash(&key)])?;
        handle(&mut c, &registration(&key, "earlier"))?;
        assert!(handle(&mut c, &registration(&key, "again")).is_err());
        Ok(())
    }

    #[test]
    fn normalization_and_transactional_consumption() -> Result<()> {
        for name in [
            "",
            "aa",
            "3cats",
            "@@test",
            "user-name",
            "two words",
            "bøb",
            "@",
            "admin\nuser",
            "first_name_is_over_24_chars",
        ] {
            assert!(username(name).is_err(), "{name:?}");
        }
        assert_eq!(username(" @MaTH_1 ")?, "math_1");
        let mut c = Connection::open_in_memory()?;
        initialize(&c)?;
        let count = |db: &Connection| {
            db.query_row("SELECT count(*) FROM activations", [], |row| {
                row.get::<_, i64>(0)
            })
        };
        let key = new_key(&c)?;
        let mut claim = registration(&key.to_ascii_lowercase(), "@Ada");
        assert_eq!(count(&c)?, 1);
        assert_eq!(handle(&mut c, &claim)?["username"], "ada");
        assert_eq!(count(&c)?, 0);
        assert!(handle(&mut c, &claim).is_err());
        assert!(handle(&mut c, &registration(&key, "bob")).is_err());
        let again = new_key(&c)?;
        assert!(handle(&mut c, &registration(&again, "ADA")).is_err());
        assert_eq!(count(&c)?, 1);
        assert!(handle(&mut c, &registration(&again, "bob")).is_ok());
        assert_eq!(count(&c)?, 0);
        claim["op"] = json!("issue");
        assert!(handle(&mut c, &claim).is_err());
        Ok(())
    }
    #[test]
    fn registration_is_atomic_across_two_writers() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let path = dir.path().join("directory.sqlite");
        let c = Connection::open(&path)?;
        initialize(&c)?;
        let key = new_key(&c)?;
        let barrier = std::sync::Arc::new(std::sync::Barrier::new(2));
        let jobs = ["ada", "bob"].map(|name| {
            let path = path.clone();
            let barrier = barrier.clone();
            let claim = registration(&key, name);
            std::thread::spawn(move || {
                let mut db = Connection::open(path).unwrap();
                barrier.wait();
                handle(&mut db, &claim).is_ok()
            })
        });
        let winners: usize = jobs.into_iter().map(|j| j.join().unwrap() as usize).sum();
        assert_eq!(winners, 1);
        assert_eq!(
            c.query_row("SELECT count(*) FROM activations", [], |row| row
                .get::<_, usize>(0))?,
            0
        );
        assert_eq!(
            c.query_row("SELECT count(*) FROM accounts", [], |row| row
                .get::<_, usize>(0))?,
            1
        );
        Ok(())
    }
}
