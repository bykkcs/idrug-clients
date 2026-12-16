#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]
mod appearance;
mod events;
mod executor;
mod icons;
#[cfg(feature = "motion-lab")]
mod motion_lab;
mod theme;
use iced::{
    widget::{button, container, scrollable, space, text_editor},
    window, Element, Fill, Font, Size, Subscription, Task, Theme,
};
use idrug_runtime::{
    application::Application,
    connection::{
        self,
        plan::{SplitMode, WebsiteMode},
        HealthState, NetworkPolicy, Phase, Status,
    },
    http::Method,
    library::{Entry, LibraryError, SourceSummary},
};
use serde_json::{json, Value};
use std::{path::PathBuf, sync::Arc, time::Duration};
use theme::Material;

fn has_active_tunnel(status: &Status) -> bool {
    status.phase == Phase::Connected
        || (status.phase == Phase::Verifying && status.health.last_success_unix_ms.is_some())
}

fn has_quality_warning(status: &Status) -> bool {
    has_active_tunnel(status) && !status.traffic_ready()
}

// Complex shaping retains the bundled family for Cyrillic and mixed-script labels.
fn text<'a>(content: impl iced::widget::text::IntoFragment<'a>) -> iced::widget::Text<'a> {
    iced::widget::text(content)
        .shaping(iced::widget::text::Shaping::Advanced)
        .line_height(1.5)
}

fn text_input<'a>(placeholder: &str, value: &str) -> iced::widget::TextInput<'a, Message> {
    iced::widget::text_input(placeholder, value).style(|theme: &Theme, status| {
        let m = Material::palette(theme.palette().background.r > 0.5);
        let focused = matches!(status, iced::widget::text_input::Status::Focused { .. });
        iced::widget::text_input::Style {
            background: m.surface_container_lowest.into(),
            border: iced::Border {
                radius: 12.0.into(),
                width: if focused { 2. } else { 1. },
                color: if focused { m.primary } else { m.outline },
            },
            icon: m.muted,
            placeholder: m.muted,
            value: m.text,
            selection: m.secondary_container,
        }
    })
}
fn editor_style(
    theme: &Theme,
    status: iced::widget::text_editor::Status,
) -> iced::widget::text_editor::Style {
    let m = Material::palette(theme.palette().background.r > 0.5);
    let focused = matches!(status, iced::widget::text_editor::Status::Focused { .. });
    iced::widget::text_editor::Style {
        background: m.surface_container_lowest.into(),
        border: iced::Border {
            radius: 12.0.into(),
            width: if focused { 2. } else { 1. },
            color: if focused { m.primary } else { m.outline },
        },
        placeholder: m.muted,
        value: m.text,
        selection: m.secondary_container,
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Page {
    Gaming,
    Apps,
    Connections,
    Account,
    Family,
    Support,
    Settings,
}
#[derive(Clone, Debug)]
enum Action {
    Power,
    Disconnect,
    Gaming,
    StartVpn,
    AccountData,
    Login,
    Logout,
    Refresh,
    Devices,
    DeleteDevice(String),
    Family,
    InviteFamily,
    RemoveFamily(String),
    LeaveFamily,
    Referrals,
    SupportRead,
    SupportSend(String, String),
    SupportClose,
    Promo(u32, String),
    Pay(u32, String),
    RemoveSource(String),
    Diagnostic,
    RunningApps,
    CheckUpdate,
    DownloadUpdate,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Default)]
pub enum NoticeTone {
    #[default]
    Info,
    Success,
    Error,
}

pub fn sanitize_error(raw: &str) -> String {
    let lower = raw.to_lowercase();
    if lower.contains("devicelimit")
        || lower.contains("device_limit")
        || lower.contains("лимит устройств")
        || lower.contains("too_many_devices")
        || lower.contains("hwid_limit")
    {
        "Лимит устройств подписки исчерпан. Отключите старые устройства в разделе «Аккаунт».".into()
    } else if lower.contains("выберите профиль") || lower.contains("добавьте подписку")
    {
        "Добавьте подписку или войдите через idrug.pw".into()
    } else if lower.contains("отключите vpn перед") {
        "Отключите VPN перед проверкой задержки".into()
    } else if lower.contains("сеанс входа истёк") || lower.contains("сессия истекла")
    {
        "Сессия входа истекла. Попробуйте войти снова.".into()
    } else if lower.contains("список приложений") {
        raw.trim().to_string()
    } else if lower.contains("xray")
        || lower.contains("vless")
        || lower.contains("awg")
        || lower.contains("amnezia")
        || lower.contains("tun")
        || lower.contains("wintun")
        || lower.contains("socks")
        || lower.contains("ядра")
        || lower.contains("трафика")
        || lower.contains("сетевую проверку")
        || lower.contains("привилегированный")
        || lower.contains("очистку ресурсов")
        || lower.contains("команда отменена")
        || lower.contains("процесс ядра")
        || lower.contains("конфигурац")
        || lower.contains("broker")
        || lower.contains("timeout")
        || lower.contains("probe")
    {
        "Не удалось подключиться. Проверьте интернет и попробуйте снова.".into()
    } else {
        raw.trim().to_string()
    }
}

#[derive(Clone, Debug)]
enum UiOperation {
    Import,
    Command { action: Action, background: bool },
}
impl UiOperation {
    fn changes_library(&self) -> bool {
        matches!(
            self,
            Self::Import
                | Self::Command {
                    action: Action::Refresh
                        | Action::Login
                        | Action::Logout
                        | Action::RemoveSource(_),
                    ..
                }
        )
    }

    fn resource_key(&self) -> Option<&'static str> {
        match self {
            Self::Command { action, .. } => match action {
                Action::AccountData => Some("account"),
                Action::Devices | Action::DeleteDevice(_) => Some("devices"),
                Action::Family
                | Action::InviteFamily
                | Action::RemoveFamily(_)
                | Action::LeaveFamily => Some("family"),
                Action::Referrals => Some("referrals"),
                Action::SupportRead | Action::SupportSend(..) | Action::SupportClose => {
                    Some("support")
                }
                Action::RunningApps => Some("apps"),
                Action::CheckUpdate | Action::DownloadUpdate => Some("update"),
                _ => None,
            },
            _ => None,
        }
    }
    fn success(&self, value: &Value) -> Option<(String, NoticeTone)> {
        match self {
            Self::Import => Some(("Подписка успешно добавлена".into(), NoticeTone::Success)),
            Self::Command {
                background: true, ..
            } => None,
            Self::Command { action, .. } => match action {
                Action::Refresh => {
                    Some(("Список подключений обновлён".into(), NoticeTone::Success))
                }
                Action::Logout => Some(("Вы вышли из аккаунта".into(), NoticeTone::Info)),
                Action::DeleteDevice(_) => {
                    Some(("Устройство отвязано".into(), NoticeTone::Success))
                }
                Action::RemoveSource(_) => Some(("Источник удалён".into(), NoticeTone::Success)),
                Action::Disconnect => Some(("VPN отключён".into(), NoticeTone::Info)),
                Action::Pay(..) | Action::Diagnostic => value["result"]
                    .as_str()
                    .map(|s| (s.to_owned(), NoticeTone::Success)),
                _ => None,
            },
        }
    }
}
#[derive(Clone, Copy, PartialEq, Eq)]
enum QuitState {
    Ready,
    Stopping,
    Unconfirmed,
}

