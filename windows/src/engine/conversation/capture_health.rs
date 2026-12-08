//! A capture thread that exits without being asked to stop has failed, including an unwind.
use std::sync::atomic::{AtomicBool, Ordering};

pub struct CaptureExit<'a> {
    pub running: &'a AtomicBool,
    pub lost: &'a AtomicBool,
}

impl Drop for CaptureExit<'_> {
    fn drop(&mut self) {
        if self.running.load(Ordering::SeqCst) { self.lost.store(true, Ordering::SeqCst); }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn capture_errors_and_panics_are_reported_as_lost() {
        for panic in [false, true] {
            let running = AtomicBool::new(true);
            let lost = AtomicBool::new(false);
            let _ = std::panic::catch_unwind(|| {
                let _exit = CaptureExit { running: &running, lost: &lost };
                if panic { panic!("simulated capture failure"); }
            });
            assert!(lost.load(Ordering::SeqCst));
        }
    }

    #[test]
    fn a_requested_stop_is_not_a_device_failure() {
        let running = AtomicBool::new(true);
        let lost = AtomicBool::new(false);
        {
            let _exit = CaptureExit { running: &running, lost: &lost };
            running.store(false, Ordering::SeqCst);
        }
        assert!(!lost.load(Ordering::SeqCst));
    }
}
