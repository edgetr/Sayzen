//! Sayzen's secrets (the provider API keys, connections' tokens and the key that seals history and recordings)
//! in one file, `credentials.sealed`, sealed with AES-256-GCM under a 32-byte master key, as on the Mac
//! (Sources/Sayzen/Credentials.swift). On Windows the master key is kept by DPAPI for the signed-in user
//! (`Platform::master_key`); pages only ever learn whether a secret is saved.

use super::error::CommandError;
use aes_gcm::aead::{Aead, KeyInit, Payload};
use aes_gcm::{Aes256Gcm, Nonce};
use base64::Engine as _;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Arc, Mutex};

pub type MasterKey = [u8; 32];
pub type MasterKeySource = Arc<dyn Fn() -> Result<MasterKey, CommandError> + Send + Sync>;

const CONTEXT: &[u8] = b"sayzen-credentials-v1";
pub const FILE_NAME: &str = "credentials.sealed";
pub const HISTORY_ACCOUNT: &str = "history-key";

pub fn api_key_account(provider: &str) -> String { format!("{provider}-api-key") }
pub fn connection_account(server: &str) -> String { format!("connection-{server}") }

#[derive(Serialize, Deserialize, Clone, Default, PartialEq, Debug)]
struct Contents {
    version: u32,
    #[serde(with = "base64_map")]
    items: BTreeMap<String, Vec<u8>>,
}

mod base64_map {
    use super::*;
    use serde::{Deserializer, Serializer};
    pub fn serialize<S: Serializer>(map: &BTreeMap<String, Vec<u8>>, serializer: S) -> Result<S::Ok, S::Error> {
        let encoded: BTreeMap<&String, String> = map.iter().map(|(k, v)| (k, base64::engine::general_purpose::STANDARD.encode(v))).collect();
        encoded.serialize(serializer)
    }
    pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<BTreeMap<String, Vec<u8>>, D::Error> {
        let encoded = BTreeMap::<String, String>::deserialize(deserializer)?;
        encoded.into_iter()
            .map(|(k, v)| base64::engine::general_purpose::STANDARD.decode(v).map(|v| (k, v)).map_err(serde::de::Error::custom))
            .collect()
    }
}

enum State { Unloaded, Ready(MasterKey, Contents), Failed(CommandError) }

/// Every secret is read and written through this store. One that could not get the master key or open the
/// file refuses both, and never replaces the file.
pub struct CredentialStore {
    file: Option<PathBuf>,
    master: MasterKeySource,
    state: Mutex<State>,
}

fn unavailable() -> CommandError {
    CommandError::storage("Sayzen couldn't reach its saved keys. Restart Sayzen and try again.", "credentials_unavailable")
}
fn unreadable() -> CommandError {
    CommandError::storage("Sayzen's saved keys couldn't be read. The file was kept as it is.", "credentials_unreadable")
}

impl CredentialStore {
    pub fn new(file: Option<PathBuf>, master: MasterKeySource) -> Self {
        Self { file, master, state: Mutex::new(State::Unloaded) }
    }

    /// In memory, under a random key: for tests.
    #[cfg(test)]
    pub fn ephemeral() -> Self {
        let key: MasterKey = rand::random();
        Self::new(None, Arc::new(move || Ok(key)))
    }

    fn with_loaded<T>(&self, body: impl FnOnce(&MasterKey, &mut Contents, &Option<PathBuf>) -> Result<T, CommandError>) -> Result<T, CommandError> {
        let mut state = self.state.lock().unwrap();
        if matches!(*state, State::Unloaded) {
            *state = match self.load() { Ok((key, contents)) => State::Ready(key, contents), Err(error) if error.code == "credentials_unavailable" => return Err(error), Err(error) => State::Failed(error) };
        }
        match &mut *state {
            State::Ready(key, contents) => body(key, contents, &self.file),
            State::Failed(error) => Err(error.clone()),
            State::Unloaded => unreachable!(),
        }
    }

    fn load(&self) -> Result<(MasterKey, Contents), CommandError> {
        let key = (self.master)().map_err(|_| unavailable())?;
        let contents = match &self.file {
            Some(file) => match std::fs::read(file) {
                Ok(data) => open(&data, &key).ok_or_else(unreadable)?,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => Contents { version: 1, ..Default::default() },
                Err(_) => return Err(unreadable()),
            }
            _ => Contents { version: 1, ..Default::default() },
        };
        Ok((key, contents))
    }

    pub fn read(&self, account: &str) -> Result<Option<Vec<u8>>, CommandError> {
        self.with_loaded(|_, contents, _| Ok(contents.items.get(account).cloned()))
    }

    pub fn read_string(&self, account: &str) -> Result<Option<String>, CommandError> {
        Ok(self.read(account)?.and_then(|data| String::from_utf8(data).ok()))
    }

    pub fn contains(&self, account: &str) -> bool { self.read(account).ok().flatten().is_some() }

    pub fn write(&self, account: &str, value: &[u8]) -> Result<(), CommandError> {
        self.with_loaded(|key, contents, file| {
            let mut next = contents.clone();
            next.items.insert(account.to_owned(), value.to_vec());
            commit(file, key, &next)?;
            *contents = next;
            Ok(())
        })
    }

