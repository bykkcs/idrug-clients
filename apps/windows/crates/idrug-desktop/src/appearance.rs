//! Native rendering of the existing Material layout; values follow renderer.tailwind.css.
use super::*;
mod expressive;
mod heading;
mod motion;
mod screens;
use crate::icons;
use heading::heading;
use iced::widget::{column, row};
use iced::{
    alignment, font,
    widget::{mouse_area, opaque, stack, svg},
    Border, Color, Padding,
};
const FACE: Font = Font::with_name("iDRUG Material Sans");
fn medium() -> Font {
    Font {
        weight: font::Weight::Medium,
        ..FACE
    }
}
fn semibold() -> Font {
    Font {
        weight: font::Weight::Semibold,
        ..FACE
    }
}
impl Desktop {
    pub(super) fn material_view(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let page = if self.page == Page::Connections {
            self.connections_material()
        } else {
            self.screens_material()
        };
        let elapsed = self.navigation_started.elapsed().as_secs_f32();
        let page = if self.pending_page.is_some() {
            motion::departure(page, self.departure_started.elapsed().as_secs_f32(), m.low)
        } else if !self.visual_fixture && elapsed < 0.36 {
            motion::destination(page, elapsed, m.low)
        } else {
            page
        };
        let content = container(
            scrollable(
                container(container(page).max_width(1120))
                    .center_x(Fill)
                    .padding(Padding {
                        right: 10.,
                        ..Padding::ZERO
                    }),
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
                style.vertical_rail.scroller.background = m.line.into();
                style.vertical_rail.scroller.border.radius = 99.0.into();
                style
            }),
        )
        .padding([28, 32])
        .width(Fill)
        .height(Fill)
        .style(move |_| m.panel(m.low, 32.));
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
        .width(Fill)
        .style(move |_| m.panel(m.surface, 0.));
        if let Some(entry) = self
            .card_menu
            .as_ref()
            .and_then(|id| self.entries.iter().find(|e| &e.id == id))
        {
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
                variants = variants.push(
                    button(
                        row![
                            icons::icon(
                                if variant.selected { "check" } else { "globe" },
                                m.primary,
                                20.
                            ),
                            column![
                                text(variant.transport.clone()).font(semibold()).size(14),
                                text(variant.name.clone()).size(12).color(m.muted)
                            ]
                            .spacing(4)
                            .width(Fill)
                        ]
                        .spacing(12)
                        .align_y(alignment::Vertical::Center),
                    )
                    .padding(16)
                    .width(Fill)
                    .on_press(Message::Select(variant.id.clone()))
                    .style(m.button(false, variant.selected)),
                );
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
                .style(move |_| m.panel(m.high, 28.));
            return self.modal_surface(body.into(), dialog.into());
        }
        if self.close_dialog {
            let dialog = container(
                column![
                    text("Закрыть iDRUG Connections?").size(26).font(medium()),
                    text("Можно оставить VPN работать в трее или завершить приложение.")
                        .size(14)
                        .color(m.muted),
                    row![
                        self.material_button("Отмена", None, Message::Dismiss, false),
                        self.material_button(
                            "В трей",
                            Some("user"),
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
            .style(move |_| m.panel(m.high, 28.));
            return self.modal_surface(body.into(), dialog.into());
        }
        if self.list_dialog {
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
            .style(move |_| m.panel(m.high, 28.));
            return self.modal_surface(body.into(), dialog.into());
        }
        if self.importing {
            let modal = container(
                column![
                    row![
                        text("Добавить подключения").size(26).font(medium()),
                        space().width(Fill),
                        self.material_icon("close", Message::CloseImport, 40.)
                    ],
                    text(
                        "Подписка по HTTPS, JSON, VLESS, Trojan, Shadowsocks, SOCKS или AmneziaWG"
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
                                "Читаем…"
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
            .style(move |_| m.panel(m.high, 28.));
            return self.modal_surface(body.into(), modal.into());
        }
        self.feedback(body.into())
    }
    pub(super) fn has_modal(&self) -> bool {
        self.importing || self.list_dialog || self.close_dialog || self.card_menu.is_some()
    }
    fn modal_surface<'a>(
        &'a self,
        body: Element<'a, Message>,
        panel: Element<'a, Message>,
    ) -> Element<'a, Message> {
        let m = Material::new(self.light);
        let backdrop = mouse_area(
            container(space().width(Fill).height(Fill))
                .width(Fill)
                .height(Fill)
                .style(|_| container::Style {
                    background: Some(Color::from_rgba(0., 0., 0., 0.55).into()),
                    ..Default::default()
                }),
        )
        .on_press(Message::Dismiss);
        let elapsed = if self.visual_fixture {
            2.
        } else {
            self.modal_started.elapsed().as_secs_f32()
        };
        let panel = motion::dialog(
            panel,
            elapsed,
            crate::material::mix(m.surface, Color::BLACK, 0.55),
        );
        self.feedback(
            stack![
                motion::inert(body),
                backdrop,
                container(opaque(panel)).center_x(Fill).center_y(Fill)
            ]
            .into(),
        )
    }
    fn feedback<'a>(&'a self, body: Element<'a, Message>) -> Element<'a, Message> {
        if self.notice.is_empty() {
            return body;
        }
        let m = Material::new(self.light);
        let (bg, fg, icon_name) = match self.notice_tone {
            crate::NoticeTone::Success => (m.primary, m.on_primary, "check"),
            crate::NoticeTone::Error => (
                m.error,
                if self.light { Color::WHITE } else { m.surface },
                "info",
            ),
            crate::NoticeTone::Info => (m.container, m.text, "info"),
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
            move |s| {
                let mut style = style(&Theme::Dark, s);
                style.text_color = fg;
                style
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
            border: iced::border::rounded(16.),
            shadow: iced::Shadow {
                color: Color::from_rgba(0., 0., 0., 0.25),
                offset: iced::Vector::new(0., 6.),
                blur_radius: 20.,
            },
            ..Default::default()
        });
        stack![
            body,
            container(toast)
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
        let m = Material::new(self.light);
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
            text(if self.visual_fixture {
                "2.0.2"
            } else {
                env!("CARGO_PKG_VERSION")
            })
            .size(11)
            .color(m.muted)
        ]
        .spacing(8)
        .align_y(alignment::Vertical::Center);
        let connected = has_active_tunnel(&self.status);
        let quality_warning = has_quality_warning(&self.status);
        let is_gaming =
            self.gaming_requested && !matches!(self.status.phase, Phase::Idle | Phase::Failed);
        let dot_color = if quality_warning {
            Color::from_rgb8(251, 188, 4)
        } else if connected {
            m.primary
        } else if matches!(
            self.status.phase,
            Phase::Preparing | Phase::Verifying | Phase::Recovering
        ) {
            Color::from_rgb8(251, 188, 4)
        } else if self.status.phase == Phase::Failed {
            m.error
        } else {
            m.outline
        };
        let label = if quality_warning {
            self.status.health.summary().unwrap_or("Проверяем связь")
        } else if is_gaming {
            if connected {
                "Для игр · Москва · Активен"
            } else {
                "Для игр · Москва"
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
                row![brand, space().width(Fill), status, space().width(Fill)]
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
        let m = Material::new(self.light);
        let path = match name {
            "minimize" => "<path d='M1 8h10'/>",
            "maximize" => "<rect x='1.5' y='1.5' width='9' height='9'/>",
            _ => "<path d='m2 2 8 8M10 2l-8 8'/>",
        };
        let color = format!(
            "#{:02x}{:02x}{:02x}",
            (m.muted.r * 255.) as u8,
            (m.muted.g * 255.) as u8,
            (m.muted.b * 255.) as u8
        );
        let glyph=format!("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 12 12' fill='none' stroke='{color}' stroke-width='1'>{path}</svg>");
        button(
            container(
                svg(svg::Handle::from_memory(glyph.into_bytes()))
                    .width(12)
                    .height(12),
            )
            .center_x(44)
            .center_y(32),
        )
        .padding(0)
        .width(44)
        .height(32)
        .on_press(message)
        .style(m.text_button())
        .into()
    }
    fn material_rail(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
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
                if active { m.on_secondary } else { m.muted },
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
            .padding([4, 0])
            .on_press(Message::Navigate(page))
            .style(m.text_button());
            let style = m.text_button();
            nav = nav.push(expressive::control(
                control,
                Some(Message::Navigate(page)),
                move |s| style(&Theme::Dark, s),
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
        .padding([4, 0])
        .on_press(Message::Navigate(Page::Account))
        .style(m.text_button());
        let active = matches!(self.page, Page::Account);
        let style = m.text_button();
        let account = expressive::control(
            account,
            Some(Message::Navigate(Page::Account)),
            move |s| style(&Theme::Dark, s),
            expressive::Kind::Nav { active, palette: m },
        );
        nav.push(space().height(Fill)).push(account).into()
    }
    fn material_icon(&self, name: &str, message: Message, size: f32) -> Element<'static, Message> {
        let m = Material::new(self.light);
        let glyph = if name == "dots" || name == "dots-vertical" {
            16.
        } else {
            18.
        };
        let control = button(
            container(icons::icon(name, m.muted, glyph))
                .center_x(size)
                .center_y(size),
        )
        .padding(0)
        .width(size)
        .height(size);
        let style = m.text_button();
        expressive::control(
            control,
            Some(message),
            move |s| style(&Theme::Dark, s),
            expressive::Kind::Plain,
        )
    }
    fn material_button(
        &self,
        label: &str,
        icon: Option<&str>,
        message: Message,
        filled: bool,
    ) -> Element<'static, Message> {
        let m = Material::new(self.light);
        let mut content = row![].spacing(8).align_y(alignment::Vertical::Center);
        if let Some(icon) = icon {
            let color = if filled { m.on_secondary } else { m.text };
            content = if icon == "plus" {
                content.push(icons::native_plus(color, 18.))
            } else {
                content.push(icons::icon(icon, color, 18.))
            };
        }
        content = content.push(
            text(label.to_owned())
                .size(13)
                .line_height(1.25)
                .font(semibold()),
        );
        let enabled = !self.busy || !matches!(message, Message::Action(_));
        let control = button(container(content).center_y(Fill))
            .height(40)
            .padding([0, 16]);
        let style = m.button(false, filled);
        expressive::control(
            control,
            enabled.then_some(message),
            move |s| style(&Theme::Dark, s),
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
        let m = Material::new(self.light);
        let phase = if phase == Phase::Verifying && has_active_tunnel(&self.status) {
            Phase::Connected
        } else {
            phase
        };
        let connected = phase == Phase::Connected;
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
            power_glyph(foreground, phase, self.motion_frame).into()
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
                .width(168)
                .height(144),
            Some(action),
            move |status| {
                let amount = match status {
                    button::Status::Hovered => 0.08,
                    button::Status::Pressed => 0.12,
                    _ => 0.0,
                };
                button::Style {
                    background: Some(crate::material::mix(base, foreground, amount).into()),
                    text_color: foreground,
                    border: iced::border::rounded(32.),
                    ..Default::default()
                }
            },
            expressive::Kind::Power { checked: connected },
        )
    }
    fn location_columns(&self) -> usize {
        (((self.viewport.width - 104. - 12. - 64. - 10. + 10.) / 230.).floor() as usize).clamp(1, 4)
    }
    fn render_sectioned_grid(&self, entries: &[Entry]) -> Element<'static, Message> {
        let m = Material::new(self.light);
        let sections = partition_sections(entries);
        let cols = self.location_columns();
        let mut root = column![].spacing(18).width(Fill);
        for (section_title, section_entries) in sections {
            let mut section_col = column![
                container(
                    text(section_title)
                        .size(16)
                        .font(semibold())
                        .color(m.primary)
                )
                .padding(Padding {
                    left: 4.,
                    top: 2.,
                    bottom: 2.,
                    right: 0.,
                })
            ]
            .spacing(10)
            .width(Fill);
            for chunk in section_entries.chunks(cols) {
                let mut cards = row![].spacing(10);
                for entry in chunk {
                    cards = cards.push(self.material_card(entry));
                }
                for _ in chunk.len()..cols {
                    cards = cards.push(space().width(Fill));
                }
                section_col = section_col.push(cards);
            }
            root = root.push(section_col);
        }
        root.into()
    }
    fn connections_material(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let phase = if self.gaming_requested {
            Phase::Idle
        } else {
            self.status.phase
        };
        let official = group_entries(
            self.entries
                .iter()
                .filter(|e| e.kind == idrug_runtime::library::SourceKind::Official),
        );
        let selected = self.entries.iter().find(|e| e.selected);
        let has_entries = !self.entries.is_empty();
        let background_check = phase == Phase::Verifying && has_active_tunnel(&self.status);
        let connected = phase == Phase::Connected || background_check;
        let quality_message = if connected {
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
        let proto_name = selected
            .map(|e| {
                if e.protocol.eq_ignore_ascii_case("amneziawg") {
                    "AmneziaWG"
                } else if e.protocol.eq_ignore_ascii_case("vless") {
                    "VLESS"
                } else if e.protocol.eq_ignore_ascii_case("trojan") {
                    "Trojan"
                } else if e.protocol.eq_ignore_ascii_case("shadowsocks")
                    || e.protocol.eq_ignore_ascii_case("ss")
                {
                    "Shadowsocks"
                } else if !e.protocol.is_empty() {
                    e.protocol.as_str()
                } else {
                    "VPN"
                }
            })
            .unwrap_or("VPN");
        let is_gaming = self.gaming_requested;
        let (badge_color, badge_text) = if !has_entries {
            (m.primary, "iDRUG · Быстрый старт".to_string())
        } else if quality_message.is_some() {
            (
                Color::from_rgb8(251, 188, 4),
                format!("{proto_name} · Проверяем качество"),
            )
        } else if is_gaming {
            match phase {
                Phase::Connected => (m.primary, "Для игр · Подключено".to_string()),
                Phase::Preparing | Phase::Verifying | Phase::Recovering => {
                    (m.primary, "Для игр · Подключение".to_string())
                }
                Phase::Stopping => (m.outline, "Для игр · Отключение".to_string()),
                Phase::Failed => (m.error, "Для игр · Ошибка".to_string()),
                Phase::Idle => (m.outline, "Для игр · Москва".to_string()),
            }
        } else {
            match phase {
                Phase::Connected => (m.primary, format!("{proto_name} · Подключено")),
                Phase::Preparing | Phase::Verifying | Phase::Recovering => {
                    (m.primary, format!("{proto_name} · Подключение"))
                }
                Phase::Stopping => (m.outline, format!("{proto_name} · Отключение")),
                Phase::Failed => (m.error, format!("{proto_name} · Ошибка")),
                Phase::Idle => (m.outline, proto_name.to_string()),
            }
        };
        let (title, description) = if !has_entries {
            (
                "Добро пожаловать в iDRUG",
                "Войдите через сайт или добавьте подписку, чтобы начать пользоваться быстрым VPN.",
            )
        } else if background_check {
            (
                "Проверяем соединение",
                quality_message.unwrap_or("Проверяем передачу данных через туннель"),
            )
        } else if let Some(message) = quality_message {
            ("VPN включён", message)
        } else {
            match phase {
                Phase::Idle => ("VPN выключен", "Интернет работает напрямую"),
                Phase::Connected => ("VPN включён", "Подключено"),
                Phase::Preparing => ("Подключаемся", "Готовим соединение"),
                Phase::Verifying => ("Подключаемся", "Проверяем доступ"),
                Phase::Recovering => ("Переподключаемся", "Восстанавливаем соединение"),
                Phase::Stopping => ("Отключаем VPN", "Завершаем соединение"),
                Phase::Failed => ("Нет подключения", "Попробуйте подключиться ещё раз"),
            }
        };
        let location_text = if !has_entries {
            if self.authenticated {
                "Добавьте подписку или ключ"
            } else {
                "Войдите через idrug.pw"
            }
        } else if let Some(sel) = selected {
            &sel.location_name
        } else {
            "Выберите локацию ниже"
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
                text(location_text.to_owned()).font(semibold()).size(13)
            ]
            .spacing(8)
            .align_y(alignment::Vertical::Center)
            .height(20)
        ]
        .width(Fill);
        let power = if !has_entries {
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
        let details = button(
            row![
                text("Сведения о соединении").size(12),
                space().width(Fill),
                icons::icon(
                    if self.details { "up" } else { "down" },
                    subtitle_color,
                    16.
                )
            ]
            .height(Fill)
            .align_y(alignment::Vertical::Center),
        )
        .height(44)
        .padding([4, 0])
        .width(Fill)
        .on_press(Message::Details)
        .style(move |_, status| {
            let base = if connected {
                m.primary_container
            } else {
                m.container
            };
            let amount = match status {
                button::Status::Hovered => 0.08,
                button::Status::Pressed => 0.12,
                _ => 0.0,
            };
            button::Style {
                background: Some(crate::material::mix(base, subtitle_color, amount).into()),
                text_color: subtitle_color,
                border: iced::border::rounded(12.),
                ..Default::default()
            }
        });
        let mut hero = column![
            row![
                copy,
                container(power)
                    .width(176)
                    .align_x(alignment::Horizontal::Right)
            ]
            .spacing(32)
            .height(144)
            .align_y(alignment::Vertical::Center),
            space().height(20),
            container(space().height(1))
                .width(Fill)
                .style(move |_| m.panel(crate::material::mix(m.container, m.text, 0.15), 0.)),
            details
        ];
        if self.details {
            hero =
                hero.push(
                    column![
                        row![
                            text(if has_quality_warning(&self.status) {
                                "IP ipify (последний подтверждённый)"
                            } else {
                                "IP (ipify)"
                            })
                            .size(13)
                            .color(m.muted)
                            .width(Fill),
                            text(self.public_ip.as_deref().unwrap_or(
                                if self.ip_pending.is_some() {
                                    "Определяем…"
                                } else {
                                    "Не удалось определить"
                                }
                            ))
                            .size(13)
                        ],
                        row![
                            text("Приложения").size(13).color(m.muted).width(Fill),
                            text(
                                self.selected_split
                                    .as_ref()
                                    .map(|p| p.name.as_str())
                                    .unwrap_or("Все приложения")
                            )
                            .size(13)
                        ],
                        self.material_button(
                            "Настроить приложения",
                            Some("apps"),
                            Message::Navigate(Page::Apps),
                            false
                        )
                    ]
                    .spacing(12)
                    .padding(Padding {
                        bottom: 16.,
                        ..Padding::ZERO
                    }),
                );
        }
        let hero = container(hero)
            .padding(Padding {
                top: 24.,
                left: 28.,
                right: 28.,
                bottom: 0.,
            })
            .width(Fill)
            .style(move |_| container::Style {
                text_color: Some(hero_color),
                ..m.panel(
                    if connected {
                        m.primary_container
                    } else {
                        m.container
                    },
                    32.,
                )
            });
        let location_heading = row![
            row![
                heading("Локации", 22., 1.5),
                container(text(official.len().to_string()).size(12).color(m.muted))
                    .center_x(26)
                    .center_y(26)
                    .style(move |_| m.panel(m.highest, 9.))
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
                        "Проверяем…"
                    } else {
                        "Проверить задержку"
                    },
                    Some(if self.measuring_latency {
                        "refresh"
                    } else {
                        "gauge"
                    }),
                    Message::Action(Action::MeasureLatency),
                    false
                ),
                self.material_button("Добавить", Some("plus"), Message::OpenImport, true)
            ]
            .spacing(8)
        ]
        .height(40)
        .align_y(alignment::Vertical::Center);
        let grid: Element<'_, Message> = if official.is_empty() {
            container(
                column![
                    row![
                        container(icons::icon("shield", m.primary, 32.))
                            .center_x(56)
                            .center_y(56)
                            .style(move |_| m.panel(m.secondary, 20.)),
                        column![
                            text("Официальные локации iDRUG").size(18).font(medium()),
                            text("Войдите через сайт или добавьте свой ключ, чтобы получить доступ ко всем серверам.")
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
                            "Добавить свой ключ / ссылку",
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
            .style(move |_| m.panel(m.container, 28.))
            .into()
        } else {
            self.render_sectioned_grid(&official)
        };
        let mut locations = column![location_heading, grid].spacing(16);
        for source in self
            .sources
            .iter()
            .filter(|s| s.kind != idrug_runtime::library::SourceKind::Official)
        {
            let entries = group_entries(self.entries.iter().filter(|e| e.source_id == source.id));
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
            collection = collection.push(self.render_sectioned_grid(&entries));
            locations = locations.push(collection);
        }
        let gaming_active = self.gaming_requested && self.status.phase == Phase::Connected;
        let vpn_active = !self.gaming_requested && self.status.phase == Phase::Connected;
        let quick = row![
            self.material_quick(
                "apps",
                "Весь компьютер",
                if vpn_active {
                    "Активен"
                } else {
                    "Настроить приложения"
                },
                Page::Apps,
                vpn_active,
            ),
            self.material_quick(
                "game",
                "Для игр · Москва",
                if gaming_active {
                    "Включено · Активен"
                } else {
                    "Отдельное подключение"
                },
                Page::Gaming,
                gaming_active,
            )
        ]
        .spacing(8);
        let mut page = column![heading("Подключения", 32., 1.25), hero]
            .spacing(24)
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
                    .style(move |_| m.panel(m.container, 20.)),
                );
            }
        }
        page.push(locations).push(quick).into()
    }
    fn material_card(&self, entry: &Entry) -> Element<'static, Message> {
        let m = Material::new(self.light);
        let color = if entry.selected {
            m.on_secondary
        } else {
            m.text
        };
        let is_smart = is_smart_entry(entry);
        let has_apple = entry.name.contains('🍏');
        let c_code = country(&entry.name);

        // Top-left icon: Brain for Smart cards, Flag or Blue Globe for Standard cards (matching mobile UI)
        let leading: Element<'static, Message> = if is_smart {
            brain_icon(34.)
        } else if !c_code.is_empty() {
            flag_sized(c_code, 34., m)
        } else {
            globe_icon(34.)
        };

        let latency = self.latencies.get(&entry.id).copied();
        let dots_anim = match (self.motion_frame / 12) % 3 {
            0 => ".  ",
            1 => ".. ",
            _ => "...",
        };
        let latency_label = if self.measuring_latency {
            if let Some(v) = latency {
                format!("{v} ms")
            } else {
                dots_anim.to_string()
            }
        } else {
            latency
                .map(|v| format!("{v} ms"))
                .unwrap_or_else(|| "—".into())
        };

        let ping_text_color = if self.measuring_latency && latency.is_none() {
            if entry.selected {
                m.on_secondary
            } else {
                m.primary
            }
        } else {
            match latency {
                Some(_) => {
                    if entry.selected {
                        m.on_secondary
                    } else {
                        m.primary
                    }
                }
                None => m.muted,
            }
        };

        let head = row![leading, space().width(Fill)]
            .spacing(8)
            .height(36)
            .align_y(alignment::Vertical::Center);

        // Middle title row:
        // - For Smart cards: inline country flag + title (e.g. "[EU] Лучший для вас", "[RU] Москва · Мультихоп")
        // - For Standard cards: title + inline green apple if Apple Reality (e.g. "Финляндия [🍏]", "Speleo TEST")
        let mut title_row = row![].spacing(6).align_y(alignment::Vertical::Center);
        if is_smart && !c_code.is_empty() {
            title_row = title_row.push(flag_sized(c_code, 18., m));
        }
        title_row = title_row.push(
            text(entry.location_name.clone())
                .font(semibold())
                .size(15)
                .color(color)
                .line_height(1.25),
        );
        if !is_smart && has_apple {
            title_row = title_row.push(apple_icon(16.));
        }

        let subtitle = format_protocol_transport(entry);
        let bottom_row = row![
            text(subtitle)
                .size(12)
                .color(if entry.selected {
                    m.on_secondary
                } else {
                    m.muted
                })
                .width(Fill),
            text(latency_label).size(12).color(ping_text_color)
        ]
        .spacing(8)
        .align_y(alignment::Vertical::Center);

        let content = column![
            head,
            space().height(Fill),
            column![title_row, bottom_row].spacing(6)
        ]
        .height(Fill);

        let selected = entry.selected;
        let selector = button(content).width(Fill).height(142).padding([14, 16]);
        let selector = expressive::control(
            selector,
            Some(Message::Select(entry.id.clone())),
            move |state| button::Style {
                background: Some(
                    if selected {
                        m.secondary
                    } else if state == button::Status::Hovered {
                        m.high
                    } else {
                        m.container
                    }
                    .into(),
                ),
                text_color: color,
                border: Border {
                    radius: 24.0.into(),
                    ..Default::default()
                },
                ..Default::default()
            },
            expressive::Kind::Rounded,
        );
        // Top-right 3-dots vertical button (matching mobile UI)
        let dots = self.material_icon(
            if entry.favorite {
                "star"
            } else {
                "dots-vertical"
            },
            Message::CardMenu(entry.id.clone()),
            36.,
        );
        let tile = stack![
            selector,
            container(dots)
                .width(Fill)
                .height(142)
                .align_x(alignment::Horizontal::Right)
                .align_y(alignment::Vertical::Top)
                .padding(8)
        ];
        tile.width(Fill).into()
    }
    fn material_quick<'a>(
        &self,
        glyph: &str,
        title: &'a str,
        subtitle: &'a str,
        page: Page,
        active: bool,
    ) -> Element<'a, Message> {
        let m = Material::new(self.light);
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
        button(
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
        .width(Fill)
        .on_press(Message::Navigate(page))
        .style(move |_, status| {
            let base = if active { m.high } else { m.container };
            let amount = match status {
                button::Status::Hovered => 0.05,
                button::Status::Pressed => 0.09,
                _ => 0.0,
            };
            button::Style {
                background: Some(crate::material::mix(base, m.primary, amount).into()),
                text_color: m.text,
                border: Border {
                    radius: 28.0.into(),
                    ..Border::default()
                },
                ..button::Style::default()
            }
        })
        .into()
    }
}

fn is_smart_entry(entry: &Entry) -> bool {
    let lower = entry.name.to_lowercase();
    entry.name.contains('🧠')
        || entry.name.contains('🛟')
        || entry.name.contains('🔀')
        || lower.contains("лучший для вас")
        || lower.contains("best for you")
        || lower.contains("smart config")
        || lower.contains("smart edge")
        || entry.transport.starts_with("Auto")
}

fn is_auto_recommended(entry: &Entry) -> bool {
    let lower = entry.name.to_lowercase();
    lower.contains("лучший для вас")
        || lower.contains("best for you")
        || entry.transport.starts_with("Auto")
}

fn format_protocol_transport(entry: &Entry) -> String {
    if entry.protocol.eq_ignore_ascii_case("amneziawg") {
        return "AmneziaWG".into();
    }
    let proto = if entry.protocol.eq_ignore_ascii_case("vless") {
        "VLESS".to_owned()
    } else if entry.protocol.eq_ignore_ascii_case("trojan") {
        "Trojan".to_owned()
    } else if entry.protocol.eq_ignore_ascii_case("shadowsocks")
        || entry.protocol.eq_ignore_ascii_case("ss")
    {
        "Shadowsocks".to_owned()
    } else {
        entry.protocol.to_uppercase()
    };
    let short_transport = if is_auto_recommended(entry) {
        "Auto"
    } else {
        entry
            .transport
            .split(" · ")
            .next()
            .unwrap_or(&entry.transport)
    };
    if short_transport.is_empty() || short_transport.eq_ignore_ascii_case(&proto) {
        proto
    } else {
        format!("{proto} · {short_transport}")
    }
}

fn partition_sections(entries: &[Entry]) -> Vec<(&'static str, Vec<Entry>)> {
    let mut smart = Vec::new();
    let mut vless = Vec::new();
    let mut awg = Vec::new();
    let mut trojan = Vec::new();
    let mut shadowsocks = Vec::new();
    let mut other = Vec::new();

    for entry in entries {
        if is_smart_entry(entry) {
            smart.push(entry.clone());
        } else if entry.protocol.eq_ignore_ascii_case("vless") {
            vless.push(entry.clone());
        } else if entry.protocol.eq_ignore_ascii_case("amneziawg") {
            awg.push(entry.clone());
        } else if entry.protocol.eq_ignore_ascii_case("trojan") {
            trojan.push(entry.clone());
        } else if entry.protocol.eq_ignore_ascii_case("shadowsocks")
            || entry.protocol.eq_ignore_ascii_case("ss")
        {
            shadowsocks.push(entry.clone());
        } else {
            other.push(entry.clone());
        }
    }

    // Ensure "Лучший для вас" is always first inside Smart, preserving subscription order for the rest
    smart.sort_by_key(|e| !is_auto_recommended(e));

    let mut sections = Vec::new();
    if !smart.is_empty() {
        sections.push(("Smart", smart));
    }
    if !vless.is_empty() {
        sections.push(("VLESS", vless));
    }
    if !awg.is_empty() {
        sections.push(("AmneziaWG", awg));
    }
    if !trojan.is_empty() {
        sections.push(("Trojan", trojan));
    }
    if !shadowsocks.is_empty() {
        sections.push(("Shadowsocks", shadowsocks));
    }
    if !other.is_empty() {
        sections.push(("Другие", other));
    }
    sections
}

fn country(name: &str) -> &'static str {
    for (term, code) in [
        ("🇪🇺", "eu"),
        ("🇷🇺", "ru"),
        ("🇫🇮", "fi"),
        ("🇩🇪", "de"),
        ("🇨🇭", "ch"),
        ("🇳🇴", "no"),
        ("🇬🇧", "gb"),
        ("🇧🇬", "bg"),
        ("🇳🇱", "nl"),
        ("🇫🇷", "fr"),
        ("🇺🇸", "us"),
        ("🇯🇵", "jp"),
        ("🇪🇸", "es"),
        ("🇸🇪", "se"),
        ("🇨🇿", "cz"),
        ("🇵🇱", "pl"),
        ("🇹🇷", "tr"),
        ("🇰🇿", "kz"),
        ("Лучший для вас", "eu"),
        ("Best for you", "eu"),
        ("Европ", "eu"),
        ("Нидерланд", "nl"),
        ("Амстердам", "nl"),
        ("Герман", "de"),
        ("Франкфурт", "de"),
        ("Финлянд", "fi"),
        ("Хельсин", "fi"),
        ("Франц", "fr"),
        ("Париж", "fr"),
        ("США", "us"),
        ("Япони", "jp"),
        ("Москв", "ru"),
        ("Росси", "ru"),
        ("Испан", "es"),
        ("Швеци", "se"),
        ("Швейцар", "ch"),
        ("Цюрих", "ch"),
        ("Праг", "cz"),
        ("Чехи", "cz"),
        ("Норвег", "no"),
        ("Осло", "no"),
        ("Лондон", "gb"),
        ("Великобрит", "gb"),
        ("Англи", "gb"),
        ("Болгар", "bg"),
        ("София", "bg"),
        ("Польш", "pl"),
        ("Варшав", "pl"),
        ("Турц", "tr"),
        ("Стамбул", "tr"),
        ("Казахстан", "kz"),
    ] {
        if name.contains(term) {
            return code;
        }
    }
    ""
}

