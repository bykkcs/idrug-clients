//! Read-only Windows Security log attribution for failed split handshakes.
use super::SplitStats;
use std::time::{Duration, Instant};
use tokio::task::JoinHandle;
use windows_sys::Win32::{
    Foundation::{GetLastError, ERROR_NO_MORE_ITEMS},
    System::EventLog::{
        EvtClose, EvtNext, EvtQuery, EvtQueryChannelPath, EvtQueryReverseDirection,
    },
};

#[derive(Default)]
pub(super) struct SplitAudit {
    started: Option<Instant>,
    last_query: Option<Instant>,
    pending: Option<JoinHandle<Result<bool, u32>>>,
    last_result: Option<Result<bool, u32>>,
}

impl SplitAudit {
    pub(super) fn start() -> Self {
        Self {
            started: Some(Instant::now()),
            ..Default::default()
        }
    }

    pub(super) async fn sample(&mut self) -> SplitStats {
        let mut stats = SplitStats::capture();
        if self.pending.as_ref().is_some_and(JoinHandle::is_finished) {
            if let Some(task) = self.pending.take() {
                self.last_result = task.await.ok();
            }
        }
        match self.last_result {
            Some(Ok(found)) => stats.wfp_drop_recorded = Some(found),
            Some(Err(code)) => stats.wfp_query_error = Some(code),
            None => {}
        }
        let port = zeltun::ffi::TCP_RELAY_PORT.load(std::sync::atomic::Ordering::Relaxed) as u16;
        if port > 0
            && stats.tcp_syn_injected > stats.tcp_syn_ack_seen
            && stats.accepted_tcp == 0
            && self.pending.is_none()
            && !matches!(self.last_result, Some(Ok(true)) | Some(Err(_)))
            && self
                .last_query
                .is_none_or(|t| t.elapsed() >= Duration::from_secs(15))
        {
            let window = self
                .started
                .map_or(0, |t| t.elapsed().as_millis())
                .min(120_000);
            self.last_query = Some(Instant::now());
            self.pending = Some(tokio::task::spawn_blocking(move || lookup(port, window)));
        }
        stats
    }
}

fn lookup(port: u16, window_ms: u128) -> Result<bool, u32> {
    let channel: Vec<u16> = "Security\0".encode_utf16().collect();
    let local = super::super::plan::TUN_V4;
    let peer = super::SPLIT_GATEWAY;
    let query = format!("*[System[(EventID=5152 or EventID=5157) and TimeCreated[timediff(@SystemTime) <= {window_ms}]]] and *[EventData[Data[@Name='Protocol']='6' and Data[@Name='SourceAddress']='{peer}' and Data[@Name='DestAddress']='{local}' and Data[@Name='DestPort']='{port}']]\0");
    let query: Vec<u16> = query.encode_utf16().collect();
    unsafe {
        let handle = EvtQuery(
            0,
            channel.as_ptr(),
            query.as_ptr(),
            EvtQueryChannelPath | EvtQueryReverseDirection,
        );
        if handle == 0 {
            return Err(GetLastError());
        }
        let mut event = 0;
        let mut count = 0;
        let result = if EvtNext(handle, 1, &mut event, 1000, 0, &mut count) == 0 {
            match GetLastError() {
                ERROR_NO_MORE_ITEMS => Ok(false),
                error => Err(error),
            }
        } else {
            if count == 1 {
                EvtClose(event);
            }
            Ok(count == 1)
        };
        EvtClose(handle);
        result
    }
}