    pub fn remove(&self, account: &str) -> Result<(), CommandError> {
        self.with_loaded(|key, contents, file| {
            if !contents.items.contains_key(account) { return Ok(()); }
            let mut next = contents.clone();
            next.items.remove(account);
            commit(file, key, &next)?;
            *contents = next;
            Ok(())
        })
    }

    /// The key that seals history and recordings. With `create`, a new one is made only when there is none.
    pub fn history_key(&self, create: bool) -> Result<Option<[u8; 32]>, CommandError> {
        self.with_loaded(|key, contents, file| {
            if let Some(data) = contents.items.get(HISTORY_ACCOUNT) {
                let bytes: [u8; 32] = data.as_slice().try_into().map_err(|_| unreadable())?;
                return Ok(Some(bytes));
            }
            if !create { return Ok(None); }
            let made: [u8; 32] = rand::random();
            let mut next = contents.clone();
            next.items.insert(HISTORY_ACCOUNT.into(), made.to_vec());
            commit(file, key, &next)?;
            *contents = next;
            Ok(Some(made))
        })
    }
}

fn commit(file: &Option<PathBuf>, key: &MasterKey, contents: &Contents) -> Result<(), CommandError> {
    if let Some(file) = file {
        let data = seal(contents, key)?;
        super::settings::write_atomic(file, &data).map_err(|error| CommandError::storage(format!("Keys were not saved: {error}"), "write"))?;
    }
    Ok(())
}

/// `nonce (12) ‖ ciphertext ‖ tag (16)`, the layout of CryptoKit's `combined`.
fn seal(contents: &Contents, key: &MasterKey) -> Result<Vec<u8>, CommandError> {
    let plain = serde_json::to_vec(contents).map_err(|_| unreadable())?;
    seal_bytes(&plain, key, CONTEXT)
}

fn open(data: &[u8], key: &MasterKey) -> Option<Contents> {
    serde_json::from_slice(&open_bytes(data, key, CONTEXT)?).ok()
}

/// AES-256-GCM with a random nonce, authenticating `context`. Also seals History and recordings.
pub fn seal_bytes(plain: &[u8], key: &[u8; 32], context: &[u8]) -> Result<Vec<u8>, CommandError> {
    let cipher = Aes256Gcm::new(key.into());
    let nonce: [u8; 12] = rand::random();
    let sealed = cipher.encrypt(Nonce::from_slice(&nonce), Payload { msg: plain, aad: context }).map_err(|_| unreadable())?;
    let mut out = nonce.to_vec();
    out.extend_from_slice(&sealed);
    Ok(out)
}

pub fn open_bytes(data: &[u8], key: &[u8; 32], context: &[u8]) -> Option<Vec<u8>> {
    if data.len() < 12 + 16 { return None; }
    let cipher = Aes256Gcm::new(key.into());
    cipher.decrypt(Nonce::from_slice(&data[..12]), Payload { msg: &data[12..], aad: context }).ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_file() -> PathBuf { std::env::temp_dir().join(format!("sayzen-credentials-{}.sealed", uuid::Uuid::new_v4())) }

    #[test]
    fn secrets_survive_a_reopen_and_never_appear_in_the_file() {
        let file = temp_file();
        let key: MasterKey = rand::random();
        let store = CredentialStore::new(Some(file.clone()), Arc::new(move || Ok(key)));
        store.write(&api_key_account("anthropic"), b"sk-ant-secret").unwrap();
        let history = store.history_key(true).unwrap().unwrap();
        let raw = std::fs::read(&file).unwrap();
        assert!(!raw.windows(13).any(|w| w == b"sk-ant-secret"));
        let reopened = CredentialStore::new(Some(file.clone()), Arc::new(move || Ok(key)));
        assert_eq!(reopened.read_string("anthropic-api-key").unwrap().as_deref(), Some("sk-ant-secret"));
        assert_eq!(reopened.history_key(true).unwrap(), Some(history));
        reopened.remove("anthropic-api-key").unwrap();
        assert!(!reopened.contains("anthropic-api-key"));
        std::fs::remove_file(file).unwrap();
    }

    #[test]
    fn a_wrong_master_key_refuses_and_keeps_the_file() {
        let file = temp_file();
        let store = CredentialStore::new(Some(file.clone()), Arc::new(|| Ok([1; 32])));
        store.write("openai-api-key", b"sk-1").unwrap();
        let before = std::fs::read(&file).unwrap();
        let wrong = CredentialStore::new(Some(file.clone()), Arc::new(|| Ok([2; 32])));
        assert_eq!(wrong.read("openai-api-key").unwrap_err().code, "credentials_unreadable");
        assert!(wrong.write("openai-api-key", b"sk-2").is_err());
        assert_eq!(std::fs::read(&file).unwrap(), before);
        std::fs::remove_file(file).unwrap();
    }

    #[test]
    fn a_missing_master_key_refuses_everything() {
        let store = CredentialStore::new(None, Arc::new(|| Err(CommandError::invalid("no key"))));
        assert_eq!(store.read("x").unwrap_err().code, "credentials_unavailable");
        assert!(store.history_key(true).is_err());
    }

    #[test]
    fn sealed_bytes_are_bound_to_their_context() {
        let key = [7u8; 32];
        let sealed = seal_bytes(b"words", &key, b"history").unwrap();
        assert_eq!(open_bytes(&sealed, &key, b"history").as_deref(), Some(&b"words"[..]));
        assert!(open_bytes(&sealed, &key, b"other").is_none());
    }
}
