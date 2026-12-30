# Sign in to Coset

This feature needs the matching desktop app and relay. Local projects work without an account.

## Create an account

1. Open **Projects → Account** and choose **Create Account**. Enter a one-time activation key and a new username. Choose a unique password of at least 12 characters. Spaces count, so you can use a few unrelated words. Pick a name you will recognize for this computer.
2. Choose **Continue**. Coset checks the invitation and username. Save the recovery code in your password manager. Anyone with your username and code can reset your password.
3. Confirm that you saved the code and choose **Create Account**. Closing the form before this step leaves the invitation usable. A code from a canceled attempt will never work.

On your next computer use **Sign In** with your username and password. Leave **Remember me** off on a borrowed machine. On personal computers, it saves a separate device credential and the account key using Keychain, Secret Service or Windows Data Protection. If secure storage is unavailable, you can still sign in for the session. If the relay is offline, you can continue editing local files.

## Keep a single paper from an earlier account

Earlier accounts do not convert automatically. An active legacy account uses its [recovery file](AccountRecovery.md) or [device kit](Devices.md). If the service reset your account, you need a new activation key. A legacy recovery file cannot restore a deleted account. Keep a separate copy of the local paper and its Git repository before sharing again.

For a fresh start, finish syncing the current paper and use **File → Duplicate Project**. Check the copy before closing the original. Create a separate account, open the copy, choose **Share Project** and invite your coauthors by username. The copy starts with the selected snapshot and a new history. Earlier discussions, branches and invitations stay with the original. Coauthors can keep working on the original until you agree to switch. Later edits to the original will not appear in the copy.

## Protect your account

- **Sign out** after closing shared papers. This requires a connection. Local files, private history and unsent work stay on the computer. Choose a trusted computer for sensitive papers even when you leave Remember me off.
- **Lost a computer?** From a remembered computer open **Account → Devices** and sign it out. Review the computer name and ID. This ends its access to future sync. It cannot erase prior downloads. If you also lost your password or recovery code, change your password.
- **Forgot your password?** Change it from a remembered computer, or choose **Forgot password?** and enter your username and recovery code. Both paths sign out other computers and replace the old recovery code. Keep the existing code until Coset confirms the change. If the connection drops during confirmation, try signing in with the new password before retrying.
- **Lost all three?** Without the password, a remembered computer or the latest recovery code, the operator cannot unlock your encrypted account. Keep independent copies of your working files.

## How it works

The [desktop client](../mac/Coset/PasswordAccount.swift) and [relay](../sync/src/directory/passwords.rs) use [opaque-ke](https://docs.rs/opaque-ke/4.0.1/opaque_ke/) for password registration and login over the existing authenticated transport. The [shared implementation](../engine/src/password.rs) fixes the password protocol at version 1. It uses Ristretto255, TripleDH, SHA-512 and client-side Argon2id with 64 MiB, three passes and four lanes. Passwords are normalized to NFC and never sent to the relay.

The device opens the account seed locally. One authenticated copy uses a key from the OPAQUE export key. The other uses a key derived from the random 160-bit recovery code. Both use ChaCha20-Poly1305 and bind the username and purpose. The proof for using the code is separate from the key for opening the copy. A password change preserves the seed, public ID and existing project keys. A separate account created with another activation key has a different identity.

Each sign-in has its own revocable computer credential. A confirmed local save promotes that computer to remembered status. Session-only credentials stay in memory and abandoned sessions expire after 24 hours of inactivity. Folder processes receive only a per-project grant and project key. For these accounts the grant is omitted from persisted folder settings. A new sign-in must confirm before resuming a previous session’s unsent edits.

## Relay rollout

Update the relay and [backup utility](Recovery.md) together before distributing the clients. Preserve a verified pre-upgrade backup. Confirm that new access exports use version 2 and that an isolated restore can sign in with a current account and refuses a retired computer. Never recreate the password setup for a database containing password accounts. Keep the setup, encrypted keys and device authorization records together and protected.

The relay still controls invitations, membership and account discovery. It sees usernames, device labels, project metadata and encrypted records. Protect the relay and its backups, use strong unique passwords and verify public IDs for sensitive invitations. Sign-out does not rotate existing paper keys. The new protocol integration needs independent review before a public rollout.

The disposable checks in [passwords.py](../tests/passwords.py) include a two-writer paper, blocked secure storage, interrupted registration, revocation, recovery and restoration of older content using current account permissions.
