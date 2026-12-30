# Legacy device enrollment

If you sign in with a password, see [Password accounts](PasswordAccounts.md). These instructions apply to earlier accounts.

Device access is an **opt-in pilot**. Updating the client or the relay does not migrate an account. Existing activation keys, invitations, recovery files and project history continue working for accounts that have not opted in. A relay without this feature leaves **Devices** unavailable.

## Set up the first computer

1. Check for pending work in each folder, including those on other computers. Save a separate copy of unsent edits and private work. Closed folders have unknown upload status.
2. Open **Projects → Account → Devices → Set Up**. Save a new `username.corec` outside your project folders and keep the code separately. Reopen the file and verify the code. Give the operator only the **setup code** shown after verification. Never share the file, the recovery code or your computer password.
3. Once the operator verifies you separately and approves that request, confirm **Turn On Device Access**. This changes access for the entire account. Previous recovery files, earlier app versions and other installations of your account lose service access. Coauthors with their own accounts retain their permissions.
4. Check **Devices** for any folders still waiting to reconnect. The migration rebinds the folders already registered to the first computer. On every other computer, use the new file and code to restore access and open each project in a new folder. Review private edits separately.

## Replace or remove a computer

- **From a connected computer**, choose **Account → Devices → Manage**. Check the computer name, short ID and last contact. Select **Remove**, verify the recovery file and code, and confirm the named computer.
- **From a replacement**, choose **Restore Account**. Verify your account and name the new computer. The default keeps all active computers. Select the missing one to add the replacement and remove the old one together.
- **If the connection drops**, check the outcome in Account or Devices. Coset saves an operation ID and checks the receipt. An unconfirmed change is never shown as successful. Finish an interrupted setup with the same file and code.
- **If the old computer returns**, its folder service stops reconnecting after the relay reports removal. Use **Save Private Copy** in the project to export the current local branch’s source and figures to Recovered Files. Preserve outside files, drafts, Git data and other branches separately. Restore the account before downloading new copies. The old queue stays separate.

Removal stops future use of the trusted Coset service. It cannot wipe downloaded files, recover unsent edits from a missing computer or change paper keys already on that computer. A request accepted before removal may already be in transit. A copied enrollment is revoked as a unit. If both parts of the recovery kit may be compromised, ask the operator to suspend access. Removal alone cannot contain that incident. This pilot does not rotate the recovery credential or project keys.

## Operator instructions

Use the relay binary on the server that owns the database. Verify the account owner through an independent channel. The setup fingerprint covers the exact username, proposed installation login and independent recovery credential. An ordinary login cannot choose which installation is approved. The approval expires after 30 minutes. Approving a new request replaces an unused one for that account.

```sh
/usr/local/libexec/coset-relay approve-device \
  --store /var/lib/coset-relay/relay.sqlite --username "$username" --code "$setup_code"
```

A verified support request can suspend an account while its owner investigates a compromise. Suspension also blocks recovery operations. It does not erase papers. The pilot has no automatic reinstatement. Resolve the incident and review credentials and memberships before restoring access.

```sh
/usr/local/libexec/coset-relay suspend-account \
  --store /var/lib/coset-relay/relay.sqlite --username "$username"
```

Before enrolling real users, independently review the protocol and operational recovery process. Arrange protected, independently retained current authorization records. A content archive alone cannot prove which devices remain authorized. See [server recovery](Recovery.md) before attempting a rollback. Use a device-aware relay for protected accounts.

## What changes internally

- The [v2 recovery packet](../mac/Coset/AccountRecovery.swift) has 156 bytes. It uses version byte 2 and HKDF context `Coset account recovery/v2/coset.petitnau.com`. It extends the [v1 plaintext](AccountRecovery.md) with 32 independently random bytes. The entire header and salt remain authenticated. The v1 reader rejects v2. Both readers validate exact lengths. A wrong code or modified packet fails local verification.
- [DeviceKit](../mac/Coset/Devices.swift) derives a dedicated management credential from those extra bytes. The app transmits the derived credential to the trusted relay over the fixed TLS endpoint only during setup, recovery and removal. The relay stores a verifier. The recovery file, recovery code, extra random bytes and account seed remain local. Each computer keeps the account identity, independent computer secret and a verification fingerprint in its local account record. Coset uses Keychain on macOS, the Linux keyring on Ubuntu and Windows Data Protection on Windows. Each folder gets a separate room credential and the existing paper key.
- The [directory](../sync/src/directory/devices.rs) checks the original login and a one-use, username-bound approval in the same transaction that installs the first computer, retires previous login and membership verifiers, and records the receipt. Daily credentials may issue grants only for that device’s current memberships. Adding another computer requires the verified kit. Removal from an existing computer also authenticates that computer. Removing an installation retires its login and all its grants together.
- The [relay](../sync/src/relay.rs) rechecks authorization on reads, writes and presence, and wakes open connections when access changes. The [folder service](../sync/src/sharing.rs) records removal durably and rejects automatic reuse under a fresh login. The [Mac library](../mac/Coset/Library.swift) persists a candidate credential before sending the change and verifies the server receipt and account identity before promoting it.

## Rehearse locally

Run `scripts/check.sh` with the Mac build prerequisites. The [device trial](../tests/devices.py) runs real clients against an isolated loopback relay. It exercises replacement, suspension, an idle background connection, server restart, local export of an unsent paragraph and an archive predating device support. The [native trial](../tests/RecoveryQA.swift) uses an in-memory test Keychain. After a test build, repeat it alone with `COSET_QA_DEVICES_ONLY=1 scripts/qa.sh --integration`. These checks do not migrate a real account or validate credential prompts on a second physical computer.
