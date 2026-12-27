# Coset server operations and recovery plan

**RC1 status.** The relay has a private health report and a public readiness check. The encrypted backup and recovery path has been exercised with disposable data. Independent production storage, scheduled collection, alert delivery and a recovery custodian still need setup. A pre-upgrade rollback copy on the server shares the server’s failure risks.

## What to protect

A writer’s account recovery file and code unlock their account. The operator’s backup key unlocks encrypted server snapshots. These are separate. Server recovery cannot supply a writer’s missing account secret or an edit that never reached any surviving copy.

The service stores encrypted document records and project-key envelopes. It can see account names, project titles, membership, device details, upload times, sizes and connection information. An operator controls availability and the account directory. To check a recipient independently, have them choose **Account → Copy Public ID** and send it directly over a trusted channel. Paste the complete ID into **People**. The app checks the public key for that invitation before sharing the paper key. A username alone relies on the directory. This check applies to that invitation only. A removed member can keep anything they already downloaded.

## Decisions before enabling collection

| Responsibility | Proposed arrangement |
| --- | --- |
| Service owner | Maintain the gateway, relay, operating system and a named backup operator. Keep activation invite-only. |
| Backup operator | Run a receiver on a different provider or account. Keep recovery receipts under separate control from the stored archives. Give the relay no access to either store. |
| Recovery custodian | Hold the decryption key offline. Keep a second protected copy in a physically separate location. Test that another authorized operator can recover without the first operator’s laptop. |
| Alerts | Choose a destination independent of the server and a human to acknowledge failures. Include the environment, failed check and time only. |
| Initial targets | Collect papers every 15 minutes. Collect access records every five minutes and after material access changes. Aim to stage and check a restore within four hours. Measure before promising either target to writers. |

