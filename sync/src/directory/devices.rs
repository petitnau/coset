//! A device can read the directory and obtain its own folder grants. Only
//! the recovery credential can manage a legacy device kit. Password accounts
//! have their own enrollment flow and cannot authenticate with a legacy kit.
//! The existing account seed is always needed to open the actual documents.
use super::{account, field, fixed, room_id, username};
use crate::wire::Member;
use anyhow::{bail, ensure, Context, Result};
use coset_core::digest;
use rusqlite::{params, Connection, OpenFlags, OptionalExtension, TransactionBehavior};
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::path::Path;
use std::time::Duration;

// Neither of these markers can be accepted by a pre-device relay as a verifier.
pub(super) const MEMBER: &str = "!device";
const REMOVED: &str = "Access removed. Your files and unsent changes stay on this computer.";
const VERIFY: &str = "This account could not be verified.";

pub(super) fn initialize(db: &Connection) -> Result<()> {
    db.execute_batch("
        CREATE TABLE IF NOT EXISTS account_holds(
            username TEXT PRIMARY KEY REFERENCES accounts(username));
        CREATE TABLE IF NOT EXISTS device_approvals(
            username TEXT PRIMARY KEY REFERENCES accounts(username), code TEXT NOT NULL, expires INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS device_accounts(
            username TEXT PRIMARY KEY REFERENCES accounts(username), recovery_hash TEXT NOT NULL UNIQUE);
        CREATE TABLE IF NOT EXISTS devices(
            username TEXT NOT NULL REFERENCES device_accounts(username), device TEXT NOT NULL,
            login_hash TEXT NOT NULL UNIQUE, name TEXT NOT NULL, platform TEXT NOT NULL,
            joined INTEGER NOT NULL, seen INTEGER NOT NULL, removed INTEGER,
            PRIMARY KEY(username,device));
        CREATE TABLE IF NOT EXISTS device_grants(
            username TEXT NOT NULL, device TEXT NOT NULL, room TEXT NOT NULL, access_hash TEXT NOT NULL,
            PRIMARY KEY(username,device,room), UNIQUE(room,username,access_hash),
            FOREIGN KEY(username,device) REFERENCES devices(username,device),
            FOREIGN KEY(room,username) REFERENCES members(room,username) ON DELETE CASCADE);
        CREATE TABLE IF NOT EXISTS device_operations(
            username TEXT NOT NULL REFERENCES device_accounts(username), operation TEXT NOT NULL,
            request_hash TEXT NOT NULL, device TEXT, target TEXT, created INTEGER NOT NULL,
            PRIMARY KEY(username,operation));
    ")?;
    Ok(())
}

fn administration(path: &Path) -> Result<Connection> {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_WRITE)?;
    db.busy_timeout(Duration::from_secs(8))?;
    db.execute_batch("PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON;")?;
    Ok(db)
}

pub fn approve_on_server(path: &Path, who: &str, code: &str) -> Result<()> {
    let who = username(who)?;
    let code = room_id(code.trim()).context("Copy the full setup code from this computer.")?;
    let mut db = administration(path)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    available(&tx, &who)?;
    ensure!(
        tx.execute(
            "INSERT OR REPLACE INTO device_approvals(username,code,expires)
            SELECT username,?,unixepoch()+1800 FROM accounts a WHERE username=?
            AND NOT EXISTS(SELECT 1 FROM device_accounts WHERE username=a.username)",
            params![code, who]
        )? == 1,
        "Check the username and whether devices have already been set up."
    );
    tx.commit()?;
    Ok(())
}

pub fn suspend_on_server(path: &Path, who: &str) -> Result<()> {
    let who = username(who)?;
    let mut db = administration(path)?;
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    ensure!(
        tx.execute(
            "INSERT OR REPLACE INTO account_holds SELECT username FROM accounts WHERE username=?",
            [&who]
        )? == 1,
        "Unknown username."
    );
    tx.execute("DELETE FROM device_approvals WHERE username=?", [&who])?;
    tx.commit()?;
    Ok(())
}

pub(super) fn available(db: &Connection, who: &str) -> Result<()> {
    ensure!(
        !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM account_holds WHERE username=?)",
            [who],
            |r| r.get::<_, bool>(0)
        )?,
        "Account suspended. Contact the operator of Coset."
    );
    Ok(())
}

