//! Palette and dimensions copied from the existing Material 3 desktop client.
use iced::widget::{button, container};
use iced::{Background, Border, Color, Shadow, Theme};

#[derive(Clone, Copy)]
pub struct Material {
    pub surface: Color,
    pub low: Color,
    pub container: Color,
    pub high: Color,
    pub highest: Color,
    pub primary: Color,
    pub primary_container: Color,
    pub on_primary_container: Color,
    pub on_primary: Color,
    pub secondary: Color,
    pub on_secondary: Color,
    pub text: Color,
    pub muted: Color,
    pub outline: Color,
    pub line: Color,
    pub error: Color,
}

pub fn rgb(value: u32) -> Color {
    Color::from_rgb8((value >> 16) as u8, (value >> 8) as u8, value as u8)
}

impl Material {
    pub fn new(light: bool) -> Self {
        if light {
            Self {
                surface: rgb(0xf9f7ff),
                low: rgb(0xf3f1fa),
                container: rgb(0xedebf4),
                high: rgb(0xe7e5ee),
                highest: rgb(0xe1dfe8),
                primary: rgb(0x53669b),
                primary_container: rgb(0xdce2ff),
                on_primary_container: rgb(0x0c1b3c),
                on_primary: Color::WHITE,
                secondary: rgb(0xdfe2f9),
                on_secondary: rgb(0x181b2c),
                text: rgb(0x1b1b21),
                muted: rgb(0x45464f),
                outline: rgb(0x757680),
                line: rgb(0xc5c6d0),
                error: rgb(0xba1a1a),
            }
        } else {
            Self {
                surface: rgb(0x121318),
                low: rgb(0x1a1b20),
                container: rgb(0x1e1f24),
                high: rgb(0x292a30),
                highest: rgb(0x34343a),
                primary: rgb(0xb5c5ff),
                primary_container: rgb(0x3b4e81),
                on_primary_container: rgb(0xdce2ff),
                on_primary: rgb(0x233766),
                secondary: rgb(0x44485a),
                on_secondary: rgb(0xdfe2f9),
                text: rgb(0xe3e2ea),
                muted: rgb(0xc5c6d0),
                outline: rgb(0x8f909a),
                line: rgb(0x45464f),
                error: rgb(0xffb4ab),
            }
        }
    }

    pub fn panel(self, color: Color, radius: f32) -> container::Style {
        container::Style {
            text_color: Some(self.text),
            background: Some(color.into()),
            border: Border {
                radius: radius.into(),
                color: self.outline,
                width: 0.0,
            },
            ..Default::default()
        }
    }

    pub fn button(
        self,
        filled: bool,
        selected: bool,
    ) -> impl Fn(&Theme, button::Status) -> button::Style {
        move |_, status| {
            let base = if filled {
                self.primary
            } else if selected {
                self.secondary
            } else {
                self.high
            };
            let background = if matches!(status, button::Status::Hovered) && !filled && !selected {
                self.highest
            } else if matches!(status, button::Status::Hovered) {
                mix(base, self.text, 0.08)
            } else if matches!(status, button::Status::Pressed) {
                mix(base, self.text, 0.14)
            } else {
                base
            };
            button::Style {
                background: Some(Background::Color(background)),
                text_color: if filled {
                    self.on_primary
                } else if selected {
                    self.on_secondary
                } else {
                    self.text
                },
                border: Border {
                    radius: 24.0.into(),
                    ..Default::default()
                },
                shadow: Shadow::default(),
                snap: true,
            }
        }
    }

    pub fn text_button(self) -> impl Fn(&Theme, button::Status) -> button::Style {
        move |_, status| button::Style {
            background: if matches!(status, button::Status::Hovered | button::Status::Pressed) {
                Some(self.highest.into())
            } else {
                None
            },
            text_color: self.muted,
            border: Border {
                radius: 18.0.into(),
                ..Default::default()
            },
            shadow: Shadow::default(),
            snap: true,
        }
    }
}

pub fn mix(a: Color, b: Color, t: f32) -> Color {
    Color {
        r: a.r + (b.r - a.r) * t,
        g: a.g + (b.g - a.g) * t,
        b: a.b + (b.b - a.b) * t,
        a: a.a + (b.a - a.a) * t,
    }
}
