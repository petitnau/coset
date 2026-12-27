//! Project operations are atomic with directory changes, ticket revocation
//! and role checks. The relay never receives a project key in plaintext.
use super::*;

pub(super) fn initialize(db: &Connection) -> Result<()> {
    db.execute_batch("CREATE TABLE IF NOT EXISTS member_options(
        room TEXT NOT NULL,username TEXT NOT NULL,archived INTEGER NOT NULL DEFAULT 0,
        reviewer INTEGER NOT NULL DEFAULT 0,
        PRIMARY KEY(room,username),
        FOREIGN KEY(room,username) REFERENCES members(room,username) ON DELETE CASCADE);
        CREATE TABLE IF NOT EXISTS owner_offers(
        room TEXT PRIMARY KEY, target TEXT NOT NULL, leave_after INTEGER NOT NULL, offer TEXT NOT NULL,
        FOREIGN KEY(room,target) REFERENCES members(room,username) ON DELETE CASCADE);
        CREATE TABLE IF NOT EXISTS initial_upload(
        room TEXT PRIMARY KEY REFERENCES projects(room) ON DELETE CASCADE, expected INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS project_usage(
        room TEXT PRIMARY KEY REFERENCES projects(room) ON DELETE CASCADE, bytes INTEGER NOT NULL, entries INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS review_rooms(
        room TEXT PRIMARY KEY REFERENCES projects(room) ON DELETE CASCADE);")?;
    Ok(())
}

pub(crate) fn reviewer(db: &Connection, room: &str, user: &str) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM member_options WHERE room=? AND username=? AND reviewer=1)",
        params![room, user],
        |r| r.get(0),
    )?)
}
pub(crate) fn needs_review_client(db: &Connection, room: &str) -> Result<bool> {
    Ok(db.query_row(
        "SELECT EXISTS(SELECT 1 FROM review_rooms WHERE room=?)",
        [room],
        |r| r.get(0),
    )?)
}
pub(super) fn require_ready(db: &Connection, room: &str) -> Result<()> {
    ensure!(
        !db.query_row(
            "SELECT EXISTS(SELECT 1 FROM initial_upload WHERE room=?)",
            [room],
            |r| r.get::<_, bool>(0)
        )?,
        "Wait for the first upload to finish."
    );
    Ok(())
}
pub(super) fn invitation(db: &Connection, v: &Value, room: &str, target: &str) -> Result<()> {
    let count: i64 = db.query_row("SELECT count(*) FROM members WHERE room=?", [room], |r| {
        r.get(0)
    })?;
    ensure!(
        count <= 128,
        "A project can have up to 128 members and invitations."
    );
    match (v["op"].as_str(), v.get("role")) {
        (Some("invite"), None) => {} // 0.9 editor
        (Some("invite"), Some(role)) if role == "editor" => {}
        (Some("inviteReviewer"), Some(role)) if role == "reviewer" => {
            db.execute(
                "INSERT INTO member_options(room,username,reviewer) VALUES(?,?,1)",
                params![room, target],
            )?;
        }
        _ => bail!("Choose Editor or Reviewer."),
    }
    Ok(())
}

fn is_member(db: &Connection, who: &str, room: &str) -> Result<()> {
    ensure!(db.query_row("SELECT EXISTS(SELECT 1 FROM members WHERE username=? AND room=? AND access_hash IS NOT NULL)",params![who,room],|r|r.get::<_,bool>(0))?,
        "You no longer have access to this project.");
    Ok(())
}