fn credential(token: &str) -> String {
    digest(format!("device-login:{token}").as_bytes())
}
fn recovery(v: &Value) -> Result<String> {
    Ok(digest(
        format!("recovery:{}", fixed(v, "authority", 32)?).as_bytes(),
    ))
}
fn public_id(value: &str) -> String {
    use std::fmt::Write;
    let mut id = String::with_capacity(64);
    for byte in Sha256::digest(value.as_bytes()) {
        write!(&mut id, "{byte:02x}").expect("writing to a string");
    }
    id
}
pub(super) fn identifier(token: &str) -> String {
    public_id(&format!("Coset/device/v1/{token}"))
}
fn setup_code(who: &str, v: &Value) -> Result<String> {
    let login = fixed(v, "login", 32)?;
    let authority = fixed(v, "authority", 32)?;
    ensure!(
        login != authority && v["token"] != login && v["token"] != authority,
        "Use independent credentials."
    );
    Ok(public_id(&format!(
        "Coset/setup/v1/{who}/{login}/{authority}"
    )))
}

fn verify_kit(db: &Connection, who: &str, v: &Value) -> Result<()> {
    ensure!(
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM device_accounts d JOIN accounts a USING(username)
         WHERE d.username=? AND d.recovery_hash=? AND a.public_key=?)",
            params![who, recovery(v)?, fixed(v, "public", 32)?],
            |r| r.get::<_, bool>(0)
        )?,
        "This recovery file isn’t active for this account."
    );
    Ok(())
}

pub(crate) fn touch(db: &Connection, who: &str, device: &str) -> Result<()> {
    db.execute(
        "UPDATE devices SET seen=unixepoch() WHERE username=? AND device=? AND removed IS NULL
        AND seen<unixepoch()-59",
        params![who, device],
    )?;
    Ok(())
}

/// For ordinary operations a verified login is always required. A device
/// label, a project grant and the public device ID never count as a login.
pub(super) fn authenticate(db: &Connection, who: &str, v: &Value) -> Result<String> {
    available(db, who)?;
    let (public, protected): (String, bool) = db
        .query_row(
            "SELECT public_key,EXISTS(SELECT 1 FROM device_accounts WHERE username=a.username)
         FROM accounts a WHERE username=?",
            [who],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .context(VERIFY)?;
    if protected {
        let token = fixed(v, "token", 32)?;
        let device = identifier(token);
        ensure!(
            v["device"] == device
                && db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM devices
            WHERE username=? AND device=? AND login_hash=? AND removed IS NULL)",
                    params![who, device, credential(token)],
                    |r| r.get::<_, bool>(0)
                )?,
            "{REMOVED}"
        );
        touch(db, who, &device)?;
    } else {
        ensure!(
            v.get("device").is_none()
                && db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM accounts WHERE username=? AND verifier=?)",
                    params![who, account(v)?],
                    |r| r.get::<_, bool>(0)
                )?,
            "{VERIFY}"
        );
    }
    Ok(public)
}

pub(super) fn grant(db: &Connection, who: &str, v: &Value, room: &str) -> Result<()> {
    if let Some(device) = v["device"].as_str() {
        let hash = super::ticket(v, room, who)?;
        // A second open may repeat a grant, never rotate one for a
        // different installation or reactivate a revoked device.
        ensure!(db.execute("INSERT INTO device_grants(username,device,room,access_hash)
            SELECT ?,?,?,? WHERE EXISTS(SELECT 1 FROM members WHERE username=? AND room=? AND access_hash=?)
            ON CONFLICT(username,device,room) DO UPDATE SET access_hash=excluded.access_hash
            WHERE device_grants.access_hash=excluded.access_hash",
            params![who,device,room,hash,who,room,MEMBER])? == 1, "This folder grant has changed.");
    }
    Ok(())
}

