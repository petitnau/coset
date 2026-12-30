# Recovering a Coset project

## Start with the smallest recovery

**One passage is missing.** Open the source and choose **File History**. Turn off **Group edits** if necessary. Choose **Previous revision** to find when the passage disappeared. Pick a version that still has it, then choose **Current file**. **Save Private Copy** preserves the entire selected text outside the working folder. To recover just the passage, select its insertion, leave unrelated changes unchecked and choose **Restore Selection**. If the file changes, compare again. The restore becomes a new edit.

**A named draft, figure or deleted file is needed.** Open **File → Project History** (⇧⌘H). Pick a version and choose **Save Folder Copy** for an independent folder containing the included sources and assets. Check its contents before changing the shared draft. **Restore File** affects just one file. It keeps a newer name or brings back a deleted file at its old path if available.

**Another editor had an old buffer.** Use **Ignore Changes** to restore the live file. To keep some of the outside edits, use **Choose Changes…**, check the passages you want, then inspect **Result**. Reload the file in the other editor. For an overwrite that already synced, select the external save in Project History and choose **Before This Save**. Compare with the current draft and restore only the desired passages. Recovery copies are available under **Settings → Show Recovered Files**.

**The server is unavailable.** Keep working copies and their private Coset state together. Keep the same OS login, Keychain or Secret Service, and folder paths. Clients can write offline. A restart of the intact relay uses its existing history identifiers. The procedure below is for a database rollback or replacement.

## Back up the relay

Use the [production setup plan](ServerOperations.md) to choose independent storage, recovery key custody, access exports, retention and monitoring. The steps below describe a single snapshot. They do not enable recurring backups.

[coset-backup](../deploy/coset-backup) is an operator command for Python 3 and GnuPG. It can take an online SQLite backup and prepare an offline candidate. It never installs a database or restarts a service. Scheduling, off-host storage, retention and monitoring are separate operational tasks.

1. Choose a dedicated encryption key. Keep the secret key and recovery instructions on a trusted recovery machine. Export just the public key for the server and verify its fingerprint independently. Restrict changes to that file and the backup command to the administrator.
2. Choose a private, durable backup destination outside the relay machine. Use unique names, retain multiple generations and protect older backups from deletion by the relay. Allow space for the live database, its WAL, a local plaintext snapshot and encrypted output. Staging requires a filesystem that supports hard links.
3. From an administrative shell with access to the database, set the paths below to existing protected locations. The snapshot includes committed WAL data. A standalone copy of a live SQLite main file can miss it.

```sh
umask 077
archive="/var/backups/coset/relay-$(date -u +%Y%m%dT%H%M%SZ).gpg"
deploy/coset-backup save \
  --store /var/lib/coset-relay/relay.sqlite \
  --recipient /etc/coset/backup-public.gpg \
  --recipient-sha256 "$approved_certificate_sha256" \
  --output "$archive"
```

Transfer the encrypted archive off-host. Record the returned SHA-256, creation time, archive name, counts and relay version in independently protected storage. Check the digest after transfer and periodically decrypt and rehearse a restore on an isolated machine. A checksum stored solely alongside a replaceable archive does not establish its origin.

Monitor the time of the last verified off-host backup, failed transfers, available disk, the database and WAL sizes, and the service’s configured database and project caps. Check real account and sync operations with a dedicated test project. The gateway health response alone cannot confirm them.

## Stage a restore in isolation

Keep the live system and writers disconnected from the candidate. Preserve any surviving database, WAL and shared-memory files as a set. Record which computers might hold later changes. Use a protected recovery machine with the matching private key and enough space for decrypted files. The temporary directory and target volume must be private.

1. Set `archive` to the downloaded file and `digest` to the separately trusted SHA-256. Verify the archive and export the accepted members privately.

```sh
umask 077
deploy/coset-backup verify --archive "$archive" --sha256 "$digest"
deploy/coset-backup verify --archive "$archive" --sha256 "$digest" \
  --list-members > members-to-review.json
```