fn accept_owner(db: &Connection, who: &str, room: &str, v: &Value) -> Result<()> {
    let (previous, leave): (String, bool) = db
        .query_row(
            "SELECT p.owner,o.leave_after FROM owner_offers o JOIN projects p USING(room)
        WHERE o.room=? AND o.target=? AND o.offer=?",
            params![room, who, field(v, "offer")?],
            |r| Ok((r.get(0)?, r.get(1)?)),
        )
        .optional()?
        .context("The transfer was cancelled or replaced.")?;
    ensure!(
        previous == field(v, "owner")? && !reviewer(db, room, who)?,
        "The owner changed. Refresh People."
    );
    let seals = v["members"]
        .as_array()
        .context("Refresh the member list.")?;
    let count: i64 = db.query_row("SELECT count(*) FROM members WHERE room=?", [room], |r| {
        r.get(0)
    })?;
    ensure!(
        seals.len() as i64 == count,
        "Membership changed. Refresh People."
    );
    let mut seen = std::collections::BTreeSet::new();
    for row in seals {
        let user = username(field(row, "username")?)?;
        ensure!(
            seen.insert(user.clone())
                && db.execute(
                    "UPDATE members SET sealed=?1 WHERE room=?2 AND username=?3
             AND EXISTS (SELECT 1 FROM accounts WHERE username=?3 AND public_key=?4)",
                    params![
                        fixed(row, "sealed", 80)?,
                        room,
                        user,
                        fixed(row, "public", 32)?
                    ]
                )? == 1,
            "Membership changed. Refresh People."
        );
    }
    // All envelopes are now authenticated by the incoming owner. This also
    // keeps pending invitations readable by clients predating transfers.
    db.execute(
        "UPDATE projects SET owner=?,updated=unixepoch() WHERE room=?",
        params![who, room],
    )?;
    db.execute("DELETE FROM owner_offers WHERE room=?", [room])?;
    if leave {
        db.execute(
            "DELETE FROM members WHERE room=? AND username=?",
            params![room, previous],
        )?;
    }
    Ok(())
}

pub(super) fn manage(db: &Connection, who: &str, room: &str, op: &str, v: &Value) -> Result<()> {
    is_member(db, who, room)?;
    match op {
        "archive" => {
            let archived = v["archived"]
                .as_bool()
                .context("Choose Archive or Restore.")?;
            db.execute(
                "INSERT INTO member_options(room,username,archived) VALUES(?,?,?)
                ON CONFLICT(room,username) DO UPDATE SET archived=excluded.archived",
                params![room, who, archived],
            )?;
        }
        "renameProject" => {
            owner(db, who, room)?;
            db.execute(
                "UPDATE projects SET name=?,updated=unixepoch() WHERE room=?",
                params![project_name(v)?, room],
            )?;
        }
        "leave" => {
            ensure!(
                db.execute(
                    "DELETE FROM members WHERE room=?1 AND username=?2 AND
                EXISTS(SELECT 1 FROM projects WHERE room=?1 AND owner<>?2)",
                    params![room, who]
                )? == 1,
                "Transfer ownership before leaving the project."
            );
        }
        "deleteProject" => {
            owner(db, who, room)?;
            ensure!(
                field(v, "confirmRoom")? == room,
                "Confirm which shared project to delete."
            );
            ensure!(!db.query_row("SELECT EXISTS(SELECT 1 FROM members WHERE room=? AND username<>? AND access_hash IS NOT NULL)",params![room,who],|r|r.get::<_,bool>(0))?,
                "Another member has joined. Transfer ownership before leaving.");
            db.execute(
                "DELETE FROM frame_info WHERE seq IN (SELECT seq FROM frames WHERE room=?)",
                [room],
            )?;
            db.execute("DELETE FROM frames WHERE room=?", [room])?;
            db.execute("DELETE FROM members WHERE room=?", [room])?;
            db.execute("DELETE FROM projects WHERE room=?", [room])?;
            db.execute("DELETE FROM rooms WHERE room=?", [room])?;
        }
        "offerOwnership" => {
            owner(db, who, room)?;
            require_ready(db, room)?;
            let target = username(field(v, "target")?)?;
            let leave = v["leave"]
                .as_bool()
                .context("Choose whether to stay on this project.")?;
            ensure!(
                target != who && !reviewer(db, room, &target)?,
                "Choose another editor who has joined the project."
            );
            is_member(db, &target, room)?;
            db.execute(
                "INSERT INTO owner_offers VALUES(?,?,?,?) ON CONFLICT(room) DO UPDATE SET
                target=excluded.target,leave_after=excluded.leave_after,offer=excluded.offer",
                params![room, target, leave, uid()],
            )?;
        }
        "cancelOwnership" => {
            let offer = field(v, "offer")?;
            ensure!(
                db.execute(
                    "DELETE FROM owner_offers WHERE room=?1 AND offer=?2 AND
                (target=?3 OR EXISTS(SELECT 1 FROM projects WHERE room=?1 AND owner=?3))",
                    params![room, offer, who]
                )? == 1,
                "This request has already been answered."
            );
        }
        "acceptOwnership" => accept_owner(db, who, room, v)?,
        _ => bail!("Unknown project operation."),
    }
    Ok(())
}