fn brain_icon(size: f32) -> Element<'static, Message> {
    const BRAIN_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
        <path fill="#f48fb1" d="M31 12c-7.5 0-13.5 5.2-14.6 12.2C11.6 25.8 8 30.3 8 35.8c0 5.4 3.4 10 8.2 11.6 1.5 4.5 5.8 7.6 10.8 7.6 2.2 0 4-.8 4-3V15c0-1.7-1.3-3-3-3z"/>
        <path fill="#f06292" d="M33 12c7.5 0 13.5 5.2 14.6 12.2 4.8 1.6 8.4 6.1 8.4 11.6 0 5.4-3.4 10-8.2 11.6-1.5 4.5-5.8 7.6-10.8 7.6-2.2 0-4-.8-4-3V15c0-1.7 1.3-3 3-3z"/>
        <path fill="none" stroke="#ad1457" stroke-width="2.4" stroke-linecap="round" d="M32 14v39M22 22c3 0 6 2.5 6 6M16 32c4 0 8 2 8 6M20 44c3.5 0 6.5-2 7.5-5M42 22c-3 0-6 2.5-6 6M48 32c-4 0-8 2-8 6M44 44c-3.5 0-6.5-2-7.5-5"/>
    </svg>"##;
    svg(svg::Handle::from_memory(BRAIN_SVG))
        .width(size)
        .height(size)
        .into()
}

