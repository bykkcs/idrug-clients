//! Opt-in measurement build. Only synthetic UI states; no Application, Store or VPN.
use super::*;
use std::{cell::RefCell, time::Instant};

#[derive(serde::Serialize)]
struct Sample {
    name: &'static str,
    #[serde(skip)]
    start: Instant,
    frames_us: Vec<u64>,
    duration_us: u64,
}

thread_local! {
    static SAMPLES: RefCell<Vec<Sample>> = const { RefCell::new(Vec::new()) };
}

pub(super) fn frame() {
    SAMPLES.with_borrow_mut(|samples| {
        if let Some(sample) = samples.last_mut() {
            sample
                .frames_us
                .push(sample.start.elapsed().as_micros() as u64);
        }
    });
}

pub(super) fn begin(app: &mut Desktop, args: &[String]) -> Task<Message> {
    let option = |flag: &str, default, max| {
        args.windows(2)
            .find(|pair| pair[0] == flag)
            .and_then(|pair| pair[1].parse::<usize>().ok())
            .unwrap_or(default)
            .clamp(default, max)
    };
    let rounds = option("--motion-rounds", 1, 10);
    let original = app.entries.len();
    let count = option("--motion-locations", original, 2000);
    for i in original..count {
        let mut entry = app.entries[i % original].clone();
        entry.id = format!("visual:extra-{i}");
        entry.location_key = format!("visual-extra-{i}");
        entry.name = format!("{} · {i}", entry.name);
        entry.location_name.clone_from(&entry.name);
        entry.selected = false;
        app.entries.push(entry);
    }
    schedule(0, rounds, 750)
}

fn schedule(step: usize, rounds: usize, delay: u64) -> Task<Message> {
    Task::perform(
        async move { tokio::time::sleep(Duration::from_millis(delay)).await },
        move |_| Message::MotionStep(step, rounds),
    )
}

const STEPS: &[(&str, u64)] = &[
    ("idle", 500),
    ("select", 650),
    ("expand", 600),
    ("collapse", 600),
    ("settings", 850),
    ("switch-off", 650),
    ("switch-on", 650),
    ("gaming", 850),
    ("retarget", 55),
    ("locations", 850),
    ("modal-in", 650),
    ("modal-out", 650),
    ("toast-in", 600),
    ("toast-out", 600),
    ("starting", 700),
    ("ready", 650),
    ("offline", 650),
    ("settled", 550),
];

pub(super) fn step(app: &mut Desktop, index: usize, rounds: usize) -> Task<Message> {
    assert!(app.visual_fixture && app.animate_fixture && app.app.is_none());
    SAMPLES.with_borrow_mut(|samples| {
        if let Some(sample) = samples.last_mut() {
            sample.duration_us = sample.start.elapsed().as_micros() as u64;
        }
    });
    let round = index / STEPS.len();
    let action_index = index % STEPS.len();
    let target = |n: usize| if n.is_multiple_of(2) { 2 } else { 0 };
    if action_index == 0 && round > 0 {
        let selected = app.entries[target(round - 1)].selected
            && app.entries.iter().filter(|e| e.selected).count() == 1;
        if app.page != Page::Connections
            || app.pending_page.is_some()
            || app.current_modal().is_some()
            || app.fading_modal.is_some()
            || !app.notice.is_empty()
            || app.details
            || !app.auto_update
            || !selected
            || app.status.phase != Phase::Idle
        {
            eprintln!("Motion scenario did not settle. Page {:?}, pending {:?}, modal {}, notice {}, selection {}",
                app.page, app.pending_page, app.current_modal().is_some() || app.fading_modal.is_some(),
                !app.notice.is_empty(), selected);
            std::process::exit(2);
        }
        if round == rounds {
            let output = app.capture.as_ref().unwrap().with_extension("motion.json");
            SAMPLES.with_borrow(|samples| {
                std::fs::write(output, serde_json::to_vec(samples).unwrap()).unwrap();
            });
            return app.update(Message::Capture);
        }
    }
    let (name, delay) = STEPS[action_index];
    SAMPLES.with_borrow_mut(|samples| {
        samples.push(Sample {
            name,
            start: Instant::now(),
            frames_us: Vec::with_capacity(180),
            duration_us: 0,
        });
    });
    let action = match name {
        "select" => {
            let id = app.entries[target(round)].id.clone();
            app.pending_selection = Some((id.clone(), false));
            Message::SelectionSaved(app.selection_generation, id, Ok(()))
        }
        "expand" | "collapse" => Message::Details,
        "settings" => Message::Navigate(Page::Settings),
        "switch-off" | "switch-on" => Message::AutoUpdate(name == "switch-on"),
        "gaming" => Message::Navigate(Page::Gaming),
        "retarget" => Message::Navigate(Page::Apps),
        "locations" => Message::Navigate(Page::Connections),
        "modal-in" => Message::Close,
        "modal-out" => Message::Dismiss,
        "toast-in" => {
            app.set_notice("Список подключений обновлён", NoticeTone::Success);
            return schedule(index + 1, rounds, delay);
        }
        "toast-out" => Message::DismissNotice,
        "starting" | "ready" | "offline" => {
            app.status = Status::default();
            if name == "starting" {
                app.status.phase = Phase::Preparing;
            } else if name == "ready" {
                app.status.phase = Phase::Connected;
                app.status.health.state = HealthState::Healthy;
                app.status.health.last_success_unix_ms = Some(1);
                app.status.evidence = Some(connection::Evidence {
                    proxy_https: true,
                    adapter: true,
                    route: true,
                    dns_udp_v4: true,
                    https_v4: true,
                });
            }
            return schedule(index + 1, rounds, delay);
        }
        _ => return schedule(index + 1, rounds, delay),
    };
    Task::batch([app.update(action), schedule(index + 1, rounds, delay)])
}
