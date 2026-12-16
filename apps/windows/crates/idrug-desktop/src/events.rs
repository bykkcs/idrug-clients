//! Adapt native tray events and committed account changes to Iced.
use super::*;
use iced::futures::stream;
use notify::{Event, RecommendedWatcher, RecursiveMode, Watcher};

pub(super) fn tray() -> Task<Message> {
    use iced::futures::SinkExt;
    use idrug_runtime::tray::{Event, Tray};
    // recv().await is cancellation-safe. A blocking recv kept Tokio alive
    // indefinitely if the Windows tray thread still held a sender on exit.
    Task::stream(iced::stream::channel(8, async move |mut output| {
        let (tray, mut events) = match Tray::create().await {
            Ok(pair) => pair,
            Err(error) => {
                let _ = output.send(Message::TrayUnavailable(error)).await;
                return;
            }
        };
        if output
            .send(Message::TrayReady(Arc::new(tray)))
            .await
            .is_err()
        {
            return;
        }
        while let Some(event) = events.recv().await {
            let message = match event {
                Event::Show => Message::Show,
                Event::Toggle => Message::Action(Action::Power),
                Event::Quit => Message::Quit,
            };
            if output.send(message).await.is_err() {
                return;
            }
        }
        let _ = output
            .send(Message::TrayUnavailable("Трей Windows недоступен"))
            .await;
    }))
}

pub(super) fn account(app: Arc<Application>) -> Task<Message> {
    // Store commits atomically replace state.json. Watch its parent so a rename
    // cannot detach the observer. Coalesce bursts while a snapshot is in flight.
    let path = app.root.join("state.json");
    let (tx, rx) = tokio::sync::watch::channel(true);
    let watch = RecommendedWatcher::new(
        move |result: notify::Result<Event>| match result {
            Ok(event) if event.need_rescan() || event.paths.contains(&path) => {
                tx.send_modify(|_| {});
            }
            Err(_) => {
                tx.send_replace(false);
            }
            _ => {}
        },
        notify::Config::default(),
    )
    .and_then(|mut w| {
        w.watch(&app.root, RecursiveMode::NonRecursive)?;
        Ok(w)
    })
    .ok();
    let changes = stream::unfold(
        (watch, rx, app, None),
        |(mut watch, mut rx, app, mut last)| async move {
            loop {
                let snapshot = app.store.lock().ok().and_then(|store| {
                    let revision = store.revision();
                    if last == Some(revision) {
                        return None;
                    }
                    let data = store.get("profile").unwrap_or(Value::Null);
                    Some((
                        revision,
                        idrug_runtime::public_profile::public_profile(&data),
                        store.get("userId").is_some(),
                    ))
                });
                if let Some((revision, profile, signed_in)) = snapshot {
                    last = Some(revision);
                    let gaming = app.account.gaming_profile().is_ok();
                    return Some((
                        Message::AccountSnapshot(revision, profile, signed_in, gaming),
                        (watch, rx, app, last),
                    ));
                }
                if watch.is_some() {
                    if rx.changed().await.is_err() || !*rx.borrow_and_update() {
                        watch = None;
                    }
                } else {
                    // A failed native watcher must not leave the account view stale.
                    tokio::time::sleep(Duration::from_millis(500)).await;
                }
            }
        },
    );
    Task::run(changes, |message| message)
}