pub(crate) fn removed(db: &Connection, m: &Member) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM account_holds WHERE username=?1) OR
        (EXISTS(SELECT 1 FROM device_accounts WHERE username=?1) AND
         NOT EXISTS(SELECT 1 FROM devices WHERE username=?1 AND device=?2 AND removed IS NULL))",
        params![m.username, m.device],
        |r| r.get(0),
    )?)
}

fn roster(db: &Connection, who: &str) -> Result<Value> {
    let (public, protected): (String, bool) = db.query_row(
        "SELECT public_key,EXISTS(SELECT 1 FROM device_accounts WHERE username=a.username)
         FROM accounts a WHERE username=?",
        [who],
        |r| Ok((r.get(0)?, r.get(1)?)),
    )?;
    let mut query = db.prepare(
        "SELECT device,name,platform,joined,seen FROM devices
        WHERE username=? AND removed IS NULL ORDER BY seen DESC,device",
    )?;
    let devices = query.query_map([who], |r|Ok(json!({
        "id":r.get::<_,String>(0)?,"name":r.get::<_,String>(1)?,"platform":r.get::<_,String>(2)?,
        "joined":r.get::<_,i64>(3)?, "seen":r.get::<_,i64>(4)?
    })))?.collect::<rusqlite::Result<Vec<_>>>()?;
    Ok(json!({"username":who,"public":public,"protected":protected,"devices":devices}))
}

fn approval(db: &Connection, who: &str, v: &Value) -> Result<()> {
    ensure!(
        v.get("device").is_none() && v["public"] == authenticate(db, who, v)?,
        "{VERIFY}"
    );
    ensure!(db.query_row("SELECT EXISTS(SELECT 1 FROM device_approvals WHERE username=?
        AND code=? AND expires>unixepoch())",params![who,setup_code(who,v)?], |r|r.get::<_,bool>(0))?,
        "This setup request hasn’t been approved or has expired. Ask the Coset operator to approve this code.");
    Ok(())
}

fn label(v: &Value) -> Result<(&str, &str)> {
    let name = field(v, "name")?.trim();
    let platform = field(v, "platform")?;
    ensure!(
        !name.is_empty()
            && name.chars().count() <= 48
            && !name
                .chars()
                .any(|c| c.is_control()
                    || matches!(c,'\u{202a}'..='\u{202e}'|'\u{2066}'..='\u{2069}')),
        "Choose a name of 1–48 characters."
    );
    ensure!(
        matches!(platform, "macOS" | "Linux" | "Windows"),
        "Check the platform."
    );
    Ok((name, platform))
}

pub(super) fn enroll(db: &Connection, who: &str, v: &Value) -> Result<String> {
    let (name, platform) = label(v)?;
    let login = fixed(v, "login", 32)?;
    let new_id = identifier(login);
    ensure!(
        !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM devices WHERE username=? AND device=?)",
            params![who, new_id],
            |r| r.get::<_, bool>(0)
        )?,
        "This computer already has an enrollment record. Use a fresh credential."
    );
    db.execute(
        "INSERT INTO devices VALUES(?,?,?,?,?,unixepoch(),unixepoch(),NULL)",
        params![who, new_id, credential(login), name, platform],
    )?;
    Ok(new_id)
}

pub(super) fn revoke(db: &Connection, who: &str, target: &str) -> Result<()> {
    db.execute(
        "UPDATE devices SET removed=unixepoch() WHERE username=? AND device=? AND removed IS NULL",
        params![who, target],
    )?;
    db.execute(
        "DELETE FROM device_grants WHERE username=? AND device=?",
        params![who, target],
    )?;
    Ok(())
}

