//! Roll back a failed native clipboard publication before returning its error.
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn replace<E>(empty: impl FnOnce() -> Result<(), E>, write: impl FnOnce() -> Result<(), E>, restore: impl FnOnce() -> Result<(), E>) -> Result<(), E> {
    empty()?;
    if let Err(error) = write() {
        restore()?;
        return Err(error);
    }
    Ok(())
}
#[cfg(test)]
mod tests {
    #[test]
    fn failed_publication_restores_previous_contents() {
        use std::cell::RefCell;
        let clipboard = RefCell::new("previous");
        let result = super::replace(|| { *clipboard.borrow_mut() = ""; Ok(()) }, || Err("write failed"), || { *clipboard.borrow_mut() = "previous"; Ok(()) });
        assert_eq!(result, Err("write failed"));
        assert_eq!(*clipboard.borrow(), "previous");
    }
}
