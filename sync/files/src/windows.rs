//! Keep Windows path, sharing, permissions and replacement semantics here.
use anyhow::{bail, ensure, Context, Result};
use std::fs::{File, Metadata, OpenOptions};
use std::io;
use std::mem::{size_of, size_of_val};
use std::os::windows::ffi::OsStrExt;
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::path::{Component, Path, PathBuf, Prefix};
use std::ptr::{null, null_mut};
use tempfile::NamedTempFile;
use windows_sys::Win32::{
    Foundation::LocalFree,
    Security::{
        Authorization::{GetSecurityInfo, SE_FILE_OBJECT},
        *,
    },
    Storage::FileSystem::*,
    System::{
        Pipes::GetNamedPipeServerProcessId,
        SystemServices::{ACCESS_ALLOWED_ACE_TYPE, SECURITY_DESCRIPTOR_REVISION},
        Threading::{
            GetCurrentProcess, OpenProcess, OpenProcessToken, PROCESS_QUERY_LIMITED_INFORMATION,
        },
        WindowsProgramming::{DRIVE_FIXED, DRIVE_REMOVABLE},
    },
};

fn check(success: i32) -> io::Result<()> {
    if success == 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(())
    }
}

fn wide(path: &Path) -> Vec<u16> {
    path.as_os_str().encode_wide().chain([0]).collect()
}

pub fn require_local(path: &Path) -> Result<()> {
    let Some(Component::Prefix(prefix)) = path.components().next() else {
        bail!("Choose an absolute Windows path.");
    };
    let (Prefix::Disk(drive) | Prefix::VerbatimDisk(drive)) = prefix.kind() else {
        bail!("Choose a project on a local disk.");
    };
    let root = [drive as u16, b':' as u16, b'\\' as u16, 0];
    ensure!(
        path.is_absolute()
            && matches!(
                unsafe { GetDriveTypeW(root.as_ptr()) },
                DRIVE_FIXED | DRIVE_REMOVABLE
            ),
        "Choose a project on a local disk."
    );
    Ok(())
}

pub fn plain(meta: &Metadata) -> bool {
    meta.file_attributes() & FILE_ATTRIBUTE_REPARSE_POINT == 0
}

fn directory(path: &Path, access: u32) -> Result<File> {
    let dir = OpenOptions::new()
        .access_mode(FILE_READ_ATTRIBUTES | access)
        .custom_flags(FILE_FLAG_BACKUP_SEMANTICS | FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)?;
    let m = dir.metadata()?;
    ensure!(plain(&m) && m.is_dir(), "Expected an ordinary directory.");
    Ok(dir)
}

fn info(file: &File) -> io::Result<BY_HANDLE_FILE_INFORMATION> {
    let mut entry = BY_HANDLE_FILE_INFORMATION::default();
    // Query the actual opened handle, not a second lookup by filename.
    check(unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut entry) })?;
    Ok(entry)
}

pub fn folder_id(path: &Path) -> Result<(u64, u64)> {
    let m = info(&directory(path, 0)?)?;
    let id = (u64::from(m.nFileIndexHigh) << 32) | u64::from(m.nFileIndexLow);
    ensure!(id != 0, "The selected volume has no stable folder IDs.");
    Ok((u64::from(m.dwVolumeSerialNumber), id))
}

impl super::Stamp {
    pub fn inspect(path: &Path) -> Result<Option<Self>> {
        let f = OpenOptions::new()
            .access_mode(FILE_READ_ATTRIBUTES)
            .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
            .open(path)?;
        let m = f.metadata()?;
        let i = info(&f)?;
        if !plain(&m) || !m.is_file() || i.nNumberOfLinks != 1 {
            return Ok(None);
        }
        let mut basic = FILE_BASIC_INFO::default();
        // LastWriteTime alone can be restored by editors or Git. Use the
        // change timestamp, as on Unix, so those saves invalidate the cache.
        check(unsafe {
            GetFileInformationByHandleEx(
                f.as_raw_handle(),
                FileBasicInfo,
                (&raw mut basic).cast(),
                size_of_val(&basic) as u32,
            )
        })?;
        let inode = (u64::from(i.nFileIndexHigh) << 32) | u64::from(i.nFileIndexLow);
        ensure!(
            inode != 0 && basic.ChangeTime > 0,
            "Missing local file identity."
        );
        Ok(Some(Self {
            device: u64::from(i.dwVolumeSerialNumber),
            inode,
            nanoseconds: basic.ChangeTime % 10_000_000 * 100,
            seconds: basic.ChangeTime / 10_000_000,
            size: m.len(),
        }))
    }
}

