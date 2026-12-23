//! A file descriptor that one thread writes to wake another out of `poll`.

use rustix::event::{EventfdFlags, PollFd, PollFlags, Timespec, eventfd, poll};
use rustix::io::Errno;
use std::os::fd::{AsFd, OwnedFd};
use std::sync::Arc;
use std::time::{Duration, Instant};

#[derive(Clone)]
pub struct Waker(Arc<OwnedFd>);

impl Waker {
    pub fn new() -> Result<Waker, String> {
        eventfd(0, EventfdFlags::CLOEXEC | EventfdFlags::NONBLOCK).map(|f| Waker(Arc::new(f))).map_err(|e| format!("eventfd: {e}"))
    }

    pub fn wake(&self) {
        // It fails only when the count is full, and then the other thread is awake.
        let _ = rustix::io::write(&*self.0, &1u64.to_ne_bytes());
    }

    /// Waits until woken, until `other` is as asked, or until the time given. `other`'s answer.
    pub fn wait(&self, other: Option<(&dyn AsFd, PollFlags)>, until: Option<Instant>) -> Result<PollFlags, String> {
        let left = until.map(|t| t.saturating_duration_since(Instant::now()));
        // Rounded up: a wait that ends a moment early would be another turn of the loop.
        let limit = left.map(|d| d + Duration::from_millis(1)).map(|d| Timespec { tv_sec: d.as_secs().cast_signed(), tv_nsec: d.subsec_nanos().into() });
        let mut fds = vec![PollFd::new(&*self.0, PollFlags::IN)];
        if let Some((fd, flags)) = &other {
            fds.push(PollFd::from_borrowed_fd(fd.as_fd(), *flags));
        }
        match poll(&mut fds, limit.as_ref()) {
            Ok(_) | Err(Errno::INTR) => {}
            Err(e) => return Err(format!("poll: {e}")),
        }
        let _ = rustix::io::read(&*self.0, &mut [0; 8]);
        Ok(fds.get(1).map_or(PollFlags::empty(), PollFd::revents))
    }
}
