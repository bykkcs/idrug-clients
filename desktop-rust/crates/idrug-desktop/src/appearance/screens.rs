//! Screens ported from the legacy React renderer, using the same runtime as CLI.
use super::*;
use iced::widget::{column, row};
impl Desktop {
    pub(super) fn screens_material(&self) -> Element<'_, Message> {
        let page = match self.page {
            Page::Settings => self.settings_material(),
            Page::Apps => self.apps_material(),
            Page::Gaming => self.gaming_material(),
            Page::Account => self.account_material(),
            Page::Family => self.account_material(),
            Page::Support => self.support_material(),
            Page::Connections => self.connections_material(),
        };
        let keys: &[&str] = match self.page {
            Page::Settings => &["update"],
            Page::Account => &["account", "devices", "referrals"],
            Page::Family => &["account", "devices", "referrals"],
            Page::Support => &["support"],
            Page::Apps => &["apps"],
            _ => &[],
        };
        let m = Material::new(self.light);
        let mut body = column![].spacing(16);
        for key in keys {
            if let Some(error) = self.resource_errors.get(*key) {
                body = body.push(
                    container(text(error.clone()).size(13).color(m.error))
                        .padding(16)
                        .width(Fill)
                        .style(move |_| m.panel(m.container, 16.)),
                );
            }
        }
        body.push(page).into()
    }
    fn page_head(
        &self,
        title: &str,
        subtitle: &str,
        action: Option<(&str, &str, Message)>,
    ) -> Element<'static, Message> {
        let m = Material::new(self.light);
        let mut copy = column![heading(title.to_owned(), 32., 1.25)]
            .spacing(6)
            .width(Fill);
        if !subtitle.is_empty() {
            copy = copy.push(text(subtitle.to_owned()).size(13).color(m.muted));
        }
        let mut head = row![copy].spacing(16).align_y(alignment::Vertical::Center);
        if let Some((label, icon, message)) = action {
            head = head.push(self.material_button(label, Some(icon), message, false));
        }
        head.into()
    }
    fn section_head(
        &self,
        eyebrow: &str,
        title: &str,
        subtitle: &str,
        action: Option<Message>,
    ) -> Element<'static, Message> {
        let m = Material::new(self.light);
        let mut copy = column![].spacing(6).width(Fill);
        if !eyebrow.is_empty() {
            copy = copy.push(
                text(eyebrow.to_owned())
                    .size(11)
                    .font(semibold())
                    .color(m.muted),
            );
        }
        copy = copy.push(heading(title.to_owned(), 22., 1.5));
        if !subtitle.is_empty() {
            copy = copy.push(text(subtitle.to_owned()).size(13).color(m.muted));
        }
        let mut head = row![copy].spacing(16).align_y(alignment::Vertical::Center);
        if let Some(action) = action {
            head = head.push(self.material_button("Обновить", Some("refresh"), action, false));
        }
        head.into()
    }
    fn panel<'a>(&self, content: impl Into<Element<'a, Message>>) -> Element<'a, Message> {
        let m = Material::new(self.light);
        container(content)
            .padding(24)
            .width(Fill)
            .style(move |_| m.panel(m.container, 32.))
            .into()
    }
    fn divider(&self) -> Element<'static, Message> {
        let m = Material::new(self.light);
        container(space().height(1))
            .width(Fill)
            .style(move |_| m.panel(m.line, 0.))
            .into()
    }
    fn switch_row(
        &self,
        title: &str,
        subtitle: &str,
        checked: bool,
        message: Message,
    ) -> Element<'static, Message> {
        let m = Material::new(self.light);
        let control = button(space().width(52).height(44))
            .padding(0)
            .width(52)
            .height(44);
        let style = m.text_button();
        let toggle = expressive::control(
            control,
            Some(message),
            move |s| {
                let mut style = style(&Theme::Dark, s);
                style.background = None;
                style
            },
            expressive::Kind::Switch {
                checked,
                palette: m,
            },
        );
        row![
            column![
                text(title.to_owned()).font(semibold()).size(14),
                text(subtitle.to_owned()).size(12).color(m.muted)
            ]
            .spacing(3)
            .width(Fill),
            toggle
        ]
        .spacing(20)
        .padding([12, 0])
        .height(76)
        .align_y(alignment::Vertical::Center)
        .into()
    }
    fn chips(&self, options: Vec<(&str, bool, Message)>) -> Element<'static, Message> {
        let m = Material::new(self.light);
        let mut chips = row![].spacing(3);
        let count = options.len();
        for (index, (label, active, message)) in options.into_iter().enumerate() {
            chips = chips.push(
                button(
                    container(
                        text(label.to_owned())
                            .size(13)
                            .line_height(1.2)
                            .font(if active { semibold() } else { FACE }),
                    )
                    .center_x(Fill)
                    .center_y(Fill),
                )
                .height(40)
                .width(Fill)
                .padding(0)
                .on_press(message)
                .style(move |_, state| button::Style {
                    background: Some(
                        if active {
                            m.secondary
                        } else if state == button::Status::Hovered {
                            m.highest
                        } else {
                            m.high
                        }
                        .into(),
                    ),
                    text_color: if active { m.on_secondary } else { m.muted },
                    border: Border {
                        radius: if active {
                            24.0.into()
                        } else {
                            iced::border::Radius {
                                top_left: if index == 0 { 24. } else { 6. },
                                bottom_left: if index == 0 { 24. } else { 6. },
                                top_right: if index + 1 == count { 24. } else { 6. },
                                bottom_right: if index + 1 == count { 24. } else { 6. },
                            }
                        },
                        ..Default::default()
                    },
                    ..Default::default()
                }),
            );
        }
        chips.into()
    }
    fn settings_material(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let startup = self.panel(
            column![
                heading("Запуск", 22., 1.5),
                space().height(12),
                self.switch_row(
                    "Запускать с Windows",
                    "Автоматически после входа",
                    self.startup,
                    Message::Startup(!self.startup)
                ),
                self.divider(),
                self.switch_row(
                    "Запускать свёрнутым",
                    "При запуске вместе с Windows",
                    self.start_minimized,
                    Message::Preference("startMinimized", json!(!self.start_minimized))
                ),
                self.divider(),
                column![
                    text("Подключение при запуске").size(14).font(semibold()),
                    text("Работает при каждом запуске клиента")
                        .size(12)
                        .color(m.muted),
                    self.chips(vec![
                        (
                            "Не подключать",
                            self.startup_mode == "none",
                            Message::Preference("startupConnectionMode", json!("none"))
                        ),
                        (
                            "VPN",
                            self.startup_mode == "vpn",
                            Message::Preference("startupConnectionMode", json!("vpn"))
                        ),
                        (
                            "Для игр",
                            self.startup_mode == "gaming",
                            Message::Preference("startupConnectionMode", json!("gaming"))
                        )
                    ])
                ]
                .spacing(12)
                .padding([16, 0]),
                self.divider(),
                self.switch_row(
                    "Сворачивать в трей",
                    "Кнопка «Свернуть» скрывает окно",
                    self.minimize_to_tray,
                    Message::Preference("minimizeToTray", json!(!self.minimize_to_tray))
                )
            ]
            .spacing(0),
        );
        let behavior = self.panel(
            column![
                heading("Поведение окна", 22., 1.5),
                space().height(12),
                self.divider(),
                column![
                    text("При закрытии окна").size(14).font(semibold()),
                    self.chips(vec![
                        (
                            "Спрашивать",
                            self.close_behavior == "ask",
                            Message::Preference("closeBehavior", json!("ask"))
                        ),
                        (
                            "В трей",
                            self.close_behavior == "tray",
                            Message::Preference("closeBehavior", json!("tray"))
                        ),
                        (
                            "Закрывать",
                            self.close_behavior == "quit",
                            Message::Preference("closeBehavior", json!("quit"))
                        )
                    ])
                ]
                .spacing(12)
                .padding([16, 0]),
                self.divider(),
                self.switch_row(
                    "Светлая тема",
                    "Переключение без перезапуска",
                    self.light,
                    Message::Theme
                )
            ]
            .spacing(0),
        );
        let update = self.resources.get("update").unwrap_or(&Value::Null);
        let mut update_status = column![
            text(format!("iDRUG Connections {}", env!("CARGO_PKG_VERSION")))
                .font(semibold())
                .size(14),
            text(
                update["message"]
                    .as_str()
                    .unwrap_or("Официальный канал обновлений")
            )
            .size(12)
            .color(m.muted),
            self.material_button(
                "Проверить обновления",
                Some("refresh"),
                Message::Action(Action::CheckUpdate),
                true
            ),
        ]
        .spacing(12)
        .padding(Padding {
            top: 16.,
            ..Padding::ZERO
        });
        match update["phase"].as_str() {
            Some("available") => {
                update_status = update_status.push(self.material_button(
                    "Скачать",
                    Some("download"),
                    Message::Action(Action::DownloadUpdate),
                    false,
                ))
            }
            Some("ready") => {
                update_status = update_status.push(self.material_button(
                    "Установить",
                    Some("refresh"),
                    Message::Action(Action::InstallUpdate),
                    false,
                ))
            }
            _ => {}
        }
        let updates = self.panel(column![
            heading("Обновления", 22., 1.5),
            space().height(12),
            self.switch_row(
                "Обновлять автоматически",
                "Проверять новую версию в фоне",
                self.auto_update,
                Message::AutoUpdate(!self.auto_update)
            ),
            self.divider(),
            update_status,
        ]);
        let profile = self.public_profile();
        let logged = self.signed_in();
        let account = self.panel(column![
            heading("Аккаунт", 22., 1.5),
            row![
                icons::icon("user", m.primary, 32.),
                column![
                    text(
                        profile["user"]["email"]
                            .as_str()
                            .unwrap_or(if logged {
                                "Аккаунт iDRUG"
                            } else {
                                "Не выполнен вход"
                            })
                            .to_owned()
                    )
                    .font(semibold())
                    .size(14),
                    text(if logged {
                        subscription_status(&profile["subscription"])
                    } else {
                        "Вход нужен только для подписки iDRUG".into()
                    })
                    .size(12)
                    .color(m.muted)
                ]
                .spacing(3)
            ]
            .spacing(14)
            .padding([20, 0]),
            row![
                self.material_button(
                    if logged {
                        "Подписка"
                    } else {
                        "Войти в iDRUG"
                    },
                    Some(if logged { "credit" } else { "login" }),
                    if logged {
                        Message::Navigate(Page::Account)
                    } else {
                        Message::Action(Action::Login)
                    },
                    true
                ),
                self.material_button(
                    if logged {
                        "Выйти"
                    } else {
                        "Поддержка"
                    },
                    Some(if logged { "logout" } else { "heart" }),
                    if logged {
                        Message::Action(Action::Logout)
                    } else {
                        Message::Navigate(Page::Support)
                    },
                    false
                )
            ]
            .spacing(8)
        ]);
        let network = self.panel(column![
            heading("Сеть и диагностика", 22., 1.5),
            self.switch_row(
                "Локальная сеть",
                "Разрешить доступ к локальным устройствам",
                self.policy.allow_lan,
                Message::Lan(!self.policy.allow_lan)
            ),
            self.divider(),
            self.switch_row(
                "Блокировать QUIC",
                "UDP/443 — использовать TCP для HTTPS",
                self.policy.block_quic,
                Message::Quic(!self.policy.block_quic)
            ),
            self.material_button(
                "Сохранить диагностику",
                Some("download"),
                Message::Action(Action::Diagnostic),
                true
            )
        ]);
        column![
            self.page_head("Настройки", "", None),
            column![
                row![startup, behavior]
                    .spacing(16)
                    .align_y(alignment::Vertical::Top),
                row![updates, account]
                    .spacing(16)
                    .align_y(alignment::Vertical::Top),
                network
            ]
            .spacing(16)
        ]
        .spacing(24)
        .into()
    }
    fn mode_tile(
        &self,
        glyph: &str,
        title: &str,
        subtitle: &str,
        active: bool,
        message: Message,
        position: (usize, usize),
    ) -> Element<'static, Message> {
        let (index, count) = position;
        let m = Material::new(self.light);
        let mut mark: Element<'static, Message> = container(icons::icon(glyph, m.primary, 20.))
            .center_x(30)
            .center_y(30)
            .into();
        if active {
            mark = stack![
                mark,
                container(
                    container(icons::icon("check", m.on_primary, 12.))
                        .center_x(16)
                        .center_y(16)
                        .style(move |_| m.panel(m.primary, 20.))
                )
                .padding(Padding {
                    left: 22.,
                    top: 17.,
                    ..Padding::ZERO
                })
            ]
            .width(38)
            .height(33)
            .into();
        }
        button(
            column![
                mark,
                column![
                    text(title.to_owned()).font(semibold()).size(14),
                    text(subtitle.to_owned())
                        .color(m.muted)
                        .size(12)
                        .line_height(1.5)
                ]
                .spacing(5)
            ]
            .spacing(14),
        )
        .padding(20)
        .height(148)
        .width(Fill)
        .on_press(message)
        .style(move |_, status| button::Style {
            background: Some(
                if active {
                    m.secondary
                } else if status == button::Status::Hovered {
                    m.highest
                } else {
                    m.high
                }
                .into(),
            ),
            text_color: if active { m.on_secondary } else { m.text },
            border: Border {
                radius: if active {
                    24.0.into()
                } else {
                    iced::border::Radius {
                        top_left: if index == 0 { 24. } else { 8. },
                        bottom_left: if index == 0 { 24. } else { 8. },
                        top_right: if index + 1 == count { 24. } else { 8. },
                        bottom_right: if index + 1 == count { 24. } else { 8. },
                    }
                },
                ..Default::default()
            },
            ..Default::default()
        })
        .into()
    }
    fn apps_material(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let mut profiles = row![].spacing(8);
        for profile in &self.split_profiles {
            let active = self
                .selected_split
                .as_ref()
                .map(|p| p.id == profile.id)
                .unwrap_or(profile.id == "all");
            let tile = button(
                row![
                    icons::icon("apps", m.primary, 24.),
                    column![
                        text(profile.name.clone()).size(14).font(semibold()),
                        text(format!(
                            "{}{}",
                            mode_name(&profile.policy.split_mode),
                            if profile.policy.apps.is_empty() {
                                String::new()
                            } else {
                                format!(" · {}", profile.policy.apps.len())
                            }
                        ))
                        .size(11)
                        .color(m.muted)
                    ]
                    .spacing(3)
                    .width(Fill)
                ]
                .spacing(10)
                .align_y(alignment::Vertical::Center),
            )
            .padding(16)
            .height(80)
            .width(Fill)
            .on_press(Message::ApplyProfile(profile.clone()))
            .style(m.button(false, active));
            let mut actions = row![].spacing(0);
            if active {
                actions = actions.push(self.material_icon(
                    "pencil",
                    Message::RenameList(profile.id.clone()),
                    32.,
                ));
                let mut remove = button(
                    container(icons::icon(
                        "trash",
                        if self.split_profiles.len() > 1 {
                            m.muted
                        } else {
                            m.outline
                        },
                        16.,
                    ))
                    .center_x(32)
                    .center_y(32),
                )
                .padding(0)
                .style(m.text_button());
                if self.split_profiles.len() > 1 {
                    remove = remove.on_press(Message::DeleteProfile);
                }
                actions = actions.push(remove);
            }
            profiles = profiles.push(
                container(row![tile, actions].align_y(alignment::Vertical::Center))
                    .width(Fill)
                    .style(move |_| m.panel(if active { m.secondary } else { m.container }, 24.)),
            );
        }
        let websites = self.panel(
            column![
                self.section_head(
                    "САЙТЫ",
                    "Какие сайты открывать через VPN",
                    "Выберите режим для сайтов.",
                    None
                ),
                row![
                    self.mode_tile(
                        "gauge",
                        "Только при необходимости",
                        "Сайты с ограниченным доступом — через VPN, остальные — напрямую.",
                        self.policy.website_mode == WebsiteMode::Smart,
                        Message::Website(WebsiteMode::Smart),
                        (0, 2),
                    ),
                    self.mode_tile(
                        "shield-check",
                        "Все сайты",
                        "Любой сайт открывается через выбранную локацию.",
                        self.policy.website_mode == WebsiteMode::Global,
                        Message::Website(WebsiteMode::Global),
                        (1, 2),
                    )
                ]
                .spacing(4)
            ]
            .spacing(16),
        );
        let modes = self.panel(
            column![
                self.section_head(
                    "ПРИЛОЖЕНИЯ",
                    "Где использовать VPN",
                    "Выберите, для каких приложений действует подключение.",
                    None
                ),
                row![
                    self.mode_tile(
                        "shield-check",
                        "Все приложения",
                        "Использовать VPN во всех приложениях",
                        self.policy.split_mode == SplitMode::All,
                        Message::Split(SplitMode::All),
                        (0, 3),
                    ),
                    self.mode_tile(
                        "apps",
                        "Только выбранные",
                        "Использовать VPN только в выбранных приложениях",
                        self.policy.split_mode == SplitMode::Only,
                        Message::Split(SplitMode::Only),
                        (1, 3),
                    ),
                    self.mode_tile(
                        "shield-off",
                        "Кроме выбранных",
                        "Выбранные приложения работают напрямую",
                        self.policy.split_mode == SplitMode::Exclude,
                        Message::Split(SplitMode::Exclude),
                        (2, 3),
                    )
                ]
                .spacing(4)
            ]
            .spacing(16),
        );
        let mut page = column![
            self.page_head(
                "Приложения",
                "Выберите, где использовать VPN.",
                Some(("Создать список", "plus", Message::ListDialog(true)))
            ),
            profiles,
            websites,
            modes
        ]
        .spacing(24);
        if self.policy.split_mode != SplitMode::All {
            let mut names = self.policy.apps.clone();
            if let Some(items) = self
                .resources
                .get("apps")
                .and_then(|v| v["runningApps"].as_array())
            {
                names.extend(items.iter().filter_map(Value::as_str).map(str::to_owned));
            }
            names.sort_by_key(|v| (!self.policy.apps.contains(v), v.to_lowercase()));
            names.dedup();
            names.retain(|v| v.to_lowercase().contains(&self.filter.to_lowercase()));
            let mut grid = column![].spacing(4);
            for chunk in names.chunks(3) {
                let mut line = row![].spacing(4);
                for name in chunk {
                    let checked = self
                        .policy
                        .apps
                        .iter()
                        .any(|a| a.eq_ignore_ascii_case(name));
                    line = line.push(
                        button(
                            row![
                                icons::icon("apps", m.primary, 20.),
                                text(name.trim_end_matches(".exe").to_owned())
                                    .size(13)
                                    .font(semibold())
                                    .width(Fill),
                                icons::icon(
                                    if checked { "check" } else { "apps" },
                                    if checked { m.primary } else { m.outline },
                                    18.
                                )
                            ]
                            .spacing(10)
                            .align_y(alignment::Vertical::Center),
                        )
                        .padding([10, 12])
                        .height(52)
                        .width(Fill)
                        .on_press(Message::ToggleApp(name.clone(), !checked))
                        .style(m.button(false, checked)),
                    );
                }
                for _ in chunk.len()..3 {
                    line = line.push(space().width(Fill));
                }
                grid = grid.push(line);
            }
            if names.is_empty() {
                grid = grid.push(
                    text("Откройте нужное приложение и нажмите «Обновить»")
                        .size(13)
                        .color(m.muted),
                );
            }
            page = page.push(
                self.panel(
                    column![
                        self.section_head(
                            "ДОСТУПНЫЕ ПРИЛОЖЕНИЯ",
                            &format!("Выбрано: {}", self.policy.apps.len()),
                            "",
                            Some(Message::Action(Action::RunningApps))
                        ),
                        text_input("Найти запущенное приложение", &self.filter)
                            .on_input(Message::Filter)
                            .padding([14, 20])
                            .size(14),
                        grid,
                        text_input(
                            "Добавить процесс вручную: game.exe, firefox.exe",
                            &self.apps
                        )
                        .on_input(Message::Apps)
                        .padding(12)
                    ]
                    .spacing(16),
                ),
            );
        }
        page.into()
    }
    fn gaming_material(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let ready = self.gaming_ready;
        let gaming = self.gaming_requested;
        let active = gaming && !matches!(self.status.phase, Phase::Idle | Phase::Failed);
        let connected = active && self.status.phase == Phase::Connected;
        let hero = self.panel(
            row![
                column![
                    row![
                        icons::icon("game", m.muted, 20.),
                        text("Для игр").size(12).color(m.muted)
                    ]
                    .spacing(8),
                    text(if connected {
                        "Подключение включено"
                    } else if active {
                        "Подключаемся"
                    } else {
                        "Подключение выключено"
                    })
                    .size(30)
                    .font(medium())
                    .line_height(1.25),
                    text(if connected {
                        "Подключено"
                    } else if active {
                        "Проверяем соединение"
                    } else {
                        "Включите перед запуском игры."
                    })
                    .size(14)
                    .color(m.muted),
                    row![
                        icons::icon("globe", m.muted, 18.),
                        text("Москва").size(13).font(semibold())
                    ]
                    .spacing(8)
                ]
                .spacing(12)
                .width(Fill),
                self.connection_button(
                    if gaming {
                        self.status.phase
                    } else {
                        Phase::Idle
                    },
                    Message::GamingPower,
                    None,
                    None,
                )
            ]
            .spacing(32)
            .align_y(alignment::Vertical::Center),
        );
        let access = self.panel(
            row![
                icons::icon("globe", m.primary, 28.),
                column![
                    text("Для игр и голосовой связи").font(semibold()).size(14),
                    text("Включайте, если сервис недоступен через обычное соединение.")
                        .size(13)
                        .color(m.muted)
                ]
                .spacing(5)
                .width(Fill),
                text("Задержка зависит от вашего соединения")
                    .size(11)
                    .color(m.muted)
                    .width(200)
            ]
            .spacing(16)
            .align_y(alignment::Vertical::Center),
        );
        let mut metrics = row![].spacing(8);
        for (glyph, label, value) in [
            ("gauge", "СЕРВЕР", "Москва"),
            ("shield-check", "СОЕДИНЕНИЕ", "Проверка маршрута"),
            ("apps", "ПРОТОКОЛ", "AmneziaWG 3+"),
        ] {
            metrics = metrics.push(
                self.panel(
                    column![
                        icons::icon(glyph, m.primary, 24.),
                        text(label).size(11).color(m.muted),
                        text(value).size(15).font(semibold())
                    ]
                    .spacing(10),
                ),
            );
        }
        let mut page = column![
            self.page_head(
                "Игровое подключение",
                "",
                Some(("Обновить", "refresh", Message::Action(Action::Refresh)))
            ),
            hero,
            access,
            metrics
        ]
        .spacing(20);
        if !ready {
            page = page.push(
                self.panel(
                    row![
                        icons::icon("shield-off", m.muted, 24.),
                        column![
                            text("Игровой режим пока недоступен")
                                .font(semibold())
                                .size(14),
                            text("Обновите подписку и попробуйте снова.")
                                .size(12)
                                .color(m.muted)
                        ]
                        .spacing(4)
                    ]
                    .spacing(14),
                ),
            );
        }
        page.into()
    }
    fn signed_in(&self) -> bool {
        self.authenticated
    }
    fn public_profile(&self) -> Value {
        self.account_profile.clone()
    }
    fn account_material(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let profile = self.public_profile();
        let head = self.page_head(
            "Аккаунт и подписка",
            "",
            if self.signed_in() {
                Some(("Обновить", "refresh", Message::Action(Action::Refresh)))
            } else {
                None
            },
        );
        if !self.signed_in() {
            return column![
                head,
                container(
                    column![
                        container(icons::icon("shield", m.primary, 36.))
                            .center_x(88)
                            .center_y(88)
                            .style(move |_| m.panel(m.secondary, 32.)),
                        space().height(8),
                        text("Войдите в iDRUG").size(28).font(medium()),
                        text("Войдите, чтобы управлять подпиской и устройствами.")
                            .size(14)
                            .color(m.muted),
                        space().height(8),
                        self.material_button(
                            "Войти через idrug.pw",
                            Some("login"),
                            Message::Action(Action::Login),
                            true
                        )
                    ]
                    .spacing(16)
                    .align_x(alignment::Horizontal::Center)
                )
                .center_x(Fill)
                .height(400)
                .align_y(alignment::Vertical::Center)
                .padding(24)
                .style(move |_| m.panel(m.container, 32.))
            ]
            .spacing(24)
            .into();
        }
        let user = &profile["user"];
        let subscription = &profile["subscription"];
        let name = user["first_name"]
            .as_str()
            .or(user["username"].as_str())
            .or(user["email"].as_str())
            .unwrap_or("Аккаунт iDRUG");
        let identity = row![
            container(icons::icon("user", m.primary, 48.))
                .center_x(96)
                .center_y(96)
                .style(move |_| m.panel(m.secondary, 40.)),
            column![
                text("iDRUG").size(12).color(m.primary),
                text(name.to_owned()).size(26).font(medium()),
                text(
                    user["email"]
                        .as_str()
                        .map(str::to_owned)
                        .unwrap_or_else(|| format!("ID {}", user["telegram_id"]))
                )
                .size(13)
                .color(m.muted)
            ]
            .spacing(6)
            .width(Fill),
            column![
                self.material_button(
                    "Личный кабинет",
                    Some("user"),
                    Message::OpenUrl("/profile"),
                    true
                ),
                self.material_button(
                    "Платежи на сайте",
                    Some("credit"),
                    Message::OpenUrl("/profile"),
                    false
                ),
                self.material_button(
                    "Выйти",
                    Some("logout"),
                    Message::Action(Action::Logout),
                    false
                )
            ]
            .spacing(8)
        ]
        .spacing(20)
        .align_y(alignment::Vertical::Center);
        let mut metrics = row![].spacing(4);
        for (glyph, label, value) in [
            ("shield-check", "Статус", subscription_status(subscription)),
            (
                "calendar",
                "Осталось",
                subscription["days_left"]
                    .as_u64()
                    .map(|n| format!("{n} дней"))
                    .unwrap_or_else(|| "—".into()),
            ),
            (
                "globe",
                "Локации",
                subscription["routes_count"]
                    .as_u64()
                    .unwrap_or(self.entries.len() as u64)
                    .to_string(),
            ),
        ] {
            metrics = metrics.push(
                container(
                    row![
                        icons::icon(glyph, m.primary, 24.),
                        column![
                            text(label).size(12).color(m.muted),
                            text(value).size(14).font(semibold())
                        ]
                        .spacing(3)
                    ]
                    .spacing(12)
                    .align_y(alignment::Vertical::Center),
                )
                .padding(16)
                .width(Fill)
                .style(move |_| m.panel(m.high, 12.)),
            );
        }
        let hero = self.panel(column![identity, metrics].spacing(24));
        let mut plans = vec![];
        if let Some(prices) = profile["prices"].as_object() {
            for (days, price) in prices {
                let parsed_price = price.as_u64().or_else(|| price.as_f64().map(|f| f as u64));
                if let (Ok(days), Some(price)) = (days.parse::<u32>(), parsed_price) {
                    plans.push((days, price));
                }
            }
        }
        if plans.is_empty() {
            plans = vec![(30, 199), (90, 499), (180, 899), (365, 1490)];
        }
        plans.sort_by_key(|p| p.0);

        let current_days = self.duration.parse::<u32>().ok();
        let selected_days = if plans.iter().any(|(d, _)| Some(*d) == current_days) {
            self.duration.clone()
        } else {
            plans[0].0.to_string()
        };

        let mut cards = row![].spacing(8);
        for (days, price) in &plans {
            let active = selected_days == days.to_string();
            let label = profile["durations"][days.to_string()]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| format!("{days} дней"));
            cards = cards.push(
                button(
                    column![
                        row![
                            text(label).font(semibold()).size(14).width(Fill),
                            icons::icon(if active { "check" } else { "calendar" }, m.primary, 18.)
                        ],
                        text(if *days >= 365 {
                            "Максимальная выгода"
                        } else if *days >= 90 {
                            "Надолго"
                        } else {
                            "Попробовать"
                        })
                        .size(12)
                        .color(m.muted),
                        space().height(10),
                        text(format!("{price} ₽")).size(28).font(semibold())
                    ]
                    .spacing(5),
                )
                .padding(18)
                .height(140)
                .width(Fill)
                .on_press(Message::Field("duration", days.to_string()))
                .style(m.button(false, active)),
            );
        }
        let mut renewal = column![
            self.section_head("ПРОДЛЕНИЕ", "Выберите период", "Актуальные цены", None),
            cards
        ]
        .spacing(16);
        let quote = &self.promo_quote;
        let applied = quote["duration"].as_u64() == selected_days.parse::<u64>().ok()
            && quote["code"].as_str() == Some(self.promo.trim().to_uppercase().as_str());
        let price = if applied {
            quote["final_price_rub"].as_u64()
        } else {
            plans
                .iter()
                .find(|(d, _)| d.to_string() == selected_days)
                .map(|(_, p)| *p)
        };
        renewal = renewal.push(
            column![
                text("Промокод").size(12).font(semibold()),
                row![
                    text_input("Введите код", &self.promo)
                        .on_input(|v| Message::Field("promo", v))
                        .padding(14)
                        .width(300),
                    self.material_button(
                        "Применить",
                        Some("check"),
                        Message::Action(Action::Promo(
                            selected_days.parse().unwrap_or(30),
                            self.promo.clone()
                        )),
                        false
                    )
                ]
                .spacing(8)
            ]
            .spacing(8),
        );
        if applied {
            renewal = renewal.push(
                text(format!(
                    "Промокод применён · скидка {} ₽ · +{} дней",
                    quote["discount_rub"], quote["bonus_days"]
                ))
                .size(12)
                .color(m.primary),
            );
        }
        let price_val = price.unwrap_or(plans[0].1);
        let mut pay = button(
            row![
                text(format!("Продлить за {price_val} ₽"))
                    .font(semibold())
                    .size(14),
                icons::icon("external", m.on_primary, 18.)
            ]
            .spacing(10),
        )
        .padding([12, 20])
        .height(48)
        .style(m.button(true, false));
        if !self.busy {
            pay = pay.on_press(Message::Action(Action::Pay(
                selected_days.parse().unwrap_or(30),
                if applied {
                    self.promo.clone()
                } else {
                    String::new()
                },
            )));
        }
        renewal = renewal.push(
            row![
                icons::icon("credit", m.primary, 24.),
                column![
                    text("Оплата на сайте").size(14).font(semibold()),
                    text("Продолжить в браузере").size(12).color(m.muted)
                ]
                .spacing(3)
                .width(Fill),
                pay
            ]
            .spacing(14)
            .align_y(alignment::Vertical::Center),
        );
        column![
            head,
            hero,
            self.devices_panel(),
            self.referrals_panel(),
            self.panel(renewal),
        ]
        .spacing(20)
        .into()
    }
    fn devices_panel(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let value = self.resources.get("devices").unwrap_or(&Value::Null);
        let mut body = column![self.section_head(
            "БЕЗОПАСНОСТЬ",
            "Устройства подписки",
            "Управляйте устройствами, которым разрешён доступ к подписке.",
            Some(Message::Action(Action::Devices))
        )]
        .spacing(16);
        if !value.is_null() {
            body = body.push(
                container(
                    row![
                        icons::icon("shield-check", m.primary, 20.),
                        text(format!(
                            "{} из {}",
                            number(value, "used"),
                            number(value, "limit")
                        ))
                        .font(semibold())
                        .size(14),
                        text("устройств").size(12).color(m.muted).width(Fill),
                        text(format!("{} свободно", number(value, "available")))
                            .size(12)
                            .color(m.primary)
                    ]
                    .spacing(10)
                    .align_y(alignment::Vertical::Center),
                )
                .padding([12, 16])
                .width(Fill)
                .style(move |_| m.panel(m.high, 16.)),
            );
        }
        if let Some(devices) = value["devices"].as_array() {
            for chunk in devices.chunks(2) {
                let mut cards = row![].spacing(8);
                for d in chunk {
                    let mut content = row![
                        icons::icon("apps", m.primary, 24.),
                        column![
                            text(field(d, &["name", "model", "os"], "Устройство"))
                                .font(semibold())
                                .size(14),
                            text(format!(
                                "{} · {}",
                                field(d, &["os"], "—"),
                                field(d, &["os_version"], "")
                            ))
                            .size(11)
                            .color(m.muted),
                            text(format!(
                                "Последняя активность: {}",
                                field(d, &["last_used_at"], "нет данных")
                            ))
                            .size(11)
                            .color(m.muted)
                        ]
                        .spacing(3)
                        .width(Fill)
                    ]
                    .spacing(12)
                    .align_y(alignment::Vertical::Center);
                    if d["can_delete"] != false {
                        if let Some(id) = d["id"].as_str() {
                            content = content.push(self.material_icon(
                                "trash",
                                Message::Action(Action::DeleteDevice(id.into())),
                                36.,
                            ));
                        }
                    }
                    cards = cards.push(
                        container(content)
                            .padding(16)
                            .width(Fill)
                            .style(move |_| m.panel(m.high, 24.)),
                    );
                }
                for _ in chunk.len()..2 {
                    cards = cards.push(space().width(Fill));
                }
                body = body.push(cards);
            }
            if devices.is_empty() {
                body = body.push(
                    text("Зарегистрированных устройств пока нет.")
                        .color(m.muted)
                        .size(13),
                );
            }
        } else {
            body = body.push(
                text(if self.resource_errors.contains_key("devices") {
                    "Не удалось загрузить устройства. Нажмите «Обновить»."
                } else {
                    "Загружаем устройства…"
                })
                .color(m.muted)
                .size(13),
            );
        }
        self.panel(body)
    }
    fn referrals_panel(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let r = self.resources.get("referrals").unwrap_or(&Value::Null);
        let mut body = column![self.section_head(
            "ПРИГЛАШЕНИЯ",
            "Зарабатывайте на VPN",
            "Получайте процент с новых оплат приглашённых друзей.",
            Some(Message::Action(Action::Referrals))
        )]
        .spacing(16);
        if r.is_null() {
            body = body.push(self.material_button(
                "Загрузить приглашения",
                Some("gift"),
                Message::Action(Action::Referrals),
                false,
            ));
        } else {
            let mut metrics = row![].spacing(4);
            for (value, label) in [
                (number(r, "referrals_count").to_string(), "приглашено"),
                (number(r, "paid_referrals_count").to_string(), "оплатили"),
                (
                    format!("{}%", r["commission_percent"].as_u64().unwrap_or(20)),
                    "ваша ставка",
                ),
                (
                    format!("{} ₽", number(r, "balance_kopecks") / 100),
                    "доступно",
                ),
            ] {
                metrics = metrics.push(
                    container(
                        column![
                            text(value).size(26).font(medium()),
                            text(label).size(12).color(m.muted)
                        ]
                        .spacing(4),
                    )
                    .padding(16)
                    .width(Fill)
                    .style(move |_| m.panel(m.high, 16.)),
                );
            }
            body = body.push(metrics);
            let paid = number(r, "paid_referrals_count");
            body = body.push(self.chips(vec![
                ("Партнёр · 1–5 · 20%", paid <= 5, Message::Dismiss),
                (
                    "Активный · 6–15 · 25%",
                    (6..=15).contains(&paid),
                    Message::Dismiss,
                ),
                ("Амбассадор · 16+ · 30%", paid >= 16, Message::Dismiss),
            ]));
            if let Some(url) = r["url"].as_str() {
                body = body.push(
                    row![
                        text(url.to_owned()).size(13).color(m.primary).width(Fill),
                        self.material_button(
                            "Скопировать ссылку",
                            Some("copy"),
                            Message::Copy(url.into()),
                            true
                        )
                    ]
                    .spacing(12)
                    .align_y(alignment::Vertical::Center),
                );
            }
            body = body
                .push(
                    text(format!(
                        "Всего начислено: {} ₽. Новая ставка действует только на будущие оплаты.",
                        number(r, "earned_kopecks") / 100
                    ))
                    .size(12)
                    .color(m.muted),
                )
                .push(self.material_button(
                    "Написать в поддержку о выводе",
                    Some("heart"),
                    Message::Navigate(Page::Support),
                    false,
                ));
        }
        self.panel(body)
    }
    #[allow(dead_code)]
    fn family_panel(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let raw = self.resources.get("family").unwrap_or(&Value::Null);
        let family = raw.get("family").unwrap_or(raw);
        let owner = family["role"] == "owner";
        let mut body = column![self.section_head(
            "ОБЩИЙ ДОСТУП",
            "Семья",
            "Участники пользуются одной подпиской и общим лимитом устройств.",
            Some(Message::Action(Action::Family))
        )]
        .spacing(16);
        if family["available"] == false {
            body = body
                .push(text("Семейный доступ появится вместе с активной подпиской.").color(m.muted));
        } else if !family.is_null() {
            body = body.push(
                container(
                    row![
                        icons::icon("users", m.primary, 28.),
                        column![
                            text(format!(
                                "{} из {} участников",
                                number(family, "members_count"),
                                family["max_members"].as_u64().unwrap_or(5)
                            ))
                            .font(semibold())
                            .size(14),
                            text(if owner {
                                "Вы владелец подписки".into()
                            } else {
                                format!(
                                    "Владелец: {}",
                                    field(&family["owner"], &["name"], "пользователь iDRUG")
                                )
                            })
                            .size(12)
                            .color(m.muted)
                        ]
                        .spacing(4)
                    ]
                    .spacing(14),
                )
                .padding(16)
                .width(Fill)
                .style(move |_| m.panel(m.high, 24.)),
            );
            if let Some(members) = family["members"].as_array() {
                for member in members.iter().filter(|m| m["status"] == "active") {
                    let mut line = row![column![
                        text(field(member, &["name"], "Пользователь"))
                            .size(14)
                            .font(semibold()),
                        text(format!(
                            "{} · {} устройств",
                            if member["role"] == "owner" {
                                "Владелец"
                            } else {
                                "Участник"
                            },
                            number(member, "devices")
                        ))
                        .size(12)
                        .color(m.muted)
                    ]
                    .spacing(3)
                    .width(Fill)]
                    .align_y(alignment::Vertical::Center);
                    if owner && member["role"] != "owner" {
                        if let Some(id) = member["user_id"]
                            .as_u64()
                            .map(|n| n.to_string())
                            .or_else(|| member["user_id"].as_str().map(str::to_owned))
                        {
                            line = line.push(self.material_icon(
                                "trash",
                                Message::Action(Action::RemoveFamily(id)),
                                36.,
                            ));
                        }
                    }
                    body = body.push(
                        container(line)
                            .padding([10, 16])
                            .width(Fill)
                            .style(move |_| m.panel(m.high, 16.)),
                    );
                }
            }
            if owner {
                body = body.push(self.material_button(
                    "Пригласить участника",
                    Some("plus"),
                    Message::Action(Action::InviteFamily),
                    true,
                ));
            } else {
                body = body.push(self.material_button(
                    "Покинуть семью",
                    Some("logout"),
                    Message::Action(Action::LeaveFamily),
                    false,
                ));
            }
            if let Some(url) = raw["invite"]["join_url"].as_str() {
                body = body.push(
                    row![
                        text(url.to_owned()).size(13).width(Fill),
                        self.material_button(
                            "Скопировать",
                            Some("copy"),
                            Message::Copy(url.into()),
                            true
                        )
                    ]
                    .spacing(8),
                );
            }
        } else {
            body = body.push(
                text(if self.resource_errors.contains_key("family") {
                    "Не удалось загрузить семью. Нажмите «Обновить»."
                } else {
                    "Загружаем семью…"
                })
                .size(13)
                .color(m.muted),
            );
        }
        self.panel(body)
    }
    fn support_material(&self) -> Element<'_, Message> {
        let m = Material::new(self.light);
        let ticket = self.resources.get("support").unwrap_or(&Value::Null);
        let has_ticket = ticket.is_object() && ticket["id"].as_u64().is_some();
        let is_closed = ticket["status"].as_str() == Some("closed");
        let show_topics = !has_ticket || self.support_topic_selected;

        if show_topics {
            // MODE 1: Topic Selection & New Message (Material 3 Expressive)
            let mut top_bar = row![column![
                text("С чем помочь?").size(20).font(semibold()),
                text("Выберите тему и напишите, что случилось.")
                    .size(13)
                    .color(m.muted)
            ]
            .spacing(3)
            .width(Fill)]
            .align_y(alignment::Vertical::Center);

            if has_ticket {
                top_bar = top_bar.push(self.material_button(
                    "К открытому диалогу",
                    Some("back"),
                    Message::SupportBackToTopics,
                    false,
                ));
            }

            let mut categories_col = column![].spacing(8).width(Fill);
            for cat in SUPPORT_CATEGORIES {
                let active = self.support_topic == cat.id;
                let icon_box = container(icons::icon(
                    cat.icon,
                    if active { m.on_primary } else { m.primary },
                    20.,
                ))
                .center_x(40)
                .center_y(40)
                .style(move |_| m.panel(if active { m.primary } else { m.surface }, 20.));

                let card_content = row![
                    icon_box,
                    column![
                        text(cat.title).size(14).font(semibold()),
                        text(cat.hint)
                            .size(12)
                            .color(if active { m.text } else { m.muted })
                    ]
                    .spacing(2)
                    .width(Fill),
                    container(if active {
                        icons::icon("check", m.primary, 18.)
                    } else {
                        icons::icon("arrow", m.muted, 16.)
                    })
                    .padding([0, 8])
                ]
                .spacing(14)
                .align_y(alignment::Vertical::Center);

                let card = button(card_content)
                    .width(Fill)
                    .padding([12, 16])
                    .on_press(Message::SelectSupportTopic(cat.id.into()))
                    .style(m.button(false, active));

                categories_col = categories_col.push(card);
            }

            let compose_box = container(
                column![
                    text("Опишите проблему").size(13).font(semibold()),
                    text_editor(&self.support_editor)
                        .placeholder("Опишите, что произошло. Ответим здесь…")
                        .on_action(Message::SupportEdit)
                        .padding([12, 14])
                        .height(96)
                        .font(FACE)
                        .size(14)
                        .style(move |theme, status| {
                            let mut style = editor_style(theme, status);
                            style.background = m.surface.into();
                            style.border.radius = 16.0.into();
                            style
                        }),
                    row![
                        text("К сообщению прикрепятся технические данные устройства. Пароли и данные карты не отправляйте.")
                            .size(11)
                            .color(m.muted)
                            .width(Fill),
                        self.material_button(
                            "Отправить",
                            Some("send"),
                            Message::Action(Action::SupportSend(
                                self.message.clone(),
                                self.support_topic.clone(),
                            )),
                            !self.message.trim().is_empty() && !self.busy,
                        )
                    ]
                    .spacing(12)
                    .align_y(alignment::Vertical::Center)
                ]
                .spacing(12),
            )
            .width(Fill)
            .padding(18)
            .style(move |_| m.panel(m.container, 24.));

            column![
                self.page_head(
                    "Поддержка",
                    "",
                    Some(("Обновить", "refresh", Message::Action(Action::SupportRead))),
                ),
                container(column![top_bar, categories_col, compose_box].spacing(16))
                    .width(Fill)
                    .padding(20)
                    .style(move |_| m.panel(m.container, 28.))
            ]
            .spacing(20)
            .into()
        } else {
            // MODE 2: Active Chat / Conversation (Material 3 Expressive)
            let cat_id = ticket["category"].as_str().unwrap_or("connection");
            let cat_title = category_name(cat_id);

            let header = row![
                self.material_button("← Темы", None, Message::SupportNewTicket, false),
                column![
                    text(format!("Обращение #{} · {}", ticket["id"], cat_title))
                        .size(15)
                        .font(semibold()),
                    row![
                        icons::icon(
                            if is_closed { "clock" } else { "check" },
                            if is_closed {
                                m.muted
                            } else {
                                Color::from_rgb8(52, 168, 83)
                            },
                            12.,
                        ),
                        text(if is_closed {
                            "Решено · Переписка сохранена в архиве"
                        } else {
                            "Диалог открыт · Поддержка ответит здесь"
                        })
                        .size(12)
                        .color(m.muted)
                    ]
                    .spacing(6)
                    .align_y(alignment::Vertical::Center)
                ]
                .spacing(2)
                .width(Fill),
                self.material_button(
                    "Обновить",
                    Some("refresh"),
                    Message::Action(Action::SupportRead),
                    false,
                ),
                if !is_closed {
                    self.material_button(
                        "Завершить",
                        Some("check"),
                        Message::Action(Action::SupportClose),
                        false,
                    )
                } else {
                    self.material_button(
                        "Новый диалог",
                        Some("plus"),
                        Message::SupportNewTicket,
                        true,
                    )
                }
            ]
            .spacing(10)
            .padding([14, 20])
            .align_y(alignment::Vertical::Center);

            let mut messages = column![].spacing(12).padding([18, 22]).width(Fill);
            if let Some(items) = ticket["messages"].as_array() {
                for item in items {
                    let outgoing = matches!(item["sender"].as_str(), Some("client" | "user"));
                    let time_str =
                        format_support_timestamp(item["created_at"].as_str().unwrap_or(""));
                    let bubble = container(
                        column![
                            text(format!(
                                "{} · {}",
                                if outgoing {
                                    "Вы"
                                } else {
                                    "Поддержка"
                                },
                                time_str
                            ))
                            .size(11)
                            .color(if outgoing {
                                m.on_secondary
                            } else {
                                m.muted
                            }),
                            text(field(item, &["body"], "")).size(14).line_height(1.45)
                        ]
                        .spacing(5),
                    )
                    .max_width(560)
                    .padding([12, 16])
                    .style(move |_| m.panel(if outgoing { m.secondary } else { m.high }, 18.));

                    messages = messages.push(container(bubble).width(Fill).align_x(if outgoing {
                        alignment::Horizontal::Right
                    } else {
                        alignment::Horizontal::Left
                    }));
                }
            }
            if ticket["messages"].as_array().is_none_or(|v| v.is_empty()) {
                messages = messages.push(
                    container(
                        text("Диалог создан. Опишите проблему — ответ появится здесь.")
                            .size(14)
                            .color(m.muted),
                    )
                    .center_x(Fill)
                    .center_y(180),
                );
            }

            let bottom_section: Element<'_, Message> = if is_closed {
                container(
                    row![
                        icons::icon("check", Color::from_rgb8(52, 168, 83), 20.),
                        text("Обращение решено. Если у вас появился новый вопрос, начните новый диалог.")
                            .size(13)
                            .color(m.muted)
                            .width(Fill),
                        self.material_button(
                            "Начать новый диалог",
                            Some("plus"),
                            Message::SupportNewTicket,
                            true,
                        )
                    ]
                    .spacing(12)
                    .align_y(alignment::Vertical::Center),
                )
                .width(Fill)
                .padding([16, 22])
                .into()
            } else {
                container(
                    row![
                        text_editor(&self.support_editor)
                            .placeholder("Сообщение…")
                            .on_action(Message::SupportEdit)
                            .padding([10, 14])
                            .height(60)
                            .font(FACE)
                            .size(14)
                            .style(move |theme, status| {
                                let mut style = editor_style(theme, status);
                                style.background = m.surface.into();
                                style.border.radius = 16.0.into();
                                style
                            }),
                        self.material_button(
                            "Отправить",
                            Some("send"),
                            Message::Action(Action::SupportSend(
                                self.message.clone(),
                                cat_id.to_string(),
                            )),
                            !self.message.trim().is_empty() && !self.busy,
                        )
                    ]
                    .spacing(10)
                    .align_y(alignment::Vertical::Center),
                )
                .width(Fill)
                .padding([12, 20])
                .into()
            };

            column![
                self.page_head(
                    "Поддержка",
                    "",
                    Some(("Обновить", "refresh", Message::Action(Action::SupportRead))),
                ),
                container(column![
                    header,
                    self.divider(),
                    scrollable(messages).height(320),
                    self.divider(),
                    bottom_section
                ])
                .width(Fill)
                .style(move |_| m.panel(m.container, 28.))
            ]
            .spacing(20)
            .into()
        }
    }
}

