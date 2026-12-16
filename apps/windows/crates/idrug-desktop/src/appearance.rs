//! Native rendering of the existing Material layout; values follow renderer.tailwind.css.
use super::*;
mod card_face;
mod expressive;
mod frame;
mod heading;
mod motion;
mod screens;
use crate::icons;
use crate::theme::{shape, typography};
use heading::heading;
use iced::widget::{column, row};
use iced::{
    alignment,
    widget::{mouse_area, opaque, stack, svg},
    Border, Color, Padding,
};
fn medium() -> Font {
    typography::MEDIUM
}
fn semibold() -> Font {
    typography::EMPHASIZED
}
fn protocol_label(protocol: &str) -> &str {
    match protocol.to_ascii_lowercase().as_str() {
        "vless" => "VLESS",
        "vmess" => "VMess",
        "ss" | "shadowsocks" => "Shadowsocks",
        "trojan" => "Trojan",
        "hysteria" | "hysteria2" => "Hysteria 2",
        "socks" | "socks5" => "SOCKS5",
        "xray" | "zeltun" | "sing-box" | "" => "VPN",
        _ => protocol,
    }
}
const GAMING_ROUTE: &str = "Через Россию";

fn gaming_status(phase: Phase, verified: bool) -> &'static str {
    match phase {
        Phase::Connected if verified => "Игровой режим включён",
        Phase::Connected => "Проверяем связь",
        Phase::Idle => "Игровой режим выключен",
        Phase::Preparing => "Подключаемся",
        Phase::Verifying if verified => "Проверяем связь",
        Phase::Verifying => "Проверяем подключение",
        Phase::Recovering => "Восстанавливаем связь",
        Phase::Stopping => "Отключаем игровой режим",
        Phase::Failed => "Не удалось подключиться",
    }
}

#[derive(Clone, PartialEq, Eq)]
pub(super) enum Modal {
    Exiting,
    Cleanup,
    Proxy { abandoned: bool },
    Variants(String),
    Close,
    List,
    Import,
}
/// The complete visual input to a location. Iced keeps the widget tree
/// (including its button animations) until one of these values changes.
#[derive(Clone, Copy, Hash, PartialEq, Eq)]
struct LocationCard<'a> {
    id: &'a str,
    name: &'a str,
    protocol: &'a str,
    transport: &'a str,
    light: bool,
    selected: bool,
    favorite: bool,
    selecting: bool,
    ping: CardPing,
}

#[derive(Clone, Copy, Hash, PartialEq, Eq)]
enum CardPing {
    Unknown,
    Pending,
    Measured(u64),
    Failed(&'static str),
}

impl Desktop {
    pub(super) fn material_view(&self) -> Element<'_, Message> {
        let m = Material::palette(self.light);
        let page = if self.page == Page::Connections {
            self.connections_material()
        } else {
            self.screens_material()
        };
        let page = scrollable(
            container(container(page).max_width(1120))
                .padding(Padding {
                    right: 16.,
                    ..Padding::ZERO
                })
                .center_x(Fill),
        )
        .width(Fill)
        .height(Fill)
        .direction(iced::widget::scrollable::Direction::Vertical(
            iced::widget::scrollable::Scrollbar::new()
                .width(10)
                .scroller_width(4),
        ))
        .style(move |theme, status| {
            let mut style = iced::widget::scrollable::default(theme, status);
            style.vertical_rail.background = None;
            style.vertical_rail.scroller.background = m.outline_variant.into();
            style.vertical_rail.scroller.border.radius = 99.0.into();
            style
        });
        let content = container(motion::destination(
            page.into(),
            self.page,
            self.pending_page,
            self.animations_enabled(),
            m.surface_container_low,
        ))
        .padding([24, 28])
        .width(Fill)
        .height(Fill)
        .style(move |_| m.panel(m.surface_container_low, shape::PANEL));
        let body = container(column![
            self.material_titlebar(),
            row![self.material_rail(), content]
                .height(Fill)
                .padding(Padding {
                    right: 12.,
                    bottom: 12.,
                    ..Padding::ZERO
                })
        ])
        .height(Fill)
        .width(Fill);
        let current = self.current_modal();
        let modal = current.as_ref().or(self.fading_modal.as_ref());
        if modal == Some(&Modal::Exiting) {
            let text_line = if self.installing_update {
                "Готовим обновление iDRUG Connections"
            } else if matches!(self.status.phase, Phase::Idle | Phase::Failed) {
                "Закрываем iDRUG Connections"
            } else {
                "Отключаем VPN и восстанавливаем настройки сети"
            };
            let dialog = container(text(text_line).size(18).font(medium()))
                .padding(28)
                .style(move |_| m.framed(m.surface_container_high, shape::DIALOG));
            return self.modal_surface(body.into(), dialog.into());
        }
        if modal == Some(&Modal::Cleanup) {
            let dialog = container(column![
                text("Отключение не подтверждено").size(26).font(medium()),
                text("Не удалось проверить восстановление сетевых настроек. При выходе без проверки интернет может остаться недоступным.").size(14).color(m.muted),
                row![
                    self.material_button("Остаться", None, Message::Dismiss, false),
                    self.material_button("Повторить", None, Message::Quit, true),
                    self.material_button("Всё равно выйти", Some("close"), Message::ExitAfterCleanupFailure, false)
                ].spacing(8)
            ].spacing(20)).padding(28).width(560).style(move |_| m.framed(m.surface_container_high, shape::DIALOG));
            return self.modal_surface(body.into(), dialog.into());
        }
        if let Some(Modal::Proxy { abandoned }) = modal {
            let description = if *abandoned {
                "Windows отправляет запросы через локальный прокси, который больше не отвечает. Из-за этого сайты могут не открываться."
            } else {
                "В Windows включён прокси. Браузеры и другие приложения могут использовать его для подключения. Если это рабочий прокси, оставьте его включённым."
            };
            let dialog = container(
                column![
                    icons::icon("globe", m.primary, 28.),
                    text("Отключить прокси Windows?").size(25).font(medium()),
                    text(description).size(15).color(m.muted),
                    row![
                        self.material_button("Оставить", None, Message::Dismiss, false),
                        self.material_button("Отключить", None, Message::ConfirmProxy, true)
                    ]
                    .spacing(8)
                ]
                .spacing(18),
            )
            .padding(28)
            .max_width(480)
            .style(move |_| m.framed(m.surface_container_high, shape::DIALOG));
            return self.modal_surface(body.into(), dialog.into());
        }
        if let Some(entry) = modal.and_then(|m| match m {
            Modal::Variants(id) => self.entries.iter().find(|e| &e.id == id),
            _ => None,
        }) {
            let mut variants = column![
                row![
                    text(entry.location_name.clone())
                        .font(medium())
                        .size(26)
                        .width(Fill),
                    self.material_icon("close", Message::CardMenu(entry.id.clone()), 40.)
                ],
                text("Варианты соединения").size(13).color(m.muted)
            ]
            .spacing(16);
            for variant in self
                .entries
                .iter()
                .filter(|e| e.location_key == entry.location_key)
            {
                variants = variants.push(expressive::control(
                    button(
                        row![
                            icons::icon(
                                if variant.selected { "check" } else { "globe" },
                                m.primary,
                                20.
                            ),
                            column![
                                text(variant.transport.clone()).font(semibold()).size(14),
                                text(display_name(&variant.name)).size(12).color(m.muted)
                            ]
                            .spacing(4)
                            .width(Fill)
                        ]
                        .spacing(12)
                        .align_y(alignment::Vertical::Center),
                    )
                    .padding(16)
                    .width(Fill),
                    Some(Message::Select(variant.id.clone())),
                    m.button(false, variant.selected),
                    expressive::Kind::Rounded,
                ));
            }
            variants = variants.push(self.material_button(
                if entry.favorite {
                    "Убрать из избранного"
                } else {
                    "В избранное"
                },
                Some("star"),
                Message::Favorite(entry.id.clone(), !entry.favorite),
                false,
            ));
            let dialog = container(variants)
                .padding(28)
                .width(500)
                .style(move |_| m.framed(m.surface_container_high, shape::DIALOG));
            return self.modal_surface(body.into(), dialog.into());
        }
        if modal == Some(&Modal::Close) {
            let tray = self.tray.is_some();
            let active = !matches!(self.status.phase, Phase::Idle | Phase::Failed);
            let detail = match (tray, active) {
                (true, true) => "В трее VPN продолжит работать. При выходе он отключится.",
                (true, false) => "Можно свернуть приложение в трей или завершить его.",
                (false, true) => {
                    "В свёрнутом окне VPN продолжит работать. При выходе он отключится."
                }
                (false, false) => "Можно свернуть окно на панель задач или завершить приложение.",
            };
            let dialog = container(
                column![
                    text("Закрыть iDRUG Connections?").size(26).font(medium()),
                    text(detail).size(14).color(m.muted),
                    row![
                        self.material_button("Отмена", None, Message::Dismiss, false),
                        self.material_button(
                            if tray {
                                "Свернуть в трей"
                            } else {
                                "Свернуть"
                            },
                            Some("minimize"),
                            Message::Window("hide"),
                            false
                        ),
                        self.material_button("Завершить", Some("close"), Message::Quit, true)
                    ]
                    .spacing(8)
                ]
                .spacing(20),
            )
            .padding(28)
            .width(560)
            .style(move |_| m.framed(m.surface_container_high, shape::DIALOG));
            return self.modal_surface(body.into(), dialog.into());
        }
        if modal == Some(&Modal::List) {
            let dialog = container(
                column![
                    row![
                        text(if self.rename_profile_id.is_some() {
                            "Переименовать"
                        } else {
                            "Создать список"
                        })
                        .size(26)
                        .font(medium())
                        .width(Fill),
                        self.material_icon("close", Message::ListDialog(false), 40.)
                    ],
                    text("Текущие приложения и режимы сохранятся в новом списке.")
                        .size(13)
                        .color(m.muted),
                    text_input("Название списка", &self.profile_name)
                        .id("split-list-name")
                        .on_input(|v| Message::Field("profile_name", v))
                        .padding(16),
                    row![
                        self.material_button("Отмена", None, Message::ListDialog(false), false),
                        self.material_button(
                            "Сохранить",
                            Some("check"),
                            Message::SaveProfile,
                            true
                        )
                    ]
                    .spacing(8)
                ]
                .spacing(20),
            )
            .padding(28)
            .width(480)
            .style(move |_| m.framed(m.surface_container_high, shape::DIALOG));
            return self.modal_surface(body.into(), dialog.into());
        }
        if modal == Some(&Modal::Import) {
            let modal = container(
                column![
                    row![
                        text("Добавить подключения").size(26).font(medium()),
                        space().width(Fill),
                        self.material_icon("close", Message::CloseImport, 40.)
                    ],
                    text(
                        "Вставьте ссылку на подписку или настройки подключения в формате JSON, VLESS, Hysteria 2, Trojan, Shadowsocks или SOCKS."
                    )
                    .size(13)
                    .color(m.muted),
                    text_editor(&self.editor)
                        .id("import-editor")
                        .on_action(Message::Edit)
                        .font(Font::MONOSPACE)
                        .size(13)
                        .height(140)
                        .style(editor_style),
                    row![
                        self.material_button("Вставить", None, Message::Paste, false),
                        space().width(Fill),
                        self.material_button(
                            if self.busy {
                                "Добавляем…"
                            } else {
                                "Добавить"
                            },
                            Some("plus"),
                            Message::Import,
                            true
                        )
                    ]
                    .spacing(12)
                ]
                .spacing(20),
            )
            .padding(28)
            .width(560)
            .style(move |_| m.framed(m.surface_container_high, shape::DIALOG));
            return self.modal_surface(body.into(), modal.into());
        }
        // The base and stack retain their widget state (including scroll
        // position and focus) while overlays come and go.
        self.feedback(stack![motion::body(body.into(), true)].into())
    }
    pub(super) fn current_modal(&self) -> Option<Modal> {
        if self.quit_state == QuitState::Stopping {
            Some(Modal::Exiting)
        } else if self.quit_state == QuitState::Unconfirmed {
            Some(Modal::Cleanup)
        } else if self.close_dialog {
            Some(Modal::Close)
        } else if let Some(proxy) = &self.proxy_prompt {
            Some(Modal::Proxy {
                abandoned: proxy.abandoned,
            })
        } else if let Some(id) = self
            .card_menu
            .as_ref()
            .filter(|id| self.entries.iter().any(|e| &e.id == *id))
        {
            Some(Modal::Variants(id.clone()))
        } else if self.list_dialog {
            Some(Modal::List)
        } else if self.importing {
            Some(Modal::Import)
        } else {
            None
        }
    }