fn globe_icon(size: f32) -> Element<'static, Message> {
    const GLOBE_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
        <circle cx="32" cy="32" r="26" fill="#0288d1" fill-opacity="0.22" stroke="#29b6f6" stroke-width="3.2"/>
        <ellipse cx="32" cy="32" rx="13" ry="26" fill="none" stroke="#29b6f6" stroke-width="2.8"/>
        <line x1="6" y1="32" x2="58" y2="32" stroke="#29b6f6" stroke-width="2.8"/>
        <path fill="none" stroke="#29b6f6" stroke-width="2.6" d="M11 20h42M11 44h42"/>
    </svg>"##;
    svg(svg::Handle::from_memory(GLOBE_SVG))
        .width(size)
        .height(size)
        .into()
}

fn apple_icon(size: f32) -> Element<'static, Message> {
    const APPLE_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 64 64">
        <path fill="#7cb342" d="M36 6c4 0 8 3 8 8-4 0-8-3-8-8z"/>
        <path fill="#8bc34a" d="M46 18c-5 0-9 3-14 3s-9-3-14-3C10 18 6 27 6 37c0 12 8 23 16 23 4 0 6-2 10-2s6 2 10 2c8 0 16-11 16-23 0-10-4-19-12-19z"/>
    </svg>"##;
    svg(svg::Handle::from_memory(APPLE_SVG))
        .width(size)
        .height(size)
        .into()
}

