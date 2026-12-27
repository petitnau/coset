//! One local endpoint per project. Authentication is established before
//! either side exchanges documents, credentials, or commands.
use anyhow::Result;
use std::path::Path;

#[cfg(unix)]
pub(crate) use tokio::net::UnixListener as Listener;
#[cfg(unix)]
pub use tokio::net::UnixStream as Client;

#[cfg(unix)]
pub async fn connect(path: &Path) -> Result<Client> {
    Ok(Client::connect(path).await?)
}

#[cfg(windows)]
pub(crate) use pipe::Listener;
#[cfg(windows)]
pub use pipe::{connect, Client};

/// Byte-mode named pipes have no write-half shutdown. A record separator
/// cannot occur unescaped in a JSON line, so it marks ordered stdin EOF
/// *inside* the local transport only. The client keeps receiving receipts.
#[cfg(windows)]
pub const END: &str = "\x1e";

#[cfg(windows)]
mod pipe {
    use super::*;
    use std::path::PathBuf;
    pub use tokio::net::windows::named_pipe::NamedPipeClient as Client;
    use tokio::net::windows::named_pipe::{ClientOptions, NamedPipeServer, ServerOptions};

    pub async fn connect(path: &Path) -> Result<Client> {
        use windows_sys::Win32::{
            Foundation::ERROR_PIPE_BUSY, Storage::FileSystem::SECURITY_ANONYMOUS,
        };
        let mut options = ClientOptions::new();
        // Tokio sets SECURITY_SQOS_PRESENT as well. A server must not
        // impersonate an editor while its process owner is being checked.
        options.security_qos_flags(SECURITY_ANONYMOUS);
        let mut retries = 20;
        let client = loop {
            match options.open(path) {
                Ok(client) => break client,
                Err(e) if e.raw_os_error() == Some(ERROR_PIPE_BUSY as i32) && retries > 0 => {
                    // Simultaneous editors can arrive before accept() has
                    // installed the following instance. Reuse this agent.
                    retries -= 1;
                    tokio::time::sleep(std::time::Duration::from_millis(25)).await;
                }
                Err(e) => return Err(e.into()),
            }
        };
        coset_files::verify_pipe_server(&client)?;
        Ok(client)
    }

    pub(crate) struct Listener {
        path: PathBuf,
        next: NamedPipeServer,
    }

    impl Listener {
        fn create(path: &Path, first: bool) -> Result<NamedPipeServer> {
            coset_files::with_private_pipe_security(|attrs| unsafe {
                // The user SID, ACL and descriptor live through this call.
                ServerOptions::new()
                    .first_pipe_instance(first)
                    .reject_remote_clients(true)
                    .create_with_security_attributes_raw(path, attrs)
            })
        }

        pub(crate) fn bind(path: &Path) -> Result<Self> {
            Ok(Self {
                path: path.into(),
                next: Self::create(path, true)?,
            })
        }

        pub(crate) async fn accept(&mut self) -> Result<(NamedPipeServer, ())> {
            self.next.connect().await?;
            // Hold the name continuously, including between editors.
            let next = Self::create(&self.path, false)?;
            Ok((std::mem::replace(&mut self.next, next), ()))
        }
    }
}