    pub(super) fn animations_enabled(&self) -> bool {
        // A hidden window cannot present a spinner or complete a transition
        // via a redraw. Complete UI bookkeeping synchronously until restored.
        !self.hidden_to_tray && (!self.visual_fixture || self.animate_fixture)
    }

    fn modal_surface<'a>(
        &'a self,
        body: Element<'a, Message>,
        panel: Element<'a, Message>,
    ) -> Element<'a, Message> {
        let m = Material::palette(self.light);
        let backdrop = mouse_area(space().width(Fill).height(Fill)).on_press(Message::Dismiss);
        let panel = motion::dialog(
            panel,
            self.fading_modal.is_none(),
            self.animations_enabled(),
            m.surface_container_high,
        );
        self.feedback(
            stack![
                motion::body(body, false),
                backdrop,
                container(opaque(panel)).center_x(Fill).center_y(Fill)
            ]
            .into(),
        )
    }
    fn feedback<'a>(&'a self, body: Element<'a, Message>) -> Element<'a, Message> {
        if self.notice.is_empty() {
            return stack![body].into();
        }
        let m = Material::palette(self.light);
        let (bg, fg, icon_name) = match self.notice_tone {
            crate::NoticeTone::Success => (m.primary, m.on_primary, "check"),
            crate::NoticeTone::Error => (m.error, m.on_error, "info"),
            crate::NoticeTone::Info => (m.surface_container, m.text, "info"),
        };
        let style = m.text_button();
        let close = expressive::control(
            button(
                container(icons::icon("close", fg, 16.))
                    .center_x(36)
                    .center_y(36),
            )
            .padding(0),
            Some(Message::DismissNotice),
            button::Style {
                text_color: fg,
                ..style
            },
            expressive::Kind::Plain,
        );
        let toast = container(
            row![
                icons::icon(icon_name, fg, 18.),
                text(&self.notice).size(13).color(fg).font(medium()),
                space().width(4),
                close
            ]
            .spacing(12)
            .align_y(alignment::Vertical::Center),
        )
        .padding(Padding {
            top: 10.,
            bottom: 10.,
            left: 18.,
            right: 8.,
        })
        .max_width(560)
        .style(move |_| container::Style {
            text_color: Some(fg),
            background: Some(iced::Background::Color(bg)),
            border: iced::border::rounded(shape::LARGE),
            ..Default::default()
        });
        stack![
            body,
            container(opaque(motion::notice(
                toast.into(),
                self.notice_since,
                !self.hiding_notice,
                self.animations_enabled(),
                bg
            )))
            .align_x(alignment::Horizontal::Center)
            .align_y(alignment::Vertical::Bottom)
            .width(Fill)
            .height(Fill)
            .padding(Padding {
                left: 28.,
                right: 28.,
                bottom: 28.,
                top: 0.
            })
        ]
        .into()
    }
    fn material_titlebar(&self) -> Element<'_, Message> {
        let m = Material::palette(self.light);
        let brand = row![
            svg(svg::Handle::from_memory(
                include_bytes!("../../../assets/icons/brand.svg").as_slice()
            ))
            .width(24)
            .height(24),
            row![
                text("iDRUG").font(semibold()).size(13),
                text("Connections").size(13).color(m.muted)
            ]
            .spacing(4),
            text(env!("CARGO_PKG_VERSION")).size(11).color(m.muted)
        ]
        .spacing(8)
        .align_y(alignment::Vertical::Center);
        let connected = self.status.traffic_ready();
        let quality_warning = has_quality_warning(&self.status);
        let is_gaming =
            self.gaming_requested && !matches!(self.status.phase, Phase::Idle | Phase::Failed);
        let dot_color = if quality_warning {
            m.warning
        } else if connected {
            m.primary
        } else if matches!(
            self.status.phase,
            Phase::Preparing | Phase::Verifying | Phase::Recovering
        ) {
            m.warning
        } else if self.status.phase == Phase::Failed {
            m.error
        } else {
            m.outline
        };
        let label = if quality_warning {
            self.status.health.summary().unwrap_or("Проверяем связь")
        } else if is_gaming {
            if self.status.traffic_ready() {
                "Игровой режим · Через Россию"
            } else {
                gaming_status(self.status.phase, self.status.traffic_ready())
            }
        } else {
            match self.status.phase {
                Phase::Connected => "VPN включён",
                Phase::Preparing | Phase::Verifying => "Подключаемся",
                Phase::Recovering => "Переподключаемся",
                Phase::Stopping => "Отключаем VPN",
                Phase::Failed => "Нет подключения",
                Phase::Idle => "VPN выключен",
            }
        };
        let status = row![
            container(space().width(7).height(7)).style(move |_| m.panel(dot_color, 4.)),
            text(label)
                .size(12)
                .color(if connected { m.text } else { m.muted })
        ]
        .spacing(8)
        .align_y(alignment::Vertical::Center);
        let actions = row![
            self.window_glyph("minimize", Message::Window("minimize")),
            self.window_glyph("maximize", Message::Window("maximize")),
            self.window_glyph("close", Message::Close)
        ];
        let drag = mouse_area(
            container(
                row![
                    container(brand).width(212),
                    space().width(Fill),
                    status,
                    space().width(Fill),
                    space().width(80)
                ]
                .spacing(12)
                .align_y(alignment::Vertical::Center),
            )
            .width(Fill)
            .height(48)
            .align_y(alignment::Vertical::Center),
        )
        .on_press(Message::Window("drag"));
        row![drag, actions]
            .spacing(12)
            .padding(Padding {
                left: 20.,
                right: 8.,
                ..Padding::ZERO
            })
            .height(48)
            .align_y(alignment::Vertical::Center)
            .into()
    }
    fn window_glyph(&self, name: &str, message: Message) -> Element<'static, Message> {
        let m = Material::palette(self.light);
        let glyph = icons::with_stroke(name, m.muted, 16., 1.5);
        let tile = button(container(glyph).center_x(44).center_y(32)).padding(0);
        expressive::control(
            tile,
            Some(message),
            m.text_button(),
            expressive::Kind::Plain,
        )
    }
    fn material_rail(&self) -> Element<'_, Message> {
        let m = Material::palette(self.light);
        let mut nav = column![]
            .spacing(12)
            .padding(Padding {
                top: 20.,
                left: 6.,
                right: 6.,
                bottom: 12.,
            })
            .width(104)
            .height(Fill);
        for (page, glyph, label) in [
            (Page::Connections, "shield", "VPN"),
            (Page::Gaming, "game", "Для игр"),
            (Page::Apps, "apps", "Приложения"),
            (Page::Support, "heart", "Помощь"),
            (Page::Settings, "settings", "Настройки"),
        ] {
            let active = self.pending_page.unwrap_or(self.page) == page;
            let mark = container(icons::with_stroke(
                glyph,
                if active {
                    m.on_secondary_container
                } else {
                    m.muted
                },
                23.,
                if active { 2.4 } else { 1.8 },
            ))
            .center_x(60)
            .center_y(34);
            let control = button(
                column![
                    mark,
                    text(label).size(11).font(semibold()).color(if active {
                        m.text
                    } else {
                        m.muted
                    })
                ]
                .spacing(5)
                .width(Fill)
                .align_x(alignment::Horizontal::Center),
            )
            .width(92)
            .height(64)
            .padding([4, 0]);
            let style = m.text_button();
            nav = nav.push(expressive::control(
                control,
                Some(Message::Navigate(page)),
                style,
                expressive::Kind::Nav { active, palette: m },
            ));
        }
        let account = button(
            column![
                container(icons::icon("user", m.muted, 23.))
                    .center_x(60)
                    .center_y(34),
                text("Аккаунт").size(11).font(semibold()).color(m.muted)
            ]
            .spacing(5)
            .width(Fill)
            .align_x(alignment::Horizontal::Center),
        )
        .width(92)
        .height(64)
        .padding([4, 0]);
        let active = self.pending_page.unwrap_or(self.page) == Page::Account;
        let style = m.text_button();
        let account = expressive::control(
            account,
            Some(Message::Navigate(Page::Account)),
            style,
            expressive::Kind::Nav { active, palette: m },
        );
        nav.push(space().height(Fill)).push(account).into()
    }
    fn material_icon(&self, name: &str, message: Message, size: f32) -> Element<'static, Message> {
        let m = Material::palette(self.light);
        let glyph = 18.;
        let control = button(
            container(icons::icon(name, m.muted, glyph))
                .center_x(size)
                .center_y(size),
        )
        .padding(0)
        .width(size)
        .height(size);
        let style = m.text_button();
        expressive::control(control, Some(message), style, expressive::Kind::Plain)
    }
    fn material_button(
        &self,
        label: &str,
        icon: Option<&str>,
        message: Message,
        filled: bool,
    ) -> Element<'static, Message> {
        let m = Material::palette(self.light);
        let mut content = row![].spacing(8).align_y(alignment::Vertical::Center);
        if let Some(icon) = icon {
            content = content.push(icons::icon(
                icon,
                if filled {
                    m.on_secondary_container
                } else {
                    m.text
                },
                18.,
            ));
        }
        content = content.push(heading(label, typography::LABEL, 1.25));
        let enabled = !self.busy || !matches!(message, Message::Action(_));
        let control = button(container(content).center_y(Fill))
            .height(40)
            .padding([0, 16]);
        let style = m.button(false, filled);
        expressive::control(
            control,
            enabled.then_some(message),
            style,
            expressive::Kind::Plain,
        )
    }
    fn connection_button(
        &self,
        phase: Phase,
        action: Message,
        label_override: Option<&'static str>,
        icon_override: Option<&'static str>,
    ) -> Element<'static, Message> {
        let m = Material::palette(self.light);
        let phase = if phase == Phase::Verifying && has_active_tunnel(&self.status) {
            Phase::Connected
        } else {
            phase
        };
        let connected = phase == Phase::Connected && self.status.traffic_ready();
        let busy = matches!(
            phase,
            Phase::Preparing | Phase::Verifying | Phase::Recovering
        );
        let active = !matches!(phase, Phase::Idle | Phase::Failed);
        let foreground = if connected {
            m.primary_container
        } else {
            m.on_primary
        };
        let base = if connected {
            m.on_primary_container
        } else {
            m.primary
        };
        let label = if let Some(custom) = label_override {
            custom
        } else if busy {
            "Отменить"
        } else if active {
            "Отключить"
        } else {
            "Подключить"
        };
        let glyph: Element<'static, Message> = if let Some(icon_name) = icon_override {
            icons::with_stroke(icon_name, foreground, 38., 2.2).into()
        } else {
            let glyph_phase = if phase == Phase::Connected && !connected {
                Phase::Verifying
            } else {
                phase
            };
            power_glyph(foreground, glyph_phase, self.animations_enabled())
        };
        let content = column![
            container(glyph).center_x(48).center_y(48),
            text(label)
                .font(semibold())
                .size(16)
                .line_height(1.25)
                .color(foreground)
        ]
        .spacing(10)
        .align_x(alignment::Horizontal::Center);
        expressive::control(
            button(container(content).center_x(Fill).center_y(Fill))
                .padding(16)
                .width(158)
                .height(132),
            Some(action),
            button::Style {
                background: Some(base.into()),
                text_color: foreground,
                border: iced::border::rounded(shape::PANEL),
                ..Default::default()
            },
            expressive::Kind::Power { checked: connected },
        )
    }
    fn connections_material(&self) -> Element<'_, Message> {
        let m = Material::palette(self.light);
        let phase = if self.gaming_requested {
            Phase::Idle
        } else {
            self.status.phase
        };
        let official: Vec<_> = self
            .entries
            .iter()
            .filter(|e| e.kind == idrug_runtime::library::SourceKind::Official)
            .collect();
        let selected = self.entries.iter().find(|e| e.selected);
        let has_entries = !self.entries.is_empty();
        let welcome = !has_entries && matches!(phase, Phase::Idle | Phase::Failed);
        let background_check = phase == Phase::Verifying && has_active_tunnel(&self.status);
        let connected = phase == Phase::Connected && self.status.traffic_ready();
        let quality_message = if phase == Phase::Connected || background_check {
            self.status.health.summary()
        } else {
            None
        };
        let hero_color = if connected {
            m.on_primary_container
        } else {
            m.text
        };
        let subtitle_color = if connected {
            m.on_primary_container
        } else {
            m.muted
        };
        let protocol = selected
            .map(|e| protocol_label(&e.protocol))
            .unwrap_or("VPN");
        let is_gaming = self.gaming_requested;
        let (badge_color, badge_text) = if !has_entries {
            (m.primary, "VPN".to_string())
        } else if quality_message.is_some() {
            (m.warning, format!("{protocol} · Проверяем связь"))
        } else if is_gaming {
            (m.outline, "Обычный VPN".to_owned())
        } else {
            match phase {
                Phase::Connected => (m.primary, protocol.to_string()),
                Phase::Preparing | Phase::Verifying | Phase::Recovering => {
                    (m.primary, protocol.to_string())
                }
                Phase::Stopping => (m.outline, protocol.to_string()),
                Phase::Failed => (m.error, protocol.to_string()),
                Phase::Idle => (m.outline, protocol.to_string()),
            }
        };
        let (title, description) = if welcome {
            (
                "Добро пожаловать в iDRUG",
                "Войдите в аккаунт или добавьте свою подписку.",
            )
        } else if selected.is_none() && matches!(phase, Phase::Idle | Phase::Failed) {
            ("Выберите локацию", "Прежняя локация больше недоступна.")
        } else if is_gaming && !matches!(self.status.phase, Phase::Idle | Phase::Failed) {
            (
                "Обычный VPN выключен",
                "Чтобы переключиться с игрового режима, нажмите «Подключить».",
            )
        } else if background_check {
            (
                "Проверяем соединение",
                quality_message.unwrap_or("Проверяем доступ в интернет"),
            )
        } else if let Some(message) = quality_message {
            let title = if self.status.health.state == HealthState::Degraded {
                "Связь нестабильна"
            } else {
                "Проверяем соединение"
            };
            (title, message)
        } else {
            match phase {
                Phase::Idle => ("VPN выключен", "Интернет работает напрямую"),
                Phase::Connected if !self.status.traffic_ready() => {
                    ("Проверяем соединение", "Проверяем доступ в интернет")
                }
                Phase::Connected => ("VPN включён", "Подключено"),
                Phase::Preparing => ("Подключаемся", "Готовим соединение"),
                Phase::Verifying => ("Подключаемся", "Проверяем доступ"),
                Phase::Recovering => ("Переподключаемся", "Восстанавливаем соединение"),
                Phase::Stopping => ("Отключаем VPN", "Завершаем соединение"),
                Phase::Failed => ("Нет подключения", "Попробуйте подключиться ещё раз"),
            }
        };
        let location_text = if welcome {
            if self.authenticated {
                "Добавьте подписку или ключ".to_owned()
            } else {
                "Войдите через idrug.pw".to_owned()
            }
        } else if let Some(sel) = selected {
            display_name(&sel.name)
        } else if matches!(phase, Phase::Idle | Phase::Failed) {
            "Нажмите на карточку ниже".to_owned()
        } else {
            "Текущей локации больше нет в списке".to_owned()
        };
        let copy = column![
            row![
                container(space().width(7).height(7)).style(move |_| m.panel(badge_color, 4.)),
                text(badge_text).size(12).color(badge_color)
            ]
            .spacing(8)
            .align_y(alignment::Vertical::Center)
            .height(18),
            space().height(10),
            heading(title, 30., 1.25),
            space().height(6),
            text(description)
                .size(14)
                .color(subtitle_color)
                .line_height(1.5),
            space().height(16),
            row![
                icons::icon(if !has_entries { "link" } else { "globe" }, hero_color, 18.),
                text(location_text).font(semibold()).size(13)
            ]
            .spacing(8)
            .align_y(alignment::Vertical::Center)
            .height(20)
        ]
        .width(Fill);
        let power = if welcome {
            if !self.authenticated {
                self.connection_button(
                    Phase::Idle,
                    Message::Action(Action::Login),
                    Some("Войти"),
                    Some("login"),
                )
            } else {
                self.connection_button(
                    Phase::Idle,
                    Message::OpenImport,
                    Some("Добавить"),
                    Some("plus"),
                )
            }
        } else {
            self.connection_button(phase, Message::Action(Action::Power), None, None)
        };
        // A fixed footer keeps the selected location under the pointer. The
        // details enter the free space without relayout of the whole grid.
        let details = expressive::control(
            button(container(text("Сведения о соединении").size(12)).center_y(Fill))
                .height(44)
                .width(176)
                .padding([0, 6]),
            Some(Message::Details),
            button::Style {
                text_color: subtitle_color,
                border: iced::border::rounded(shape::MEDIUM),
                ..Default::default()
            },
            expressive::Kind::Disclosure {
                expanded: self.details,
            },
        );
        let ip = self
            .public_ip
            .as_deref()
            .unwrap_or(if self.ip_pending.is_some() {
                "Определяем…"
            } else {
                "Не удалось определить"
            });
        let app_list = self
            .selected_split
            .as_ref()
            .map(|p| p.name.as_str())
            .unwrap_or("Все приложения");
        let extra = row![
            connection_field(
                if has_quality_warning(&self.status) {
                    "Последний IP клиента"
                } else {
                    "Внешний IP клиента"
                },
                ip,
                subtitle_color,
                hero_color,
                m
            ),
            expressive::control(
                button(
                    row![
                        icons::icon("apps", subtitle_color, 18.),
                        connection_field("Приложения", app_list, subtitle_color, hero_color, m),
                        icons::icon("arrow", subtitle_color, 16.),
                    ]
                    .align_y(alignment::Vertical::Center)
                    .spacing(10)
                )
                .height(44)
                .width(iced::Length::FillPortion(1))
                .padding([3, 10]),
                Some(Message::Navigate(Page::Apps)),
                button::Style {
                    text_color: subtitle_color,
                    border: iced::border::rounded(shape::MEDIUM),
                    ..Default::default()
                },
                expressive::Kind::Plain,
            )
        ]
        .height(44)
        .width(Fill)
        .align_y(alignment::Vertical::Center)
        .spacing(16);
        let info = motion::details(
            extra.into(),
            self.details,
            self.animations_enabled(),
            if connected {
                m.primary_container
            } else {
                m.surface_container
            },
        );
        let hero = column![
            row![
                copy,
                container(power)
                    .width(164)
                    .align_x(alignment::Horizontal::Right)
            ]
            .spacing(32)
            .height(132)
            .align_y(alignment::Vertical::Center),
            space().height(16),
            container(space().height(1))
                .width(Fill)
                .style(move |_| m.panel(crate::theme::mix(m.surface_container, m.text, 0.15), 0.)),
            row![details, info]
                .spacing(20)
                .align_y(alignment::Vertical::Center)
        ];
        let hero = container(hero)
            .padding(Padding {
                top: 24.,
                left: 28.,
                right: 28.,
                bottom: 4.,
            })
            .width(Fill)
            .style(move |_| container::Style {
                text_color: Some(hero_color),
                ..Default::default()
            });
        let hero = motion::panel(hero.into(), connected, self.animations_enabled());
        let location_heading = row![
            row![
                heading("Локации", 22., 1.5),
                container(text(official.len().to_string()).size(12).color(m.muted))
                    .center_x(26)
                    .center_y(26)
                    .style(move |_| m.panel(m.surface_container_highest, shape::FULL))
            ]
            .spacing(6)
            .align_y(alignment::Vertical::Center),
            space().width(Fill),
            row![
                self.material_button(
                    "Обновить",
                    Some("refresh"),
                    Message::Action(Action::Refresh),
                    false
                ),
                self.material_button(
                    if self.measuring_latency {
                        "Остановить проверку"
                    } else {
                        "Проверить задержку"
                    },
                    Some(if self.measuring_latency {
                        "refresh"
                    } else {
                        "gauge"
                    }),
                    Message::MeasureLatency,
                    false
                ),
                self.material_button("Добавить", Some("plus"), Message::OpenImport, true)
            ]
            .spacing(8)
        ]
        .height(40)
        .align_y(alignment::Vertical::Center);
        let mut grid = column![].spacing(12);
        grid = grid.push(self.profile_grid(&official));
        if official.is_empty() {
            grid = grid.push(
                container(
                    column![
                        row![
                            container(icons::icon("shield", m.primary, 32.))
                                .center_x(56)
                                .center_y(56)
                                .style(move |_| m.panel(m.secondary_container, 20.)),
                            column![
                                text("Официальные локации iDRUG").size(18).font(medium()),
                                text("Войдите, чтобы загрузить локации из подписки iDRUG. Свой ключ или ссылку можно добавить отдельно.")
                                    .size(13)
                                    .color(m.muted)
                            ]
                            .spacing(4)
                            .width(Fill)
                        ]
                        .spacing(16)
                        .align_y(alignment::Vertical::Center),
                        row![
                            self.material_button(
                                "Войти через idrug.pw",
                                Some("login"),
                                Message::Action(Action::Login),
                                true
                            ),
                            self.material_button(
                                "Добавить ключ или ссылку",
                                Some("plus"),
                                Message::OpenImport,
                                false
                            )
                        ]
                        .spacing(10)
                    ]
                    .spacing(20),
                )
                .padding(24)
                .width(Fill)
                .style(move |_| m.framed(m.surface_container, shape::PANEL)),
            );
        }
        let mut locations = column![location_heading, grid].spacing(14);
        for source in self
            .sources
            .iter()
            .filter(|s| s.kind != idrug_runtime::library::SourceKind::Official)
        {
            let entries = self.entries.iter().filter(|e| e.source_id == source.id);
            let mut collection = column![row![
                column![
                    text(
                        if source.kind == idrug_runtime::library::SourceKind::Remote {
                            "СВОИ ИСТОЧНИКИ"
                        } else {
                            "ДОБАВЛЕНО ВРУЧНУЮ"
                        }
                    )
                    .size(11)
                    .color(m.muted),
                    text(source.name.clone()).size(22).font(medium())
                ]
                .spacing(6)
                .width(Fill),
                self.material_button(
                    "Обновить",
                    Some("refresh"),
                    Message::Action(Action::Refresh),
                    false
                ),
                self.material_icon(
                    "trash",
                    Message::Action(Action::RemoveSource(source.id.clone())),
                    40.
                )
            ]
            .spacing(12)
            .align_y(alignment::Vertical::Center)]
            .spacing(16);
            collection = collection.push(self.profile_grid(&entries.collect::<Vec<_>>()));
            locations = locations.push(collection);
        }
        let gaming_active = self.gaming_requested && self.status.traffic_ready();
        let vpn_active = !self.gaming_requested && self.status.traffic_ready();
        let quick = row![
            self.material_quick(
                "apps",
                match self.saved_policy.split_mode {
                    SplitMode::All => "Весь компьютер",
                    SplitMode::Only => "Только выбранные",
                    SplitMode::Exclude => "Кроме выбранных",
                },
                if vpn_active {
                    "VPN включён"
                } else {
                    "Настроить приложения"
                },
                Page::Apps,
                vpn_active,
            ),
            self.material_quick(
                "game",
                "Игровой режим",
                if gaming_active {
                    "Подключено через Россию"
                } else {
                    GAMING_ROUTE
                },
                Page::Gaming,
                gaming_active,
            )
        ]
        .spacing(8);
        let mut page = column![heading("Подключения", 32., 1.25), hero]
            .spacing(20)
            .width(Fill);
        if !self.gaming_requested {
            if let Some(error) = &self.status.error {
                page = page.push(
                    container(
                        row![
                            icons::icon("info", m.error, 20.),
                            text(error.clone()).size(13).color(m.error).width(Fill),
                            self.material_button(
                                "Повторить",
                                Some("refresh"),
                                Message::Action(Action::StartVpn),
                                false
                            )
                        ]
                        .spacing(12)
                        .align_y(alignment::Vertical::Center),
                    )
                    .padding([14, 18])
                    .width(Fill)
                    .style(move |_| m.framed(m.surface_container, shape::CARD)),
                );
            }
        }
        page.push(locations).push(quick).into()
    }
    fn profile_grid<'a>(&'a self, entries: &[&'a Entry]) -> Element<'a, Message> {
        let columns = grid_columns(self.viewport.width, entries.len());
        let mut grid = column![].spacing(12);
        for chunk in entries.chunks(columns) {
            // Lazy widgets report Shrink before their contents are available.
            // The row owns the allocation of equal-width columns.
            let mut line = row![].width(Fill).spacing(12);
            for entry in chunk {
                line = line.push(iced::widget::lazy(self.card_data(entry), |data| {
                    self.material_card(data)
                }));
            }
            for _ in chunk.len()..columns {
                line = line.push(space().width(Fill));
            }
            grid = grid.push(line);
        }
        grid.into()
    }
    fn card_data<'a>(&self, entry: &'a Entry) -> LocationCard<'a> {
        let ping = match self.latencies.get(&entry.id) {
            Some(Some(ms)) => CardPing::Measured(*ms),
            Some(None) => CardPing::Failed(
                self.latency_errors
                    .get(&entry.id)
                    .copied()
                    .unwrap_or("Нет ответа"),
            ),
            None if self.measuring_latency => CardPing::Pending,
            None => CardPing::Unknown,
        };
        LocationCard {
            id: &entry.id,
            name: &entry.name,
            protocol: &entry.protocol,
            transport: &entry.transport,
            light: self.light,
            selected: entry.selected,
            favorite: entry.favorite,
            selecting: self
                .pending_selection
                .as_ref()
                .is_some_and(|(id, _)| id == &entry.id),
            ping,
        }
    }

    fn material_card(&self, entry: &LocationCard<'_>) -> Element<'static, Message> {
        let m = Material::palette(entry.light);
        let color = if entry.selected {
            m.on_secondary_container
        } else {
            m.text
        };
        let subtitle = [protocol_label(entry.protocol), entry.transport]
            .into_iter()
            .filter(|part| !part.is_empty())
            .collect::<Vec<_>>()
            .join(" · ");
        let raw_name = entry.name.to_owned();
        let selected = entry.selected;
        let selecting = entry.selecting;
        let ping = entry.ping;
        let content = card_face::new(move || {
            let flag = flag(&country(&raw_name), m);
            let (mut label, dot) = match ping {
                CardPing::Unknown => ("—".to_owned(), None),
                CardPing::Pending => ("…".to_owned(), Some(m.primary)),
                CardPing::Failed(error) => (error.to_owned(), None),
                CardPing::Measured(ms) => {
                    let signal = match ms {
                        0..100 => m.success,
                        100..200 => m.warning,
                        _ => m.error,
                    };
                    (format!("{ms} мс"), Some(signal))
                }
            };
            if selecting {
                label = "Выбор…".into();
            }
            let ping_dot_color = dot.unwrap_or(m.outline);
            let ping_text_color = if selected && dot.is_some() {
                m.on_secondary_container
            } else {
                dot.unwrap_or(m.muted)
            };

            let check_badge = if selected {
                Some(
                    container(icons::icon("check", m.on_primary, 12.))
                        .center_x(18)
                        .center_y(18)
                        .style(move |_| m.panel(m.primary, 9.)),
                )
            } else {
                None
            };

            let mut head = row![flag]
                .spacing(8)
                .height(32)
                .align_y(alignment::Vertical::Center);
            if let Some(badge) = check_badge {
                head = head.push(badge);
            }
            let name = display_name(&raw_name);
            let title = iced::widget::tooltip(
                container(
                    text(card_title(&name))
                        .size(16)
                        .line_height(iced::Pixels(19.))
                        .font(semibold())
                        .color(color),
                )
                .width(Fill)
                .height(38)
                .clip(true),
                container(text(name).size(13).color(m.text))
                    .max_width(340)
                    .padding(8)
                    .style(move |_| m.panel(m.surface_container_highest, 8.)),
                iced::widget::tooltip::Position::FollowCursor,
            )
            .delay(Duration::from_millis(450));
            column![
                head.push(space().width(Fill))
                    .push(
                        container(space().width(6).height(6))
                            .style(move |_| m.panel(ping_dot_color, 3.))
                    )
                    .push(text(label).size(12).font(medium()).color(ping_text_color))
                    .push(space().width(32)),
                title,
                container(
                    text(subtitle.clone())
                        .size(12)
                        .color(m.muted)
                        .wrapping(iced::widget::text::Wrapping::None)
                )
                .height(18)
                .width(Fill)
                .clip(true),
            ]
            .spacing(6)
            .into()
        });
        // The entire card is one surface. Its menu has an independent,
        // overlaid hit area aligned with the latency indicator and flag.
        let selector = expressive::control(
            button(content)
                .width(Fill)
                .height(CARD_HEIGHT)
                .padding([14, 16]),
            Some(Message::Select(entry.id.to_owned())),
            button::Style {
                background: Some(
                    if selected {
                        m.secondary_container
                    } else {
                        m.surface_container
                    }
                    .into(),
                ),
                text_color: color,
                border: iced::border::rounded(shape::CARD).width(1.).color(m.edge()),
                ..Default::default()
            },
            expressive::Kind::Card {
                selected,
                palette: m,
            },
        );
        let menu = self.material_icon(
            if entry.favorite { "star" } else { "dots" },
            Message::CardMenu(entry.id.to_owned()),
            36.,
        );
        stack![
            selector,
            container(menu).align_right(Fill).padding(Padding {
                top: 12.,
                right: 8.,
                ..Padding::ZERO
            }),
        ]
        // The menu's layer belongs to this card, not the entire scrollable
        // area. Other cards need no compositing when this button changes.
        .clip(true)
        .into()
    }
    fn material_quick<'a>(
        &self,
        glyph: &str,
        title: &'a str,
        subtitle: &'a str,
        page: Page,
        active: bool,
    ) -> Element<'a, Message> {
        let m = Material::palette(self.light);
        let sub_content: Element<'a, Message> = if active {
            row![
                container(space().width(7).height(7)).style(move |_| m.panel(m.primary, 4.)),
                text(subtitle).color(m.text).size(12).font(semibold())
            ]
            .spacing(6)
            .align_y(alignment::Vertical::Center)
            .into()
        } else {
            text(subtitle).color(m.muted).size(12).into()
        };
        let tile = button(
            row![
                icons::icon(glyph, if active { m.primary } else { m.muted }, 20.),
                column![text(title).font(semibold()).size(14), sub_content]
                    .spacing(2)
                    .width(Fill),
                icons::icon("arrow", m.muted, 18.)
            ]
            .spacing(14)
            .align_y(alignment::Vertical::Center),
        )
        .padding([16, 20])
        .height(76)
        .width(Fill);
        expressive::control(
            tile,
            Some(Message::Navigate(page)),
            button::Style {
                background: Some(
                    if active {
                        m.surface_container_high
                    } else {
                        m.surface_container
                    }
                    .into(),
                ),
                text_color: m.text,
                border: iced::border::rounded(shape::CARD).width(1.).color(m.edge()),
                ..Default::default()
            },
            expressive::Kind::Rounded,
        )
    }
}
fn connection_field<'a>(
    label: &'static str,
    value: &'a str,
    sub: Color,
    fg: Color,
    m: &'static Material,
) -> Element<'a, Message> {
    let line = container(
        text(value)
            .size(13)
            .font(medium())
            .color(fg)
            .wrapping(iced::widget::text::Wrapping::None),
    )
    .clip(true)
    .width(Fill)
    .height(20);
    column![
        text(label).size(11).color(sub),
        iced::widget::tooltip(
            line,
            container(text(value).size(13).color(m.text))
                .padding(8)
                .max_width(360)
                .style(move |_| m.framed(m.surface_container_highest, 8.)),
            iced::widget::tooltip::Position::FollowCursor,
        )
        .delay(Duration::from_millis(450))
    ]
    .width(Fill)
    .into()
}
const CARD_HEIGHT: f32 = 128.;
fn grid_columns(width: f32, count: usize) -> usize {
    // Match the rail, page padding, scrollbar and page width cap.
    let available = (width - 104. - 12. - 56. - 16.).clamp(0., 1120.);
    let columns = ((available + 12.) / (264. + 12.)).floor().clamp(1., 4.) as usize;
    // Balance short subscriptions without adding a row or changing order.
    if columns == 4 && count > 4 && count.div_ceil(3) == count.div_ceil(4) {
        3
    } else {
        columns
    }
}

