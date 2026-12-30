//! Password accounts. Every login enrolls one independently revocable device.
//! The relay stores OPAQUE records and two opaque copies of the account key.
//! It never receives a password, recovery code, export key or account seed.
use super::{activation_hash, claim, devices, field, fixed, room_id, username};
use anyhow::{bail, ensure, Context, Result};
use coset_core::{
    decode, digest, encode,
    password::{identities, Suite},
    random,
};
use opaque_ke::{
    CredentialFinalization, CredentialRequest, RegistrationRequest, RegistrationUpload,
    ServerLogin, ServerLoginParameters, ServerRegistration, ServerSetup,
};
use rand_core::OsRng;
use rusqlite::{params, Connection, OptionalExtension, TransactionBehavior};
use serde_json::{json, Value};
use zeroize::Zeroizing;

const INVALID: &str = "Check your username and password.";
const RECOVERY: &str = "Check your username and recovery code.";
const CHANGED: &str = "Your sign-in request expired or the account changed. Please try again.";
const BUSY: &str = "Too many sign-in attempts. Wait a minute and try again.";
const SETUP: &str = "Password sign-in is unavailable. Contact the Coset administrator.";

pub(super) fn initialize(db: &Connection) -> Result<()> {
    // Handshakes and throttling are local to the live relay, never backed up.
    db.execute_batch("
        PRAGMA temp_store=MEMORY;
        CREATE TEMP TABLE IF NOT EXISTS password_attempts(
            id TEXT PRIMARY KEY, username TEXT NOT NULL, kind TEXT NOT NULL, expires INTEGER NOT NULL,
            credential TEXT NOT NULL, binding TEXT NOT NULL, state BLOB NOT NULL) WITHOUT ROWID;
        CREATE TEMP TABLE IF NOT EXISTS password_budget(
            username TEXT NOT NULL, kind TEXT NOT NULL, started INTEGER NOT NULL, attempts INTEGER NOT NULL,
            PRIMARY KEY(username,kind)) WITHOUT ROWID;
        CREATE TABLE IF NOT EXISTS password_setup(
            version INTEGER PRIMARY KEY CHECK(version=1), material BLOB NOT NULL);
        CREATE TABLE IF NOT EXISTS password_accounts(
            username TEXT PRIMARY KEY REFERENCES device_accounts(username),
            revision INTEGER NOT NULL CHECK(revision>=1), credential TEXT NOT NULL UNIQUE,
            record BLOB NOT NULL, wrapped TEXT NOT NULL, backup TEXT NOT NULL,
            recovery_hash TEXT NOT NULL UNIQUE, management_hash TEXT NOT NULL UNIQUE);
        CREATE TABLE IF NOT EXISTS temporary_devices(
            username TEXT NOT NULL REFERENCES password_accounts(username), device TEXT NOT NULL,
            PRIMARY KEY(username,device), FOREIGN KEY(username,device) REFERENCES devices(username,device));
    ")?;
    if !db.query_row("SELECT EXISTS(SELECT 1 FROM password_setup)", [], |r| {
        r.get::<_, bool>(0)
    })? {
        // Never silently generate replacement material for existing accounts.
        ensure!(
            !db.query_row("SELECT EXISTS(SELECT 1 FROM password_accounts)", [], |r| {
                r.get::<_, bool>(0)
            })?,
            "{SETUP}"
        );
        let bytes = Zeroizing::new(ServerSetup::<Suite>::new(&mut OsRng).serialize());
        db.execute(
            "INSERT OR IGNORE INTO password_setup VALUES(1,?)",
            [bytes.as_slice()],
        )?;
    }
    setup(db)?;
    expire_sessions(db)?;
    Ok(())
}

fn setup(db: &Connection) -> Result<ServerSetup<Suite>> {
    let material = Zeroizing::new(db.query_row(
        "SELECT material FROM password_setup WHERE version=1",
        [],
        |r| r.get::<_, Vec<u8>>(0),
    )?);
    ServerSetup::deserialize(&material).ok().context(SETUP)
}

// Quitting an unremembered session discards the only device credential.
// Retire its abandoned entry as well, even after a crash or network outage.
pub(crate) fn expire_sessions(db: &Connection) -> Result<bool> {
    let tx = db.unchecked_transaction()?;
    prune_attempts(&tx)?;
    let count = tx.execute(
        "UPDATE devices SET removed=unixepoch() WHERE removed IS NULL AND seen<=unixepoch()-86400
         AND (username,device) IN (SELECT username,device FROM temporary_devices)",
        [],
    )?;
    if count != 0 {
        tx.execute(
            "DELETE FROM device_grants WHERE (username,device) IN
            (SELECT username,device FROM devices WHERE removed IS NOT NULL)",
            [],
        )?;
    }
    tx.execute(
        "DELETE FROM temporary_devices WHERE (username,device) IN
        (SELECT username,device FROM devices WHERE removed IS NOT NULL)",
        [],
    )?;
    tx.commit()?;
    Ok(count != 0)
}

pub(super) fn handles(op: &str) -> bool {
    matches!(
        op,
        "passwordStart"
            | "passwordFinish"
            | "loginStart"
            | "loginFinish"
            | "recoverAccount"
            | "passwordStatus"
            | "rememberDevice"
            | "signOut"
    )
}

// Limit attempts, including unknown names and invalid recovery proofs. Keep
// login, recovery and registration budgets separate. Admission and one-use
// challenge consumption survive rollback of an unsuccessful directory write.
fn prune_attempts(db: &Connection) -> Result<()> {
    db.execute(
        "DELETE FROM temp.password_attempts WHERE expires<=unixepoch()",
        [],
    )?;
    db.execute(
        "DELETE FROM temp.password_budget WHERE started<=unixepoch()-60",
        [],
    )?;
    Ok(())
}

fn limit(db: &Connection, who: &str, kind: &str) -> Result<()> {
    prune_attempts(db)?;
    let size: i64 = db.query_row("SELECT count(*) FROM temp.password_budget", [], |r| {
        r.get(0)
    })?;
    let open: i64 = db.query_row("SELECT count(*) FROM temp.password_attempts", [], |r| {
        r.get(0)
    })?;
    ensure!(size < 4096 && open < 1024, "{BUSY}");
    ensure!(
        db.execute(
            "INSERT INTO temp.password_budget VALUES(?,?,unixepoch(),1)
        ON CONFLICT(username,kind) DO UPDATE SET attempts=attempts+1 WHERE attempts<12",
            params![who, kind]
        )? == 1,
        "{BUSY}"
    );
    Ok(())
}

struct Attempt {
    credential: String,
    binding: String,
    state: Zeroizing<Vec<u8>>,
}

impl Attempt {
    fn save(&self, db: &Connection, who: &str, kind: &str, response: &[u8]) -> Result<Value> {
        let id = encode(&random::<32>());
        // A registration waits for the user to save a recovery code. A login
        // is completed immediately and holds ephemeral OPAQUE state.
        let seconds = if kind == "login" { 120 } else { 360 };
        db.execute(
            "INSERT INTO temp.password_attempts VALUES(?,?,?,unixepoch()+?, ?,?,?)",
            params![
                id,
                who,
                kind,
                seconds,
                self.credential,
                self.binding,
                self.state.as_slice()
            ],
        )?;
        Ok(json!({"attempt":id,"response":encode(response),"passwordVersion":1}))
    }
    fn take(db: &Connection, who: &str, kind: &str, v: &Value) -> Result<Self> {
        db.query_row(
            "DELETE FROM temp.password_attempts WHERE id=? AND username=? AND kind=?
            AND expires>unixepoch() RETURNING credential,binding,state",
            params![fixed(v, "attempt", 32)?, who, kind],
            |r| {
                Ok(Self {
                    credential: r.get(0)?,
                    binding: r.get(1)?,
                    state: Zeroizing::new(r.get(2)?),
                })
            },
        )
        .optional()?
        .context(CHANGED)
    }
}

fn message(v: &Value, key: &str) -> Result<Vec<u8>> {
    let data = field(v, key)?;
    ensure!(data.len() <= 1024, "Invalid sign-in request.");
    decode(data).ok().context("Invalid sign-in request.")
}

fn verifier(who: &str, purpose: &str, proof: &str) -> String {
    digest(format!("password/v1/{who}/{purpose}/{proof}").as_bytes())
}

fn trusted(db: &Connection, who: &str, v: &Value) -> Result<()> {
    devices::authenticate(db, who, v)?;
    ensure!(
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM password_accounts p
        WHERE username=? AND management_hash=? AND NOT EXISTS
        (SELECT 1 FROM temporary_devices t WHERE t.username=p.username AND t.device=?))",
            params![
                who,
                verifier(who, "manage", fixed(v, "management", 32)?),
                field(v, "device")?
            ],
            |r| r.get::<_, bool>(0)
        )?,
        "Use a remembered computer or your recovery code."
    );
    Ok(())
}