/// Move in the same volume only. With no flags the native operation also
/// refuses any destination that appeared since validation.
pub fn rename_new(source: &Path, destination: &Path) -> Result<()> {
    for p in [source, destination] {
        ensure!(
            !p.as_os_str().encode_wide().any(|u| u == 0),
            "Invalid folder name."
        );
    }
    check(unsafe { MoveFileExW(wide(source).as_ptr(), wide(destination).as_ptr(), 0) })
        .context("Choose a new folder name.")
}

pub fn open_regular(path: &Path) -> Result<File> {
    let file = OpenOptions::new()
        .read(true)
        .share_mode(FILE_SHARE_READ | FILE_SHARE_DELETE)
        .custom_flags(FILE_FLAG_OPEN_REPARSE_POINT)
        .open(path)?;
    let m = file.metadata()?;
    ensure!(
        plain(&m) && m.is_file() && info(&file)?.nNumberOfLinks == 1,
        "Expected a regular file without links."
    );
    Ok(file)
}

pub(super) struct Stage(pub PathBuf);

impl Stage {
    pub fn new(parent: &Path) -> Result<Self> {
        let path = parent.join(format!(".coset-{}", coset_core::uid()));
        create_private(&path, true)?;
        Ok(Self(path))
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        // Never recursively delete a project directory.
        let _ = std::fs::remove_dir(&self.0);
    }
}

pub(super) fn replace(tmp: NamedTempFile, old: &File, dest: &Path) -> Result<()> {
    // ReplaceFile needs exclusive access to the staged file. Keep its path
    // guard until success. Never opt out of ACL/metadata preservation.
    let mut tmp = tmp.into_temp_path();
    let staged = wide(&tmp);
    let path = wide(dest);
    // Give ReplaceFile an unused backup name: without one, a failed
    // replacement can remove the original (ERROR_UNABLE_TO_MOVE_REPLACEMENT).
    let backup = dest.with_file_name(format!(".coset-{}.backup", coset_core::uid()));
    let name = wide(&backup);
    let prior = info(old)?;
    unsafe {
        check(SetFileAttributesW(staged.as_ptr(), FILE_ATTRIBUTE_NORMAL))?;
        check(ReplaceFileW(
            path.as_ptr(),
            staged.as_ptr(),
            name.as_ptr(),
            0,
            null(),
            null(),
        ))
        .with_context(|| format!("Save failed. Check {} for the original.", backup.display()))?;
    }
    tmp.disable_cleanup(true);
    // If another program renamed a file into place during replacement,
    // retain that version and tell the user where to find it.
    let moved = info(&open_regular(&backup)?)?;
    ensure!(
        prior.dwVolumeSerialNumber == moved.dwVolumeSerialNumber
            && prior.nFileIndexHigh == moved.nFileIndexHigh
            && prior.nFileIndexLow == moved.nFileIndexLow,
        "An outside save was preserved at {}.",
        backup.display()
    );
    std::fs::remove_file(&backup)?;
    Ok(())
}

const PRIVATE_INHERIT: ACE_FLAGS = CONTAINER_INHERIT_ACE | OBJECT_INHERIT_ACE;