// Keep at most two short lines in the grid. The tooltip retains the full title.
fn card_title(name: &str) -> String {
    use unicode_segmentation::UnicodeSegmentation;
    const MAX: usize = 42;
    match name.grapheme_indices(true).nth(MAX) {
        Some((end, _)) => format!("{}…", name[..end].trim_end()),
        None => name.to_owned(),
    }
}

fn regional(c: char) -> Option<u8> {
    ('🇦'..='🇿')
        .contains(&c)
        .then(|| b'a' + (c as u32 - '🇦' as u32) as u8)
}
fn country(name: &str) -> String {
    if let Some((a, b)) = name
        .chars()
        .zip(name.chars().skip(1))
        .find_map(|(a, b)| Some((regional(a)?, regional(b)?)))
    {
        return String::from_iter([char::from(a), char::from(b)]);
    }
    // Build the dictionary once, using the same punctuation and whitespace
    // rules on labels and names. Prefer the longest complete country name.
    fn normalize(s: &str) -> String {
        s.to_lowercase()
            .split(|c: char| !c.is_alphanumeric())
            .filter(|s| !s.is_empty())
            .collect::<Vec<_>>()
            .join(" ")
    }
    type Labels = std::collections::HashMap<String, Vec<(&'static str, String)>>;
    static COUNTRIES: std::sync::OnceLock<Labels> = std::sync::OnceLock::new();
    let dictionary = COUNTRIES.get_or_init(|| {
        let mut words = Labels::new();
        for (code, raw) in include_str!("../../../assets/flags/countries.tsv")
            .lines()
            .filter_map(|line| line.split_once('\t'))
        {
            let label = normalize(raw);
            if let Some(first) = label.split_whitespace().next() {
                words
                    .entry(first.to_owned())
                    .or_default()
                    .push((code, label));
            }
        }
        words
    });
    let text = normalize(name);
    let mut rest = text.as_str();
    let mut best = "";
    let mut length = 0;
    while !rest.is_empty() {
        let (word, next) = rest.split_once(' ').unwrap_or((rest, ""));
        if let Some(labels) = dictionary.get(word) {
            for (code, label) in labels {
                if label.len() > length
                    && rest
                        .strip_prefix(label)
                        .is_some_and(|tail| tail.is_empty() || tail.starts_with(' '))
                {
                    best = code;
                    length = label.len();
                }
            }
        }
        rest = next;
    }
    if !best.is_empty() {
        return best.to_owned();
    }

    for (term, code) in [
        ("Нидерланд", "nl"),
        ("Герман", "de"),
        ("Финлянд", "fi"),
        ("Франц", "fr"),
        ("США", "us"),
        ("Япони", "jp"),
        ("Москв", "ru"),
        ("Испан", "es"),
        ("Швеци", "se"),
        ("Швейцар", "ch"),
        ("Праг", "cz"),
    ] {
        if name.contains(term) {
            return code.to_owned();
        }
    }
    String::new()
}
fn display_name(name: &str) -> String {
    let mut chars = name.chars().peekable();
    let mut title = String::new();
    while let Some(c) = chars.next() {
        if regional(c).is_some() && chars.peek().is_some_and(|c| regional(*c).is_some()) {
            chars.next();
            if chars.peek() == Some(&'\u{fe0f}') {
                chars.next();
            }
        } else {
            title.push(c);
        }
    }
    let without_flags = if title != name {
        title.trim_matches(|c: char| {
            c.is_whitespace() || matches!(c, '|' | '·' | '-' | '—' | '–' | '•')
        })
    } else {
        &title
    };
    let title = without_flags
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if title.is_empty() {
        country(name).to_uppercase()
    } else {
        title
    }
}
fn flag(code: &str, m: &'static Material) -> Element<'static, Message> {
    let bytes: Option<&'static [u8]> = include!(concat!(env!("OUT_DIR"), "/flags.rs"));
    if let Some(bytes) = bytes {
        svg(svg::Handle::from_memory(bytes))
            .width(32)
            .height(32)
            .into()
    } else {
        container(icons::icon("globe", m.primary, 24.))
            .center_x(32)
            .center_y(32)
            .style(move |_| m.panel(m.surface_container_highest, 16.))
            .into()
    }
}
pub(super) fn fixture_entries() -> Vec<Entry> {
    [
        ("nl", "Нидерланды"),
        ("de", "🇩🇪 Германия · основной сервер с очень длинным названием для проверки переноса текста на карточке"),
        ("fi", "Финляндия"),
        ("fr", "Франция"),
        ("us", "США"),
        ("jp", "Япония"),
    ]
    .into_iter()
    .enumerate()
    .map(|(i, (id, name))| Entry {
        id: format!("visual:{id}"),
        revision: Default::default(),
        name: name.into(),
        protocol: "vless".into(),
        location_name: name.into(),
        location_key: format!("visual-{id}"),
        profile_routes_websites: false,
        transport: "XHTTP · Reality".into(),
        source_id: "visual".into(),
        source_name: "Visual fixture".into(),
        kind: idrug_runtime::library::SourceKind::Official,
        favorite: false,
        selected: i == 0,
    })
    .collect()
}

fn power_glyph(color: Color, phase: Phase, animate: bool) -> Element<'static, Message> {
    use std::sync::LazyLock;
    fn glyph(path: &str) -> svg::Handle {
        svg::Handle::from_memory(format!("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 48 48' fill='none' stroke='white' stroke-width='2.5' stroke-linecap='round' stroke-linejoin='round'>{path}</svg>").into_bytes())
    }
    static CONNECTED: LazyLock<svg::Handle> = LazyLock::new(|| {
        glyph("<circle cx='24' cy='24' r='20' opacity='.22'/><path d='m15 24 6 6 12-13'/>")
    });
    static BUSY: LazyLock<svg::Handle> = LazyLock::new(|| {
        glyph("<circle cx='24' cy='24' r='18' opacity='.2'/><circle cx='24' cy='24' r='18' stroke-dasharray='72 114'/>")
    });
    static IDLE: LazyLock<svg::Handle> =
        LazyLock::new(|| glyph("<path d='M24 9v15M14 14a16 16 0 1 0 20 0'/>"));
    let handle = match phase {
        Phase::Connected => &*CONNECTED,
        Phase::Preparing | Phase::Verifying | Phase::Recovering | Phase::Stopping if animate => {
            return motion::spinner(BUSY.clone(), color)
        }
        Phase::Preparing | Phase::Verifying | Phase::Recovering | Phase::Stopping => &*BUSY,
        _ => &*IDLE,
    };
    svg(handle.clone())
        .style(move |_, _| svg::Style { color: Some(color) })
        .width(48)
        .height(48)
        .into()
}

#[cfg(test)]
mod profile_display_tests {
    use super::*;
    use iced::advanced::{layout::Limits, renderer::Headless, widget::Tree};

    fn test_renderer() -> iced::Renderer {
        tokio::runtime::Builder::new_current_thread()
            .build()
            .unwrap()
            .block_on(iced::Renderer::new(
                typography::FACE,
                typography::LABEL.into(),
                Some("tiny-skia"),
            ))
            .unwrap()
    }

    #[test]
    fn card_labels_are_built_on_visibility_and_preserve_the_tooltip() {
        use iced::advanced::{clipboard, mouse, renderer, Layout, Shell};
        use iced::{Point, Rectangle, Vector};
        use std::{cell::Cell, rc::Rc};
        let mut renderer = test_renderer();
        let allocations = Rc::new(Cell::new(0));
        let counter = allocations.clone();
        let mut face = card_face::new(move || {
            counter.set(counter.get() + 1);
            iced::widget::tooltip(
                space().width(Fill).height(Fill),
                text("Полное название"),
                iced::widget::tooltip::Position::FollowCursor,
            )
            .into()
        });
        let mut tree = Tree::new(face.as_widget());
        let viewport = Rectangle::with_size(Size::new(800., 400.));
        let cursor = mouse::Cursor::Available(Point::new(80., 200.));
        let event = iced::Event::Mouse(mouse::Event::CursorEntered);
        for (width, y, expected) in [
            (320., 700., 0),
            (320., 130., 1),
            (320., 120., 1),
            (275., 120., 2),
            (275., 700., 2),
            (275., 120., 3),
        ] {
            let size = Size::new(width, 100.);
            let node = face
                .as_widget_mut()
                .layout(&mut tree, &renderer, &Limits::new(size, size));
            let layout = Layout::with_offset(Vector::new(44., y), &node);
            face.as_widget().draw(
                &tree,
                &mut renderer,
                &Theme::Dark,
                &renderer::Style::default(),
                layout,
                cursor,
                &viewport,
            );
            assert_eq!(allocations.get(), expected);
            face.as_widget_mut().update(
                &mut tree,
                &event,
                layout,
                cursor,
                &renderer,
                &mut clipboard::Null,
                &mut Shell::new(&mut Vec::new()),
                &viewport,
            );
            let tooltip =
                face.as_widget_mut()
                    .overlay(&mut tree, layout, &renderer, &viewport, Vector::ZERO);
            assert_eq!(tooltip.is_some(), y < viewport.height);
        }
    }

    #[test]
    fn cached_card_layout_fills_each_column_including_long_titles() {
        let renderer = test_renderer();
        let (mut ui, _) = Desktop::boot();
        let entries = fixture_entries();
        for (window, count, cols) in [
            (1280., 6, 3),
            (1280., 4, 4),
            (1024., 5, 3),
            (900., 6, 2),
            (610., 6, 1),
        ] {
            ui.viewport.width = window;
            let width = window - 188.;
            let limits = Limits::new(Size::ZERO, Size::new(width, 1200.));
            let cards = entries[..count].iter().collect::<Vec<_>>();
            let mut grid = ui.profile_grid(&cards);
            let mut tree = Tree::new(grid.as_widget());
            let layout = grid.as_widget_mut().layout(&mut tree, &renderer, &limits);
            assert_eq!(layout.children().len(), count.div_ceil(cols));
            let expected = (width + 12.) / cols as f32 - 12.;
            for (row, entries) in layout.children().iter().zip(cards.chunks(cols)) {
                assert_eq!(row.children().len(), cols);
                for cell in row.children().iter().take(entries.len()) {
                    assert!((cell.size().width - expected).abs() < 0.1);
                    assert_eq!(cell.size().height, CARD_HEIGHT);
                }
            }
        }
    }

    #[test]
    fn cached_cards_route_clicks_to_the_right_profile_and_menu_after_reorder() {
        use iced::advanced::{clipboard, mouse, Layout, Shell};
        let renderer = test_renderer();
        let (mut ui, _) = Desktop::boot();
        ui.viewport.width = 1280.;
        let entries = fixture_entries();
        let mut cards = entries.iter().collect::<Vec<_>>();
        let mut tree = Tree::empty();
        let viewport = iced::Rectangle::with_size(Size::new(1092., 400.));
        let mut send = |cards: &[&Entry], event, menu: bool| {
            let mut view = ui.profile_grid(cards);
            tree.diff(view.as_widget());
            let node = view.as_widget_mut().layout(
                &mut tree,
                &renderer,
                &Limits::new(Size::ZERO, viewport.size()),
            );
            let layout = Layout::new(&node);
            let bounds = layout
                .children()
                .next()
                .unwrap()
                .children()
                .nth(2)
                .unwrap()
                .bounds();
            let point = if menu {
                iced::Point::new(bounds.x + bounds.width - 26., bounds.y + 30.)
            } else {
                bounds.center()
            };
            let mut messages = Vec::new();
            view.as_widget_mut().update(
                &mut tree,
                &iced::Event::Mouse(event),
                layout,
                mouse::Cursor::Available(point),
                &renderer,
                &mut clipboard::Null,
                &mut Shell::new(&mut messages),
                &viewport,
            );
            messages
        };
        let press = mouse::Event::ButtonPressed(mouse::Button::Left);
        let release = mouse::Event::ButtonReleased(mouse::Button::Left);
        for menu in [false, true] {
            assert!(send(&cards, press, menu).is_empty());
            let clicked = send(&cards, release, menu);
            match (menu, clicked.as_slice()) {
                (true, [Message::CardMenu(id)]) | (false, [Message::Select(id)]) => {
                    assert_eq!(id, &cards[2].id);
                }
                _ => panic!("a click must trigger exactly one matching action"),
            }
            assert!(send(&cards, press, menu).is_empty());
            cards.swap(0, 2);
            assert!(send(&cards, release, menu).is_empty());
        }
    }

    #[test]
    fn scrolling_to_last_rows_and_back_keeps_clicks_aligned_with_labels() {
        use iced::advanced::{clipboard, mouse, renderer, Layout, Shell};
        use iced::{Event, Point, Rectangle};
        let mut renderer = test_renderer();
        let (mut ui, _) = Desktop::boot();
        ui.viewport.width = 1024.;
        let sample = fixture_entries();
        let entries = (0..60)
            .map(|index| {
                let mut entry = sample[index % sample.len()].clone();
                entry.id = format!("test-{index}");
                entry
            })
            .collect::<Vec<_>>();
        let cards = entries.iter().collect::<Vec<_>>();
        let mut tree = Tree::empty();
        let viewport = Rectangle::with_size(Size::new(836., 2. * CARD_HEIGHT + 12.));
        let cursor = mouse::Cursor::Available(Point::new(80., 72.));
        for (dy, id) in [(-100., "test-54"), (100., "test-0")] {
            let mut messages = Vec::new();
            for event in [
                Event::Mouse(mouse::Event::WheelScrolled {
                    delta: mouse::ScrollDelta::Lines { x: 0., y: dy },
                }),
                Event::Window(window::Event::RedrawRequested(std::time::Instant::now())),
                Event::Mouse(mouse::Event::ButtonPressed(mouse::Button::Left)),
                Event::Mouse(mouse::Event::ButtonReleased(mouse::Button::Left)),
            ] {
                let mut view: Element<'_, Message> = scrollable(ui.profile_grid(&cards))
                    .width(Fill)
                    .height(Fill)
                    .into();
                tree.diff(view.as_widget());
                let node = view.as_widget_mut().layout(
                    &mut tree,
                    &renderer,
                    &Limits::new(Size::ZERO, viewport.size()),
                );
                let layout = Layout::new(&node);
                view.as_widget_mut().update(
                    &mut tree,
                    &event,
                    layout,
                    cursor,
                    &renderer,
                    &mut clipboard::Null,
                    &mut Shell::new(&mut messages),
                    &viewport,
                );
                view.as_widget().draw(
                    &tree,
                    &mut renderer,
                    &Theme::Dark,
                    &renderer::Style::default(),
                    layout,
                    cursor,
                    &viewport,
                );
            }
            assert!(matches!(messages.as_slice(), [Message::Select(actual)] if actual == id));
        }
    }

    #[test]
    fn card_tracks_only_its_own_selection_and_latency() {
        let (mut ui, _) = Desktop::boot();
        let entries = fixture_entries();
        let card = ui.card_data(&entries[0]);
        let other = ui.card_data(&entries[1]);
        let id = entries[0].id.clone();
        ui.pending_selection = Some((id.clone(), false));
        assert!(ui.card_data(&entries[0]) != card);
        ui.pending_selection = None;
        ui.latencies.insert(id.clone(), Some(42));
        let measured = ui.card_data(&entries[0]);
        assert!(measured != card && ui.card_data(&entries[1]) == other);
        ui.latencies.insert(id.clone(), None);
        let failed = ui.card_data(&entries[0]);
        assert!(failed != measured && failed != card);
        ui.latency_errors.insert(id, "Тайм-аут");
        assert!(ui.card_data(&entries[0]) != failed);
        assert!(ui.card_data(&entries[1]) == other);
    }

    #[test]
    fn card_refreshes_after_metadata_theme_or_identity_change() {
        let (mut ui, _) = Desktop::boot();
        let entries = fixture_entries();
        let entry = &entries[0];
        let initial = ui.card_data(entry);
        for update in [
            |e: &mut Entry| e.selected = !e.selected,
            |e: &mut Entry| e.favorite = !e.favorite,
            |e: &mut Entry| e.id.push('2'),
            |e: &mut Entry| e.name.push('2'),
            |e: &mut Entry| e.protocol.push('2'),
            |e: &mut Entry| e.transport.push('2'),
        ] {
            let mut updated = entry.clone();
            update(&mut updated);
            assert!(ui.card_data(&updated) != initial);
        }
        ui.light = !ui.light;
        assert!(ui.card_data(entry) != initial);
    }

    #[test]
    fn grid_balances_short_lists_and_maintains_card_width() {
        for (count, columns) in [(4, 4), (5, 3), (6, 3), (7, 4), (8, 4), (9, 3), (14, 4)] {
            assert_eq!(grid_columns(1280., count), columns);
        }
        assert_eq!(grid_columns(1024., 14), 3);
        assert_eq!(grid_columns(900., 14), 2);
        assert_eq!(grid_columns(610., 14), 1);
        assert_eq!(grid_columns(2560., 14), 4);
    }
    #[test]
    fn every_shipped_country_name_and_flag_pair_is_recognized() {
        for (code, label) in include_str!("../../../assets/flags/countries.tsv")
            .lines()
            .filter_map(|s| s.split_once('\t'))
        {
            assert_eq!(country(label), code, "{label}");
            let emoji: String = code
                .bytes()
                .map(|b| char::from_u32('🇦' as u32 + u32::from(b - b'a')).unwrap())
                .collect();
            let title = format!("{emoji} | Test {emoji}");
            assert_eq!(country(&title), code);
            assert_eq!(display_name(&title), "Test");
        }
    }

    #[test]
    fn preserves_graphemes_and_short_names() {
        assert_eq!(display_name("🇯🇵"), "JP");
        assert_eq!(card_title("Короткий"), "Короткий");
        assert_eq!(
            card_title(&"o\u{308}".repeat(64)),
            "o\u{308}".repeat(42) + "…"
        );
        assert_eq!(country("Server — New    Zealand"), "nz");
        assert_eq!(country("fooindianabar"), "");
        assert_eq!(gaming_status(Phase::Connected, false), "Проверяем связь");
    }
}