fn flag_sized(code: &str, size: f32, m: Material) -> Element<'static, Message> {
    const EU_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><circle cx="256" cy="256" r="256" fill="#003399"/><g fill="#ffcc00"><circle cx="256" cy="116" r="14"/><circle cx="256" cy="396" r="14"/><circle cx="116" cy="256" r="14"/><circle cx="396" cy="256" r="14"/><circle cx="186" cy="135" r="14"/><circle cx="326" cy="135" r="14"/><circle cx="135" cy="186" r="14"/><circle cx="377" cy="186" r="14"/><circle cx="135" cy="326" r="14"/><circle cx="377" cy="326" r="14"/><circle cx="186" cy="377" r="14"/><circle cx="326" cy="377" r="14"/></g></svg>"##;
    const NO_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><mask id="a"><circle cx="256" cy="256" r="256" fill="#fff"/></mask><g mask="url(#a)"><rect width="512" height="512" fill="#ba0c2f"/><path fill="#fff" d="M136 0h96v512h-96zM0 208h512v96H0z"/><path fill="#00205b" d="M160 0h48v512h-48zM0 232h512v48H0z"/></g></svg>"##;
    const GB_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><mask id="a"><circle cx="256" cy="256" r="256" fill="#fff"/></mask><g mask="url(#a)"><rect width="512" height="512" fill="#012169"/><path stroke="#fff" stroke-width="60" d="M0 0l512 512M512 0L0 512"/><path stroke="#c8102e" stroke-width="32" d="M0 0l512 512M512 0L0 512"/><path fill="#fff" d="M206 0h100v512H206zM0 206h512v100H0z"/><path fill="#c8102e" d="M226 0h60v512h-60zM0 226h512v60H0z"/></g></svg>"##;
    const BG_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><mask id="a"><circle cx="256" cy="256" r="256" fill="#fff"/></mask><g mask="url(#a)"><rect width="512" height="171" fill="#fff"/><rect y="171" width="512" height="170" fill="#00966e"/><rect y="341" width="512" height="171" fill="#d62612"/></g></svg>"##;
    const PL_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><mask id="a"><circle cx="256" cy="256" r="256" fill="#fff"/></mask><g mask="url(#a)"><rect width="512" height="256" fill="#fff"/><rect y="256" width="512" height="256" fill="#dc143c"/></g></svg>"##;
    const TR_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><circle cx="256" cy="256" r="256" fill="#e30a17"/><circle cx="220" cy="256" r="102" fill="#fff"/><circle cx="246" cy="256" r="82" fill="#e30a17"/><circle cx="330" cy="256" r="34" fill="#fff"/></svg>"##;
    const KZ_SVG: &[u8] = br##"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 512"><circle cx="256" cy="256" r="256" fill="#00afca"/><circle cx="256" cy="256" r="88" fill="#fec50c"/></svg>"##;

    let bytes: Option<&'static [u8]> = match code {
        "eu" => Some(EU_SVG),
        "no" => Some(NO_SVG),
        "gb" => Some(GB_SVG),
        "bg" => Some(BG_SVG),
        "pl" => Some(PL_SVG),
        "tr" => Some(TR_SVG),
        "kz" => Some(KZ_SVG),
        "nl" => Some(include_bytes!("../../../assets/flags/nl.svg")),
        "de" => Some(include_bytes!("../../../assets/flags/de.svg")),
        "fi" => Some(include_bytes!("../../../assets/flags/fi.svg")),
        "fr" => Some(include_bytes!("../../../assets/flags/fr.svg")),
        "us" => Some(include_bytes!("../../../assets/flags/us.svg")),
        "jp" => Some(include_bytes!("../../../assets/flags/jp.svg")),
        "ru" => Some(include_bytes!("../../../assets/flags/ru.svg")),
        "es" => Some(include_bytes!("../../../assets/flags/es.svg")),
        "se" => Some(include_bytes!("../../../assets/flags/se.svg")),
        "ch" => Some(include_bytes!("../../../assets/flags/ch.svg")),
        "cz" => Some(include_bytes!("../../../assets/flags/cz.svg")),
        _ => None,
    };
    if let Some(bytes) = bytes {
        svg(svg::Handle::from_memory(bytes))
            .width(size)
            .height(size)
            .into()
    } else {
        container(icons::icon("globe", m.primary, size * 0.66))
            .center_x(size)
            .center_y(size)
            .style(move |_| m.panel(m.highest, size))
            .into()
    }
}