/// The descriptor and token SID must remain live throughout this call.
/// The owner and ACE pointers borrow storage inside the descriptor.
unsafe fn private_acl(sd: PSECURITY_DESCRIPTOR, user: PSID) -> bool {
    let (mut owner, mut acl, mut entry) = (null_mut(), null_mut(), null_mut());
    let (mut control, mut revision, mut present, mut defaulted) = (0, 0, 0, 0);
    !sd.is_null()
        && IsValidSecurityDescriptor(sd) != 0
        && GetSecurityDescriptorControl(sd, &mut control, &mut revision) != 0
        // A matching user ACE today is insufficient if a future change to
        // the parent could silently grant somebody else access.
        && control & SE_DACL_PROTECTED != 0
        && GetSecurityDescriptorOwner(sd, &mut owner, &mut defaulted) != 0
        && !owner.is_null() && EqualSid(owner, user) != 0
        && GetSecurityDescriptorDacl(sd, &mut present, &mut acl, &mut defaulted) != 0
        && present != 0 && !acl.is_null() && IsValidAcl(acl) != 0
        && (*acl).AceCount == 1
        && GetAce(acl, 0, &mut entry) != 0
        && u32::from((*entry.cast::<ACE_HEADER>()).AceType) == ACCESS_ALLOWED_ACE_TYPE
        && u32::from((*entry.cast::<ACE_HEADER>()).AceFlags) == PRIVATE_INHERIT
        && (*entry.cast::<ACCESS_ALLOWED_ACE>()).Mask == FILE_ALL_ACCESS
        && EqualSid((&raw mut (*entry.cast::<ACCESS_ALLOWED_ACE>()).SidStart).cast(), user) != 0
}

fn token_user(
    process: windows_sys::Win32::Foundation::HANDLE,
    user: &mut [usize; 32],
) -> Result<PSID> {
    let mut len = 0;
    let mut token = null_mut();
    unsafe {
        check(OpenProcessToken(process, TOKEN_QUERY, &mut token))?;
        let token = OwnedHandle::from_raw_handle(token);
        check(GetTokenInformation(
            token.as_raw_handle(),
            TokenUser,
            user.as_mut_ptr().cast(),
            size_of_val(user) as u32,
            &mut len,
        ))?;
        Ok((*user.as_ptr().cast::<TOKEN_USER>()).User.Sid)
    }
}

/// A predictable pipe name is not proof of identity. Check the owner of the
/// server process on this connection before sending any project bytes.
pub fn verify_pipe_server(pipe: &impl AsRawHandle) -> Result<()> {
    let (mut me, mut server) = ([0usize; 32], [0usize; 32]);
    let mut pid = 0;
    unsafe {
        check(GetNamedPipeServerProcessId(pipe.as_raw_handle(), &mut pid))?;
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, 0, pid);
        if process.is_null() {
            return Err(io::Error::last_os_error().into());
        }
        let process = OwnedHandle::from_raw_handle(process);
        let sid = token_user(GetCurrentProcess(), &mut me)?;
        let other = token_user(process.as_raw_handle(), &mut server)?;
        ensure!(
            EqualSid(sid, other) != 0,
            "The folder service belongs to another user."
        );
    }
    Ok(())
}

/// The borrowed descriptor is valid only for the synchronous CreateNamedPipe
/// call. Explicitly allow only the current user, with no inherited handles.
pub fn with_private_pipe_security<T>(
    create: impl FnOnce(*mut std::ffi::c_void) -> io::Result<T>,
) -> Result<T> {
    with_security(0, |attrs, _| {
        Ok(create(std::ptr::from_ref(attrs).cast_mut().cast())?)
    })
}

fn with_security<T>(
    inherit: ACE_FLAGS,
    create: impl FnOnce(&SECURITY_ATTRIBUTES, PSID) -> Result<T>,
) -> Result<T> {
    // TokenUser and the ACL each contain a variable-length SID. These aligned
    // buffers include its maximum size and stay live for all borrowed pointers.
    let mut user = [0usize; 32];
    let mut entries = [0u32; 32];
    unsafe {
        let sid = token_user(GetCurrentProcess(), &mut user)?;
        let acl = entries.as_mut_ptr().cast::<ACL>();
        check(InitializeAcl(
            acl,
            size_of_val(&entries) as u32,
            ACL_REVISION,
        ))?;
        check(AddAccessAllowedAceEx(
            acl,
            ACL_REVISION,
            inherit,
            FILE_ALL_ACCESS,
            sid,
        ))?;
        let mut descriptor = SECURITY_DESCRIPTOR::default();
        let sd = (&raw mut descriptor).cast();
        check(InitializeSecurityDescriptor(
            sd,
            SECURITY_DESCRIPTOR_REVISION,
        ))?;
        check(SetSecurityDescriptorOwner(sd, sid, 0))?;
        check(SetSecurityDescriptorDacl(sd, 1, acl, 0))?;
        check(SetSecurityDescriptorControl(
            sd,
            SE_DACL_PROTECTED,
            SE_DACL_PROTECTED,
        ))?;
        let attrs = SECURITY_ATTRIBUTES {
            nLength: size_of::<SECURITY_ATTRIBUTES>() as u32,
            lpSecurityDescriptor: sd,
            bInheritHandle: 0,
        };
        create(&attrs, sid)
    }
}