struct SupportCategoryMeta {
    id: &'static str,
    title: &'static str,
    hint: &'static str,
    icon: &'static str,
}

const SUPPORT_CATEGORIES: [SupportCategoryMeta; 5] = [
    SupportCategoryMeta {
        id: "connection",
        title: "Подключение",
        hint: "VPN не подключается или нет интернета",
        icon: "link",
    },
    SupportCategoryMeta {
        id: "payment",
        title: "Оплата",
        hint: "Платёж, тариф или срок подписки",
        icon: "credit",
    },
    SupportCategoryMeta {
        id: "devices",
        title: "Устройства",
        hint: "Лимит, новое или старое устройство",
        icon: "monitor",
    },
    SupportCategoryMeta {
        id: "account",
        title: "Аккаунт",
        hint: "Вход, профиль или доступ",
        icon: "user",
    },
    SupportCategoryMeta {
        id: "other",
        title: "Другое",
        hint: "Любой другой вопрос",
        icon: "help",
    },
];

fn category_name(id: &str) -> &'static str {
    match id {
        "connection" => "Подключение",
        "payment" => "Оплата",
        "devices" => "Устройства",
        "account" => "Аккаунт",
        _ => "Другое",
    }
}

fn format_support_timestamp(raw: &str) -> String {
    if raw.len() >= 16 {
        let parts: Vec<&str> = raw[..16].split('T').collect();
        if parts.len() == 2 {
            return format!("{} · {}", parts[0], parts[1]);
        }
    }
    raw.chars().take(19).collect()
}
fn mode_name(mode: &SplitMode) -> &'static str {
    match mode {
        SplitMode::All => "Все приложения",
        SplitMode::Only => "Только выбранные",
        SplitMode::Exclude => "Кроме выбранных",
    }
}
fn number(v: &Value, key: &str) -> u64 {
    v[key].as_u64().unwrap_or(0)
}
fn field(v: &Value, keys: &[&str], fallback: &str) -> String {
    keys.iter()
        .find_map(|key| v[key].as_str())
        .unwrap_or(fallback)
        .into()
}
fn subscription_status(v: &Value) -> String {
    match v["status"].as_str() {
        Some("active") => "Активна".into(),
        Some("expired") => "Истекла".into(),
        Some("inactive") => "Неактивна".into(),
        Some(s) => s.into(),
        None => "Нет подписки".into(),
    }
}
