//! Keep the window responsive while asynchronous work is in flight.
use std::{future::Future, time::Duration};
use tokio::runtime::Runtime;

pub(crate) struct DesktopExecutor(Option<Runtime>);

impl DesktopExecutor {
    fn runtime(&self) -> &Runtime {
        // Only Drop takes the value, with exclusive access to the executor.
        self.0.as_ref().expect("desktop runtime")
    }
}

impl iced::Executor for DesktopExecutor {
    fn new() -> std::io::Result<Self> {
        idrug_runtime::control_runtime().map(|runtime| Self(Some(runtime)))
    }

    fn spawn(&self, future: impl Future<Output = ()> + Send + 'static) {
        drop(self.runtime().spawn(future));
    }

    fn block_on<T>(&self, future: impl Future<Output = T>) -> T {
        self.runtime().block_on(future)
    }

    fn enter<R>(&self, f: impl FnOnce() -> R) -> R {
        let _guard = self.runtime().enter();
        f()
    }
}

impl Drop for DesktopExecutor {
    fn drop(&mut self) {
        // The window's Quit handler waits separately for the connection actor
        // and notification icon. This bound applies only to final GUI teardown.
        // A cancelled DNS lookup (getaddrinfo) can still be inside a blocking
        // Windows call. Runtime::drop would otherwise wait for it indefinitely.
        if let Some(runtime) = self.0.take() {
            runtime.shutdown_timeout(Duration::from_millis(1500));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use iced::Executor;

    #[test]
    fn desktop_executor_runs_timers_and_releases_workers() {
        let runtime = DesktopExecutor::new().unwrap();
        let (done, signal) = tokio::sync::oneshot::channel();
        let delay = runtime.enter(|| tokio::time::sleep(Duration::from_millis(1)));
        runtime.spawn(async move {
            delay.await;
            done.send(42).unwrap();
        });
        assert_eq!(runtime.block_on(signal).unwrap(), 42);
        assert!(runtime.runtime().metrics().num_workers() <= 4);
        drop(runtime);
    }
}