An outage can lose edits newer than the last good copy. Verify the actual recovery window in a rehearsal. Use versioned, retention-locked storage with a policy that protects older generations even if the collection account is compromised. Keep a periodically refreshed offline copy. See [CISA’s recovery guidance](https://www.cisa.gov/sites/default/files/2023-10/StopRansomware-Guide-508C-v3_1.pdf#page=5).

### 1. Prepare keys and hosts

1. On a trusted offline machine, generate a dedicated GnuPG encryption key with a passphrase. Record the full fingerprint and expiry in the recovery instructions. Export **only the public certificate**. Verify the fingerprint through an independent channel and record the SHA-256 of those exact exported bytes. Repeat this approval when rotating keys. Keep the prior keys for the lifetime of their archives.
2. Install the matching `coset-backup` and `coset-vault` executables together in a root-owned directory on the relay, receiver and isolated restore host. Use Python 3.10+ and GnuPG. Keep the public certificate and its approved digest in root-owned files outside the relay’s writable directory. Only the restore host needs the private key. The sender uses [GnuPG’s recipient file](https://www.gnupg.org/documentation/manuals/gnupg/GPG-Key-related-Options.html), separate from the operator’s keyring.
3. Give the receiver a dedicated SSH identity for each stream. Pin the relay host key through a trusted channel. Allow only a fixed export with server-side paths. Use a [restricted forced command](https://man.openbsd.org/sshd.8#AUTHORIZED_KEYS_FILE_FORMAT), no shell, agent, forwarding, PTY or user-supplied arguments. If a privileged wrapper is needed to read the private database, allow only that exact root-owned wrapper. Never give the receiver a general administrator login.
4. On the receiver, create private directories owned by the collection user with mode 0700. Use a filesystem that supports hard links, durable directory sync and atomic creation. Keep archives and independent receipts on separate protected volumes. Copy finished objects to immutable storage and independently record their digests. A local hard link prevents accidental replacement by the collector. It cannot provide provider-enforced immutability.

### 2. Transfer two independent streams

The receiver initiates both transfers. These are examples for the operator to configure after choosing hosts and credentials. Use the actual verified key digest in the fixed sender. Never put a private key or passphrase in these commands.

```sh
# On the relay, the fixed paper export command
/usr/local/libexec/coset-vault send \
  --store /var/lib/coset-relay/relay.sqlite \
  --recipient /etc/coset/backup-public.gpg \
  --recipient-sha256 "$approved_certificate_sha256"
```

The access export uses the same fixed command with `--access-only`. It copies the current account and device verifiers, suspensions, removals, grants, accepted membership, roles and ownership in one read transaction. It omits project names, document history, one-use codes, outstanding setup approvals and unanswered invitations. The separate export is sensitive and is encrypted too. The full paper snapshot uses the [SQLite online backup API](https://www.sqlite.org/backup.html), which includes committed changes still in the write-ahead log.

```bash
# On the receiver, use pinned SSH aliases with forced commands
set -euo pipefail
umask 077
vault=/usr/local/libexec/coset-vault
papers=(--vault /archives/papers --records /receipts/papers)
access=(--access-only --vault /archives/access --records /receipts/access)
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes coset-paper-export |
  "$vault" receive "${papers[@]}"
ssh -T -o BatchMode=yes -o StrictHostKeyChecking=yes coset-access-export |
  "$vault" receive "${access[@]}"
"$vault" check "${papers[@]}" --max-age-minutes 30
"$vault" check "${access[@]}" --max-age-minutes 10
```

Run the streams independently so a large paper transfer cannot hold up access capture. Alert on any failed pipeline, missing copy, stale receipt, unexpected clock offset, unavailable immutable copy or digest mismatch. A successful receipt follows durable storage and a second read of the ciphertext. It measures transfer integrity and freshness. A compromised source could send incorrect data. Retain the independent receipts, perform real restores, and review permission changes separately.

### 3. Monitor the live service

| Location | Check and response |
| --- | --- |
| Independent monitor | Run the release relay binary with `probe --gateway` each minute. It exercises TLS, the WebSocket route and database reads. Escalate after two failures. The static `/healthz` endpoint checks the gateway alone. |
| Relay | Run `/usr/local/sbin/coset-health` as root or via a restricted rule for that exact command with its default paths. Exit 0 means healthy, 1 means a warning and 2 means the check itself failed. Alert on both nonzero results and missing reports. |
| Receiver | Check receipt ages and archive hashes on its own schedule even if the relay is down. Check free space and the external retention policy. Alert independently of the sender. |
| Test collaboration | Use a separate approved synthetic account and disposable paper for periodic end-to-end testing. Readiness alone cannot establish that two writers can upload and recover edits. |

The local report contains aggregate counts and timestamps. It refreshes every 30 seconds. The checker flags stale data, recent write refusals or connection saturation, 80% of the database or largest project allowance, a large WAL, and limited space for snapshots. Include process restarts and memory pressure in host monitoring. Recent refusal counters reset on restart. The supplied unit caps the relay database at 2 GiB and individual project history at 512 MiB. Keep room for WAL, a SQLite working copy, encrypted output and the operating system. Backups and restore staging need separate capacity estimates.

The server-side `coset-key` command issues a single-use registration code valid for seven days by default. A lifetime in hours from 1 to 720 may be supplied. Existing codes issued before this change keep their original behavior. Never log the code. Review [device enrollment and suspension](Devices.md) before approving a replacement.

### 4. Retain, rehearse and recover

- Initially keep every copy for a day, a daily copy for 30 days and a weekly copy for about six months. Review the privacy implications and cost before enabling that policy. Run `coset-vault retention` with the appropriate receiver arguments for a read-only proposal. It deletes nothing. Preserve extra copies around upgrades and incidents.
- Each month, bring an older paper archive, its receipt and a separately verified current access export into the isolated recovery environment. Check both with `coset-vault verify` and the corresponding receiver arguments. Use `--receipt` with the selected receipt name without its extension. Verification decrypts locally. Use a private temporary directory on a protected volume.
- Follow the [restore runbook](Recovery.md#stage-a-restore-in-isolation). Stop writes or confirm the exact final access state independently. A five-minute-old copy might predate a removal. **If that state is uncertain, keep access closed.** Reconcile affected accounts and removals first. Do not select the newest file on timestamp alone.
- Confirm the right owners and reviewers, denied access for removed computers, pending invitation expiry, text and figures, interrupted uploads, a returning offline editor and a second restart. Record the elapsed time, operator, tool version and receipt IDs in the protected operations record. Rehearse again after schema or key changes.
- Before enabling production collection, prove that a second operator can restore and that a missed transfer triggers a real alert. After cutover, take fresh copies, confirm the off-host receipts and schedule a review of temporary local rollback copies.

## Reproduce the local checks

From the repository root, run `scripts/check.sh` with GnuPG installed. The recovery tests use generated accounts, disposable keyrings and private directories. Run `python3 -B tests/compatibility.py` for the older client. On Ubuntu with Caddy, OpenSSL and python3-websockets installed, run `python3 -B tests/gateway.py --relay target/release/coset` after building the release relay. This last test binds only to loopback and uses a temporary certificate trusted by that test alone.

To check a transfer between two machines, use `python3 -B tests/backup_transport.py PATH_TO_TEST_VM_WRAPPER` on the Mac after the local checks. The wrapper must run a command on a pinned private Linux test VM containing the same checkout at `~/src/coset`. This trial creates disposable records, transfers both streams, verifies their separate receipts and stages an owners-only restore. The private key stays on the Mac. Never point this trial at a production host.