/// Create a protected directory whose children inherit only this user's
/// access. Reject an unexpected directory without modifying its permissions.
pub fn private_directory(path: &Path) -> Result<()> {
    create_private(path, false)
}

pub(super) fn create_private(path: &Path, exclusive: bool) -> Result<()> {
    ensure!(
        !path.as_os_str().encode_wide().any(|u| u == 0),
        "Invalid directory name."
    );
    let name = wide(path);
    with_security(PRIVATE_INHERIT, |attrs, sid| unsafe {
        if let Err(e) = check(CreateDirectoryW(name.as_ptr(), attrs)) {
            if exclusive || e.kind() != io::ErrorKind::AlreadyExists {
                return Err(e.into());
            }
        }
        let dir = directory(path, READ_CONTROL)?;
        let mut descriptor = null_mut();
        let status = GetSecurityInfo(
            dir.as_raw_handle(),
            SE_FILE_OBJECT,
            OWNER_SECURITY_INFORMATION | DACL_SECURITY_INFORMATION,
            null_mut(),
            null_mut(),
            null_mut(),
            null_mut(),
            &mut descriptor,
        );
        if status != 0 {
            return Err(io::Error::from_raw_os_error(status as i32).into());
        }
        let valid = private_acl(descriptor, sid);
        LocalFree(descriptor);
        ensure!(
            valid,
            "Coset requires a folder with protected, owner-only permissions. Check the folder permissions or choose a local NTFS volume."
        );
        Ok(())
    })
}

#[cfg(test)]
#[test]
fn private_acl_requires_exact_owner_protection_and_child_permissions() -> Result<()> {
    use windows_sys::Win32::Security::Authorization::{
        ConvertStringSecurityDescriptorToSecurityDescriptorW, ConvertStringSidToSidW,
        SDDL_REVISION_1,
    };
    let mut user = null_mut();
    unsafe {
        // Use an artificial user SID, independent of the test machine's ACLs.
        check(ConvertStringSidToSidW(
            wide(Path::new("S-1-5-21-11-22-33-1001")).as_ptr(),
            &mut user,
        ))?;
        for (case, expected) in [
            ("O:@D:P(A;OICI;FA;;;@)", true),
            ("O:@D:(A;OICI;FA;;;@)", false),
            ("O:SYD:P(A;OICI;FA;;;@)", false),
            ("O:@D:P(A;OICI;FA;;;SY)", false),
            ("O:@D:P(A;OI;FA;;;@)", false),
            ("O:@D:P(A;CI;FA;;;@)", false),
            ("O:@D:P(A;OICI;FR;;;@)", false),
            ("O:@D:P(A;OICI;FA;;;SY)(A;OICI;FA;;;@)", false),
            ("O:@D:P(A;OICI;FA;;;@)(A;OICI;FR;;;WD)", false),
        ] {
            let text = case.replace('@', "S-1-5-21-11-22-33-1001");
            let mut sd = null_mut();
            check(ConvertStringSecurityDescriptorToSecurityDescriptorW(
                wide(Path::new(&text)).as_ptr(),
                SDDL_REVISION_1,
                &mut sd,
                null_mut(),
            ))?;
            let result = private_acl(sd, user);
            LocalFree(sd);
            assert_eq!(result, expected, "{case}");
        }
        LocalFree(user);
    }
    Ok(())
}