2. Check identities and project owners independently. Compare the room-to-username lists with a trusted record of removals and invitations since the snapshot. Create `approved.json` containing every project and only still-authorized accepted users, including the owner. The tool rejects additions and missing current owners. A transfer requires the new owner to have been an accepted member in the archive. Current authority supplies the new owner’s envelopes, current roles and per-user archive flags. Pending transfers and invitations expire. A deleted room may be excluded only if current authority also lacks the room and the reviewed JSON explicitly gives it an empty list. Preserve projects created after the archive separately. The tool reports how many such projects exist. If guests cannot be verified, use `--owners-only` in place of `--approved approved.json` and invite them again after review. Stop if an owner’s account is in doubt.
3. Stop writes to the authoritative access database. Supply a separate, trusted current SQLite copy of the device-aware relay as `--current-access`. Keep its WAL and database consistent by using the SQLite backup API. Preserve these records independently of content backups. The tool can detect some rollbacks, but only the operator can establish that the credential source is current. **If the latest authorization state is unavailable, keep access blocked and reconcile independently.** An old paper archive or a list of approved usernames cannot establish which computers were removed. Stage the candidate at a fresh path. Existing output files and SQLite sidecars are refused.

```sh
deploy/coset-backup prepare --archive "$archive" --sha256 "$digest" \
  --current-access "$current_access" --approved approved.json --output candidate.sqlite
```

When a separately stored encrypted access export has been confirmed current, use it in place of the live database. This must be an **access-only export** with its own independently stored receipt. Review changes between its capture time and the write stop. If confirmation is impossible, leave the gateway closed to writers.

```sh
deploy/coset-backup verify --access-only --archive "$authority" --sha256 "$authority_digest"
deploy/coset-backup prepare --archive "$archive" --sha256 "$digest" \
  --current-access-archive "$authority" --access-sha256 "$authority_digest" \
  --approved approved.json --output candidate.sqlite
```

For a password-enabled relay, use the matching backup tool and a current v2 access export. It includes the relay setup, password records, encrypted account keys, recovery verifiers and temporary session markers. Rehearse a sign-in and confirm a previously removed computer stays blocked. Keep the access database as private as the full archive. Never substitute an older export to work around a rejected restore.

Preparation drops activation keys, setup approvals, unanswered invitations and unapproved memberships. It requires the retained membership envelopes and account identities to agree with current authorization records. It carries forward the current account and recovery verifiers, suspensions, device records, removal receipts and surviving grants. Each room gets a fresh history identifier so clients replay and offer surviving changes. **Never serve a rolled-back snapshot under its old identifiers.** Sequence numbers can be reused for different edits after a rollback.

4. Rehearse on an isolated relay with authorized test copies. Check membership and removed-user denial, invite state, text, figure digests and another restart. For actual cutover, stop all relay processes, preserve the original database set, use a fresh database location without old sidecars and restore the service's file ownership and private permissions. Start behind restricted access. Reconnect trusted surviving replicas first, then a fresh folder and compare exact content before opening access more broadly. Reissue needed activation keys and invitations individually. Retain the recovery record and take a new verified backup.

A returning member can supply missing encrypted changes even if the original writer is absent. An edit missing from the archive and **every** surviving replica cannot be reconstructed. Accounts and projects created after a snapshot also require separate reconciliation. Do not assign their usernames to someone else. The server archive cannot replace a lost account secret or a private recovery kit.

## Rehearse with disposable data

On the development Mac, run `scripts/check.sh` with GnuPG and MacTeX installed. After it builds the test binaries, run `python3 -B tests/recovery.py` to repeat just the [rollback drill](../tests/recovery.py). It uses an isolated keyring, temporary databases, a local relay and synthetic authors. Set `COSET_TEST_OLD_HELPER` to a 0.4 test helper to include an earlier client. The drill checks overdue receipts, resumption of an initial upload from zero or one record, current owner and reviewer roles, explicit deletion, sequence reuse, a returning coauthor without the original writer, a new reader, recovery of an encrypted version name and its exact original folder, a second restart, a missing edit held only by its original writer and removal of access. Run `python3 -B tests/devices.py` with GnuPG installed to restore the older paper and a separate, current encrypted access export. It checks both removed devices against the restored service. Neither drill certifies production storage.
