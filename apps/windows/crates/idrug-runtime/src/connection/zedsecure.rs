use super::*;
use serde_json::{json, Value};
use std::path::Path;
use std::process::Stdio;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader, Lines};
use tokio::process::{Child, ChildStdout, Command};

pub(super) struct Backend {
    child: Child,
    output: Lines<BufReader<ChildStdout>>,
}

impl Backend {
    fn start(root: &Path) -> Result<Self> {
        let mut child = Command::new(root.join("ZedSecure.exe"))
            .current_dir(root)
            .arg("--idrug-backend")
            .creation_flags(0x08000000)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|_| ConnectionError::Process)?;
        let output = BufReader::new(child.stdout.take().ok_or(ConnectionError::Process)?).lines();
        Ok(Self { child, output })
    }

    async fn command(&mut self, request: Value) -> Result<Value> {
        let input = self.child.stdin.as_mut().ok_or(ConnectionError::Process)?;
        input
            .write_all(format!("{request}\n").as_bytes())
            .await
            .map_err(|_| ConnectionError::Process)?;
        loop {
            let line = self
                .output
                .next_line()
                .await
                .map_err(|_| ConnectionError::Process)?
                .ok_or(ConnectionError::Process)?;
            if let Some(reply) = line.strip_prefix("IDRUG_BACKEND ") {
                return serde_json::from_str(reply).map_err(|_| ConnectionError::Process);
            }
        }
    }
}

pub(super) async fn run(root: PathBuf, mut rx: watch::Receiver<Intent>, tx: watch::Sender<Status>) {
    // Start the desktop JVM while the user is choosing a profile.
    // Keep the existing lazy retry if the process cannot be started here.
    let mut backend = Backend::start(&root).ok();
    while rx.changed().await.is_ok() {
        let intent = rx.borrow_and_update().clone();
        let generation = intent.generation;
        let (phase, expected, command) = match intent.request {
            Some(request) => {
                let xray = matches!(&request.profile, Profile::Json(p) if p.summary().engine == idrug_core::config::Engine::Xray);
                let profile = match request.profile {
                    Profile::Json(profile) => {
                        let mut document = profile.backend_document().clone();
                        if let Some(resources) = profile.backend_resources() {
                            if let Err(error) = plan::expand_resources(&mut document, resources) {
                                publish(&tx, generation, Phase::Failed, 0, Some(error), None);
                                continue;
                            }
                        }
                        document.to_string()
                    }
                };
                (
                    Phase::Preparing,
                    "Connected",
                    json!({"command":"connect","profile":profile,"xray":xray}),
                )
            }
            None if backend.is_none() => {
                publish(&tx, generation, Phase::Idle, 0, None, None);
                continue;
            }
            None => (Phase::Stopping, "Idle", json!({"command":"disconnect"})),
        };
        publish(&tx, generation, phase, 0, None, None);
        let result = async {
            if backend.is_none() {
                backend = Some(Backend::start(&root)?);
            }
            let reply = backend
                .as_mut()
                .ok_or(ConnectionError::Process)?
                .command(command)
                .await?;
            if reply["state"] != expected {
                return Err(ConnectionError::TunUnavailable);
            }
            Ok(())
        }
        .await;
        if matches!(result, Err(ConnectionError::Process)) {
            backend = None;
        }
        if rx.borrow().generation == generation {
            match result {
                Ok(()) => publish(
                    &tx,
                    generation,
                    if expected == "Idle" {
                        Phase::Idle
                    } else {
                        Phase::Connected
                    },
                    0,
                    None,
                    None,
                ),
                Err(error) => publish(&tx, generation, Phase::Failed, 0, Some(error), None),
            }
        }
    }
    if let Some(mut backend) = backend {
        drop(backend.child.stdin.take());
        let _ = backend.child.wait().await;
    }
}