#[derive(Clone, Debug)]
enum Message {
    #[cfg(feature = "motion-lab")]
    MotionStep(usize, usize),
    Loaded(Result<Arc<Application>, String>),
    Due(Deadline),
    MeasureLatency,
    LatencySample(u64, String, Option<u64>, Option<&'static str>),
    LatenciesMeasured(u64, Result<idrug_runtime::latency::Results, String>),
    ModalHidden,
    NoticeHidden(std::time::Instant),
    ConnectionStatus(Status),
    Resize(Size),
    WindowOpened(window::Id, Size),
    FocusNext(bool),
    RendererInfo {
        backend: String,
        adapter: String,
    },
    Navigate(Page),
    PageHidden(Page),
    PublicIp(u64, Result<String, String>),
    Select(String),
    SelectionSaved(u64, String, Result<(), String>),
    Favorite(String, bool),
    FavoriteSaved(String, bool, Result<(), String>),
    Filter(String),
    OpenImport,
    CloseImport,
    Edit(text_editor::Action),
    SupportEdit(text_editor::Action),
    SelectSupportTopic(String),
    SupportNewTicket,
    SupportBackToTopics,
    Paste,
    Pasted(Option<String>),
    Import,
    ImportFile(PathBuf),
    Action(Action),
    Background(Action),
    Completed(u64, UiOperation, Result<Value, String>),
    AccountSnapshot(u64, Value, bool, bool),
    Theme,
    Dismiss,
    DismissNotice,
    CheckProxy,
    ProxyChecked(
        u64,
        bool,
        Result<Option<idrug_runtime::proxy_recovery::Conflict>, String>,
    ),
    ConfirmProxy,
    ProxyRepaired(Result<bool, String>),
    Lan(bool),
    Quic(bool),
    Split(SplitMode),
    Website(WebsiteMode),
    ApplyProfile(idrug_runtime::preferences::SplitProfile),
    SaveProfile,
    DeleteProfile,
    Startup(bool),
    Preference(&'static str, Value),
    OpenUrl(&'static str),
    Copy(String),
    ListDialog(bool),
    RenameList(String),
    GamingPower,
    AutoUpdate(bool),
    ToggleApp(String, bool),
    Apps(String),
    AddApps,
    Field(&'static str, String),
    Close,
    Quit,
    InstallUpdate,
    UpdateFailed(String),
    Show,
    TrayReady(Arc<idrug_runtime::tray::Tray>),
    TrayUnavailable(&'static str),
    TrayStopped(bool),
    Closed(Result<(), String>),
    ExitAfterCleanupFailure,
    Capture,
    Captured(window::Screenshot),
    Window(&'static str),
    Details,
    CardMenu(String),
    VisualReady,
}
#[derive(Clone, Copy, Hash, Debug, PartialEq, Eq)]
enum Deadline {
    PublicIp,
    Notice,
    Updates,
    Support,
    Refresh,
}

fn deadline_stream(
    &(kind, when): &(Deadline, std::time::Instant),
) -> impl iced::futures::Stream<Item = Message> + use<> {
    iced::futures::stream::once(async move {
        tokio::time::sleep_until(when.into()).await;
        Message::Due(kind)
    })
}

struct Desktop {
    app: Option<Arc<Application>>,
    page: Page,
    pending_page: Option<Page>,
    fading_modal: Option<appearance::Modal>,
    public_ip: Option<String>,
    ip_epoch: u64,
    ip_pending: Option<u64>,
    ip_checked: Option<std::time::Instant>,
    entries: Vec<Entry>,
    sources: Vec<SourceSummary>,
    status: Status,
    policy: NetworkPolicy,
    saved_policy: NetworkPolicy,
    light: bool,
    pub(crate) notice: String,
    pub(crate) notice_tone: NoticeTone,
    pub(crate) notice_since: std::time::Instant,
    hiding_notice: bool,
    account_profile: Value,
    account_revision: u64,
    authenticated: bool,
    gaming_ready: bool,
    resource_errors: std::collections::BTreeMap<String, String>,
    busy: bool,
    power_task: Option<iced::task::Handle>,
    import_task: Option<iced::task::Handle>,
    operation_generation: u64,
    proxy_epoch: u64,
    proxy_prompt: Option<idrug_runtime::proxy_recovery::Conflict>,
    proxy_dismissed: Option<idrug_runtime::proxy_recovery::Conflict>,
    filter: String,
    importing: bool,
    editor: text_editor::Content,
    support_editor: text_editor::Content,
    device_id: String,
    member_id: String,
    message: String,
    promo: String,
    duration: String,
    app_input: String,
    split_profiles: Vec<idrug_runtime::preferences::SplitProfile>,
    selected_split: Option<idrug_runtime::preferences::SplitProfile>,
    profile_name: String,
    startup: bool,
    auto_connect: bool,
    auto_update: bool,
    last_update_check: std::time::Instant,
    last_refresh: std::time::Instant,
    tray: Option<Arc<idrug_runtime::tray::Tray>>,
    hidden_to_tray: bool,
    close_to_tray: bool,
    start_minimized: bool,
    minimize_to_tray: bool,
    startup_mode: String,
    close_behavior: String,
    close_dialog: bool,
    quit_state: QuitState,
    installing_update: bool,
    list_dialog: bool,
    rename_profile_id: Option<String>,
    resources: std::collections::BTreeMap<String, Value>,
    promo_quote: Value,
    details: bool,
    card_menu: Option<String>,
    visual_fixture: bool,
    animate_fixture: bool,
    latencies: std::collections::BTreeMap<String, Option<u64>>,
    pub(crate) measuring_latency: bool,
    pending_selection: Option<(String, bool)>,
    selection_generation: u64,
    pending_favorites: std::collections::BTreeSet<String>,
    latency_task: Option<iced::task::Handle>,
    latency_generation: u64,
    latency_errors: std::collections::BTreeMap<String, &'static str>,
    pub(crate) support_topic: String,
    pub(crate) support_topic_selected: bool,
    last_support_poll: std::time::Instant,
    booted: std::time::Instant,
    viewport: Size,
    window_id: Option<window::Id>,
    gaming_requested: bool,
    regular_vpn_requested: bool,
    gaming_generation: Option<u64>,
    pending_gaming_notice: Option<u64>,
    capture: Option<PathBuf>,
}
fn renderer_info() -> Task<Message> {
    iced::system::information().map(|info| Message::RendererInfo {
        backend: info.graphics_backend,
        adapter: info.graphics_adapter,
    })
}

fn main() -> iced::Result {
    if let Some(code) = connection::broker_entry() {
        std::process::exit(if code == std::process::ExitCode::SUCCESS {
            0
        } else {
            1
        });
    }
    let fixture = std::env::args().any(|a| a == "--visual-fixture");
    let area = if fixture {
        None
    } else {
        idrug_runtime::system::window_work_area()
    };
    let size = area
        .map(|(w, h)| Size::new(w.min(1280.), (h - 8.).min(840.)))
        .unwrap_or(Size::new(1280., 840.));
    iced::application(Desktop::boot, Desktop::update, Desktop::view)
        .title("iDRUG Connections")
        .settings(iced::Settings {
            default_text_size: theme::typography::LABEL.into(),
            // On Windows, schedule motion on the event loop instead of
            // blocking input on the swap chain. See appearance::frame.
            vsync: !cfg!(windows),
            ..iced::Settings::default()
        })
        .font(include_bytes!("../../../assets/fonts/MaterialSans-Regular.ttf").as_slice())
        .font(include_bytes!("../../../assets/fonts/MaterialSans-Medium.ttf").as_slice())
        .font(include_bytes!("../../../assets/fonts/MaterialSans-Semibold.ttf").as_slice())
        .default_font(theme::typography::FACE)
        .window(window::Settings {
            size,
            min_size: Some(Size::new(size.width.min(1024.), size.height.min(700.))),
            decorations: false,
            icon: window::icon::from_rgba(
                include_bytes!(concat!(env!("OUT_DIR"), "/window.rgba")).to_vec(),
                32,
                32,
            )
            .ok(),
            exit_on_close_request: false,
            ..window::Settings::default()
        })
        .theme(|s: &Desktop| Material::iced_theme(s.light))
        .style(|s: &Desktop, _| {
            let m = Material::palette(s.light);
            iced::theme::Style {
                background_color: m.surface,
                text_color: m.text,
            }
        })
        .subscription(Desktop::subscription)
        .executor::<executor::DesktopExecutor>()
        .run()
}
impl Desktop {
    fn boot() -> (Self, Task<Message>) {
        let args = std::env::args().collect::<Vec<_>>();
        let capture = args
            .windows(2)
            .find(|v| v[0] == "--capture")
            .map(|v| PathBuf::from(&v[1]));
        (
            Self {
                app: None,
                page: args
                    .windows(2)
                    .find(|v| v[0] == "--page")
                    .map(|v| match v[1].as_str() {
                        "settings" => Page::Settings,
                        "apps" => Page::Apps,
                        "account" => Page::Account,
                        "family" => Page::Family,
                        "support" => Page::Support,
                        "gaming" => Page::Gaming,
                        _ => Page::Connections,
                    })
                    .unwrap_or(Page::Connections),
                pending_page: None,
                fading_modal: None,
                public_ip: None,
                ip_epoch: 0,
                ip_pending: None,
                ip_checked: None,
                entries: vec![],
                sources: vec![],
                status: Status::default(),
                policy: NetworkPolicy::default(),
                saved_policy: NetworkPolicy::default(),
                light: args.iter().any(|v| v == "--light"),
                notice: String::new(),
                notice_tone: NoticeTone::default(),
                notice_since: std::time::Instant::now(),
                hiding_notice: false,
                account_profile: Value::Null,
                account_revision: 0,
                authenticated: false,
                gaming_ready: false,
                resource_errors: Default::default(),
                busy: false,
                power_task: None,
                import_task: None,
                operation_generation: 0,
                proxy_epoch: 0,
                proxy_prompt: None,
                proxy_dismissed: None,
                filter: String::new(),
                importing: false,
                editor: text_editor::Content::new(),
                support_editor: text_editor::Content::new(),
                device_id: String::new(),
                member_id: String::new(),
                message: String::new(),
                promo: String::new(),
                duration: "30".into(),
                app_input: String::new(),
                split_profiles: vec![],
                selected_split: None,
                profile_name: String::new(),
                startup: false,
                auto_connect: false,
                auto_update: true,
                last_update_check: std::time::Instant::now(),
                last_refresh: std::time::Instant::now(),
                tray: None,
                hidden_to_tray: false,
                close_to_tray: true,
                start_minimized: false,
                minimize_to_tray: false,
                startup_mode: "none".into(),
                close_behavior: "ask".into(),
                close_dialog: false,
                quit_state: QuitState::Ready,
                installing_update: false,
                list_dialog: false,
                rename_profile_id: None,
                resources: Default::default(),
                promo_quote: Value::Null,
                details: false,
                card_menu: None,
                latencies: std::collections::BTreeMap::new(),
                measuring_latency: false,
                pending_selection: None,
                selection_generation: 0,
                pending_favorites: Default::default(),
                latency_task: None,
                latency_generation: 0,
                latency_errors: Default::default(),
                support_topic: "connection".into(),
                support_topic_selected: false,
                last_support_poll: std::time::Instant::now(),
                visual_fixture: args.iter().any(|v| v == "--visual-fixture"),
                animate_fixture: args.iter().any(|v| v == "--animate-fixture"),
                booted: std::time::Instant::now(),
                viewport: Size::new(1280., 840.),
                window_id: None,
                gaming_requested: false,
                regular_vpn_requested: false,
                gaming_generation: None,
                pending_gaming_notice: None,
                capture,
            },
            if args.iter().any(|v| v == "--visual-fixture") {
                Task::done(Message::VisualReady)
            } else {
                Task::perform(
                    async { Application::load_desktop().map(Arc::new) },
                    Message::Loaded,
                )
            },
        )
    }
    fn subscription(&self) -> Subscription<Message> {
        let mut subscriptions = vec![iced::event::listen_with(|event, status, id| match event {
            iced::Event::Keyboard(iced::keyboard::Event::KeyPressed {
                key: iced::keyboard::Key::Named(iced::keyboard::key::Named::Escape),
                ..
            }) if status == iced::event::Status::Ignored => Some(Message::Dismiss),
            iced::Event::Keyboard(iced::keyboard::Event::KeyPressed {
                key: iced::keyboard::Key::Named(iced::keyboard::key::Named::Tab),
                modifiers,
                ..
            }) if status == iced::event::Status::Ignored => {
                Some(Message::FocusNext(modifiers.shift()))
            }
            iced::Event::Window(window::Event::Resized(size)) => Some(Message::Resize(size)),
            iced::Event::Window(window::Event::Opened { size, .. }) => {
                Some(Message::WindowOpened(id, size))
            }
            iced::Event::Window(window::Event::CloseRequested) => Some(Message::Close),
            iced::Event::Window(window::Event::FileDropped(path)) => {
                Some(Message::ImportFile(path))
            }
            _ => None,
        })];
        for (kind, when) in self.deadlines().into_iter().flatten() {
            subscriptions.push(Subscription::run_with((kind, when), deadline_stream));
        }
        Subscription::batch(subscriptions)
    }

    fn deadlines(&self) -> [Option<(Deadline, std::time::Instant)>; 5] {
        if self.quit_state != QuitState::Ready {
            return [None; 5];
        }
        let ready = self.app.is_some() && !self.busy;
        let ip_due = self.app.is_some()
            && matches!(
                self.status.phase,
                Phase::Idle | Phase::Connected | Phase::Failed
            )
            && self.ip_pending != Some(self.ip_epoch);
        [
            ip_due.then(|| {
                (
                    Deadline::PublicIp,
                    self.ip_checked
                        .map(|t| t + Duration::from_secs(60))
                        .unwrap_or(self.booted),
                )
            }),
            (!self.notice.is_empty() && !self.hiding_notice).then(|| {
                (
                    Deadline::Notice,
                    self.notice_since + Duration::from_millis(4200),
                )
            }),
            (ready && self.auto_update).then(|| {
                (
                    Deadline::Updates,
                    self.last_update_check + Duration::from_secs(3600),
                )
            }),
            (ready && self.page == Page::Support).then(|| {
                (
                    Deadline::Support,
                    self.last_support_poll + Duration::from_secs(4),
                )
            }),
            ready.then(|| {
                (
                    Deadline::Refresh,
                    self.last_refresh + Duration::from_secs(300),
                )
            }),
        ]
    }
    pub(crate) fn set_notice(&mut self, text: impl Into<String>, tone: NoticeTone) {
        self.hiding_notice = false;
        self.notice = text.into();
        self.notice_tone = tone;
        self.notice_since = std::time::Instant::now();
    }
    fn hide_notice(&mut self) {
        self.hiding_notice = self.animations_enabled() && !self.notice.is_empty();
        if !self.hiding_notice {
            self.notice.clear();
        }
    }
    pub(crate) fn notify_error(&mut self, raw: &str) {
        let clean = sanitize_error(raw);
        self.set_notice(clean, NoticeTone::Error);
    }
    fn check_proxy(&mut self, active: bool, manual: bool) -> Task<Message> {
        self.proxy_epoch = self.proxy_epoch.wrapping_add(1);
        let epoch = self.proxy_epoch;
        Task::perform(idrug_runtime::proxy_recovery::inspect(active), move |r| {
            Message::ProxyChecked(epoch, manual, r)
        })
    }
    // Only one disk commit is allowed in flight. Rapid clicks replace the
    // pending destination and only the final committed selection can connect.
    fn persist_selection(&mut self, id: String) -> Task<Message> {
        let Some(app) = &self.app else {
            return Task::none();
        };
        let library = app.library.clone();
        self.selection_generation = self.selection_generation.wrapping_add(1);
        let generation = self.selection_generation;
        let target = id.clone();
        Task::perform(
            async move {
                tokio::task::spawn_blocking(move || library.select(&target))
                    .await
                    .map_err(|_| "Не удалось сохранить выбор сервера")?
                    .map_err(|e| e.to_string())
            },
            move |result| Message::SelectionSaved(generation, id.clone(), result),
        )
    }

    fn stop_latency(&mut self) {
        self.latency_generation = self.latency_generation.wrapping_add(1);
        self.measuring_latency = false;
        if let Some(task) = self.latency_task.take() {
            task.abort();
        }
    }

    fn replace_entries(&mut self, entries: Vec<Entry>) {
        // A location keeps its ID when its endpoint or Smart rules change.
        // Pings belong to a specific document, unlike selection and favorites.
        if self.measuring_latency || !self.latencies.is_empty() || !self.latency_errors.is_empty() {
            let old = self
                .entries
                .iter()
                .map(|e| (e.id.as_str(), &e.revision))
                .collect::<std::collections::BTreeMap<_, _>>();
            let unchanged = entries
                .iter()
                .filter(|e| old.get(e.id.as_str()).copied() == Some(&e.revision))
                .map(|e| e.id.as_str())
                .collect::<std::collections::BTreeSet<_>>();
            if self.measuring_latency && unchanged.len() != old.len() {
                self.stop_latency();
            }
            self.latencies
                .retain(|id, _| unchanged.contains(id.as_str()));
            self.latency_errors
                .retain(|id, _| unchanged.contains(id.as_str()));
        }
        self.card_menu = self
            .card_menu
            .take()
            .filter(|id| entries.iter().any(|e| e.id == *id));
        self.entries = entries;
    }

    fn reload(&mut self) {
        if let Some(app) = &self.app {
            match (app.library.entries(), app.library.sources()) {
                (Ok(e), Ok(s)) => {
                    self.replace_entries(e);
                    self.sources = s;
                }
                (Err(e), _) | (_, Err(e)) => self.notify_error(&e.to_string()),
            }
        }
    }
    fn vpn_action(&self, action: Action, phase: Phase) -> Result<Action, LibraryError> {
        // Resolve a toggle once. Stop must stay available if a refresh has
        // removed the running profile, even if the status changes meanwhile.
        if matches!(action, Action::Power) && !matches!(phase, Phase::Idle | Phase::Failed) {
            return Ok(Action::Disconnect);
        }
        if matches!(action, Action::Power | Action::StartVpn) {
            if self.entries.is_empty() {
                return Err(LibraryError::Empty);
            }
            if !self.entries.iter().any(|entry| entry.selected) {
                return Err(LibraryError::NoSelection);
            }
        }
        Ok(action)
    }
    fn policy_restart_needed(&mut self) -> bool {
        if self.saved_policy == self.policy {
            return false;
        }
        self.saved_policy.clone_from(&self.policy);
        // Stopping is also published while swapping profiles. User intent decides
        // whether a second edit should supersede the in-flight restart.
        self.quit_state == QuitState::Ready && self.regular_vpn_requested
    }

    fn apply_saved_policy(&mut self) -> Task<Message> {
        if self.policy_restart_needed() {
            return self.update(Message::Action(Action::StartVpn));
        }
        Task::none()
    }

    fn add_applications(&mut self, items: &[&str]) -> bool {
        if items.is_empty()
            || items.len() > 256
            || items
                .iter()
                .any(|name| !NetworkPolicy::valid_application(name))
        {
            self.notify_error("Укажите имя EXE или полный локальный путь. Для WSL используйте режим «Все приложения».");
            return false;
        }
        let mut next = self.policy.apps.clone();
        for &name in items {
            let key = name.to_lowercase();
            let basename = NetworkPolicy::application_name(&key);
            if key.contains('\\') {
                // A deliberate path selection upgrades an old name-only rule.
                next.retain(|old| old.to_lowercase() != basename);
            } else if next
                .iter()
                .any(|old| NetworkPolicy::application_name(old).to_lowercase() == key)
            {
                continue;
            }
            if !next.iter().any(|old| old.to_lowercase() == key) {
                if next.len() >= 256 {
                    self.notify_error("Можно выбрать до 256 приложений.");
                    return false;
                }
                next.push(name.to_owned());
            }
        }
        self.policy.apps = next;
        true
    }

    fn save_policy(&mut self) -> Task<Message> {
        if let Some(app) = self.app.clone() {
            if let Err(e) = self.policy.validate() {
                self.notify_error(&e.to_string());
                return Task::none();
            }
            let result = app
                .store
                .lock()
                .map_err(|_| "Хранилище занято".to_owned())
                .and_then(|mut s| {
                    idrug_runtime::preferences::save_policy(&mut s, &self.policy, self.light)
                });
            match result {
                Err(e) => self.notify_error(&e),
                Ok(profiles) => {
                    self.selected_split = self
                        .selected_split
                        .as_ref()
                        .and_then(|current| profiles.iter().find(|p| p.id == current.id))
                        .or_else(|| profiles.first())
                        .cloned();
                    self.split_profiles = profiles;
                    return self.apply_saved_policy();
                }
            }
        }
        Task::none()
    }

    fn update(&mut self, message: Message) -> Task<Message> {
        let old_modal = self.current_modal();
        let task = self.handle(message);
        if self.current_modal().is_some() || !self.animations_enabled() {
            self.fading_modal = None;
        } else if old_modal.is_some() {
            self.fading_modal = old_modal;
        }
        task
    }

    fn finish_exit(&mut self) -> Task<Message> {
        self.quit_state = QuitState::Stopping;
        if let Some(tray) = self.tray.take() {
            return Task::perform(async move { tray.shutdown().await }, Message::TrayStopped);
        }
        iced::exit()
    }

    fn handle(&mut self, message: Message) -> Task<Message> {
        // Ignore queued actions from the tray, timers and completed imports
        // after Quit. In particular a late callback must never restart the VPN.
        if self.quit_state != QuitState::Ready {
            let window_event = matches!(
                &message,
                Message::Show
                    | Message::Resize(_)
                    | Message::WindowOpened(..)
                    | Message::Window("drag")
            );
            let allowed = match self.quit_state {
                QuitState::Stopping => {
                    matches!(&message, Message::Closed(_) | Message::TrayStopped(_))
                        || (self.installing_update && matches!(&message, Message::UpdateFailed(_)))
                }
                QuitState::Unconfirmed => {
                    matches!(
                        &message,
                        Message::Quit
                            | Message::Close
                            | Message::Dismiss
                            | Message::ExitAfterCleanupFailure
                            | Message::TrayReady(_)
                            | Message::TrayUnavailable(_)
                            | Message::FocusNext(_)
                    ) || (self.visual_fixture
                        && matches!(
                            &message,
                            Message::RendererInfo { .. } | Message::Capture | Message::Captured(_)
                        ))
                }
                QuitState::Ready => true,
            };
            if !window_event && !allowed {
                return Task::none();
            }
        }
        let background = matches!(&message, Message::Background(_));
        match message {
            Message::Loaded(result) => {
                let mut events_task = Task::none();
                match result {
                    Ok(app) => {
                        if let Ok(store) = app.store.lock() {
                            if let Some(v) = store.get("networkPolicy") {
                                if let Ok(p) = serde_json::from_value(v) {
                                    self.policy = p;
                                }
                            }
                            self.light = store.get("theme") == Some(json!("light"));
                            self.startup = store.get("startup") == Some(json!(true));
                            self.auto_update = store.get("autoUpdate") != Some(json!(false));
                            self.start_minimized = store.get("startMinimized") == Some(json!(true));
                            self.minimize_to_tray =
                                store.get("minimizeToTray") == Some(json!(true));
                            self.startup_mode = store
                                .get("startupConnectionMode")
                                .and_then(|v| v.as_str().map(str::to_owned))
                                .unwrap_or_else(|| {
                                    if store.get("autoConnect") == Some(json!(true)) {
                                        "vpn".into()
                                    } else {
                                        "none".into()
                                    }
                                });
                            self.close_behavior = store
                                .get("closeBehavior")
                                .and_then(|v| v.as_str().map(str::to_owned))
                                .unwrap_or_else(|| "ask".into());
                            self.auto_connect = self.startup_mode != "none";
                            self.close_to_tray = !matches!(
                                store
                                    .get("closeBehavior")
                                    .and_then(|v| v.as_str().map(str::to_owned))
                                    .as_deref(),
                                Some("quit" | "exit")
                            );
                            self.split_profiles =
                                idrug_runtime::preferences::profiles(&store).unwrap_or_default();
                            self.selected_split = self
                                .split_profiles
                                .iter()
                                .find(|p| store.get("activeSplitProfileId") == Some(json!(&p.id)))
                                .cloned();
                            if store.get("networkPolicy").is_none() {
                                if let Some(p) = &self.selected_split {
                                    self.policy = p.policy.clone();
                                }
                            }
                        }
                        self.policy.remove_legacy_wsl();
                        self.saved_policy = self.policy.clone();
                        self.app_input.clear();
                        self.account_profile = app.account.public_profile();
                        self.authenticated = app.account.signed_in();
                        self.gaming_ready = app.account.gaming_profile().is_ok();
                        self.app = Some(app);
                        events_task = events::tray();
                        self.notice.clear();
                        self.reload();
                    }
                    Err(e) => self.set_notice(e, NoticeTone::Error),
                }
                let connection_events = self
                    .app
                    .as_ref()
                    .map(|app| {
                        Task::run(
                            iced::futures::stream::unfold(
                                app.connection.subscribe(),
                                |mut receiver| async move {
                                    receiver.changed().await.ok()?;
                                    let status = receiver.borrow_and_update().clone();
                                    Some((status, receiver))
                                },
                            ),
                            Message::ConnectionStatus,
                        )
                    })
                    .unwrap_or_else(Task::none);
                let account_events = self
                    .app
                    .clone()
                    .map(events::account)
                    .unwrap_or_else(Task::none);
                let renderer = if self.app.is_some() {
                    renderer_info()
                } else {
                    Task::none()
                };
                let connection_events =
                    Task::batch([connection_events, events_task, account_events, renderer]);
                if self.capture.is_some() {
                    return Task::batch([
                        connection_events,
                        Task::perform(
                            async { tokio::time::sleep(Duration::from_secs(2)).await },
                            |_| Message::Capture,
                        ),
                    ]);
                }
                if self.app.is_some()
                    && self.auto_connect
                    && !std::env::args().any(|v| v == "--safe-mode")
                {
                    let start = self.update(if self.startup_mode == "gaming" {
                        Message::GamingPower
                    } else {
                        Message::Action(Action::Power)
                    });
                    return Task::batch([connection_events, start]);
                }
                if std::env::args()
                    .any(|v| v == "--minimized" || (v == "--startup" && self.start_minimized))
                {
                    return Task::batch([
                        connection_events,
                        window::latest().then(|id| match id {
                            Some(id) => window::minimize(id, true),
                            None => Task::none(),
                        }),
                    ]);
                }
                return connection_events;
            }
            Message::ConnectionStatus(status) => {
                if self.power_task.is_some() {
                    return Task::none();
                }
                let status = self
                    .app
                    .as_ref()
                    .map_or(status, |app| app.connection.status());
                if status.generation >= self.status.generation {
                    if let Some(generation) = self.pending_gaming_notice {
                        if generation < status.generation
                            || (generation == status.generation
                                && matches!(status.phase, Phase::Failed | Phase::Idle))
                        {
                            self.pending_gaming_notice = None;
                        } else if generation == status.generation && status.traffic_ready() {
                            self.pending_gaming_notice = None;
                            self.set_notice("Игровое подключение включено", NoticeTone::Success);
                        }
                    }
                    // A background quality check keeps ownership of the same
                    // tunnel. Preserve its last observed IP; only a real new
                    // lifecycle/attempt invalidates asynchronous address results.
                    let new_lifecycle = self.status.generation != status.generation
                        || self.status.attempt != status.attempt
                        || (self.status.phase != status.phase
                            && matches!(
                                status.phase,
                                Phase::Idle
                                    | Phase::Stopping
                                    | Phase::Recovering
                                    | Phase::Failed
                                    | Phase::Preparing
                            ));
                    if new_lifecycle {
                        self.ip_epoch = self.ip_epoch.wrapping_add(1);
                        self.public_ip = None;
                        self.ip_checked = None;
                    }
                    let failed = (status.phase == Phase::Failed
                        && self.status.phase != Phase::Failed)
                        || (status.health.state == HealthState::Degraded
                            && self.status.health.state != HealthState::Degraded);
                    if self.status.phase != status.phase
                        && matches!(status.phase, Phase::Connected | Phase::Failed | Phase::Idle)
                    {
                        idrug_runtime::diagnostics::process_memory("connection_settled");
                    }
                    self.status = status;
                    if failed {
                        return self.check_proxy(true, false);
                    }
                }
            }
            Message::RendererInfo { backend, adapter } => {
                let report = json!({"backend": backend, "adapter": adapter});
                if let Some(path) = &self.capture {
                    if let Ok(bytes) = serde_json::to_vec_pretty(&report) {
                        let _ = std::fs::write(path.with_extension("renderer.json"), bytes);
                    }
                }
                idrug_runtime::diagnostics::event("info", "gui", "renderer_selected", report);
            }
            Message::Resize(size) => self.viewport = size,
            Message::WindowOpened(id, size) => {
                self.window_id = Some(id);
                self.viewport = size;
            }
            Message::FocusNext(back) => {
                return if back {
                    iced::widget::operation::focus_previous()
                } else {
                    iced::widget::operation::focus_next()
                }
            }
            Message::ModalHidden => self.fading_modal = None,
            Message::NoticeHidden(since) => {
                if self.hiding_notice && self.notice_since == since {
                    self.hiding_notice = false;
                    self.notice.clear();
                }
            }
            Message::PublicIp(epoch, result) => {
                if self.ip_pending == Some(epoch) {
                    self.ip_pending = None;
                }
                if epoch == self.ip_epoch {
                    self.ip_checked = Some(std::time::Instant::now());
                    self.public_ip = result.ok();
                }
            }
            Message::AccountSnapshot(revision, profile, authenticated, gaming) => {
                if self
                    .app
                    .as_ref()
                    .and_then(|a| a.store.try_lock().ok().map(|s| s.revision()))
                    .is_some_and(|current| current > revision)
                {
                    return Task::none();
                }
                if revision >= self.account_revision {
                    self.account_revision = revision;
                    self.account_profile = profile;
                    self.authenticated = authenticated;
                    self.gaming_ready = gaming;
                }
            }
            Message::Due(kind) => {
                // A timer can already be queued when its originating state changes.
                let due = self
                    .deadlines()
                    .into_iter()
                    .flatten()
                    .any(|(key, when)| key == kind && when <= std::time::Instant::now());
                if !due {
                    return Task::none();
                }
                match kind {
                    Deadline::PublicIp => {
                        let epoch = self.ip_epoch;
                        self.ip_pending = Some(epoch);
                        return Task::perform(idrug_runtime::public_ip::fetch(), move |r| {
                            Message::PublicIp(epoch, r)
                        });
                    }
                    Deadline::Notice => self.hide_notice(),
                    Deadline::Updates => {
                        self.last_update_check = std::time::Instant::now();
                        return self.update(Message::Background(Action::CheckUpdate));
                    }
                    Deadline::Support => {
                        self.last_support_poll = std::time::Instant::now();
                        return self.update(Message::Background(Action::SupportRead));
                    }
                    Deadline::Refresh => {
                        self.last_refresh = std::time::Instant::now();
                        return self.update(Message::Background(Action::Refresh));
                    }
                }
            }
            Message::Navigate(page) => {
                self.pending_page = (page != self.page).then_some(page);
                if self.pending_page.is_some() && !self.animations_enabled() {
                    return self.update(Message::PageHidden(self.page));
                }
            }
            Message::PageHidden(outgoing) => {
                // Only one exit can complete. The target may have changed
                // after the last frame was drawn, before this message arrived.
                if outgoing != self.page {
                    return Task::none();
                }
                let Some(page) = self.pending_page.take() else {
                    return Task::none();
                };
                self.page = page;
                self.card_menu = None;
                self.filter.clear();
                let action = match page {
                    Page::Apps => Some(Action::RunningApps),
                    Page::Account if self.authenticated => Some(Action::AccountData),
                    Page::Support => Some(Action::SupportRead),
                    _ => None,
                };
                if let Some(action) = action {
                    return self.update(Message::Background(action));
                }
            }
            Message::Select(id) => {
                self.card_menu = None;
                if self.app.is_none() || self.quit_state != QuitState::Ready {
                    return Task::none();
                }
                if let Some((pending, _)) = &mut self.pending_selection {
                    *pending = id;
                    return Task::none();
                }
                let selected = self
                    .entries
                    .iter()
                    .any(|entry| entry.id == id && entry.selected);
                let restart = !matches!(
                    self.status.phase,
                    Phase::Idle | Phase::Failed | Phase::Stopping
                ) || self.regular_vpn_requested;
                if selected {
                    if self.gaming_requested && restart {
                        return self.update(Message::Action(Action::StartVpn));
                    }
                    return Task::none();
                }
                if restart {
                    self.stop_latency();
                }
                idrug_runtime::diagnostics::process_memory("before_selection");
                self.pending_selection = Some((id.clone(), restart));
                return self.persist_selection(id);
            }
            Message::SelectionSaved(generation, id, result) => {
                if generation != self.selection_generation {
                    return Task::none();
                }
                let Some((target, restart)) = self.pending_selection.take() else {
                    return Task::none();
                };
                if self.quit_state != QuitState::Ready {
                    return Task::none();
                }
                if target != id {
                    self.pending_selection = Some((target.clone(), restart));
                    return self.persist_selection(target);
                }
                if let Err(error) = result {
                    self.reload();
                    self.notify_error(&error);
                    return Task::none();
                }
                if !self.entries.iter().any(|entry| entry.id == id) {
                    self.reload();
                    self.notify_error(&LibraryError::NoSelection.to_string());
                    return Task::none();
                }
                idrug_runtime::diagnostics::process_memory("after_selection");
                for entry in &mut self.entries {
                    entry.selected = entry.id == id;
                }
                if restart {
                    return self.update(Message::Action(Action::StartVpn));
                }
            }
            Message::Favorite(id, value) => {
                self.card_menu = None;
                if let Some(app) = &self.app {
                    if !self.pending_favorites.insert(id.clone()) {
                        return Task::none();
                    }
                    let library = app.library.clone();
                    let target = id.clone();
                    return Task::perform(
                        async move {
                            tokio::task::spawn_blocking(move || library.favorite(&target, value))
                                .await
                                .map_err(|_| "Не удалось сохранить избранное")?
                                .map_err(|e| e.to_string())
                        },
                        move |result| Message::FavoriteSaved(id.clone(), value, result),
                    );
                }
            }
            Message::FavoriteSaved(id, value, result) => {
                if !self.pending_favorites.remove(&id) {
                    return Task::none();
                }
                match result {
                    Err(e) => self.notify_error(&e),
                    Ok(()) => {
                        if let Some(entry) = self.entries.iter_mut().find(|entry| entry.id == id) {
                            entry.favorite = value;
                        }
                    }
                }
            }
            Message::Filter(v) => self.filter = v,
            Message::OpenImport => {
                self.importing = true;
                self.editor = text_editor::Content::new();
                return iced::widget::operation::focus("import-editor");
            }
            Message::CloseImport => {
                self.importing = false;
                if let Some(task) = self.import_task.take() {
                    task.abort();
                    self.operation_generation += 1;
                    self.busy = false;
                    self.notice.clear();
                }
            }
            Message::Edit(action) => self.editor.perform(action),
            Message::SupportEdit(action) => {
                self.support_editor.perform(action);
                self.message = self.support_editor.text();
            }
            Message::SelectSupportTopic(topic) => {
                self.support_topic = topic;
            }
            Message::SupportNewTicket => {
                self.support_topic_selected = true;
            }
            Message::SupportBackToTopics => {
                self.support_topic_selected = false;
            }
            Message::Paste => return iced::clipboard::read().map(Message::Pasted),
            Message::Pasted(Some(v)) => self.editor = text_editor::Content::with_text(&v),
            Message::Pasted(None) => {}
            Message::Import | Message::ImportFile(_) => {
                if self.busy {
                    return Task::none();
                }
                let Some(app) = self.app.clone() else {
                    return Task::none();
                };
                self.busy = true;
                self.operation_generation += 1;
                let generation = self.operation_generation;
                let input = match message {
                    Message::ImportFile(p) => Ok(p),
                    _ => Err(self.editor.text()),
                };
                let task = Task::perform(
                    async move {
                        let value = match input {
                            Err(v) => v,
                            Ok(p) => tokio::task::spawn_blocking(move || {
                                idrug_runtime::subscription_fetch::read_import_file(&p)
                            })
                            .await
                            .map_err(|_| "Не удалось прочитать профиль")??,
                        };
                        app.import(&value).await?;
                        Ok(json!({"result":"Профили добавлены и зашифрованы"}))
                    },
                    move |r| Message::Completed(generation, UiOperation::Import, r),
                );
                let (task, handle) = task.abortable();
                self.import_task = Some(handle.abort_on_drop());
                return task;
            }
            Message::MeasureLatency => {
                if self.measuring_latency {
                    self.stop_latency();
                    return Task::none();
                }
                if let Some(app) = self.app.clone() {
                    self.stop_latency();
                    self.latencies.clear();
                    self.latency_errors.clear();
                    self.measuring_latency = true;
                    let generation = self.latency_generation;
                    let events = iced::stream::channel(64, async move |mut sender| {
                        use iced::futures::SinkExt;
                        let measured =
                            idrug_runtime::latency::measure_with_progress(app, |id, ms, reason| {
                                let _ = sender.try_send(Message::LatencySample(
                                    generation,
                                    id.to_owned(),
                                    ms,
                                    reason,
                                ));
                            })
                            .await;
                        let _ = sender
                            .send(Message::LatenciesMeasured(generation, measured))
                            .await;
                    });
                    let (task, handle) = Task::run(events, |message| message).abortable();
                    self.latency_task = Some(handle.abort_on_drop());
                    return task;
                }
            }
            Message::LatencySample(generation, id, value, reason) => {
                if self.latency_generation == generation && self.measuring_latency {
                    if let Some(reason) = reason {
                        self.latency_errors.insert(id.clone(), reason);
                    }
                    self.latencies.insert(id, value);
                }
            }
            Message::LatenciesMeasured(generation, result) => {
                if generation != self.latency_generation || !self.measuring_latency {
                    return Task::none();
                }
                self.stop_latency();
                match result {
                    Ok(latencies) => {
                        let replied = latencies.values().filter(|value| value.is_some()).count();
                        let total = latencies.len();
                        self.latencies = latencies;
                        self.set_notice(
                            format!("Ответили {replied} из {total} серверов"),
                            if replied > 0 {
                                NoticeTone::Info
                            } else {
                                NoticeTone::Error
                            },
                        );
                    }
                    Err(error) => self.notify_error(&error),
                }
            }
            Message::Action(action) | Message::Background(action) => {
                let Some(app) = self.app.clone() else {
                    return Task::none();
                };
                if self.busy
                    && !matches!(
                        action,
                        Action::Power
                            | Action::StartVpn
                            | Action::Gaming
                            | Action::Disconnect
                            | Action::Logout
                    )
                {
                    return Task::none();
                }
                let mut action = if matches!(action, Action::Power) && self.gaming_requested {
                    Action::StartVpn
                } else {
                    action
                };
                if matches!(action, Action::Login | Action::Logout) {
                    self.pending_selection = None;
                    self.pending_favorites.clear();
                }
                if let Some((_, start_after)) = &mut self.pending_selection {
                    match action {
                        Action::StartVpn => {
                            *start_after = true;
                            return Task::none();
                        }
                        Action::Power
                            if matches!(
                                app.connection.status().phase,
                                Phase::Idle | Phase::Failed
                            ) && self.power_task.is_none() =>
                        {
                            *start_after = !*start_after;
                            return Task::none();
                        }
                        Action::Power | Action::Gaming | Action::Disconnect => *start_after = false,
                        _ => {}
                    }
                }
                if matches!(
                    action,
                    Action::Power | Action::StartVpn | Action::Gaming | Action::Disconnect
                ) {
                    if self.power_task.is_some() && matches!(action, Action::Power) {
                        action = Action::Disconnect;
                    }
                    action = match self.vpn_action(action, app.connection.status().phase) {
                        Ok(action) => action,
                        Err(error) => {
                            self.notify_error(&error.to_string());
                            return Task::none();
                        }
                    };
                    if let Some(task) = self.power_task.take() {
                        task.abort();
                    }
                }
                if matches!(
                    action,
                    Action::Login
                        | Action::Logout
                        | Action::Power
                        | Action::StartVpn
                        | Action::Gaming
                        | Action::Disconnect
                ) {
                    self.stop_latency();
                }
                if matches!(action, Action::Login | Action::Logout) {
                    self.latencies.clear();
                    self.latency_errors.clear();
                }
                if matches!(action, Action::Logout) {
                    self.regular_vpn_requested = false;
                }
                if matches!(action, Action::Login | Action::Logout) {
                    if let Some(task) = self.power_task.take() {
                        task.abort();
                    }
                    self.resources.clear();
                    self.promo_quote = Value::Null;
                }
                let policy = self.policy.clone();
                self.busy = true;

                self.operation_generation += 1;
                let generation = self.operation_generation;
                if matches!(action, Action::Gaming) {
                    self.gaming_requested = true;
                }
                if matches!(action, Action::Power | Action::StartVpn) {
                    self.gaming_requested = false;
                }
                let power = matches!(
                    action,
                    Action::Power | Action::StartVpn | Action::Gaming | Action::Disconnect
                );
                if power {
                    self.pending_gaming_notice = None;
                    self.notice.clear();
                    if matches!(action, Action::Disconnect) {
                        self.regular_vpn_requested = false;
                        self.status.phase = Phase::Stopping;
                    } else {
                        self.regular_vpn_requested = !matches!(action, Action::Gaming);
                        idrug_runtime::diagnostics::event(
                            "info",
                            "gui",
                            "connect_requested",
                            json!({"operation":generation}),
                        );
                        self.status.phase = Phase::Preparing;
                        self.status.evidence = None;
                        self.status.health = Default::default();
                    }
                }
                let operation = UiOperation::Command {
                    action: action.clone(),
                    background,
                };
                let task = Task::perform(execute(app, action, policy), move |r| {
                    Message::Completed(generation, operation.clone(), r)
                });
                if power {
                    let (task, handle) = task.abortable();
                    self.power_task = Some(handle.abort_on_drop());
                    if self.status.phase == Phase::Preparing {
                        let check = self.check_proxy(false, false);
                        return Task::batch([task, check]);
                    }
                    self.proxy_epoch = self.proxy_epoch.wrapping_add(1);
                    self.proxy_prompt = None;
                    return task;
                }
                return task;
            }
            Message::Completed(generation, operation, result) => {
                if generation != self.operation_generation {
                    // Power actions can overtake a background refresh. Read the
                    // current store without publishing stale operation status.
                    if operation.changes_library() {
                        self.reload();
                    }
                    return Task::none();
                }
                self.busy = false;
                self.power_task = None;
                self.import_task = None;
                if matches!(
                    operation,
                    UiOperation::Command {
                        action: Action::Power
                            | Action::StartVpn
                            | Action::Gaming
                            | Action::Disconnect,
                        ..
                    }
                ) {
                    if let Some(next) = result
                        .as_ref()
                        .ok()
                        .and_then(|value| value["connection_generation"].as_u64())
                    {
                        self.status.generation = next;
                        let gaming = matches!(
                            operation,
                            UiOperation::Command {
                                action: Action::Gaming,
                                ..
                            }
                        );
                        self.gaming_generation = gaming.then_some(next);
                        self.pending_gaming_notice = self.gaming_generation;
                    }
                    if let Some(app) = &self.app {
                        let status = app.connection.status();
                        if result.is_err() {
                            self.gaming_requested =
                                self.gaming_generation == Some(status.generation);
                        }
                        let _ = self.update(Message::ConnectionStatus(status));
                    }
                }
                match result {
                    Ok(value) => {
                        if let Some(key) = operation.resource_key() {
                            self.resource_errors.remove(key);
                        }
                        if let Some((notice, tone)) = operation.success(&value) {
                            self.set_notice(notice, tone);
                        }
                        if let Some(update) = value.get("update") {
                            self.resources.insert("update".into(), update.clone());
                        }
                        if let Some(errors) = value["resource_errors"].as_object() {
                            self.resource_errors
                                .extend(errors.iter().filter_map(|(k, v)| {
                                    v.as_str().map(|s| (k.clone(), s.to_owned()))
                                }));
                        }
                        if let Some(data) = value["account_resources"].as_object() {
                            self.resources
                                .extend(data.iter().map(|(k, v)| (k.clone(), v.clone())));
                        }
                        if let Some(data) = value.get("resource") {
                            if let Some(kind) = value["kind"].as_str() {
                                self.resources.insert(kind.into(), data.clone());
                                if kind == "support"
                                    && matches!(
                                        operation,
                                        UiOperation::Command {
                                            action: Action::SupportSend(..),
                                            ..
                                        }
                                    )
                                {
                                    self.message.clear();
                                    self.support_editor = text_editor::Content::new();
                                    self.support_topic_selected = false;
                                }
                            }
                        }
                        if value.get("final_price_rub").is_some() {
                            self.promo_quote = value.clone();
                        }
                        if matches!(
                            operation,
                            UiOperation::Command {
                                action: Action::Logout,
                                ..
                            }
                        ) {
                            self.account_profile = Value::Null;
                            self.authenticated = false;
                            self.gaming_ready = false;
                        }
                        if matches!(operation, UiOperation::Import) {
                            self.importing = false;
                            self.editor = text_editor::Content::new();
                        }
                    }
                    Err(e) => {
                        if let Some(app) = &self.app {
                            self.account_profile = app.account.public_profile();
                            self.authenticated = app.account.signed_in();
                        }
                        if let Some(key) = operation.resource_key() {
                            self.resource_errors.insert(key.into(), e.clone());
                        }
                        if matches!(
                            operation,
                            UiOperation::Command {
                                background: true,
                                ..
                            }
                        ) {
                            idrug_runtime::diagnostics::event(
                                "warn",
                                "gui",
                                "background_action_failed",
                                json!({"resource":operation.resource_key(),"error":e}),
                            );
                        } else {
                            self.notify_error(&e);
                        }
                    }
                }
                if operation.changes_library() {
                    self.reload();
                }
            }
            Message::Theme => {
                self.light = !self.light;
                return self.save_policy();
            }
            Message::Lan(v) => {
                self.policy.allow_lan = v;
                return self.save_policy();
            }
            Message::Quic(v) => {
                self.policy.block_quic = v;
                return self.save_policy();
            }
            Message::Website(value) => {
                self.policy.website_mode = value;
                return self.save_policy();
            }
            Message::ApplyProfile(profile) => {
                if let Some(app) = &self.app {
                    match app
                        .store
                        .lock()
                        .map_err(|_| "Хранилище занято".to_string())
                        .and_then(|mut s| {
                            idrug_runtime::preferences::select_profile(&mut s, &profile.id)
                        }) {
                        Ok(policy) => {
                            self.policy = policy;
                            self.app_input.clear();
                            self.selected_split = Some(profile);
                        }
                        Err(e) => {
                            self.notify_error(&e);
                            return Task::none();
                        }
                    }
                }
                return self.apply_saved_policy();
            }
            Message::SaveProfile => {
                if let Some(app) = &self.app {
                    match app
                        .store
                        .lock()
                        .map_err(|_| "Хранилище занято".to_string())
                        .and_then(|mut s| {
                            if let Some(id) = &self.rename_profile_id {
                                idrug_runtime::preferences::rename_profile(
                                    &mut s,
                                    id,
                                    &self.profile_name,
                                )?;
                            } else {
                                idrug_runtime::preferences::save_profile(
                                    &mut s,
                                    &self.profile_name,
                                    self.policy.clone(),
                                )?;
                            }
                            idrug_runtime::preferences::profiles(&s)
                        }) {
                        Ok(profiles) => {
                            self.split_profiles = profiles;
                            self.set_notice("Список приложений сохранён", NoticeTone::Success);
                            self.list_dialog = false;
                            self.selected_split = self
                                .split_profiles
                                .iter()
                                .find(|p| p.name == self.profile_name.trim())
                                .cloned();
                        }
                        Err(e) => self.notify_error(&e),
                    }
                }
            }
            Message::DeleteProfile => {
                if let (Some(app), Some(profile)) = (&self.app, &self.selected_split) {
                    match app
                        .store
                        .lock()
                        .map_err(|_| "Хранилище занято".to_string())
                        .and_then(|mut s| {
                            idrug_runtime::preferences::remove_profile(&mut s, &profile.id)?;
                            idrug_runtime::preferences::profiles(&s)
                        }) {
                        Ok(profiles) => {
                            self.split_profiles = profiles;
                            self.selected_split = self.split_profiles.first().cloned();
                            if let Some(profile) = &self.selected_split {
                                self.policy = profile.policy.clone();
                                self.app_input.clear();
                            }
                        }
                        Err(e) => {
                            self.notify_error(&e);
                            return Task::none();
                        }
                    }
                }
                return self.apply_saved_policy();
            }
            Message::Startup(value) => {
                if let Some(app) = &self.app {
                    match idrug_runtime::system::set_startup(value)
                        .map_err(|e| e.to_string())
                        .and_then(|_| {
                            app.store
                                .lock()
                                .map_err(|_| "Хранилище занято".to_string())?
                                .set_many(std::collections::BTreeMap::from([(
                                    "startup".into(),
                                    json!(value),
                                )]))
                                .map_err(|e| e.to_string())
                        }) {
                        Ok(()) => self.startup = value,
                        Err(e) => self.notify_error(&e),
                    }
                }
            }
            Message::AutoUpdate(value) => {
                self.auto_update = value;
                if let Some(app) = self.app.clone() {
                    if let Ok(mut s) = app.store.lock() {
                        if let Err(e) = s.set_many(std::collections::BTreeMap::from([(
                            "autoUpdate".into(),
                            json!(value),
                        )])) {
                            self.notify_error(&e.to_string());
                        }
                    }
                }
            }
            Message::ToggleApp(name, value) => {
                if value {
                    if !self.add_applications(&[&name]) {
                        return Task::none();
                    }
                } else {
                    let key = name.to_lowercase();
                    self.policy.apps.retain(|v| v.to_lowercase() != key);
                }
                if self.policy.split_mode == SplitMode::Only && self.policy.apps.is_empty() {
                    self.set_notice(
                        "Выберите хотя бы одно приложение. Действующие настройки сохранены.",
                        NoticeTone::Info,
                    );
                    return Task::none();
                }
                return self.save_policy();
            }
            Message::Split(v) => {
                self.policy.split_mode = v;
                if self.policy.split_mode == SplitMode::Only && self.policy.apps.is_empty() {
                    self.set_notice(
                        "Выберите приложение, чтобы применить этот режим.",
                        NoticeTone::Info,
                    );
                    return Task::none();
                }
                return self.save_policy();
            }
            // Never replace a live routing policy or write DPAPI data for each
            // keystroke. Submit a complete, validated batch on Enter or Add.
            Message::Apps(value) => self.app_input = value,
            Message::AddApps => {
                let value = self.app_input.trim().to_owned();
                if value.is_empty() {
                    return Task::none();
                }
                let items = if value.contains('\\') {
                    vec![value.trim_matches('"')]
                } else {
                    value
                        .split([',', ';', '\n'])
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .collect()
                };
                if !self.add_applications(&items) {
                    return Task::none();
                }
                self.app_input.clear();
                return self.save_policy();
            }
            Message::Field(name, v) => match name {
                "device" => self.device_id = v,
                "member" => self.member_id = v,
                "message" => self.message = v,
                "promo" => {
                    self.promo = v;
                    self.promo_quote = Value::Null;
                }
                "duration" => {
                    self.duration = v;
                    self.promo_quote = Value::Null;
                }
                "profile_name" => self.profile_name = v,
                _ => {}
            },
            Message::RenameList(id) => {
                if let Some(profile) = self.split_profiles.iter().find(|p| p.id == id) {
                    self.profile_name = profile.name.clone();
                    self.rename_profile_id = Some(id);
                    self.list_dialog = true;
                }
            }
            Message::ListDialog(value) => {
                self.rename_profile_id = None;
                self.list_dialog = value;
                if value {
                    self.profile_name.clear();
                    return iced::widget::operation::focus("split-list-name");
                }
            }
            Message::Copy(value) => return iced::clipboard::write(value),
            Message::OpenUrl(path) => {
                if let Err(e) =
                    idrug_runtime::application::open_url(&format!("https://idrug.pw{path}"))
                {
                    self.notify_error(&e.to_string());
                }
            }
            Message::GamingPower => {
                return self.update(Message::Action(
                    if self.gaming_requested
                        && !matches!(self.status.phase, Phase::Idle | Phase::Failed)
                    {
                        Action::Disconnect
                    } else {
                        Action::Gaming
                    },
                ));
            }
            Message::Preference(key, value) => {
                if let Some(app) = &self.app {
                    let result = app
                        .store
                        .lock()
                        .map_err(|_| "Хранилище занято".to_string())
                        .and_then(|mut store| {
                            store
                                .set_many(std::collections::BTreeMap::from([(
                                    key.into(),
                                    value.clone(),
                                )]))
                                .map_err(|e| e.to_string())
                        });
                    if let Err(e) = result {
                        self.notify_error(&e);
                        return Task::none();
                    }
                }
                match key {
                    "startMinimized" => self.start_minimized = value == true,
                    "minimizeToTray" => self.minimize_to_tray = value == true,
                    "startupConnectionMode" => {
                        self.startup_mode = value.as_str().unwrap_or("none").into();
                        self.auto_connect = self.startup_mode != "none";
                    }
                    "closeBehavior" => {
                        self.close_behavior = value.as_str().unwrap_or("ask").into();
                        self.close_to_tray = self.close_behavior != "quit";
                    }
                    _ => {}
                }
            }
            Message::TrayReady(tray) => self.tray = Some(tray),
            Message::TrayUnavailable(reason) => {
                self.tray = None;
                idrug_runtime::diagnostics::event(
                    "warn",
                    "gui",
                    "tray_unavailable",
                    json!({"reason":reason}),
                );
                if self.hidden_to_tray {
                    self.set_notice("Трей недоступен. Окно восстановлено.", NoticeTone::Info);
                    return self.update(Message::Show);
                }
            }
            Message::TrayStopped(clean) => {
                if self.quit_state == QuitState::Stopping {
                    idrug_runtime::diagnostics::event(
                        "info",
                        "gui",
                        "tray_stopped",
                        json!({"confirmed":clean}),
                    );
                    // A fixture run can prove that the *real* notification
                    // icon was created and removed, even without an account.
                    if self.visual_fixture {
                        if let Some(path) = &self.capture {
                            let _ = std::fs::write(
                                path.with_extension("exit.json"),
                                json!({"tray_created":true,"tray_stopped":clean,
                                    "uptime_ms":self.booted.elapsed().as_millis()})
                                .to_string(),
                            );
                        }
                    }
                    return iced::exit();
                }
            }
            Message::Show => {
                self.hidden_to_tray = false;
                return window::latest().then(|id| match id {
                    Some(id) => window::set_mode(id, window::Mode::Windowed)
                        .chain(window::minimize(id, false))
                        .chain(window::gain_focus(id)),
                    None => Task::none(),
                });
            }
            Message::ExitAfterCleanupFailure => {
                if self.quit_state == QuitState::Unconfirmed {
                    self.installing_update = false;
                    return self.finish_exit();
                }
            }
            Message::InstallUpdate => {
                if self.busy
                    || self.app.is_none()
                    || !self
                        .resources
                        .get("update")
                        .is_some_and(|u| u["phase"] == "ready")
                {
                    return Task::none();
                }
                self.installing_update = true;
                return self.update(Message::Quit);
            }
            Message::UpdateFailed(error) => {
                if !self.installing_update {
                    return Task::none();
                }
                self.installing_update = false;
                self.quit_state = QuitState::Ready;
                self.busy = false;
                self.close_dialog = false;
                if let Some(app) = &self.app {
                    app.connection.cancel_shutdown();
                    self.status = app.connection.status();
                    if self.status.phase == Phase::Idle {
                        self.regular_vpn_requested = false;
                    }
                }
                self.resources.insert(
                    "update".into(),
                    json!({"phase":"available","message":error}),
                );
                self.notify_error(&error);
                return self.update(Message::Show);
            }
            Message::Close if self.quit_state == QuitState::Unconfirmed => {
                return self.update(Message::Show)
            }
            Message::Close if self.close_behavior == "ask" => {
                self.close_dialog = true;
            }
            Message::Close if self.close_to_tray && self.tray.is_some() => {
                return self.update(Message::Window("hide"));
            }
            Message::Close if self.close_to_tray => {
                // A missing tray must not lose the window or turn a request to
                // hide into an unexpected VPN disconnect.
                return self.update(Message::Window("minimize"));
            }
            Message::Close | Message::Quit => {
                self.quit_state = QuitState::Stopping;
                self.notice.clear();
                self.close_dialog = false;
                self.pending_selection = None;
                self.pending_gaming_notice = None;
                if !self.installing_update {
                    self.regular_vpn_requested = false;
                }
                idrug_runtime::diagnostics::event(
                    "info",
                    "gui",
                    "quit_requested",
                    json!({"phase":self.status.phase, "update":self.installing_update}),
                );
                self.stop_latency();
                self.power_task = None;
                self.import_task = None;
                if let Some(app) = self.app.clone() {
                    return Task::future(shutdown_for_exit(app, self.installing_update));
                }
                return self.finish_exit();
            }
            Message::Closed(Ok(())) => {
                idrug_runtime::diagnostics::event("info", "gui", "quit_network_cleaned", json!({}));
                return self.finish_exit();
            }
            Message::Closed(Err(e)) => {
                idrug_runtime::diagnostics::event(
                    "error",
                    "gui",
                    "quit_network_unconfirmed",
                    json!({}),
                );
                self.quit_state = QuitState::Unconfirmed;
                self.close_dialog = true;
                self.notify_error(&e);
                return self.update(Message::Show);
            }
            #[cfg(feature = "motion-lab")]
            Message::MotionStep(step, rounds) => return motion_lab::step(self, step, rounds),
            Message::VisualReady => {
                if self.animate_fixture {
                    self.status.phase = Phase::Verifying;
                }
                self.entries = appearance::fixture_entries();
                self.latencies = self
                    .entries
                    .iter()
                    .zip([34, 50, 66, 82, 98, 114])
                    .map(|(e, n)| (e.id.clone(), Some(n)))
                    .collect();
                self.split_profiles = vec![idrug_runtime::preferences::SplitProfile {
                    id: "all".into(),
                    name: "Весь компьютер".into(),
                    policy: NetworkPolicy::default(),
                }];
                let args = std::env::args().collect::<Vec<_>>();
                self.details = args.iter().any(|v| v == "--fixture-details");
                self.authenticated =
                    self.page != Page::Account || args.iter().any(|v| v == "--fixture-account");
                self.gaming_ready = true;
                self.account_profile = json!({
                    "user":{"id":"fixture","first_name":"Александр","email":"demo@example.test"},
                    "subscription":{"status":"active","days_left":120,"routes_count":6},
                    "prices":{"30":199,"90":499,"180":899,"365":1599}
                });
                self.resources.insert("devices".into(), json!({"used":1,"limit":5,"available":4,
                    "devices":[{"id":"fixture-device","name":"Windows 10","os":"Windows","os_version":"10"}]}));
                self.resources.insert(
                    "apps".into(),
                    json!({"runningApps":["firefox.exe","discord.exe","steam.exe"]}),
                );
                self.resources.insert("family".into(),json!({"available":true,"role":"owner","members_count":1,
                    "max_members":5,"members":[{"user_id":"fixture","name":"Александр","role":"owner","is_me":true,"devices":1}]}));
                self.resources.insert("referrals".into(),json!({"url":"https://idrug.pw/ref/demo","referrals_count":0,
                    "paid_referrals_count":0,"commission_percent":20,"balance_kopecks":0,"earned_kopecks":0}));
                if let Some(state) = args.windows(2).find(|v| v[0] == "--fixture-state") {
                    self.status.phase = match state[1].as_str() {
                        "connected" => Phase::Connected,
                        "failed" => Phase::Failed,
                        "stopping" => Phase::Stopping,
                        "verifying" => Phase::Verifying,
                        "recovering" => Phase::Recovering,
                        _ => Phase::Idle,
                    };
                }
                self.gaming_requested =
                    self.page == Page::Gaming || args.iter().any(|v| v == "--fixture-gaming");
                // Synthetic visual states only: this branch never loads an account
                // or starts a VPN and is used for isolated release screenshots.
                if let Some(health) = args.windows(2).find(|v| v[0] == "--fixture-health") {
                    self.status.health.state = match health[1].as_str() {
                        "degraded" => HealthState::Degraded,
                        "checking" => HealthState::Checking,
                        "stale" => HealthState::Stale,
                        _ => HealthState::Healthy,
                    };
                    self.status.health.last_success_unix_ms = Some(1);
                    if self.status.health.state == HealthState::Healthy {
                        self.status.evidence = Some(connection::Evidence {
                            proxy_https: true,
                            adapter: true,
                            route: true,
                            dns_udp_v4: true,
                            https_v4: true,
                        });
                    }
                    self.public_ip = Some("203.0.113.10".into());
                }
                if let Some(modal) = args.windows(2).find(|v| v[0] == "--fixture-modal") {
                    self.importing = modal[1] == "import";
                    self.list_dialog = modal[1] == "list";
                    if modal[1] == "variants" {
                        self.card_menu = self.entries.first().map(|entry| entry.id.clone());
                    }
                    self.close_dialog = matches!(modal[1].as_str(), "close" | "cleanup");
                    if modal[1] == "cleanup" {
                        self.quit_state = QuitState::Unconfirmed;
                    }
                }
                self.notice.clear();
                #[cfg(feature = "motion-lab")]
                if self.visual_fixture
                    && self.animate_fixture
                    && self.capture.is_some()
                    && args.iter().any(|a| a == "--motion-lab")
                {
                    return Task::batch([renderer_info(), motion_lab::begin(self, &args)]);
                }
                if self.capture.is_some() {
                    return Task::batch([
                        renderer_info(),
                        if args.iter().any(|a| a == "--fixture-tray") {
                            events::tray()
                        } else {
                            Task::none()
                        },
                        Task::perform(
                            async { tokio::time::sleep(Duration::from_secs(2)).await },
                            |_| Message::Capture,
                        ),
                    ]);
                }
            }
            Message::CheckProxy => return self.check_proxy(true, true),
            Message::ProxyChecked(epoch, manual, result) => {
                if epoch != self.proxy_epoch {
                    return Task::none();
                }
                match result {
                    Ok(Some(conflict))
                        if manual || self.proxy_dismissed.as_ref() != Some(&conflict) =>
                    {
                        self.proxy_prompt = Some(conflict);
                    }
                    Ok(None) if manual => {
                        self.set_notice("Прокси Windows выключен", NoticeTone::Info)
                    }
                    Err(e) if manual => self.notify_error(&e),
                    _ => {}
                }
            }
            Message::ConfirmProxy => {
                if let Some(conflict) = self.proxy_prompt.take() {
                    self.proxy_epoch = self.proxy_epoch.wrapping_add(1);
                    return Task::perform(
                        idrug_runtime::proxy_recovery::repair(conflict),
                        Message::ProxyRepaired,
                    );
                }
            }
            Message::ProxyRepaired(result) => match result {
                Ok(true) => {
                    self.proxy_dismissed = None;
                    self.set_notice(
                        "Прокси отключён. Можно продолжать работу.",
                        NoticeTone::Success,
                    );
                }
                Ok(false) => self.set_notice(
                    "Настройки прокси уже изменились. Проверьте их ещё раз.",
                    NoticeTone::Info,
                ),
                Err(_) => self
                    .notify_error("Не удалось отключить прокси. Проверьте настройки сети Windows."),
            },
            Message::DismissNotice => self.hide_notice(),
            Message::Dismiss if self.quit_state == QuitState::Unconfirmed => {
                self.quit_state = QuitState::Ready;
                self.installing_update = false;
                self.regular_vpn_requested = false;
                self.busy = false;
                if let Some(app) = &self.app {
                    app.connection.cancel_shutdown();
                    self.status = app.connection.status();
                }
                self.close_dialog = false;
            }
            Message::Dismiss => {
                if let Some(conflict) = self.proxy_prompt.take() {
                    self.proxy_dismissed = Some(conflict);
                    return Task::none();
                }
                self.notice.clear();
                self.close_dialog = false;
                self.card_menu = None;
                self.list_dialog = false;
                if self.importing {
                    return self.update(Message::CloseImport);
                }
            }
            Message::Details => self.details = !self.details,
            Message::CardMenu(id) => {
                self.card_menu = if self.card_menu.as_deref() == Some(&id) {
                    None
                } else {
                    Some(id)
                }
            }
            Message::Window(action) => {
                if action == "drag" {
                    if let Some(id) = self.window_id {
                        return window::drag(id);
                    }
                }
                self.close_dialog = false;
                let to_tray = self.tray.is_some()
                    && (action == "hide" || (action == "minimize" && self.minimize_to_tray));
                if matches!(action, "hide" | "minimize") {
                    self.hidden_to_tray = to_tray;
                }
                return window::latest().then(move |id| match id {
                    Some(id) => match action {
                        "hide" | "minimize" if to_tray => {
                            window::set_mode(id, window::Mode::Hidden)
                        }
                        "hide" | "minimize" => window::minimize(id, true),
                        "maximize" => window::toggle_maximize(id),
                        "drag" => window::drag(id),
                        _ => Task::none(),
                    },
                    None => Task::none(),
                });
            }
            Message::Capture => {
                return window::latest().then(|id| match id {
                    Some(id) => window::screenshot(id).map(Message::Captured),
                    None => Task::none(),
                })
            }
            Message::Captured(s) => {
                if let Some(p) = &self.capture {
                    let _ = save_capture(p, &s);
                }
                return self.update(Message::Quit);
            }
        }
        Task::none()
    }
    fn view(&self) -> Element<'_, Message> {
        self.material_view()
    }
}

async fn shutdown_for_exit(app: Arc<Application>, install_update: bool) -> Message {
    // Verify the exact downloaded image before touching an active connection.
    // Keep it open until launch, including while waiting for the broker.
    let prepared = if install_update {
        match app.updates.lock().await.prepare_install().await {
            Ok(image) => Some(image),
            Err(error) => return Message::UpdateFailed(error.to_string()),
        }
    } else {
        None
    };
    if let Err(error) = app.connection.shutdown().await {
        return Message::Closed(Err(error.to_string()));
    }
    if let Some(image) = prepared {
        if let Err(error) = image.launch() {
            return Message::UpdateFailed(error.to_string());
        }
        idrug_runtime::diagnostics::event("info", "gui", "installer_started", json!({}));
    }
    Message::Closed(Ok(()))
}

async fn execute(
    app: Arc<Application>,
    action: Action,
    policy: NetworkPolicy,
) -> Result<Value, String> {
    use Action::*;
    let api = app.account.api();
    let kind = match &action {
        Action::Devices | Action::DeleteDevice(_) => Some("devices"),
        Action::Family | Action::InviteFamily | Action::RemoveFamily(_) | Action::LeaveFamily => {
            Some("family")
        }
        Action::Referrals => Some("referrals"),
        Action::SupportRead | Action::SupportSend(..) | Action::SupportClose => Some("support"),
        Action::RunningApps => Some("apps"),
        _ => None,
    };
    let result = match action {
        Gaming => {
            let profile = app
                .account
                .fresh_gaming_profile()
                .await
                .map_err(|_| "Игровой профиль недоступен. Обновите подписку.")?;
            let policy = policy.gaming_full_tunnel();
            let generation = app
                .connection
                .connect(connection::Request { profile, policy })
                .map_err(|e| e.to_string())?;
            json!({"connection_generation":generation,"result":"Запускаем игровое подключение"})
        }
        StartVpn | Power => {
            let profile = app.library.selected_profile().map_err(|e| e.to_string())?;
            let policy = app.connection_policy(policy, &profile).await?;
            let generation = app
                .connection
                .connect(connection::Request { profile, policy })
                .map_err(|e| e.to_string())?;
            json!({"connection_generation":generation,"result":"Запускаем VPN"})
        }
        Disconnect => {
            app.connection
                .disconnect()
                .await
                .map_err(|e| e.to_string())?;
            json!({"result":"VPN отключён"})
        }
        AccountData => {
            let devices = app
                .account
                .request("/api/v1/me/devices", Method::Get, None)
                .await
                .map_err(|e| e.to_string())?;
            let referrals = app
                .account
                .request("/api/v1/referrals", Method::Get, None)
                .await
                .map_err(|e| e.to_string())?;
            json!({"account_resources":{"devices":devices,"referrals":referrals}})
        }
        Login => {
            app.account.login().await.map_err(|e| e.to_string())?;
            app.account.refresh().await.map_err(|e| e.to_string())?
        }
        Logout => {
            app.account.logout().await.map_err(|e| e.to_string())?;
            json!({"result":"Вы вышли из аккаунта"})
        }
        Refresh => {
            let mut profile = Value::Null;
            if app.account.signed_in() {
                profile = app.account.refresh().await.map_err(|e| e.to_string())?;
            }
            app.refresh_external().await?;
            if profile.is_null() {
                json!({"result":"Источники обновлены"})
            } else {
                profile
            }
        }
        Devices => app
            .account
            .request("/api/v1/me/devices", Method::Get, None)
            .await
            .map_err(|e| e.to_string())?,
        DeleteDevice(id) => {
            api.delete_device(&id).await.map_err(|e| e.to_string())?;
            app.account
                .request("/api/v1/me/devices", Method::Get, None)
                .await
                .map_err(|e| e.to_string())?
        }
        Family => app
            .account
            .request("/api/v1/family", Method::Get, None)
            .await
            .map_err(|e| e.to_string())?,
        InviteFamily => api.invite_family().await.map_err(|e| e.to_string())?,
        RemoveFamily(id) => api.remove_family(&id).await.map_err(|e| e.to_string())?,
        LeaveFamily => api.leave_family().await.map_err(|e| e.to_string())?,
        Referrals => app
            .account
            .request("/api/v1/referrals", Method::Get, None)
            .await
            .map_err(|e| e.to_string())?,
        SupportRead => serde_json::to_value(
            app.support
                .conversation()
                .await
                .map_err(|e| e.to_string())?,
        )
        .map_err(|_| "Некорректный диалог")?,
        SupportSend(message, topic) => serde_json::to_value(
            app.support
                .send(&message, &topic)
                .await
                .map_err(|e| e.to_string())?,
        )
        .map_err(|_| "Некорректный диалог")?,
        SupportClose => {
            app.support.close().await.map_err(|e| e.to_string())?;
            json!({"result":"Диалог закрыт"})
        }
        Promo(duration, code) => serde_json::to_value(
            api.validate_promo(duration, &code, &app.account.public_profile())
                .await
                .map_err(|e| e.to_string())?,
        )
        .map_err(|_| "Некорректный промокод")?,
        Pay(duration, code) => {
            let payment = api
                .create_payment(duration, &code, &app.account.public_profile())
                .await
                .map_err(|e| e.to_string())?;
            idrug_runtime::application::open_url(payment.trusted_url().as_str())
                .map_err(|e| e.to_string())?;
            json!({"result":"Оплата открыта в браузере"})
        }
        RemoveSource(id) => {
            app.connection
                .disconnect()
                .await
                .map_err(|e| e.to_string())?;
            app.library.remove_source(&id).map_err(|e| e.to_string())?;
            json!({"result":"Источник удалён"})
        }
        CheckUpdate => {
            let transport =
                idrug_runtime::http::HttpsTransport::new().map_err(|e| e.to_string())?;
            let version = app
                .updates
                .lock()
                .await
                .check(&transport)
                .await
                .map_err(|e| e.to_string())?;
            let phase = if version.is_some() {
                "available"
            } else {
                "current"
            };
            json!({"update":{"phase":phase,"message":version.map(|v|format!("Доступно обновление {v}")).unwrap_or_else(||"Установлена актуальная версия".into())}})
        }
        DownloadUpdate => {
            let version = app
                .updates
                .lock()
                .await
                .download(&app.root.join("updates"))
                .await
                .map_err(|e| e.to_string())?;
            json!({"update":{"phase":"ready","message":format!("Обновление {version} скачано и проверено")}})
        }
        RunningApps => {
            let apps = tokio::task::spawn_blocking(idrug_runtime::system::running_apps)
                .await
                .map_err(|_| "Не удалось получить список программ")?
                .map_err(|e| e.to_string())?;
            json!({"runningApps":apps})
        }
        Diagnostic => {
            let path = idrug_runtime::diagnostics::export(&app).await?;
            json!({"result":format!("Диагностика сохранена: {}",path.display())})
        }
    };
    if let Some(kind) = kind {
        Ok(json!({"kind":kind,"resource":result}))
    } else {
        Ok(result)
    }
}
fn save_capture(
    path: &std::path::Path,
    s: &window::Screenshot,
) -> Result<(), Box<dyn std::error::Error>> {
    let file = std::fs::File::create(path)?;
    let mut encoder = png::Encoder::new(std::io::BufWriter::new(file), s.size.width, s.size.height);
    encoder.set_color(png::ColorType::Rgba);
    encoder.set_depth(png::BitDepth::Eight);
    let mut writer = encoder.write_header()?;
    writer.write_image_data(&s.rgba)?;
    writer.finish()?;
    Ok(())
}

#[cfg(test)]
mod ui_state_tests {
    use super::*;
    fn desktop() -> Desktop {
        let (s, load) = Desktop::boot();
        drop(load);
        s
    }
    #[test]
    fn tray_does_not_depend_on_frames_for_notices_or_navigation() {
        let mut d = desktop();
        d.hidden_to_tray = true;
        d.status.phase = Phase::Preparing;
        assert!(!d.animations_enabled());
        d.set_notice("Готово", NoticeTone::Info);
        let _ = d.update(Message::DismissNotice);
        assert!(d.notice.is_empty() && !d.hiding_notice);
        let _ = d.update(Message::Navigate(Page::Settings));
        assert!(d.page == Page::Settings && d.pending_page.is_none());
        let _ = d.update(Message::Show);
        assert!(d.animations_enabled() && d.status.phase == Phase::Preparing);
    }

    #[test]
    fn idle_fixture_has_no_deadline_and_a_stale_timer_keeps_the_new_notice() {
        let mut desktop = desktop();
        assert!(desktop.deadlines().into_iter().flatten().next().is_none());
        desktop.set_notice("Готово", NoticeTone::Info);
        let _ = desktop.update(Message::Due(Deadline::Notice));
        assert_eq!(desktop.notice, "Готово");
        desktop.notice_since -= Duration::from_secs(5);
        let _ = desktop.update(Message::Due(Deadline::Notice));
        assert!(desktop.hiding_notice);
        assert!(desktop
            .deadlines()
            .into_iter()
            .flatten()
            .all(|(k, _)| k != Deadline::Notice));
        let _ = desktop.update(Message::NoticeHidden(desktop.notice_since));
        assert!(desktop.notice.is_empty());
    }

    #[test]
    fn a_previous_notice_cannot_dismiss_a_newer_one() {
        let mut d = desktop();
        d.set_notice("Готово", NoticeTone::Success);
        d.notice_since -= Duration::from_secs(1);
        let first = d.notice_since;
        let _ = d.update(Message::DismissNotice);
        d.set_notice("Нет подключения", NoticeTone::Error);
        let _ = d.update(Message::NoticeHidden(first));
        assert_eq!(d.notice, "Нет подключения");
        assert!(!d.hiding_notice);
    }

    #[test]
    fn a_single_page_exit_always_enters_the_last_requested_destination() {
        let mut desktop = desktop();
        let _ = desktop.update(Message::Navigate(Page::Gaming));
        let _ = desktop.update(Message::Navigate(Page::Settings));
        let _ = desktop.update(Message::PageHidden(Page::Connections));
        assert_eq!(desktop.page, Page::Settings);
        assert_eq!(desktop.pending_page, None);
        let _ = desktop.update(Message::Navigate(Page::Gaming));
        let _ = desktop.update(Message::PageHidden(Page::Connections));
        assert_eq!(desktop.page, Page::Settings);
        assert_eq!(desktop.pending_page, Some(Page::Gaming));
        let _ = desktop.update(Message::PageHidden(Page::Settings));
        let _ = desktop.update(Message::Navigate(Page::Apps));
        let _ = desktop.update(Message::Navigate(Page::Connections));
        let _ = desktop.update(Message::PageHidden(Page::Gaming));
        assert_eq!(desktop.page, Page::Connections);
        assert_eq!(desktop.pending_page, None);
    }

    #[test]
    fn returning_to_the_current_page_cancels_its_pending_exit() {
        let mut d = desktop();
        let _ = d.update(Message::Navigate(Page::Settings));
        let _ = d.update(Message::Navigate(Page::Connections));
        let _ = d.update(Message::PageHidden(Page::Connections));
        assert_eq!(d.page, Page::Connections);
        assert!(d.pending_page.is_none());
    }

    #[test]
    fn typing_never_changes_a_policy_until_a_valid_batch_is_submitted() {
        let mut s = desktop();
        s.policy.apps = vec!["Game.exe".into()];
        s.policy.split_mode = SplitMode::Only;
        s.saved_policy = s.policy.clone();
        s.regular_vpn_requested = true;
        for value in ["g", "ga", "game.", "editor.exe, ?????"] {
            assert_eq!(s.update(Message::Apps(value.into())).units(), 0);
            assert_eq!(s.policy, s.saved_policy);
        }
        let _ = s.update(Message::AddApps);
        assert_eq!(s.policy.apps, ["Game.exe"]);
        let _ = s.update(Message::Apps("Editor.exe, editor.EXE, Tool.exe".into()));
        let _ = s.update(Message::AddApps);
        assert_eq!(s.policy.apps, ["Game.exe", "Editor.exe", "Tool.exe"]);
        assert!(s.app_input.is_empty());
    }

    #[test]
    fn choose_exact_image_without_merging_two_apps_or_keeping_the_legacy_name() {
        let mut s = desktop();
        s.policy.apps = vec!["GAME.exe".into()];
        let path = r"C:\Игры\game.exe";
        let other = r"D:\Другая\GAME.exe";
        let _ = s.update(Message::ToggleApp(path.into(), true));
        let _ = s.update(Message::ToggleApp(other.into(), true));
        assert_eq!(s.policy.apps, [path, other]);
        let _ = s.update(Message::ToggleApp(path.to_lowercase(), false));
        assert_eq!(s.policy.apps, [other]);
    }

    #[test]
    fn saved_tunnel_settings_restart_only_the_active_regular_vpn() {
        let mut s = desktop();
        s.regular_vpn_requested = true;
        for phase in [
            Phase::Preparing,
            Phase::Verifying,
            Phase::Connected,
            Phase::Recovering,
            Phase::Stopping,
            Phase::Failed,
        ] {
            s.status.phase = phase;
            s.policy.block_quic = !s.policy.block_quic;
            assert!(s.policy_restart_needed());
            assert!(!s.policy_restart_needed());
        }
        s.regular_vpn_requested = false;
        for phase in [Phase::Idle, Phase::Failed, Phase::Stopping] {
            s.status.phase = phase;
            s.policy.allow_lan = !s.policy.allow_lan;
            assert!(!s.policy_restart_needed());
        }
        s.status.phase = Phase::Connected;
        s.gaming_requested = true;
        s.policy.apps.push("browser.exe".into());
        assert!(!s.policy_restart_needed());
        s.gaming_requested = false;
        s.regular_vpn_requested = true;
        s.quit_state = QuitState::Stopping;
        s.policy.apps.clear();
        assert!(!s.policy_restart_needed());
    }

    #[test]
    fn closing_with_no_tray_never_strands_the_window_or_disconnects_on_hide() {
        let mut s = desktop();
        s.close_behavior = "ask".into();
        let _ = s.update(Message::Close);
        assert!(s.close_dialog);
        let _ = s.update(Message::Window("hide"));
        assert!(!s.hidden_to_tray && !s.close_dialog && s.quit_state == QuitState::Ready);
        s.close_to_tray = true;
        s.close_behavior = "tray".into();
        let _ = s.update(Message::Close);
        assert!(s.quit_state == QuitState::Ready && !s.hidden_to_tray);
        s.hidden_to_tray = true;
        let _ = s.update(Message::TrayUnavailable("test"));
        assert!(!s.hidden_to_tray && s.tray.is_none());
    }

    #[test]
    fn closing_blocks_late_work_and_multiple_clicks_until_cleanup() {
        let mut s = desktop();
        s.close_behavior = "ask".into();
        s.set_notice("Готово", NoticeTone::Success);
        let _ = s.update(Message::Close);
        assert!(s.close_dialog);
        let _ = s.update(Message::Quit);
        assert!(s.quit_state == QuitState::Stopping);
        assert!(s.current_modal() == Some(appearance::Modal::Exiting));
        assert!(s.deadlines().iter().all(Option::is_none));
        for pending in [
            Message::Close,
            Message::Quit,
            Message::InstallUpdate,
            Message::Dismiss,
            Message::Window("hide"),
            Message::Due(Deadline::PublicIp),
            Message::GamingPower,
            Message::Action(Action::Power),
            Message::MeasureLatency,
        ] {
            assert_eq!(s.update(pending).units(), 0);
        }
        assert!(s.quit_state == QuitState::Stopping && !s.hidden_to_tray);
    }

    #[test]
    fn install_failure_restores_controls_and_does_not_repeat_the_request() {
        let mut s = desktop();
        assert_eq!(s.update(Message::InstallUpdate).units(), 0);
        assert!(!s.installing_update && s.quit_state == QuitState::Ready);
        s.quit_state = QuitState::Stopping;
        s.installing_update = true;
        s.regular_vpn_requested = true;
        assert_eq!(s.update(Message::InstallUpdate).units(), 0);
        assert_eq!(s.update(Message::Action(Action::Power)).units(), 0);
        let _ = s.update(Message::UpdateFailed("Ошибка проверки обновления".into()));
        assert!(s.quit_state == QuitState::Ready && !s.installing_update && !s.busy);
        assert!(s.regular_vpn_requested && !s.close_dialog);
        assert_eq!(s.resources["update"]["phase"], "available");
        assert_eq!(s.notice, "Ошибка проверки обновления");
        let _ = s.update(Message::Quit);
        assert!(s.quit_state == QuitState::Stopping && !s.installing_update);
    }

    #[test]
    fn update_cleanup_failure_requires_a_choice_and_never_installs_on_forced_exit() {
        for choice in [
            Message::Dismiss,
            Message::ExitAfterCleanupFailure,
            Message::Quit,
        ] {
            let mut s = desktop();
            s.installing_update = true;
            s.quit_state = QuitState::Stopping;
            let _ = s.update(Message::Closed(Err("cleanup".into())));
            assert!(s.quit_state == QuitState::Unconfirmed && s.installing_update);
            assert_eq!(s.update(Message::InstallUpdate).units(), 0);
            let retry = matches!(choice, Message::Quit);
            let _ = s.update(choice);
            assert_eq!(s.installing_update, retry);
        }
    }

    fn unconfirmed_exit() -> Desktop {
        let mut s = desktop();
        s.close_to_tray = true;
        s.quit_state = QuitState::Stopping;
        assert_eq!(s.update(Message::ExitAfterCleanupFailure).units(), 0);
        let _ = s.update(Message::Closed(Err("cleanup".into())));
        assert!(s.quit_state == QuitState::Unconfirmed && s.close_dialog);
        let _ = s.update(Message::Close);
        assert!(s.quit_state == QuitState::Unconfirmed && !s.hidden_to_tray);
        s
    }

    #[test]
    fn failed_quit_blocks_queued_actions_and_allows_explicit_cancel() {
        let mut s = unconfirmed_exit();
        for message in [
            Message::Action(Action::Power),
            Message::Window("hide"),
            Message::Due(Deadline::PublicIp),
            Message::GamingPower,
            Message::MeasureLatency,
        ] {
            assert_eq!(s.update(message).units(), 0);
            assert!(s.quit_state == QuitState::Unconfirmed && s.close_dialog);
        }
        let _ = s.update(Message::Dismiss);
        assert!(s.quit_state == QuitState::Ready && !s.close_dialog);
        assert_eq!(s.update(Message::ExitAfterCleanupFailure).units(), 0);
    }

    #[test]
    fn failed_quit_allows_retry_or_explicit_exit_but_no_late_cancellation() {
        for choice in [Message::Quit, Message::ExitAfterCleanupFailure] {
            let mut s = unconfirmed_exit();
            assert!(s.update(choice).units() > 0);
            let _ = s.update(Message::Dismiss);
            assert!(s.quit_state == QuitState::Stopping);
            assert_eq!(s.update(Message::ExitAfterCleanupFailure).units(), 0);
        }
    }

    #[test]
    fn latency_progress_is_immediate_and_stale_results_cannot_overwrite_it() {
        let mut model = desktop();
        model.measuring_latency = true;
        let g = model.latency_generation;
        let _ = model.update(Message::LatencySample(g, "test".into(), Some(25), None));
        assert_eq!(model.latencies.get("test"), Some(&Some(25)));
        let _ = model.update(Message::MeasureLatency);
        assert!(!model.measuring_latency);
        let _ = model.update(Message::LatencySample(
            g,
            "test".into(),
            None,
            Some("Тайм-аут"),
        ));
        let _ = model.update(Message::LatenciesMeasured(g, Ok(Default::default())));
        assert_eq!(model.latencies.get("test"), Some(&Some(25)));
        assert!(model.latency_errors.is_empty());
    }
    #[test]
    fn latency_results_survive_background_completion_and_report_unreachable_profiles() {
        let mut desktop = desktop();
        desktop.measuring_latency = true;
        let _ = desktop.update(Message::Completed(
            desktop.operation_generation,
            UiOperation::Command {
                action: Action::Refresh,
                background: true,
            },
            Ok(json!({})),
        ));
        assert!(desktop.measuring_latency);
        desktop.busy = true;
        let measured = [("reachable".into(), Some(42)), ("timeout".into(), None)].into();
        let _ = desktop.update(Message::LatenciesMeasured(
            desktop.latency_generation,
            Ok(measured),
        ));
        assert!(!desktop.measuring_latency);
        assert!(desktop.busy);
        assert_eq!(desktop.latencies["timeout"], None);
        assert_eq!(desktop.notice, "Ответили 1 из 2 серверов");
    }
    #[test]
    fn background_refresh_does_not_notify_or_destroy_open_import() {
        let mut s = desktop();
        s.operation_generation = 4;
        s.importing = true;
        s.editor = text_editor::Content::with_text("draft");
        let _ = s.update(Message::Completed(
            4,
            UiOperation::Command {
                action: Action::Refresh,
                background: true,
            },
            Ok(json!({"user":{"id":"demo"}})),
        ));
        assert!(s.notice.is_empty());
        assert!(s.importing);
        assert_eq!(s.editor.text(), "draft");
    }
    #[test]
    fn refreshing_conversation_preserves_an_unsent_message() {
        let mut s = desktop();
        s.operation_generation = 4;
        s.message = "unsent".into();
        let _ = s.update(Message::Completed(
            4,
            UiOperation::Command {
                action: Action::SupportRead,
                background: true,
            },
            Ok(json!({"kind":"support","resource":{"id":1,"messages":[]}})),
        ));
        assert_eq!(s.message, "unsent");
        assert!(s.notice.is_empty());
    }
    #[test]
    fn missing_location_blocks_start_and_autostart_but_never_disconnect() {
        let mut s = desktop();
        s.entries = appearance::fixture_entries();
        s.entries[0].selected = false;
        for action in [Action::Power, Action::StartVpn] {
            assert!(matches!(
                s.vpn_action(action, Phase::Idle),
                Err(LibraryError::NoSelection)
            ));
        }
        assert!(matches!(
            s.vpn_action(Action::Power, Phase::Connected),
            Ok(Action::Disconnect)
        ));
        assert!(matches!(
            s.vpn_action(Action::Power, Phase::Recovering),
            Ok(Action::Disconnect)
        ));
        assert!(matches!(
            s.vpn_action(Action::Gaming, Phase::Idle),
            Ok(Action::Gaming)
        ));
        s.entries[2].selected = true;
        assert!(matches!(
            s.vpn_action(Action::Power, Phase::Idle),
            Ok(Action::Power)
        ));
        s.entries.clear();
        assert!(matches!(
            s.vpn_action(Action::StartVpn, Phase::Idle),
            Err(LibraryError::Empty)
        ));
        assert!(matches!(
            s.vpn_action(Action::Power, Phase::Connected),
            Ok(Action::Disconnect)
        ));
    }
    #[test]
    fn a_reorder_retains_pings_but_replacing_a_profile_discards_late_samples() {
        let mut d = desktop();
        d.entries = appearance::fixture_entries();
        let first = d.entries[0].id.clone();
        let second = d.entries[1].id.clone();
        d.card_menu = Some(first.clone());
        d.latencies.insert(first.clone(), None);
        d.latency_errors.insert(first.clone(), "Недоступен");
        d.latencies.insert(second.clone(), Some(35));
        d.measuring_latency = true;
        let generation = d.latency_generation;
        let mut entries = d.entries.clone();
        entries.reverse();
        d.replace_entries(entries.clone());
        assert_eq!(d.latencies.len(), 2);
        assert!(d.measuring_latency);
        assert_eq!(d.card_menu.as_ref(), Some(&first));
        entries.retain(|entry| entry.id != first);
        d.replace_entries(entries);
        assert!(!d.measuring_latency);
        assert!(d.card_menu.is_none());
        let _ = d.update(Message::LatencySample(generation, first, Some(99), None));
        assert_eq!(d.latencies.len(), 1);
        assert_eq!(d.latencies[&second], Some(35));
        assert!(d.latency_errors.is_empty());
    }

    #[test]
    fn delayed_write_for_a_removed_location_cannot_restart_a_different_profile() {
        let mut s = desktop();
        s.entries = appearance::fixture_entries();
        s.entries[0].selected = false;
        s.pending_selection = Some(("removed".to_owned(), true));
        let result = s.update(Message::SelectionSaved(
            s.selection_generation,
            "removed".to_owned(),
            Ok(()),
        ));
        assert_eq!(result.units(), 0);
        assert!(s.notice.contains("Выберите локацию"));
        assert!(s.entries.iter().all(|e| !e.selected));
        assert!(!s.regular_vpn_requested);
    }
    #[test]
    fn obsolete_profile_write_cannot_replace_the_latest_intent() {
        let mut d = desktop();
        d.selection_generation = 5;
        d.entries = appearance::fixture_entries();
        d.entries[2].id = "latest".into();
        d.pending_selection = Some(("latest".to_string(), false));
        let _ = d.update(Message::SelectionSaved(4, "old".into(), Ok(())));
        assert_eq!(d.pending_selection.as_ref().unwrap().0, "latest");
        let _ = d.update(Message::SelectionSaved(5, "latest".into(), Ok(())));
        assert!(d.pending_selection.is_none());
        assert!(d.entries[2].selected && !d.entries[0].selected);
        assert!(!d.regular_vpn_requested);
    }
    #[test]
    fn starting_a_connection_does_not_generate_a_success_toast() {
        let mut s = desktop();
        s.operation_generation = 4;
        let _ = s.update(Message::Completed(
            4,
            UiOperation::Command {
                action: Action::Power,
                background: false,
            },
            Ok(json!({"result":"Начата проверка подключения"})),
        ));
        assert!(s.notice.is_empty());
        assert_eq!(s.status.phase, Phase::Idle);
    }
    #[test]
    fn gaming_notice_requires_verified_traffic_from_the_requested_generation() {
        let mut s = desktop();
        s.operation_generation = 1;
        let _ = s.update(Message::Completed(
            1,
            UiOperation::Command {
                action: Action::Gaming,
                background: false,
            },
            Ok(json!({"result":"Запускаем игровое подключение", "connection_generation":8})),
        ));
        assert!(s.notice.is_empty());
        let evidence = connection::Evidence {
            proxy_https: true,
            adapter: true,
            route: true,
            dns_udp_v4: true,
            https_v4: true,
        };
        let mut status = Status {
            generation: 7,
            phase: Phase::Connected,
            evidence: Some(evidence.clone()),
            ..Default::default()
        };
        let _ = s.update(Message::ConnectionStatus(status.clone()));
        assert!(s.notice.is_empty());
        status.generation = 8;
        status.evidence = None;
        let _ = s.update(Message::ConnectionStatus(status.clone()));
        assert!(s.notice.is_empty());
        status.evidence = Some(evidence);
        status.health.state = HealthState::Degraded;
        status.health.last_success_unix_ms = Some(123);
        let _ = s.update(Message::ConnectionStatus(status.clone()));
        assert!(s.notice.is_empty());
        status.health.state = HealthState::Healthy;
        let _ = s.update(Message::ConnectionStatus(status.clone()));
        assert_eq!(s.notice, "Игровое подключение включено");
        s.notice.clear();
        let _ = s.update(Message::ConnectionStatus(status));
        assert!(s.notice.is_empty());
    }
    #[test]
    fn connection_status_is_authoritative_and_rejects_old_generations() {
        let mut s = desktop();
        s.status.phase = Phase::Preparing;
        let _ = s.update(Message::ConnectionStatus(Status {
            generation: 7,
            phase: Phase::Connected,
            ..Status::default()
        }));
        assert_eq!(s.status.phase, Phase::Connected);
        let _ = s.update(Message::ConnectionStatus(Status {
            generation: 6,
            phase: Phase::Failed,
            ..Status::default()
        }));
        assert_eq!(s.status.phase, Phase::Connected);
        let _ = s.update(Message::ConnectionStatus(Status {
            generation: 8,
            phase: Phase::Idle,
            ..Status::default()
        }));
        assert_eq!(s.status.phase, Phase::Idle);
        assert!(s.notice.is_empty());
    }
    #[test]
    fn transient_health_change_preserves_ip_but_real_lifecycle_clears_it() {
        let mut s = desktop();
        s.status.generation = 7;
        s.status.phase = Phase::Connected;
        s.status.health.last_success_unix_ms = Some(100);
        s.public_ip = Some("203.0.113.5".into());
        s.ip_epoch = 9;
        let mut quality = s.status.clone();
        quality.health.state = HealthState::Degraded;
        let _ = s.update(Message::ConnectionStatus(quality.clone()));
        assert_eq!(s.public_ip.as_deref(), Some("203.0.113.5"));
        assert_eq!(s.ip_epoch, 9);
        assert!(has_quality_warning(&s.status));
        quality.phase = Phase::Verifying;
        quality.health.state = HealthState::Checking;
        let _ = s.update(Message::ConnectionStatus(quality.clone()));
        assert_eq!(s.public_ip.as_deref(), Some("203.0.113.5"));
        assert!(has_active_tunnel(&s.status));
        quality.phase = Phase::Stopping;
        let _ = s.update(Message::ConnectionStatus(quality));
        assert!(s.public_ip.is_none());
        assert_eq!(s.ip_epoch, 10);
        assert!(!has_active_tunnel(&s.status));
    }

    #[test]
    fn fresh_start_is_not_presented_as_an_existing_tunnel() {
        let mut status = Status {
            phase: Phase::Verifying,
            ..Status::default()
        };
        assert!(!has_active_tunnel(&status));
        status.health.last_success_unix_ms = Some(100);
        assert!(has_active_tunnel(&status));
        status.phase = Phase::Recovering;
        assert!(!has_active_tunnel(&status));
    }

    #[test]
    fn old_ip_response_cannot_replace_new_connection_address() {
        let mut s = desktop();
        s.ip_epoch = 5;
        s.ip_pending = Some(5);
        s.public_ip = Some("203.0.113.5".into());
        let _ = s.update(Message::PublicIp(4, Ok("203.0.113.4".into())));
        assert_eq!(s.public_ip.as_deref(), Some("203.0.113.5"));
        assert_eq!(s.ip_pending, Some(5));
        let _ = s.update(Message::ConnectionStatus(Status {
            generation: 6,
            phase: Phase::Verifying,
            ..Status::default()
        }));
        assert!(s.public_ip.is_none());
        let _ = s.update(Message::PublicIp(5, Ok("203.0.113.5".into())));
        assert!(s.public_ip.is_none());
    }
    #[test]
    fn stale_completions_do_not_replace_feedback_or_clear_busy() {
        let mut s = desktop();
        s.operation_generation = 5;
        s.busy = true;
        s.notice = "current".into();
        let _ = s.update(Message::Completed(
            4,
            UiOperation::Import,
            Err("old error".into()),
        ));
        assert_eq!(s.notice, "current");
        assert!(s.busy);
    }
}
