//! Connection sign-ins, sealed in the credential store under `connection-<server id>` (`ConnectionVault`).
//! Refreshes run one at a time per connection, so two tool calls never spend the same refresh token twice, and a
//! token goes only to the address it was signed in for.

use super::oauth::{self, OAuthError, OAuthGrant};
use crate::engine::credentials::{connection_account, CredentialStore};
use crate::engine::tools::McpError;
use crate::engine::{Platform, Surface};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};

/// The sign-in a connection was opened with. Its requests use that sign-in's tokens only: after "Sign in again"
/// (perhaps as another account) a request still under way fails instead of finishing with the new account's token.
#[derive(Default)]
pub struct SignInPin(Mutex<Option<u64>>);

impl SignInPin {
    /// Whether `current` is the pinned sign-in, pinning it on first use.
    pub fn check(&self, current: u64) -> bool {
        let mut pinned = self.0.lock().unwrap();
        match *pinned { Some(generation) => generation == current, None => { *pinned = Some(current); true } }
    }
}

#[derive(Default)]
struct Inner {
    /// Changes whenever a sign-in is saved or removed, so a refresh for an earlier sign-in never replaces a newer one.
    generations: HashMap<String, u64>,
    counter: u64,
    /// Sign-ins that ended (a refresh refused): Settings shows "Sign in again" for them.
    expired: HashSet<String>,
    refreshing: HashMap<String, Arc<tokio::sync::Mutex<()>>>,
}

pub struct Vault {
    store: Arc<CredentialStore>,
    platform: Arc<dyn Platform>,
    inner: Mutex<Inner>,
    /// Held from checking a sign-in's generation to writing or removing it, so a refresh that finishes as the person
    /// disconnects or signs in again can never bring the old sign-in back. Never held across a network request.
    writes: Mutex<()>,
}

impl Vault {
    pub fn new(store: Arc<CredentialStore>, platform: Arc<dyn Platform>) -> Self { Self { store, platform, inner: Mutex::default(), writes: Mutex::new(()) } }

    fn changed(&self) { self.platform.emit(Some(Surface::Main), "connections-changed", Value::Null); }

    fn bump(&self, id: &str) {
        let mut inner = self.inner.lock().unwrap();
        inner.counter += 1;
        let next = inner.counter;
        inner.generations.insert(id.to_owned(), next);
    }

    fn generation(&self, id: &str) -> u64 {
        let mut inner = self.inner.lock().unwrap();
        if let Some(generation) = inner.generations.get(id) { return *generation; }
        inner.counter += 1;
        let next = inner.counter;
        inner.generations.insert(id.to_owned(), next);
        next
    }

    pub fn grant(&self, id: &str) -> Option<OAuthGrant> {
        self.store.read(&connection_account(id)).ok().flatten().and_then(|data| serde_json::from_slice(&data).ok())
    }

    /// A new sign-in: any refresh of the one before it is abandoned.
    pub fn save(&self, grant: &OAuthGrant, id: &str) -> Result<(), McpError> {
        let _writing = self.writes.lock().unwrap();
        self.bump(id);
        self.write(grant, id)
    }

    pub fn remove(&self, id: &str) -> Result<(), McpError> {
        let _writing = self.writes.lock().unwrap();
        self.bump(id);
        self.store.remove(&connection_account(id))?;
        self.inner.lock().unwrap().expired.remove(id);
        self.changed();
        Ok(())
    }

    fn write(&self, grant: &OAuthGrant, id: &str) -> Result<(), McpError> {
        let data = serde_json::to_vec(grant).map_err(|_| McpError::ProtocolFailure)?;
        self.store.write(&connection_account(id), &data)?;
        self.inner.lock().unwrap().expired.remove(id);
        self.changed();
        Ok(())
    }

    /// The access token to send, refreshed first when it is about to expire or `refresh` asks (after a 401).
    /// `resource` is the server's address now: tokens signed in for another address are never sent to it.
    pub async fn access_token(&self, id: &str, refresh: bool, resource: Option<&str>, pin: Option<&SignInPin>) -> Result<String, McpError> {
        let current = self.grant(id).filter(|g| resource.is_none() || g.resource.as_deref() == resource).ok_or(McpError::OAuth(OAuthError::SignInNeeded))?;
        let generation = self.generation(id);
        if pin.is_some_and(|p| !p.check(generation)) { return Err(McpError::Changed); }
        if !refresh && !current.needs_refresh(oauth::now()) { return Ok(current.access_token); }
        let lock = self.inner.lock().unwrap().refreshing.entry(id.to_owned()).or_default().clone();
        let _one_at_a_time = lock.lock().await;
        // A sign-in saved or removed meanwhile wins: a pinned request stops; any other uses the newer sign-in.
        if self.generation(id) != generation {
            if pin.is_some() { return Err(McpError::Changed); }
            return self.grant(id).map(|g| g.access_token).ok_or(McpError::OAuth(OAuthError::SignInNeeded));
        }
        // Another call refreshed while this one waited: its token is the answer.
        if let Some(latest) = self.grant(id).filter(|latest| latest != &current) { return Ok(latest.access_token); }
        match oauth::refresh(&current).await {
            Ok(next) => {
                let writing = self.writes.lock().unwrap();
                if self.generation(id) != generation {
                    drop(writing);
                    if pin.is_some() { return Err(McpError::Changed); }
                    return self.grant(id).map(|g| g.access_token).ok_or(McpError::OAuth(OAuthError::SignInNeeded));
                }
                // Saved whenever anything changed: a rotated refresh token or a new expiry matters as much as the token.
                if self.grant(id).as_ref() != Some(&next) { self.write(&next, id)?; }
                drop(writing);
                Ok(next.access_token)
            }
            Err(error) => {
                if error == McpError::OAuth(OAuthError::SignInNeeded) && self.generation(id) == generation && self.inner.lock().unwrap().expired.insert(id.to_owned()) {
                    self.changed();
                }
                Err(error)
            }
        }
    }
}
