# Legacy account recovery files

If you sign in with a password, see [Password accounts](PasswordAccounts.md). These instructions apply to earlier accounts.

This page describes the original v1 file. If you have enabled individual computers, follow [Device access](Devices.md) for v2 setup, removal and replacement. Your previous v1 files no longer authorize connections after setup.

Coset 0.7 adds an optional recovery file. Create one **while you still have access** to your account. Earlier public releases cannot create or open these files.

## On the Mac you use now

1. Open **Projects → Account → Create Recovery File**. Choose **Save Encrypted File** and a folder outside your projects. Coset suggests `username.corec` without the `@` sign. You can rename it if you prefer to keep your username out of the filename. Confirm your identity with macOS.
2. Keep the `.corec` file somewhere you can reach if you lose this Mac. Save its 32-character code in a different place, such as a password manager. Anyone with both can use the account.
3. Choose **Continue** and enter the saved code. Wait for **Recovery file verified**. You can repeat this check offline from **Account → Verify File**.
4. Before moving, open any folders Coset lists as unchecked. Wait until uploads finish. Keep an independent backup of local papers, unsent work, unposted comments, recovered files and Git history.

Coset 0.7 can also open `.cosetrecovery` files from earlier Nightly builds, even those with the extension twice. The file format and recovery code are unchanged. You can keep an existing backup as it is.

**Copy Code** is optional. Coset asks macOS to keep the clipboard item on this Mac and marks it as sensitive. Coset clears its copy after one minute, on successful verification or when the sheet closes. Copying something else supersedes the code. Other clipboard software may keep a copy. Reveal the code and transcribe it if you prefer to avoid the clipboard.

## On a new Mac

1. Install a recovery-capable version of Coset. On **Activate Coset**, choose **Restore Account**. Leave the activation fields empty.
2. Choose the recovery file and enter the code. Spaces, hyphens and letter case are ignored. Select **Check Account** while connected to the internet.
3. Check the username shown by Coset. Only choose **Restore Account** on a Mac you trust. Cancelling at this point leaves the Keychain untouched.
4. In Projects, choose a shared paper and open it in a new empty folder. Other writers can keep working throughout.

A successful restore gives the new Mac the same account and access to projects you still belong to, including the history the server holds. Changes uploaded after you created the file are available too. The file recovers your account credentials. The server supplies the encrypted papers.

| What you see | What to do |
| --- | --- |
| Account unavailable | Allow Keychain access and try again. Local papers remain available. |
| No Restore Account button | Check whether this Mac already has an account or activation in progress. Coset preserves both. |
| A code or file mismatch | Check that the code belongs to this file. You can select a different file without changing the account. |
| Server check failed | Reconnect and try again. If the confirmed identity differs, stop. |
| One half of the backup is missing | If you still have an activated Mac, create and verify a fresh pair. Earlier pairs remain valid. |
| A Mac was lost or stolen | Restoring does **not** sign it out. Treat a lost unlocked Mac or a leaked file and code together as a potential account compromise. |

A new activation key creates a new account. It cannot restore an old one. If you lose every activated Mac and either part of the backup, this version has no account reset. A project owner can choose to invite a new username where appropriate. This release has no device list or remote sign-out.

## How the file works

[AccountRecovery.swift](../mac/Coset/AccountRecovery.swift) uses an independent, randomly generated code for each export. [CryptoKit](https://developer.apple.com/documentation/cryptokit/symmetrickey) supplies 32 random bytes. Five bits of each byte select a character from `ABCDEFGHJKLMNPQRSTUVWXYZ23456789`, giving 160 random bits. The printed code uses eight groups of four. It is never a chosen password.

The v1 file is exactly 124 bytes. Byte offsets start at zero.

| Bytes | Contents |
| --- | --- |
| 0–22 | ASCII `Coset account recovery` followed by one line feed |
| 23 | Version byte 1 |
| 24–39 | Random 16-byte salt |
| 40–51 | Random 12-byte nonce |
| 52–107 | 56 encrypted bytes |
| 108–123 | 16-byte authentication tag |

HKDF-SHA256 takes the 32 ungrouped uppercase ASCII characters as input key material, the stored salt, and UTF-8 `Coset account recovery/v1/coset.petitnau.com` as its context. It produces a 32-byte key. [ChaCha20-Poly1305](https://developer.apple.com/documentation/cryptokit/chachapoly) authenticates bytes 0–39 as additional data. The plaintext holds the 32-byte account seed followed by the canonical ASCII username, padded on the right with zero bytes to 24 bytes. No other fields are accepted. Activation keys, project contents, local paths and network endpoints are outside this format.

[RecoveryFile.swift](../mac/Coset/RecoveryFile.swift) limits reads to regular files and rejects symlinks at the filename. The writer opens a new file exclusively with mode 0600, checks known project folders by filesystem identity, synchronizes its writes and reads the bytes back. Initial verification rereads the file, checks that it matches the new export and confirms the recovered account against the unlocked one. Coset remembers the last successful verification date under a hash of the public key. That date cannot show whether a copy still exists.

[Account.swift](../mac/Coset/Account.swift) derives the usual login credential and public key locally. [RecoverySession.swift](../mac/Coset/RecoverySession.swift) sends the normal authenticated identity request to Coset’s existing directory. The server receives the username and the normal login token over TLS. The file, recovery code and seed stay local. The app checks both username and public key, then repeats the check after confirmation. The final Keychain operation uses [SecItemAdd](https://developer.apple.com/documentation/security/secitemadd%28_%3A_%3A%29) and rejects duplicates. It never updates an existing item during restore.

Security depends on a trusted Mac, a trusted directory service and keeping both parts safe. An account recovery file cannot repair deleted server data. Server operators have a separate [encrypted backup procedure](Recovery.md). This design has not had an independent security audit.

## Verification

Run [the test suite](../scripts/check.sh) on macOS. [The file tests](../tests/AccountRecoverySmoke.swift) check an independent v1 fixture, damaged files, invalid codes, unsupported paths and concurrent imports. [The recovery drill](../tests/account_recovery.py) stops the original client, restarts an isolated server and restores two projects on a new client. The test removes one membership and sends a new invitation after export to check that current access rules still apply. [The Mac tests](../tests/RecoveryQA.swift) exercise user confirmation, cancellation, clipboard expiry, pending activation and upload warnings. These tests use an isolated account store and simulate the owner prompt.

To check real Keychain prompts, repeat the round trip in disposable macOS logins. Approve access in the first signed build, then install a second build in the same channel and reopen Projects. Check prompt behavior across builds and between Coset and Nightly. Deny a prompt once and try opening a local paper. Create a file, confirm the username on the second login and check both owned and invited papers with the first client offline. Keep the trial separate from real accounts and projects.
