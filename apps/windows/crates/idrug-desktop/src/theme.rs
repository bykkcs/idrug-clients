//! Desktop presentation tokens in logical pixels, shared by both color schemes.
use iced::{font, Font};
use material_colors::{
    color::Argb,
    dynamic_color::{DynamicScheme, Variant},
    scheme::Scheme,
};
use std::sync::LazyLock;

pub mod shape {
    pub const FULL: f32 = 9999.;
    pub const PANEL: f32 = 26.;
    pub const CARD: f32 = 20.;
    pub const DIALOG: f32 = 28.;
    pub const LARGE: f32 = 16.;
    pub const MEDIUM: f32 = 12.;
    pub const SMALL: f32 = 8.;
}

pub mod typography {
    use super::*;
    pub const FACE: Font = Font::with_name("iDRUG Material Sans");
    pub const MEDIUM: Font = Font {
        weight: font::Weight::Medium,
        ..FACE
    };
    pub const EMPHASIZED: Font = Font {
        weight: font::Weight::Semibold,
        ..FACE
    };
    pub const HEADLINE: f32 = 32.;
    pub const TITLE: f32 = 22.;
    pub const LABEL: f32 = 14.;
}

pub const HOVER: f32 = 0.08;
pub const PRESSED: f32 = 0.14;
pub const FOCUS: f32 = 0.10;

use iced::widget::{button, container};
use iced::{Border, Color, Theme};

pub struct Material {
    pub surface: Color,
    pub surface_container_lowest: Color,
    pub surface_container_low: Color,
    pub surface_container: Color,
    pub surface_container_high: Color,
    pub surface_container_highest: Color,
    pub primary: Color,
    pub primary_container: Color,
    pub on_primary_container: Color,
    pub on_primary: Color,
    pub secondary_container: Color,
    pub on_secondary_container: Color,
    pub text: Color,
    pub muted: Color,
    pub outline: Color,
    pub outline_variant: Color,
    pub error: Color,
    pub on_error: Color,
    pub success: Color,
    pub warning: Color,
}

const SEED: Argb = Argb::new(255, 0x53, 0x66, 0x9b);