fn recover(db: &Connection, who: &str, v: &Value) -> Result<Value> {
    let proof = fixed(v, "recovery", 32)?;
    db.query_row("SELECT p.backup,a.public_key FROM password_accounts p JOIN accounts a USING(username)
        WHERE p.username=? AND p.recovery_hash=? AND NOT EXISTS(SELECT 1 FROM account_holds WHERE username=p.username)",
        params![who,verifier(who,"recover",proof)], |r| Ok(json!({
            "username":who,"public":r.get::<_,String>(1)?,"backup":r.get::<_,String>(0)?
        }))).optional()?.context(RECOVERY)
}

// Recheck authorization when committing, including the specific record being
// changed. Starting a new password never spends an invitation or signs out a device.
fn authority(db: &Connection, who: &str, v: &Value) -> Result<String> {
    match field(v, "intent")? {
        "create" => {
            let code = field(v, "key")?;
            ensure!(code.len() <= 128, "Check the activation key.");
            let tag = activation_hash(code);
            ensure!(
                db.query_row(
                    "SELECT EXISTS(SELECT 1 FROM activations a
                LEFT JOIN activation_expiry e USING(verifier) WHERE a.verifier=?
                AND (e.expires IS NULL OR e.expires>unixepoch()))",
                    [&tag],
                    |r| r.get::<_, bool>(0)
                )?,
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
            return Ok(tag);
        }
        "reset" => {
            recover(db, who, v)?;
        }
        "change" => {
            trusted(db, who, v)?;
        }
        _ => bail!("Unknown password request."),
    }
    let id: String = db
        .query_row(
            "SELECT credential FROM password_accounts WHERE username=?",
            [who],
            |r| r.get(0),
        )
        .optional()?
        .context(CHANGED)?;
    Ok(format!("{id}/{}", v["device"].as_str().unwrap_or_default()))
}

