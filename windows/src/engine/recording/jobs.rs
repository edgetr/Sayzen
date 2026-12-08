//! Bounded native work queue. Cancellation identities travel with jobs, including obsolete queued work.
use std::sync::mpsc;
use crate::engine::Cancellation;
pub(crate) fn queue<T>() -> (mpsc::SyncSender<T>, mpsc::Receiver<T>) { mpsc::sync_channel(4) }
pub(crate) fn current<T>(cancel: &Cancellation, run: impl FnOnce() -> T) -> Option<T> {
    if cancel.is_cancelled() { None } else { Some(run()) }
}
#[cfg(test)]
mod tests {
    #[test]
    fn obsolete_jobs_are_skipped_and_queue_is_bounded() {
        let (tx, rx) = super::queue();
        for _ in 0..4 { tx.try_send(1).unwrap(); }
        assert!(matches!(tx.try_send(1), Err(std::sync::mpsc::TrySendError::Full(_))));
        let obsolete = crate::engine::Cancellation::default();
        obsolete.cancel();
        for _ in rx.try_iter() { assert!(super::current(&obsolete, || panic!("obsolete inference ran")).is_none()); }
        assert_eq!(super::current(&Default::default(), || 42), Some(42));
    }
}
