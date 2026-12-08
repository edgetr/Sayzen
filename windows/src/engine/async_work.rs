//! Bounded independent work. No spawned tasks outlive the caller; results retain input order.
use futures_util::{stream, StreamExt, TryStreamExt};
use std::future::Future;

pub async fn try_map_ordered<I, O, E, F, Work>(inputs: Vec<I>, limit: usize, operation: F) -> Result<Vec<O>, E>
where
    F: Fn(I) -> Work,
    Work: Future<Output = Result<O, E>>,
{
    assert!(limit > 0);
    let mut results: Vec<(usize, O)> = stream::iter(inputs.into_iter().enumerate())
        .map(|(index, input)| {
            let work = operation(input);
            async move { work.await.map(|output| (index, output)) }
        })
        .buffer_unordered(limit)
        .try_collect().await?;
    results.sort_by_key(|(index, _)| *index);
    Ok(results.into_iter().map(|(_, output)| output).collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, atomic::{AtomicUsize, Ordering}};
    use tokio::sync::Semaphore;
    use std::time::Duration;

    struct Finished(Arc<AtomicUsize>);
    impl Drop for Finished { fn drop(&mut self) { self.0.fetch_add(1, Ordering::SeqCst); } }

    async fn wait_for(count: &AtomicUsize, target: usize) {
        tokio::time::timeout(Duration::from_secs(1), async {
            while count.load(Ordering::SeqCst) < target { tokio::task::yield_now().await; }
        }).await.expect("children started");
    }

    #[tokio::test]
    async fn bounded_work_replenishes_slots_and_keeps_input_order() {
        let started = Arc::new(AtomicUsize::new(0));
        let first = Arc::new(Semaphore::new(0));
        let later = Arc::new(Semaphore::new(0));
        let work = tokio::spawn({
            let started = started.clone(); let first = first.clone(); let later = later.clone();
            async move {
                try_map_ordered((0..8).collect(), 2, |index| {
                    let started = started.clone(); let first = first.clone(); let later = later.clone();
                    async move {
                        started.fetch_add(1, Ordering::SeqCst);
                        let _permit = if index == 0 { first.acquire().await } else { later.acquire().await }.unwrap();
                        Ok::<_, ()>(index)
                    }
                }).await.unwrap()
            }
        });
        wait_for(&started, 2).await;
        assert_eq!(started.load(Ordering::SeqCst), 2);
        later.add_permits(8);
        wait_for(&started, 8).await;
        first.add_permits(1);
        assert_eq!(work.await.unwrap(), (0..8).collect::<Vec<_>>());
    }

    #[tokio::test]
    async fn failure_drops_running_siblings_and_leaves_queued_work_alone() {
        let started = Arc::new(AtomicUsize::new(0));
        let finished = Arc::new(AtomicUsize::new(0));
        let release = Arc::new(Semaphore::new(0));
        let work = tokio::spawn({
            let started = started.clone(); let finished = finished.clone(); let release = release.clone();
            async move {
                try_map_ordered((0..8).collect(), 2, |index| {
                    let started = started.clone(); let finished = finished.clone(); let release = release.clone();
                    async move {
                        started.fetch_add(1, Ordering::SeqCst);
                        let _finished = Finished(finished);
                        if index == 0 {
                            let _permit = release.acquire().await.unwrap();
                            return Err::<(), _>("refused");
                        }
                        std::future::pending().await
                    }
                }).await
            }
        });
        wait_for(&started, 2).await;
        release.add_permits(1);
        assert_eq!(work.await.unwrap(), Err("refused"));
        assert_eq!(started.load(Ordering::SeqCst), 2);
        assert_eq!(finished.load(Ordering::SeqCst), 2);
    }

    #[tokio::test]
    async fn parent_cancellation_drops_all_active_children() {
        let started = Arc::new(AtomicUsize::new(0));
        let finished = Arc::new(AtomicUsize::new(0));
        let work = tokio::spawn({
            let started = started.clone(); let finished = finished.clone();
            async move {
                try_map_ordered((0..8).collect(), 2, |_| {
                    let started = started.clone(); let finished = finished.clone();
                    async move {
                        started.fetch_add(1, Ordering::SeqCst);
                        let _finished = Finished(finished);
                        std::future::pending::<Result<(), ()>>().await
                    }
                }).await
            }
        });
        wait_for(&started, 2).await;
        work.abort();
        assert!(work.await.unwrap_err().is_cancelled());
        assert_eq!(started.load(Ordering::SeqCst), 2);
        assert_eq!(finished.load(Ordering::SeqCst), 2);
    }
}
