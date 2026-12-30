//! Password accounts v1. OPAQUE is supplied by opaque-ke. Only protocol
//! messages cross the network. The export key wraps the account identity
//! locally, independent of both the password and this device's credential.
use crate::{authorship::valid_username, decode, encode};
use argon2::{Algorithm, Argon2, Params, Version};
use opaque_ke::{
    CipherSuite, ClientLogin, ClientLoginFinishParameters, ClientRegistration,
    ClientRegistrationFinishParameters, CredentialResponse, Identifiers, RegistrationResponse,
    Ristretto255, TripleDh,
};
use rand_core::OsRng;
use std::ffi::{c_char, c_int, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::ptr;
use zeroize::Zeroizing;

pub struct Suite;
impl CipherSuite for Suite {
    type OprfCs = Ristretto255;
    type KeyExchange = TripleDh<Ristretto255, sha2::Sha512>;
    type Ksf = Argon2<'static>;
}

pub fn identities(username: &str) -> Identifiers<'_> {
    Identifiers {
        client: Some(username.as_bytes()),
        server: Some(b"coset.petitnau.com/password/v1"),
    }
}

// Pin the KSF to the protocol version. Never accept costs from the peer.
fn ksf() -> Argon2<'static> {
    let params = Params::new(64 * 1024, 3, 4, None).expect("fixed Argon2id parameters");
    Argon2::new(Algorithm::Argon2id, Version::V0x13, params)
}

enum Step {
    Create(ClientRegistration<Suite>),
    Login(Box<ClientLogin<Suite>>),
}

pub struct Exchange {
    username: String,
    password: Zeroizing<Vec<u8>>,
    request: CString,
    step: Option<Step>,
}

impl Exchange {
    fn new(create: bool, username: &str, password: &[u8]) -> Option<Self> {
        if !valid_username(username) || !(1..=1024).contains(&password.len()) {
            return None;
        }
        let (step, request) = if create {
            let r = ClientRegistration::<Suite>::start(&mut OsRng, password).ok()?;
            (Step::Create(r.state), encode(&r.message.serialize()))
        } else {
            let r = ClientLogin::<Suite>::start(&mut OsRng, password).ok()?;
            (
                Step::Login(Box::new(r.state)),
                encode(&r.message.serialize()),
            )
        };
        Some(Self {
            username: username.to_owned(),
            password: Zeroizing::new(password.to_vec()),
            request: CString::new(request).ok()?,
            step: Some(step),
        })
    }

    fn finish(&mut self, response: &str, login: &str, key: &mut [u8]) -> Option<CString> {
        let step = self.step.take()?;
        if response.len() > 1024 || key.len() != 32 {
            return None;
        }
        let bytes = decode(response).ok()?;
        let ids = identities(&self.username);
        let ksf = ksf();
        let (message, export) = match step {
            Step::Create(start) => {
                let r = start
                    .finish(
                        &mut OsRng,
                        &self.password,
                        RegistrationResponse::deserialize(&bytes).ok()?,
                        ClientRegistrationFinishParameters::new(ids, Some(&ksf)),
                    )
                    .ok()?;
                (encode(&r.message.serialize()), Zeroizing::new(r.export_key))
            }
            Step::Login(start) => {
                if login.len() != 43 || decode(login).ok()?.len() != 32 {
                    return None;
                }
                // Authorize this particular new device in the OPAQUE transcript.
                let r = start
                    .finish(
                        &mut OsRng,
                        &self.password,
                        CredentialResponse::deserialize(&bytes).ok()?,
                        ClientLoginFinishParameters::new(Some(login.as_bytes()), ids, Some(&ksf)),
                    )
                    .ok()?;
                (encode(&r.message.serialize()), Zeroizing::new(r.export_key))
            }
        };
        key.copy_from_slice(&export[..32]);
        CString::new(message).ok()
    }
}

/// # Safety
/// username is a NUL-terminated UTF-8 string. bytes is readable for len
/// bytes. The returned pointer is exclusively owned until destroy.
#[no_mangle]
pub unsafe extern "C" fn coset_password_start(
    create: c_int,
    username: *const c_char,
    bytes: *const u8,
    len: usize,
) -> *mut Exchange {
    catch_unwind(|| {
        if username.is_null() || bytes.is_null() || !(1..=1024).contains(&len) {
            return None;
        }
        let who = CStr::from_ptr(username).to_str().ok()?;
        let exchange = Exchange::new(create != 0, who, std::slice::from_raw_parts(bytes, len))?;
        Some(Box::into_raw(Box::new(exchange)))
    })
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// Handle is live. Returned string is borrowed until destroy.
#[no_mangle]
pub unsafe extern "C" fn coset_password_request(handle: *const Exchange) -> *const c_char {
    (*handle).request.as_ptr()
}

/// # Safety
/// Handle is live and exclusively held. Inputs are NUL-terminated UTF-8.
/// key is writable for exactly 32 bytes. Free the result with coset_release.
#[no_mangle]
pub unsafe extern "C" fn coset_password_finish(
    handle: *mut Exchange,
    response: *const c_char,
    login: *const c_char,
    key: *mut u8,
) -> *mut c_char {
    catch_unwind(AssertUnwindSafe(|| {
        if response.is_null() || login.is_null() || key.is_null() {
            return None;
        }
        let exchange = handle.as_mut()?;
        let response = CStr::from_ptr(response).to_str().ok()?;
        let login = CStr::from_ptr(login).to_str().ok()?;
        let message = exchange.finish(response, login, std::slice::from_raw_parts_mut(key, 32))?;
        Some(message.into_raw())
    }))
    .ok()
    .flatten()
    .unwrap_or(ptr::null_mut())
}

/// # Safety
/// Release a non-null handle from coset_password_start exactly once.
#[no_mangle]
pub unsafe extern "C" fn coset_password_destroy(handle: *mut Exchange) {
    if !handle.is_null() {
        drop(Box::from_raw(handle));
    }
}