fn start_password(db: &Connection, who: &str, v: &Value) -> Result<Value> {
    let binding = authority(db, who, v)?;
    let credential = encode(&random::<32>());
    let request = RegistrationRequest::deserialize(&message(v, "request")?)
        .ok()
        .context(CHANGED)?;
    let result = ServerRegistration::<Suite>::start(&setup(db)?, request, credential.as_bytes())
        .ok()
        .context(CHANGED)?;
    let attempt = Attempt {
        credential,
        binding,
        state: Zeroizing::default(),
    };
    let mut reply = attempt.save(db, who, field(v, "intent")?, &result.message.serialize())?;
    reply["credential"] = json!(attempt.credential);
    Ok(reply)
}

fn enroll(db: &Connection, who: &str, v: &Value) -> Result<String> {
    let active: i64 = db.query_row(
        "SELECT count(*) FROM devices WHERE username=? AND removed IS NULL",
        [who],
        |r| r.get(0),
    )?;
    ensure!(
        active < 64,
        "Sign out an unused computer or use your recovery code to reset access."
    );
    let id = devices::enroll(db, who, v)?;
    db.execute(
        "INSERT INTO temporary_devices VALUES(?,?)",
        params![who, id],
    )?;
    Ok(id)
}

fn finish_password(db: &Connection, who: &str, v: &Value, pending: Attempt) -> Result<Value> {
    ensure!(pending.binding == authority(db, who, v)?, "{CHANGED}");
    let record = ServerRegistration::<Suite>::finish(
        RegistrationUpload::deserialize(&message(v, "proof")?)
            .ok()
            .context(CHANGED)?,
    )
    .serialize();
    let public = fixed(v, "public", 32)?;
    let wrapped = fixed(v, "wrapped", 84)?;
    let backup = fixed(v, "backup", 84)?;
    let recovery = verifier(who, "recover", fixed(v, "newRecovery", 32)?);
    let management = verifier(who, "manage", fixed(v, "management", 32)?);
    ensure!(
        wrapped != backup
            && v["newRecovery"] != v["recovery"]
            && v["newRecovery"] != v["management"],
        "Use a new recovery code."
    );
    let intent = field(v, "intent")?;
    if intent == "create" {
        claim(db, v, who, &format!("!device/{who}"))?;
        // Never accept a device-kit authority or a pre-device account token.
        db.execute(
            "INSERT INTO device_accounts VALUES(?,'!password/'||?)",
            params![who, who],
        )?;
        db.execute(
            "INSERT INTO password_accounts VALUES(?,1,?,?,?,?,?,?)",
            params![
                who,
                pending.credential,
                record.as_slice(),
                wrapped,
                backup,
                recovery,
                management
            ],
        )?;
    } else {
        ensure!(
            db.execute(
                "UPDATE password_accounts SET revision=revision+1,credential=?,record=?,
            wrapped=?,backup=?,recovery_hash=? WHERE username=? AND management_hash=?
            AND EXISTS(SELECT 1 FROM accounts WHERE username=? AND public_key=?)",
                params![
                    pending.credential,
                    record.as_slice(),
                    wrapped,
                    backup,
                    recovery,
                    who,
                    management,
                    who,
                    public
                ]
            )? == 1,
            "{CHANGED}"
        );
        let keep = if intent == "change" {
            field(v, "device")?
        } else {
            ""
        };
        db.execute("UPDATE devices SET removed=unixepoch() WHERE username=? AND device<>? AND removed IS NULL",
            params![who,keep])?;
        db.execute(
            "DELETE FROM device_grants WHERE username=? AND device<>?",
            params![who, keep],
        )?;
        db.execute("DELETE FROM temporary_devices WHERE username=?", [who])?;
    }
    let device = if intent == "change" {
        field(v, "device")?.to_owned()
    } else {
        enroll(db, who, v)?
    };
    Ok(json!({"username":who,"public":public,"device":device,"credential":pending.credential}))
}