pub(super) fn fixture_entries() -> Vec<Entry> {
    [
        ("nl", "Нидерланды"),
        ("de", "Германия"),
        ("fi", "Финляндия"),
        ("fr", "Франция"),
        ("us", "США"),
        ("jp", "Япония"),
    ]
    .into_iter()
    .enumerate()
    .map(|(i, (id, name))| Entry {
        id: format!("visual:{id}"),
        name: name.into(),
        protocol: "vless".into(),
        location_name: name.into(),
        location_key: format!("visual-{id}"),
        transport: "XHTTP · Reality".into(),
        source_id: "visual".into(),
        source_name: "Visual fixture".into(),
        kind: idrug_runtime::library::SourceKind::Official,
        favorite: false,
        selected: i == 0,
    })
    .collect()
}

fn power_glyph(color: Color, phase: Phase, frame: u32) -> svg::Svg<'static> {
    let path = if phase == Phase::Connected {
        "<circle cx='24' cy='24' r='20' opacity='.22'/><path d='m15 24 6 6 12-13'/>".into()
    } else if matches!(
        phase,
        Phase::Preparing | Phase::Verifying | Phase::Recovering | Phase::Stopping
    ) {
        format!("<circle cx='24' cy='24' r='18' opacity='.2'/><g transform='rotate({} 24 24)'><circle cx='24' cy='24' r='18' stroke-dasharray='72 114'/></g>",(frame%60)*6)
    } else {
        "<path d='M24 9v15M14 14a16 16 0 1 0 20 0'/>".into()
    };
    let source=format!("<svg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 48 48' fill='none' stroke='#{:02x}{:02x}{:02x}' stroke-width='2.5' stroke-linecap='round' stroke-linejoin='round'>{path}</svg>",(color.r*255.)as u8,(color.g*255.)as u8,(color.b*255.)as u8);
    svg(svg::Handle::from_memory(source.into_bytes()))
        .width(48)
        .height(48)
}

fn group_entries<'a>(entries: impl Iterator<Item = &'a Entry>) -> Vec<Entry> {
    let mut groups: Vec<Entry> = vec![];
    for entry in entries {
        if let Some(current) = groups
            .iter_mut()
            .find(|e| e.location_key == entry.location_key)
        {
            let favorite = current.favorite || entry.favorite;
            if entry.selected || (!current.selected && entry.transport.starts_with("XHTTP")) {
                *current = entry.clone();
            }
            current.favorite = favorite;
        } else {
            groups.push(entry.clone());
        }
    }
    groups
}