impl Material {
    /// Both palettes are immutable. Widgets and style callbacks only carry
    /// a reference, regardless of how many cards are in the subscription.
    pub fn palette(light: bool) -> &'static Self {
        static LIGHT: LazyLock<Material> = LazyLock::new(|| Material::from_seed(SEED, true));
        static DARK: LazyLock<Material> = LazyLock::new(|| Material::from_seed(SEED, false));
        if light {
            &LIGHT
        } else {
            &DARK
        }
    }

    fn from_seed(seed: Argb, light: bool) -> Self {
        let s = Scheme::from(DynamicScheme::by_variant(
            seed,
            &Variant::TonalSpot,
            !light,
            None,
        ));
        let color = |c: Argb| Color::from_rgb8(c.red, c.green, c.blue);
        let status = |r, g, b| {
            let hue = material_colors::blend::harmonize(Argb::new(255, r, g, b), seed);
            let palette = material_colors::palette::TonalPalette::from_hct(hue.into());
            color(palette.tone(if light { 40 } else { 80 }))
        };
        Self {
            surface: color(s.surface),
            surface_container_lowest: color(s.surface_container_lowest),
            surface_container_low: color(s.surface_container_low),
            surface_container: color(s.surface_container),
            surface_container_high: color(s.surface_container_high),
            surface_container_highest: color(s.surface_container_highest),
            primary: color(s.primary),
            on_primary: color(s.on_primary),
            primary_container: color(s.primary_container),
            on_primary_container: color(s.on_primary_container),
            secondary_container: color(s.secondary_container),
            on_secondary_container: color(s.on_secondary_container),
            text: color(s.on_surface),
            muted: color(s.on_surface_variant),
            outline: color(s.outline),
            outline_variant: color(s.outline_variant),
            error: color(s.error),
            on_error: color(s.on_error),
            success: status(52, 168, 83),
            warning: status(251, 188, 4),
        }
    }

    pub fn iced_theme(light: bool) -> Theme {
        fn build(light: bool) -> Theme {
            let m = Material::palette(light);
            Theme::custom(
                "iDRUG Material",
                iced::theme::Palette {
                    background: m.surface,
                    text: m.text,
                    primary: m.primary,
                    success: m.success,
                    warning: m.warning,
                    danger: m.error,
                },
            )
        }
        static LIGHT: LazyLock<Theme> = LazyLock::new(|| build(true));
        static DARK: LazyLock<Theme> = LazyLock::new(|| build(false));
        if light {
            LIGHT.clone()
        } else {
            DARK.clone()
        }
    }

    pub fn segment(&self, selected: bool, index: usize, count: usize, outer: f32) -> button::Style {
        let start = if index == 0 || selected {
            outer
        } else {
            shape::SMALL
        };
        let end = if index + 1 == count || selected {
            outer
        } else {
            shape::SMALL
        };
        button::Style {
            background: Some(
                if selected {
                    self.secondary_container
                } else {
                    self.surface_container_high
                }
                .into(),
            ),
            text_color: if selected {
                self.on_secondary_container
            } else {
                self.text
            },
            border: Border {
                radius: iced::border::Radius {
                    top_left: start,
                    bottom_left: start,
                    top_right: end,
                    bottom_right: end,
                },
                ..Default::default()
            },
            ..Default::default()
        }
    }

    pub fn panel(&self, color: Color, radius: f32) -> container::Style {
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

    pub fn edge(&self) -> Color {
        self.outline_variant.scale_alpha(0.54)
    }

    pub fn framed(&self, color: Color, radius: f32) -> container::Style {
        let mut style = self.panel(color, radius);
        style.border.width = 1.;
        style.border.color = self.edge();
        style
    }

    pub fn button(&self, filled: bool, selected: bool) -> button::Style {
        let (base, text_color) = if filled {
            (self.primary, self.on_primary)
        } else if selected {
            (self.secondary_container, self.on_secondary_container)
        } else {
            (self.surface_container_high, self.text)
        };
        button::Style {
            background: Some(base.into()),
            text_color,
            border: iced::border::rounded(shape::FULL)
                .width(1.)
                .color(if filled {
                    Color::TRANSPARENT
                } else {
                    self.edge()
                }),
            ..Default::default()
        }
    }

    pub fn text_button(&self) -> button::Style {
        button::Style {
            text_color: self.muted,
            border: iced::border::rounded(shape::FULL),
            ..Default::default()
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

/// Angular frequencies of critically damped responses. Each value controls
/// the time to travel 90% of the distance, independent of display frequency.
#[derive(Clone, Copy)]
pub struct Response {
    omega: f32,
    epsilon: f32,
}
impl Response {
    const fn millis_to_90_percent(ms: f32) -> Self {
        Self {
            omega: 3889.72 / ms,
            epsilon: 0.5 / 255.,
        }
    }
}
pub const SELECTION: Response = Response::millis_to_90_percent(172.);
// Radii use logical pixels, unlike the unit intervals of colors and weights.
pub const CORNER: Response = Response {
    epsilon: 0.08,
    ..SELECTION
};
pub const FILL: Response = Response::millis_to_90_percent(145.);
pub const HOVER_EFFECT: Response = Response::millis_to_90_percent(115.);
pub const PRESS: Response = Response::millis_to_90_percent(80.);

#[derive(Clone, Copy)]
pub struct Spring {
    pub value: f32,
    target: f32,
    velocity: f32,
}
impl Spring {
    pub fn new(value: f32) -> Self {
        Self {
            value,
            target: value,
            velocity: 0.,
        }
    }

    /// Sample at frame time. Changing direction preserves position and
    /// velocity. A long idle interval must never consume the next transition.
    pub fn advance(&mut self, target: f32, dt: f32, response: Response) -> bool {
        if self.value != self.target || self.velocity != 0. {
            let omega = response.omega;
            let x = self.value - self.target;
            let slope = self.velocity + omega * x;
            let decay = (-omega * dt).exp();
            self.value = self.target + decay * (x + slope * dt);
            self.velocity = decay * (self.velocity - omega * slope * dt);
            // Do not spend frames on invisible subpixel tails.
            if (self.value - self.target).abs() <= response.epsilon
                && self.velocity.abs() <= omega * response.epsilon
            {
                *self = Self::new(self.target);
            }
        }
        self.target = target;
        self.value != target || self.velocity != 0.
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn corner_matches_selection_curve_and_finishes_at_subpixel_precision() {
        for (start, end) in [(26., 44.), (44., 26.)] {
            let mut radius = Spring::new(start);
            assert!(radius.advance(end, 0., CORNER));
            assert!(radius.advance(end, 0.172, CORNER));
            assert!(((radius.value - start) / (end - start) - 0.9).abs() < 0.001);
            assert!(!radius.advance(end, 0.19, CORNER));
            assert_eq!(radius.value, end);
        }
    }

    #[test]
    fn springs_retarget_continuously_and_stop_requesting_frames() {
        for preset in [SELECTION, FILL, HOVER_EFFECT, PRESS] {
            let mut s = Spring::new(0.);
            s.advance(1., 30., preset);
            assert_eq!(s.value, 0.);
            s.advance(1., 0.06, preset);
            let before = (s.value, s.velocity);
            s.advance(0., 0., preset);
            assert_eq!((s.value, s.velocity), before);
            for _ in 0..160 {
                s.advance(0., 1. / 120., preset);
            }
            assert!(!s.advance(0., 1. / 120., preset));
        }
    }

    #[test]
    fn switch_and_button_motion_remains_bounded_across_stalls_and_reversals() {
        for preset in [SELECTION, FILL, HOVER_EFFECT, PRESS] {
            for hz in [30, 60, 90, 120, 144, 240] {
                let mut s = Spring::new(0.);
                s.advance(1., 600., preset);
                assert_eq!(s.value, 0.);
                for i in 0..hz {
                    let target = if i < hz / 9 || i >= hz / 4 { 1. } else { 0. };
                    s.advance(target, 1. / hz as f32, preset);
                    assert!((0. ..=1.).contains(&s.value));
                }
                assert_eq!(s.value, 1.);
                assert!(!s.advance(1., 0.5, preset));
            }
        }
    }

    #[test]
    fn springs_are_independent_of_refresh_rate() {
        for preset in [SELECTION, FILL, HOVER_EFFECT, PRESS] {
            let sample = |hz: i32| {
                let mut s = Spring::new(0.);
                s.advance(1., 0., preset);
                for _ in 0..hz / 4 {
                    s.advance(1., 1. / hz as f32, preset);
                }
                s.value
            };
            assert!((sample(60) - sample(120)).abs() < 0.00001);
        }
    }
}