pub(super) fn manage(db: &Connection, who: &str, op: &str, v: &Value) -> Result<Value> {
    available(db, who)?;
    match op {
        "devices" => {
            authenticate(db, who, v)?;
            return roster(db, who);
        }
        "recoveryDevices" => {
            verify_kit(db, who, v)?;
            return roster(db, who);
        }
        "checkSetup" => {
            approval(db, who, v)?;
            return roster(db, who);
        }
        "deviceOperation" => {
            authenticate(db, who, v)?;
            let id = room_id(field(v, "operation")?)?;
            let result: Option<(Option<String>, Option<String>)> = db
                .query_row(
                    "SELECT device,target FROM device_operations WHERE username=? AND operation=?",
                    params![who, id],
                    |r| Ok((r.get(0)?, r.get(1)?)),
                )
                .optional()?;
            return Ok(json!({"operation":id,"confirmed":result.is_some(),
                "device":result.as_ref().and_then(|r| r.0.as_ref()), "target":result.as_ref().and_then(|r| r.1.as_ref())}));
        }
        "enableDevices" | "enrollDevice" | "removeDevice" => {}
        _ => bail!("Unknown device operation."),
    }
    let id = room_id(field(v, "operation")?)?;
    // The fingerprint covers the whole request, including credentials.
    // Replaying the same request only reads its receipt. A different
    // request can never inherit a partly completed replacement.
    let fingerprint = digest(&serde_json::to_vec(v)?);
    let prior: Option<String> = db
        .query_row(
            "SELECT request_hash FROM device_operations WHERE username=? AND operation=?",
            params![who, id],
            |r| r.get(0),
        )
        .optional()?;
    if let Some(prior) = prior {
        ensure!(prior == fingerprint, "This operation was already used.");
        verify_kit(db, who, v)?;
        return receipt(db, who, id);
    }
    let migration = op == "enableDevices";
    if migration {
        approval(db, who, v)?;
        ensure!(
            v.get("target").is_none(),
            "Cannot replace a device during setup."
        );
        db.execute(
            "INSERT INTO device_accounts VALUES(?,?)",
            params![who, recovery(v)?],
        )?;
        db.execute("DELETE FROM device_approvals WHERE username=?", [who])?;
        db.execute(
            "UPDATE accounts SET verifier='!device/'||username WHERE username=?",
            [who],
        )?;
        db.execute(
            "UPDATE members SET access_hash=? WHERE username=? AND access_hash IS NOT NULL",
            params![MEMBER, who],
        )?;
    } else {
        verify_kit(db, who, v)?;
    }
    let target = if v.get("target").is_some() {
        // A second trusted computer may have removed the same device
        // between choosing it and submitting the recovery request. The
        // tombstone is authoritative. Check it *before* inserting the new
        // login, so an unknown target can never name the new computer.
        let target = room_id(field(v, "target")?)?;
        ensure!(
            db.query_row(
                "SELECT EXISTS(SELECT 1 FROM devices WHERE username=? AND device=?)",
                params![who, target],
                |r| r.get::<_, bool>(0)
            )?,
            "This computer isn’t in your device list. Check the selected computer."
        );
        Some(target)
    } else {
        None
    };
    let mut device = None;
    if op != "removeDevice" {
        ensure!(v["authority"] != v["login"], "Use independent credentials.");
        let new_id = enroll(db, who, v)?;
        device = Some(new_id);
    } else {
        authenticate(db, who, v)?;
        ensure!(
            target.is_some() && target != v["device"].as_str(),
            "Choose another computer to remove."
        );
    }
    if let Some(target) = target {
        revoke(db, who, target)?;
    }
    let count: i64 = db.query_row(
        "SELECT count(*) FROM devices WHERE username=? AND removed IS NULL",
        [who],
        |r| r.get(0),
    )?;
    ensure!(
        (1..=64).contains(&count),
        "Keep between one and 64 active computers."
    );
    db.execute(
        "INSERT INTO device_operations VALUES(?,?,?,?,?,unixepoch())",
        params![who, id, fingerprint, device, target],
    )?;
    receipt(db, who, id)
}

fn receipt(db: &Connection, who: &str, id: &str) -> Result<Value> {
    let mut result = roster(db, who)?;
    result["operation"] = json!(id);
    Ok(result)
}
