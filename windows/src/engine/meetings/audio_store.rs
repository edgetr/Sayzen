//! Per-session ciphertext only on disk; Drop removes chunks on success, error and cancellation.
use super::{error, CommandError};
use crate::engine::credentials::{open_bytes, seal_bytes};
use std::path::PathBuf;
const CONTEXT: &[u8] = b"sayzen-meeting-temp-v1";
#[derive(Default)]
pub(super) struct AudioStore {
    directory: Option<PathBuf>,
    key: [u8; 32],
    chunks: usize,
    pending: Vec<u8>,
}
impl AudioStore {
    pub fn append(&mut self, a: &[f32], b: &[f32]) -> Result<(), CommandError> {
        if self.directory.is_none() {
            let path =
                std::env::temp_dir().join(format!("sayzen-meeting-{}", uuid::Uuid::new_v4()));
            std::fs::create_dir(&path)
                .map_err(|_| error("audio", "Could not keep meeting audio"))?;
            self.directory = Some(path);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                std::fs::set_permissions(
                    self.directory.as_ref().unwrap(),
                    std::fs::Permissions::from_mode(0o700),
                )
                .map_err(|_| error("audio", "Could not protect audio folder"))?;
            }
            self.key = rand::random();
        }
        // Accumulate at most one second per track before sealing.
        for i in 0..a.len().max(b.len()) {
            self.pending
                .extend_from_slice(&a.get(i).copied().unwrap_or(0.).to_le_bytes());
            self.pending
                .extend_from_slice(&b.get(i).copied().unwrap_or(0.).to_le_bytes());
            if self.pending.len() == 16000 * 8 {
                self.flush()?;
            }
        }
        Ok(())
    }
    fn flush(&mut self) -> Result<(), CommandError> {
        let sealed = seal_bytes(&self.pending, &self.key, CONTEXT)?;
        std::fs::write(
            self.directory
                .as_ref()
                .unwrap()
                .join(self.chunks.to_string()),
            sealed,
        )
        .map_err(|_| error("audio", "Could not keep meeting audio"))?;
        self.pending.clear();
        self.chunks += 1;
        Ok(())
    }
    pub fn read(&self) -> Result<(Vec<f32>, Vec<f32>), CommandError> {
        let (mut a, mut b) = (vec![], vec![]);
        for i in 0..self.chunks {
            let data = std::fs::read(self.directory.as_ref().unwrap().join(i.to_string()))
                .map_err(|_| error("audio", "Could not read meeting audio"))?;
            let plain = open_bytes(&data, &self.key, CONTEXT)
                .ok_or_else(|| error("audio", "Could not open meeting audio"))?;
            for pair in plain.chunks_exact(8) {
                a.push(f32::from_le_bytes(pair[..4].try_into().unwrap()));
                b.push(f32::from_le_bytes(pair[4..].try_into().unwrap()));
            }
        }
        for pair in self.pending.chunks_exact(8) {
            a.push(f32::from_le_bytes(pair[..4].try_into().unwrap()));
            b.push(f32::from_le_bytes(pair[4..].try_into().unwrap()));
        }
        Ok((a, b))
    }
}
impl Drop for AudioStore {
    fn drop(&mut self) {
        if let Some(path) = self.directory.take() {
            let _ = std::fs::remove_dir_all(path);
        }
        self.key.fill(0);
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn encrypted_chunks_round_trip_and_are_removed_on_drop() {
        let mut s = AudioStore::default();
        s.append(&vec![0.25; 32001], &vec![-0.1; 32001]).unwrap();
        assert_eq!(s.chunks, 2);
        assert_eq!(s.pending.len(), 8);
        let path = s.directory.clone().unwrap();
        let bytes = std::fs::read(path.join("0")).unwrap();
        assert!(!bytes.windows(16).any(|w| w == [0, 0, 128, 62].repeat(4)));
        let (a, b) = s.read().unwrap();
        assert_eq!(a, vec![0.25; 32001]);
        assert_eq!(b, vec![-0.1; 32001]);
        drop(s);
        assert!(!path.exists());
    }
}