fn login_parameters<'a>(who: &'a str, login: &'a str) -> ServerLoginParameters<'a, 'a> {
    ServerLoginParameters {
        identifiers: identities(who),
        context: Some(login.as_bytes()),
    }
}

fn start_login(db: &Connection, who: &str, v: &Value) -> Result<Value> {
    let login = fixed(v, "login", 32)?;
    let request = CredentialRequest::deserialize(&message(v, "request")?)
        .ok()
        .context(INVALID)?;
    let record: Option<(String, Vec<u8>)> = db
        .query_row(
            "SELECT credential,record FROM password_accounts p WHERE username=?
        AND NOT EXISTS(SELECT 1 FROM account_holds h WHERE h.username=p.username)",
            [who],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?;
    // Use opaque-ke's dummy record for unknown, suspended and legacy accounts.
    let (credential, file) = match record {
        Some((id, bytes)) => (
            id,
            Some(
                ServerRegistration::deserialize(&bytes)
                    .ok()
                    .context(SETUP)?,
            ),
        ),
        None => (format!("unknown/{who}"), None),
    };
    let result = ServerLogin::<Suite>::start(
        &mut OsRng,
        &setup(db)?,
        file,
        request,
        credential.as_bytes(),
        login_parameters(who, login),
    )
    .ok()
    .context(INVALID)?;
    Attempt {
        credential,
        binding: devices::identifier(login),
        state: Zeroizing::new(result.state.serialize().to_vec()),
    }
    .save(db, who, "login", &result.message.serialize())
}

fn finish_login(db: &Connection, who: &str, v: &Value, pending: Attempt) -> Result<Value> {
    let login = fixed(v, "login", 32)?;
    ensure!(pending.binding == devices::identifier(login), "{INVALID}");
    let proof = CredentialFinalization::deserialize(&message(v, "proof")?)
        .ok()
        .context(INVALID)?;
    ServerLogin::<Suite>::deserialize(&pending.state)
        .ok()
        .context(INVALID)?
        .finish(proof, login_parameters(who, login))
        .ok()
        .context(INVALID)?;
    devices::available(db, who)?;
    let (public, wrapped): (String, String) = db
        .query_row(
            "SELECT a.public_key,p.wrapped FROM password_accounts p JOIN accounts a USING(username)
         WHERE p.username=? AND p.credential=?",
            params![who, pending.credential],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .context(CHANGED)?;
    let device = enroll(db, who, v)?;
    Ok(json!({"username":who,"public":public,"wrapped":wrapped,"device":device}))
}

fn session(db: &Connection, who: &str, v: &Value) -> Result<Value> {
    let public = devices::authenticate(db, who, v)?;
    let device = field(v, "device")?;
    ensure!(
        db.query_row(
            "SELECT EXISTS(SELECT 1 FROM password_accounts WHERE username=?)",
            [who],
            |r| r.get::<_, bool>(0)
        )?,
        "This account doesn’t use a password."
    );
    if v["op"] == "passwordStatus" {
        return Ok(db.query_row(
            "SELECT credential,wrapped,EXISTS(SELECT 1 FROM temporary_devices t
            WHERE t.username=p.username AND t.device=?) FROM password_accounts p WHERE username=?",
            params![device, who],
            |r| {
                Ok(json!({
                    "username":who,"public":public,"device":device,
                    "credential":r.get::<_,String>(0)?,"wrapped":r.get::<_,String>(1)?,
                    "temporary":r.get::<_,bool>(2)?
                }))
            },
        )?);
    }
    if v["op"] == "rememberDevice" {
        // The client promotes a session only after a secure-store readback.
        ensure!(db.query_row("SELECT EXISTS(SELECT 1 FROM password_accounts WHERE username=? AND management_hash=?)",
            params![who, verifier(who,"manage",fixed(v,"management",32)?)], |r|r.get::<_,bool>(0))?, "{INVALID}");
        db.execute(
            "DELETE FROM temporary_devices WHERE username=? AND device=?",
            params![who, device],
        )?;
    } else {
        let target = room_id(field(v, "target")?)?;
        if target != device {
            trusted(db, who, v)?;
        }
        ensure!(
            db.query_row(
                "SELECT EXISTS(SELECT 1 FROM devices WHERE username=? AND device=?)",
                params![who, target],
                |r| r.get::<_, bool>(0)
            )?,
            "Check the selected computer."
        );
        devices::revoke(db, who, target)?;
        db.execute(
            "DELETE FROM temporary_devices WHERE username=? AND device=?",
            params![who, target],
        )?;
    }
    Ok(json!({"username":who,"public":public,"device":device,"target":v["target"]}))
}

pub(super) fn handle(db: &mut Connection, v: &Value) -> Result<Value> {
    ensure!(
        v["type"] == "directory" && v["version"] == 2 && v["passwordVersion"] == 1,
        "Update Coset to use password sign-in."
    );
    let who = username(field(v, "username")?)?;
    let who = who.as_str();
    let op = field(v, "op")?;
    match op {
        "passwordStart" | "loginStart" | "recoverAccount" => limit(db, who, op)?,
        _ => {}
    }
    // Consume finish attempts outside the transaction. An invalid finish
    // cannot be retried against the same OPAQUE state.
    let pending = match op {
        "passwordFinish" => {
            let intent = field(v, "intent")?;
            ensure!(matches!(intent, "create" | "reset" | "change"), "{CHANGED}");
            Some(Attempt::take(db, who, intent, v)?)
        }
        "loginFinish" => Some(Attempt::take(db, who, "login", v)?),
        _ => None,
    };
    let tx = db.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let result = match op {
        "passwordStart" => start_password(&tx, who, v),
        "passwordFinish" => finish_password(&tx, who, v, pending.context(CHANGED)?),
        "loginStart" => start_login(&tx, who, v),
        "loginFinish" => finish_login(&tx, who, v, pending.context(CHANGED)?),
        "recoverAccount" => recover(&tx, who, v),
        "passwordStatus" | "rememberDevice" | "signOut" => session(&tx, who, v),
        _ => bail!("Unknown password request."),
    }?;
    tx.commit()?;
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::directory;

    fn directory_db() -> Result<Connection> {
        let db = Connection::open_in_memory()?;
        directory::initialize(&db)?;
        Ok(db)
    }

    #[test]
    fn one_use_attempts_expiry_and_independent_budgets() -> Result<()> {
        let db = directory_db()?;
        let step = Attempt {
            credential: encode(&random::<32>()),
            binding: "test".into(),
            state: Zeroizing::new(vec![1, 2, 3]),
        };
        let request = step.save(&db, "euler", "login", b"test")?;
        assert!(Attempt::take(&db, "noether", "login", &request).is_err());
        assert!(Attempt::take(&db, "euler", "reset", &request).is_err());
        assert_eq!(
            Attempt::take(&db, "euler", "login", &request)?.credential,
            step.credential
        );
        assert!(Attempt::take(&db, "euler", "login", &request).is_err());
        let stale = step.save(&db, "euler", "login", b"test")?;
        db.execute(
            "UPDATE temp.password_attempts SET expires=unixepoch()-1",
            [],
        )?;
        assert!(Attempt::take(&db, "euler", "login", &stale).is_err());
        for _ in 0..12 {
            limit(&db, "euler", "loginStart")?;
        }
        assert!(limit(&db, "euler", "loginStart").is_err());
        limit(&db, "euler", "recoverAccount")?;
        limit(&db, "noether", "loginStart")?;
        db.execute("UPDATE temp.password_budget SET started=unixepoch()-60", [])?;
        assert!(!expire_sessions(&db)?);
        for table in ["password_attempts", "password_budget"] {
            assert_eq!(
                db.query_row(&format!("SELECT count(*) FROM temp.{table}"), [], |r| r
                    .get::<_, i64>(0))?,
                0
            );
        }
        limit(&db, "euler", "loginStart")
    }

    #[test]
    fn abandoned_session_expires_without_retiring_active_or_saved_computers() -> Result<()> {
        let db = directory_db()?;
        db.execute_batch("
            INSERT INTO accounts VALUES('ada','!device/ada','public',unixepoch());
            INSERT INTO device_accounts VALUES('ada','!password/ada');
            INSERT INTO password_accounts VALUES('ada',1,'receipt',X'01','wrap','backup','proof','management');
            INSERT INTO devices VALUES
                ('ada','old','a','Old','macOS',0,unixepoch()-86400,NULL),
                ('ada','open','b','Open','Linux',0,unixepoch(),NULL),
                ('ada','saved','c','Saved','Windows',0,unixepoch()-86401,NULL);
            INSERT INTO temporary_devices VALUES('ada','old'),('ada','open');
        ")?;
        assert!(expire_sessions(&db)?);
        assert!(!expire_sessions(&db)?);
        let removed = db.query_row(
            "SELECT group_concat(device) FROM devices WHERE removed IS NOT NULL",
            [],
            |r| r.get::<_, String>(0),
        )?;
        let active = db.query_row(
            "SELECT group_concat(device) FROM temporary_devices",
            [],
            |r| r.get::<_, String>(0),
        )?;
        assert_eq!((removed.as_str(), active.as_str()), ("old", "open"));
        db.execute("DELETE FROM password_setup", [])?;
        assert!(initialize(&db).is_err());
        assert!(
            !db.query_row("SELECT EXISTS(SELECT 1 FROM password_setup)", [], |r| r
                .get::<_, bool>(0))?
        );
        Ok(())
    }
}
