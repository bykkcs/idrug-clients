#![cfg_attr(target_os = "windows", windows_subsystem = "windows")]
mod appearance;
mod icons;
mod material;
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
    library::{Entry, SourceSummary},
};
use material::Material;
use serde_json::{json, Value};
use std::{path::PathBuf, sync::Arc, time::Duration};

fn has_active_tunnel(status: &Status) -> bool {
    status.phase == Phase::Connected
        || (status.phase == Phase::Verifying && status.health.last_success_unix_ms.is_some())
}

fn has_quality_warning(status: &Status) -> bool {
    has_active_tunnel(status)
        && matches!(
            status.health.state,
            HealthState::Degraded | HealthState::Checking | HealthState::Stale
        )
}

// Complex shaping retains the bundled family for Cyrillic and mixed-script labels.
fn text<'a>(content: impl iced::widget::text::IntoFragment<'a>) -> iced::widget::Text<'a> {
    iced::widget::text(content)
        .shaping(iced::widget::text::Shaping::Advanced)
        .line_height(1.5)
}

fn text_input<'a>(placeholder: &str, value: &str) -> iced::widget::TextInput<'a, Message> {
    iced::widget::text_input(placeholder, value).style(|theme: &Theme, status| {
        let m = Material::new(theme.palette().background.r > 0.5);
        let focused = matches!(status, iced::widget::text_input::Status::Focused { .. });
        iced::widget::text_input::Style {
            background: m.container.into(),
            border: iced::Border {
                radius: 12.0.into(),
                width: if focused { 2. } else { 1. },
                color: if focused { m.primary } else { m.outline },
            },
            icon: m.muted,
            placeholder: m.muted,
            value: m.text,
            selection: m.secondary,
        }
    })
}
fn editor_style(
    theme: &Theme,
    status: iced::widget::text_editor::Status,
) -> iced::widget::text_editor::Style {
    let m = Material::new(theme.palette().background.r > 0.5);
    let focused = matches!(status, iced::widget::text_editor::Status::Focused { .. });
    iced::widget::text_editor::Style {
        background: m.container.into(),
        border: iced::Border {
            radius: 12.0.into(),
            width: if focused { 2. } else { 1. },
            color: if focused { m.primary } else { m.outline },
        },
        placeholder: m.muted,
        value: m.text,
        selection: m.secondary,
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
    MeasureLatency,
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
    InstallUpdate,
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
                Action::CheckUpdate | Action::DownloadUpdate | Action::InstallUpdate => {
                    Some("update")
                }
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
                Action::Gaming => {
                    let connected = value["result"]
                        .as_str()
                        .is_some_and(|s| s.contains("Запускаем"));
                    if connected {
                        Some(("Игровое подключение включено".into(), NoticeTone::Success))
                    } else {
                        Some(("Игровое подключение выключено".into(), NoticeTone::Info))
                    }
                }
                Action::Pay(..) | Action::Diagnostic => value["result"]
                    .as_str()
                    .map(|s| (s.to_owned(), NoticeTone::Success)),
                _ => None,
            },
        }
    }
}
#[derive(Clone, Debug)]
enum Message {
    Loaded(Result<Arc<Application>, String>),
    Tick,
    Motion,
    ConnectionStatus(Status),
    Resize(Size),
    WindowOpened(window::Id, Size),
    FocusNext(bool),
    RendererInfo(iced::system::Information),
    Navigate(Page),
    EnterPage(Page),
    PublicIp(u64, Result<String, String>),
    Select(String),
    Favorite(String, bool),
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
    Field(&'static str, String),
    Close,
    Quit,
    Show,
    Closed,
    Capture,
    Captured(window::Screenshot),
    Window(&'static str),
    Details,
    CardMenu(String),
    VisualReady,
}
struct Desktop {
    app: Option<Arc<Application>>,
    page: Page,
    pending_page: Option<Page>,
    departure_started: std::time::Instant,
    public_ip: Option<String>,
    ip_epoch: u64,
    ip_pending: Option<u64>,
    ip_checked: Option<std::time::Instant>,
    entries: Vec<Entry>,
    sources: Vec<SourceSummary>,
    status: Status,
    policy: NetworkPolicy,
    light: bool,
    pub(crate) notice: String,
    pub(crate) notice_tone: NoticeTone,
    pub(crate) notice_snapshot: String,
    pub(crate) notice_since: std::time::Instant,
    account_profile: Value,
    account_revision: u64,
    snapshot_pending: bool,
    authenticated: bool,
    gaming_ready: bool,
    resource_errors: std::collections::BTreeMap<String, String>,
    busy: bool,
    power_task: Option<iced::task::Handle>,
    import_task: Option<iced::task::Handle>,
    operation_generation: u64,
    payload: Value,
    filter: String,
    importing: bool,
    editor: text_editor::Content,
    support_editor: text_editor::Content,
    device_id: String,
    member_id: String,
    message: String,
    promo: String,
    duration: String,
    apps: String,
    split_profiles: Vec<idrug_runtime::preferences::SplitProfile>,
    selected_split: Option<idrug_runtime::preferences::SplitProfile>,
    profile_name: String,
    startup: bool,
    auto_connect: bool,
    auto_update: bool,
    last_update_check: std::time::Instant,
    last_refresh: std::time::Instant,
    tray: Option<idrug_runtime::tray::Tray>,
    tray_events: Option<std::sync::mpsc::Receiver<idrug_runtime::tray::Event>>,
    close_to_tray: bool,
    start_minimized: bool,
    minimize_to_tray: bool,
    startup_mode: String,
    close_behavior: String,
    close_dialog: bool,
    list_dialog: bool,
    rename_profile_id: Option<String>,
    resources: std::collections::BTreeMap<String, Value>,
    promo_quote: Value,
    details: bool,
    card_menu: Option<String>,
    visual_fixture: bool,
    animate_fixture: bool,
    latencies: std::collections::BTreeMap<String, u64>,
    pub(crate) measuring_latency: bool,
    pub(crate) support_topic: String,
    pub(crate) support_topic_selected: bool,
    last_support_poll: std::time::Instant,
    renderer_info_requested: bool,
    viewport: Size,
    window_id: Option<window::Id>,
    gaming_requested: bool,
    motion_frame: u32,
    navigation_started: std::time::Instant,
    modal_started: std::time::Instant,
    capture: Option<PathBuf>,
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
            default_text_size: 14.into(),
            ..iced::Settings::default()
        })
        .font(include_bytes!("../../../assets/fonts/GoogleSans-Variable.ttf").as_slice())
        .font(include_bytes!("../../../assets/fonts/MaterialSans-Regular.ttf").as_slice())
        .font(include_bytes!("../../../assets/fonts/MaterialSans-Medium.ttf").as_slice())
        .font(include_bytes!("../../../assets/fonts/MaterialSans-Semibold.ttf").as_slice())
        .default_font(Font::with_name("iDRUG Material Sans"))
        .window(window::Settings {
            size,
            min_size: Some(Size::new(size.width.min(1024.), size.height.min(700.))),
            decorations: false,
            exit_on_close_request: false,
            ..window::Settings::default()
        })
        .theme(|s: &Desktop| {
            let m = Material::new(s.light);
            Theme::custom(
                "iDRUG Material",
                iced::theme::Palette {
                    background: m.surface,
                    text: m.text,
                    primary: m.primary,
                    success: m.primary,
                    warning: m.muted,
                    danger: m.error,
                },
            )
        })
        .style(|s: &Desktop, _| {
            let m = Material::new(s.light);
            iced::theme::Style {
                background_color: m.surface,
                text_color: m.text,
            }
        })
        .subscription(Desktop::subscription)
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
                departure_started: std::time::Instant::now(),
                public_ip: None,
                ip_epoch: 0,
                ip_pending: None,
                ip_checked: None,
                entries: vec![],
                sources: vec![],
                status: Status::default(),
                policy: NetworkPolicy::default(),
                light: args.iter().any(|v| v == "--light"),
                notice: String::new(),
                notice_tone: NoticeTone::default(),
                notice_snapshot: String::new(),
                notice_since: std::time::Instant::now(),
                account_profile: Value::Null,
                account_revision: 0,
                snapshot_pending: false,
                authenticated: false,
                gaming_ready: false,
                resource_errors: Default::default(),
                busy: false,
                power_task: None,
                import_task: None,
                operation_generation: 0,
                payload: Value::Null,
                filter: String::new(),
                importing: false,
                editor: text_editor::Content::new(),
                support_editor: text_editor::Content::new(),
                device_id: String::new(),
                member_id: String::new(),
                message: String::new(),
                promo: String::new(),
                duration: "30".into(),
                apps: String::new(),
                split_profiles: vec![],
                selected_split: None,
                profile_name: String::new(),
                startup: false,
                auto_connect: false,
                auto_update: true,
                last_update_check: std::time::Instant::now(),
                last_refresh: std::time::Instant::now(),
                tray: None,
                tray_events: None,
                close_to_tray: true,
                start_minimized: false,
                minimize_to_tray: false,
                startup_mode: "none".into(),
                close_behavior: "ask".into(),
                close_dialog: false,
                list_dialog: false,
                rename_profile_id: None,
                resources: Default::default(),
                promo_quote: Value::Null,
                details: false,
                card_menu: None,
                latencies: std::collections::BTreeMap::new(),
                measuring_latency: false,
                support_topic: "connection".into(),
                support_topic_selected: false,
                last_support_poll: std::time::Instant::now(),
                visual_fixture: args.iter().any(|v| v == "--visual-fixture"),
                animate_fixture: args.iter().any(|v| v == "--animate-fixture"),
                renderer_info_requested: false,
                viewport: Size::new(1280., 840.),
                window_id: None,
                gaming_requested: false,
                motion_frame: 0,
                navigation_started: std::time::Instant::now(),
                modal_started: std::time::Instant::now(),
                capture,
            },
            if args.iter().any(|v| v == "--visual-fixture") {
                Task::done(Message::VisualReady)
            } else {
                Task::perform(async { Application::load().map(Arc::new) }, Message::Loaded)
            },
        )
    }
    fn subscription(&self) -> Subscription<Message> {
        let animation = if (!self.visual_fixture || self.animate_fixture)
            && (self.pending_page.is_some()
                || self.navigation_started.elapsed() < Duration::from_millis(360)
                || (self.has_modal() && self.modal_started.elapsed() < Duration::from_millis(200))
                || self.measuring_latency
                || matches!(
                    self.status.phase,
                    Phase::Preparing | Phase::Verifying | Phase::Recovering | Phase::Stopping
                )) {
            iced::time::every(Duration::from_millis(16)).map(|_| Message::Motion)
        } else {
            Subscription::none()
        };
        Subscription::batch([
            animation,
            iced::time::every(Duration::from_millis(500)).map(|_| Message::Tick),
            iced::event::listen_with(|event, status, id| match event {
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
            }),
        ])
    }
    pub(crate) fn set_notice(&mut self, text: impl Into<String>, tone: NoticeTone) {
        self.notice = text.into();
        self.notice_tone = tone;
        self.notice_snapshot = self.notice.clone();
        self.notice_since = std::time::Instant::now();
    }
    pub(crate) fn notify_error(&mut self, raw: &str) {
        let clean = sanitize_error(raw);
        self.set_notice(clean, NoticeTone::Error);
    }
    fn reload(&mut self) {
        if let Some(app) = &self.app {
            match (app.library.entries(), app.library.sources()) {
                (Ok(mut e), Ok(s)) => {
                    e.sort_by_key(|e| {
                        (
                            !e.favorite,
                            e.kind != idrug_runtime::library::SourceKind::Official,
                            e.name.to_lowercase(),
                        )
                    });
                    self.entries = e;
                    self.sources = s;
                }
                (Err(e), _) | (_, Err(e)) => self.notify_error(&e.to_string()),
            }
        }
    }
    fn save_policy(&mut self) {
        if let Some(app) = self.app.clone() {
            if let Err(e) = self.policy.validate() {
                self.notify_error(&e.to_string());
                return;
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
                    let id = self
                        .selected_split
                        .as_ref()
                        .map(|p| p.id.clone())
                        .unwrap_or_else(|| profiles[0].id.clone());
                    self.selected_split = profiles.iter().find(|p| p.id == id).cloned();
                    self.split_profiles = profiles;
                }
            }
        }
    }

    fn update(&mut self, message: Message) -> Task<Message> {
        let background = matches!(&message, Message::Background(_));
        match message {
            Message::Loaded(result) => {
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
                        self.apps = self.policy.apps.join(", ");
                        self.account_profile = app.account.public_profile();
                        self.authenticated = app.account.signed_in();
                        self.gaming_ready = app.account.gaming_profile().is_ok();
                        self.payload = self.account_profile.clone();
                        let bg_app = app.clone();
                        tokio::spawn(async move {
                            let _ = bg_app.sync_routing_rules().await;
                        });
                        self.app = Some(app);
                        if let Ok((tray, events)) = idrug_runtime::tray::Tray::create() {
                            self.tray = Some(tray);
                            self.tray_events = Some(events);
                        }
                        self.notice.clear();
                        self.reload();
                    }
                    Err(e) => self.notice = e,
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
                if status.generation >= self.status.generation {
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
                    self.status = status;
                }
            }
            Message::RendererInfo(info) => {
                trim_working_set();
                if let Some(path) = &self.capture {
                    let report =
                        json!({"backend":info.graphics_backend,"adapter":info.graphics_adapter});
                    if let Ok(bytes) = serde_json::to_vec_pretty(&report) {
                        let _ = std::fs::write(path.with_extension("renderer.json"), bytes);
                    }
                }
                idrug_runtime::diagnostics::event(
                    "info",
                    "gui",
                    "renderer_selected",
                    json!({"backend":info.graphics_backend,"adapter":info.graphics_adapter}),
                );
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
            Message::Motion => {
                self.motion_frame = self.motion_frame.wrapping_add(1);
                if self.departure_started.elapsed() >= Duration::from_millis(90) {
                    if let Some(page) = self.pending_page.take() {
                        return self.update(Message::EnterPage(page));
                    }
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
                self.snapshot_pending = false;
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
            Message::Tick => {
                if self.app.is_some()
                    && matches!(
                        self.status.phase,
                        Phase::Idle | Phase::Connected | Phase::Failed
                    )
                    && self.ip_pending != Some(self.ip_epoch)
                    && self
                        .ip_checked
                        .is_none_or(|time| time.elapsed() > Duration::from_secs(60))
                {
                    let epoch = self.ip_epoch;
                    self.ip_pending = Some(epoch);
                    let connected = matches!(self.status.phase, Phase::Connected);
                    return Task::perform(
                        async move {
                            if connected {
                                idrug_runtime::public_ip::fetch_tunneled().await
                            } else {
                                idrug_runtime::public_ip::fetch().await
                            }
                        },
                        move |result| Message::PublicIp(epoch, result),
                    );
                }
                if self.notice != self.notice_snapshot {
                    self.notice_snapshot = self.notice.clone();
                    self.notice_since = std::time::Instant::now();
                }
                if !self.notice.is_empty()
                    && self.notice_since.elapsed() > Duration::from_millis(4200)
                {
                    self.notice.clear();
                    self.notice_snapshot.clear();
                }
                if !self.snapshot_pending {
                    if let Some(app) = self.app.clone() {
                        let revision = app.store.try_lock().ok().map(|s| s.revision());
                        if revision.is_some_and(|r| r != self.account_revision) {
                            self.snapshot_pending = true;
                            return Task::perform(
                                async move {
                                    let (revision, profile, authenticated) = {
                                        let store = app.store.lock().map_err(|_| ()).ok();
                                        if let Some(store) = store {
                                            (
                                                store.revision(),
                                                idrug_runtime::public_profile::public_profile(
                                                    &store.get("profile").unwrap_or(Value::Null),
                                                ),
                                                store.get("userId").is_some(),
                                            )
                                        } else {
                                            (0, Value::Null, false)
                                        }
                                    };
                                    let gaming = app.account.gaming_profile().is_ok();
                                    (revision, profile, authenticated, gaming)
                                },
                                |(r, p, a, g)| Message::AccountSnapshot(r, p, a, g),
                            );
                        }
                    }
                }
                if self.app.is_some() && !self.renderer_info_requested {
                    self.renderer_info_requested = true;
                    return iced::system::information().map(Message::RendererInfo);
                }
                if self.auto_update
                    && self.app.is_some()
                    && !self.busy
                    && self.last_update_check.elapsed() > Duration::from_secs(3600)
                {
                    self.last_update_check = std::time::Instant::now();
                    return self.update(Message::Background(Action::CheckUpdate));
                }
                if self.page == Page::Support
                    && self.app.is_some()
                    && !self.busy
                    && self.last_support_poll.elapsed() >= Duration::from_secs(4)
                {
                    self.last_support_poll = std::time::Instant::now();
                    return self.update(Message::Background(Action::SupportRead));
                }
                if let Some(event) = self.tray_events.as_ref().and_then(|rx| rx.try_recv().ok()) {
                    return self.update(match event {
                        idrug_runtime::tray::Event::Show => Message::Show,
                        idrug_runtime::tray::Event::Toggle => Message::Action(Action::Power),
                        idrug_runtime::tray::Event::Quit => Message::Quit,
                    });
                }
                if self.app.is_some()
                    && !self.busy
                    && self.last_refresh.elapsed() > Duration::from_secs(300)
                {
                    self.last_refresh = std::time::Instant::now();
                    return self.update(Message::Background(Action::Refresh));
                }
            }
            Message::Navigate(page) => {
                if self.visual_fixture && !self.animate_fixture {
                    return self.update(Message::EnterPage(page));
                }
                if page != self.page {
                    self.pending_page = Some(page);
                    self.departure_started = std::time::Instant::now();
                } else {
                    self.pending_page = None;
                }
            }
            Message::EnterPage(page) => {
                self.navigation_started = std::time::Instant::now();
                self.page = page;
                self.card_menu = None;
                self.filter.clear();
                self.payload = if page == Page::Account {
                    self.account_profile.clone()
                } else {
                    Value::Null
                };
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
                let restart = !self.gaming_requested
                    && !matches!(self.status.phase, Phase::Idle | Phase::Failed);
                if let Some(app) = &self.app {
                    if let Err(e) = app.library.select(&id) {
                        self.notice = e.to_string();
                    }
                    self.reload();
                    if restart {
                        return self.update(Message::Action(Action::StartVpn));
                    }
                }
            }
            Message::Favorite(id, value) => {
                self.card_menu = None;
                if let Some(app) = &self.app {
                    if let Err(e) = app.library.favorite(&id, value) {
                        self.notice = e.to_string();
                    }
                    self.reload();
                }
            }
            Message::Filter(v) => self.filter = v,
            Message::OpenImport => {
                self.modal_started = std::time::Instant::now();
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
                            Ok(p) => {
                                let n = tokio::fs::metadata(&p)
                                    .await
                                    .map_err(|_| "Не удалось открыть файл")?
                                    .len();
                                if n > idrug_core::config::MAX_IMPORT_BYTES as u64 {
                                    return Err("Файл превышает 32 MiB".into());
                                }
                                tokio::fs::read_to_string(p)
                                    .await
                                    .map_err(|_| "Не удалось прочитать текстовый профиль")?
                            }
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
                if matches!(
                    action,
                    Action::Power | Action::StartVpn | Action::Gaming | Action::Disconnect
                ) {
                    if let Some(task) = self.power_task.take() {
                        task.abort();
                        if matches!(action, Action::Power | Action::Disconnect) {
                            action = Action::Disconnect;
                        }
                    }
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
                if matches!(action, Action::MeasureLatency) {
                    self.measuring_latency = true;
                }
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
                    let phase = app.connection.status().phase;
                    if matches!(action, Action::Disconnect)
                        || (matches!(action, Action::Power)
                            && !matches!(phase, Phase::Idle | Phase::Failed))
                    {
                        self.status.phase = Phase::Stopping;
                    } else if matches!(phase, Phase::Idle | Phase::Failed) {
                        self.status.phase = Phase::Preparing;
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
                    return task;
                }
                return task;
            }
            Message::Completed(generation, operation, result) => {
                if generation != self.operation_generation {
                    return Task::none();
                }
                self.busy = false;
                self.measuring_latency = false;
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
                    if let Some(app) = &self.app {
                        let status = app.connection.status();
                        let _ = self.update(Message::ConnectionStatus(status));
                    }
                }
                match result {
                    Ok(value) => {
                        if let Some(map) = value["latencies"].as_object() {
                            self.latencies = map
                                .iter()
                                .filter_map(|(k, v)| v.as_u64().map(|n| (k.clone(), n)))
                                .collect();
                        }
                        if value["exit_after_install"] == true {
                            return iced::exit();
                        }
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
                        self.payload = value;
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
                self.reload();
            }
            Message::Theme => {
                self.light = !self.light;
                self.save_policy();
            }
            Message::Lan(v) => {
                self.policy.allow_lan = v;
                self.save_policy();
            }
            Message::Quic(v) => {
                self.policy.block_quic = v;
                self.save_policy();
            }
            Message::Website(value) => {
                self.policy.website_mode = value;
                self.save_policy();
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
                            self.apps = self.policy.apps.join(", ");
                            self.selected_split = Some(profile);
                        }
                        Err(e) => self.notify_error(&e),
                    }
                }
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
                                self.apps = self.policy.apps.join(", ");
                            }
                        }
                        Err(e) => self.notify_error(&e),
                    }
                }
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
                if value && !self.policy.apps.contains(&name) {
                    self.policy.apps.push(name);
                } else if !value {
                    self.policy.apps.retain(|v| v != &name);
                }
                self.apps = self.policy.apps.join(", ");
                self.save_policy();
            }
            Message::Split(v) => {
                self.policy.split_mode = v;
                self.save_policy();
            }
            Message::Apps(v) => {
                self.apps = v.clone();
                self.policy.apps = v
                    .split([',', ';', '\n'])
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_owned)
                    .collect();
                self.save_policy();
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
                self.modal_started = std::time::Instant::now();
                if let Some(profile) = self.split_profiles.iter().find(|p| p.id == id) {
                    self.profile_name = profile.name.clone();
                    self.rename_profile_id = Some(id);
                    self.list_dialog = true;
                }
            }
            Message::ListDialog(value) => {
                self.modal_started = std::time::Instant::now();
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
            Message::Show => {
                return window::latest().then(|id| match id {
                    Some(id) => Task::batch([
                        window::set_mode(id, window::Mode::Windowed),
                        window::gain_focus(id),
                    ]),
                    None => Task::none(),
                })
            }
            Message::Close if self.close_behavior == "ask" => {
                self.close_dialog = true;
                self.modal_started = std::time::Instant::now();
            }
            Message::Close if self.close_to_tray && self.tray.is_some() => {
                trim_working_set();
                return window::latest().then(|id| match id {
                    Some(id) => window::set_mode(id, window::Mode::Hidden),
                    None => Task::none(),
                });
            }
            Message::Close | Message::Quit => {
                self.power_task = None;
                self.import_task = None;
                if let Some(app) = self.app.clone() {
                    return Task::perform(
                        async move {
                            let _ = tokio::time::timeout(
                                std::time::Duration::from_millis(1500),
                                app.connection.disconnect(),
                            )
                            .await;
                        },
                        |_| Message::Closed,
                    );
                }
                return iced::exit();
            }
            Message::Closed => return iced::exit(),
            Message::VisualReady => {
                if self.animate_fixture {
                    self.status.phase = Phase::Verifying;
                }
                self.entries = appearance::fixture_entries();
                self.latencies = self
                    .entries
                    .iter()
                    .zip([34, 50, 66, 82, 98, 114])
                    .map(|(e, n)| (e.id.clone(), n))
                    .collect();
                self.split_profiles = vec![idrug_runtime::preferences::SplitProfile {
                    id: "all".into(),
                    name: "Весь компьютер".into(),
                    policy: NetworkPolicy::default(),
                }];
                let args = std::env::args().collect::<Vec<_>>();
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
                    self.public_ip = Some("203.0.113.10".into());
                }
                if let Some(modal) = args.windows(2).find(|v| v[0] == "--fixture-modal") {
                    self.importing = modal[1] == "import";
                    self.close_dialog = modal[1] == "close";
                }
                self.notice.clear();
                if self.capture.is_some() {
                    return Task::batch([
                        iced::system::information().map(Message::RendererInfo),
                        Task::perform(
                            async { tokio::time::sleep(Duration::from_secs(2)).await },
                            |_| Message::Capture,
                        ),
                    ]);
                }
            }
            Message::DismissNotice => {
                self.notice.clear();
                self.notice_snapshot.clear();
            }
            Message::Dismiss => {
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
                self.modal_started = std::time::Instant::now();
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
                let minimize_to_tray = self.minimize_to_tray && self.tray.is_some();
                return window::latest().then(move |id| match id {
                    Some(id) => match action {
                        "hide" => window::set_mode(id, window::Mode::Hidden),
                        "minimize" => {
                            if minimize_to_tray {
                                window::set_mode(id, window::Mode::Hidden)
                            } else {
                                window::minimize(id, true)
                            }
                        }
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
                return iced::exit();
            }
        }
        Task::none()
    }
    fn view(&self) -> Element<'_, Message> {
        self.material_view()
    }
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
        MeasureLatency => {
            let entries = app.library.entries().map_err(|e| e.to_string())?;
            let mut targets = Vec::new();
            for entry in entries {
                if let Ok(profile) = app.library.profile(&entry.id) {
                    targets.push((entry.id, profile));
                }
            }
            let active_id = if has_active_tunnel(&app.connection.status()) {
                app.library.selected().ok().flatten()
            } else {
                None
            };
            let root = app.root.clone();
            let bundle = connection::CoreBundle::discover().ok();
            let values = measure_latencies_concurrent(targets, active_id, root, bundle).await;
            json!({"latencies":values,"result":"Проверка задержки завершена"})
        }
        Gaming => {
            app.connection
                .disconnect()
                .await
                .map_err(|e| e.to_string())?;
            if app.account.gaming_profile().is_err() {
                app.account.refresh().await.map_err(|e| e.to_string())?;
            }
            let profile = app
                .account
                .gaming_profile()
                .map_err(|_| "Игровой профиль недоступен. Обновите подписку.")?;
            let policy = app.connection_policy(policy).await?;
            app.connection
                .connect(connection::Request { profile, policy })
                .map_err(|e| e.to_string())?;
            json!({"result":"Запускаем игровое подключение"})
        }
        Disconnect => {
            app.connection
                .disconnect()
                .await
                .map_err(|e| e.to_string())?;
            json!({"result":"VPN отключён"})
        }
        StartVpn => {
            app.connection
                .disconnect()
                .await
                .map_err(|e| e.to_string())?;
            let id = app
                .library
                .selected()
                .map_err(|e| e.to_string())?
                .ok_or("Добавьте подписку или войдите через idrug.pw")?;
            let profile = app.library.profile(&id).map_err(|e| e.to_string())?;
            let policy = app.connection_policy(policy).await?;
            app.connection
                .connect(connection::Request { profile, policy })
                .map_err(|e| e.to_string())?;
            json!({"result":"Запускаем VPN"})
        }
        Power => {
            if matches!(app.connection.status().phase, Phase::Idle | Phase::Failed) {
                let id = app
                    .library
                    .selected()
                    .map_err(|e| e.to_string())?
                    .ok_or("Добавьте подписку или войдите через idrug.pw")?;
                let profile = app.library.profile(&id).map_err(|e| e.to_string())?;
                let policy = app.connection_policy(policy).await?;
                app.connection
                    .connect(connection::Request { profile, policy })
                    .map_err(|e| e.to_string())?;
                json!({"result":"Начата проверка подключения"})
            } else {
                app.connection
                    .disconnect()
                    .await
                    .map_err(|e| e.to_string())?;
                json!({"result":"VPN отключён"})
            }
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
            let _ = app.sync_routing_rules().await;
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
        InstallUpdate => {
            app.connection
                .disconnect()
                .await
                .map_err(|e| e.to_string())?;
            app.updates
                .lock()
                .await
                .install()
                .await
                .map_err(|e| e.to_string())?;
            json!({"result":"Установщик запущен","exit_after_install":true})
        }
        RunningApps => {
            json!({"runningApps":idrug_runtime::system::running_apps().map_err(|e|e.to_string())?})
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

#[cfg(target_os = "windows")]
fn trim_working_set() {
    extern "system" {
        fn GetCurrentProcess() -> *mut std::ffi::c_void;
        fn SetProcessWorkingSetSize(
            hProcess: *mut std::ffi::c_void,
            dwMinimumWorkingSetSize: usize,
            dwMaximumWorkingSetSize: usize,
        ) -> i32;
    }
    unsafe {
        SetProcessWorkingSetSize(GetCurrentProcess(), usize::MAX, usize::MAX);
    }
}
#[cfg(not(target_os = "windows"))]
fn trim_working_set() {}

async fn measure_latencies_concurrent(
    targets: Vec<(String, idrug_core::subscription::Profile)>,
    active_id: Option<String>,
    root: std::path::PathBuf,
    bundle: Option<connection::CoreBundle>,
) -> serde_json::Map<String, serde_json::Value> {
    use tokio::task::JoinSet;
    let mut set = JoinSet::new();
    let semaphore = std::sync::Arc::new(tokio::sync::Semaphore::new(4));

    for (id, profile) in targets {
        let permit = semaphore.clone();
        let root = root.clone();
        let bundle = bundle.clone();
        let is_active = active_id.as_deref() == Some(&id);
        set.spawn(async move {
            let _guard = permit.acquire_owned().await;
            // A failed active TUN must remain unavailable, even if a separate
            // proxy or the remote endpoint can still be reached directly.
            let latency = select_latency_probe(
                is_active,
                idrug_runtime::connection::probe_active_tunnel(),
                async {
                    // Inactive profiles: probe their own proxy, then endpoint reachability.
                    if let Some(b) = bundle {
                        let test_dir = root.join("latency-tests").join(&id);
                        let request = connection::Request {
                            profile: profile.clone(),
                            policy: NetworkPolicy::default(),
                        };
                        if let Ok(Ok(ms)) = tokio::time::timeout(
                            std::time::Duration::from_millis(3500),
                            connection::latency_profile(b, test_dir, request),
                        )
                        .await
                        {
                            return Some(ms);
                        }
                    }
                    // This fallback is never used for the active TUN.
                    if let Some((host, port)) = profile.primary_endpoint() {
                        if let Some(ms) = ping_endpoint(&host, port).await {
                            return Some(ms);
                        }
                    }
                    None
                },
            )
            .await;
            (id, latency)
        });
    }

    let mut map = serde_json::Map::new();
    while let Some(res) = set.join_next().await {
        if let Ok((id, Some(ms))) = res {
            map.insert(id, json!(ms));
        }
    }
    map
}

/// Poll exactly the selected measurement; in particular no fallthrough after
/// an active-tunnel failure. Keeping this boundary explicit enables offline tests.
async fn select_latency_probe(
    active: bool,
    tunnel: impl std::future::Future<Output = Option<u64>>,
    inactive: impl std::future::Future<Output = Option<u64>>,
) -> Option<u64> {
    if active {
        tunnel.await
    } else {
        inactive.await
    }
}

async fn ping_endpoint(host: &str, port: u16) -> Option<u64> {
    let timeout = std::time::Duration::from_millis(1500);
    let target = format!("{}:{}", host, port);
    let started = std::time::Instant::now();
    match tokio::time::timeout(timeout, tokio::net::TcpStream::connect(&target)).await {
        Ok(Ok(_stream)) => {
            let ms = started.elapsed().as_millis().clamp(1, 9999) as u64;
            Some(ms)
        }
        Ok(Err(err)) => {
            // TCP RST from remote server means packet reached host and returned 1 RTT
            if err.kind() == std::io::ErrorKind::ConnectionRefused {
                let ms = started.elapsed().as_millis().clamp(1, 9999) as u64;
                Some(ms)
            } else {
                None
            }
        }
        Err(_) => None,
    }
}

#[cfg(test)]
mod ui_state_tests {
    use super::*;
    #[tokio::test]
    async fn failed_active_tunnel_never_polls_a_healthy_fallback() {
        let result = select_latency_probe(true, async { None }, async {
            panic!("must not replace failed TUN with independent proxy/TCP latency");
        })
        .await;
        assert_eq!(result, None);
        assert_eq!(
            select_latency_probe(true, async { Some(123) }, async {
                panic!("active TUN must be the only measurement");
            })
            .await,
            Some(123)
        );
    }

    #[tokio::test]
    async fn inactive_profile_keeps_its_own_measurement_without_probing_tun() {
        assert_eq!(
            select_latency_probe(
                false,
                async {
                    panic!("inactive profile must not measure the current tunnel");
                },
                async { Some(45) }
            )
            .await,
            Some(45)
        );
        assert_eq!(
            select_latency_probe(false, async { Some(10) }, async { None }).await,
            None
        );
    }

    fn desktop() -> Desktop {
        let (s, load) = Desktop::boot();
        drop(load);
        s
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
