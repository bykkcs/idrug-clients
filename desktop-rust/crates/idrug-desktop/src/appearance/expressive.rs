//! Material 3 Expressive motion from the legacy client, retained in widget state.
//! Local redraws stop when settled; no application messages or network timers.
use super::*;
use iced::advanced::Renderer as _;
use iced::advanced::{
    layout, mouse, overlay, renderer,
    widget::{self, operation::Focusable, tree, Tree},
    Clipboard, Layout, Shell, Widget,
};
use iced::{Background, Event, Length, Point, Rectangle, Shadow, Transformation, Vector};
use std::time::{Duration, Instant};
#[derive(Clone, Copy)]
pub(super) enum Kind {
    Plain,
    Rounded,
    Power { checked: bool },
    Nav { active: bool, palette: Material },
    Switch { checked: bool, palette: Material },
}
impl Kind {
    fn selection(self) -> f32 {
        match self {
            Self::Nav { active, .. } => u8::from(active) as f32,
            Self::Switch { checked, .. } => u8::from(checked) as f32,
            _ => 0.,
        }
    }
    fn radius(self, fallback: f32, pressed: bool) -> f32 {
        match self {
            Self::Power { checked } => {
                if pressed {
                    22.
                } else if checked {
                    52.
                } else {
                    32.
                }
            }
            _ => fallback,
        }
    }
    fn scale(self, pressed: bool) -> f32 {
        if !pressed {
            1.
        } else {
            match self {
                Self::Power { .. } => 0.94,
                Self::Rounded => 0.98,
                _ => 1.,
            }
        }
    }
    fn ripple(self) -> bool {
        matches!(self, Self::Power { .. } | Self::Rounded)
    }
}
#[derive(Clone, Copy)]
struct Spring {
    value: f32,
    velocity: f32,
}
impl Spring {
    fn new(value: f32) -> Self {
        Self {
            value,
            velocity: 0.,
        }
    }
    fn step(&mut self, target: f32, dt: f32) {
        if dt > 0.25 {
            self.value = target;
            self.velocity = 0.;
            return;
        }
        let omega = 800f32.sqrt();
        let damping = 0.6;
        let wd = omega * (1f32 - damping * damping).sqrt();
        let decay = (-damping * omega * dt).exp();
        let x = self.value - target;
        let b = (self.velocity + damping * omega * x) / wd;
        self.value = target + decay * (x * (wd * dt).cos() + b * (wd * dt).sin());
        self.velocity = decay
            * ((-damping * omega * x + wd * b) * (wd * dt).cos()
                + (-damping * omega * b - wd * x) * (wd * dt).sin());
        if (self.value - target).abs() < 0.001 && self.velocity.abs() < 0.01 {
            self.value = target;
            self.velocity = 0.;
        }
    }
    fn moving(self, target: f32) -> bool {
        (self.value - target).abs() > 0.001 || self.velocity.abs() > 0.01
    }
}
struct Ripple {
    start: Instant,
    #[allow(dead_code)]
    point: Point,
}
struct State {
    pressed: bool,
    keyboard_pressed: bool,
    hovered: bool,
    focused: bool,
    keyboard_focus: bool,
    scale: Spring,
    radius: Spring,
    selection: Spring,
    last: Instant,
    ripple: Option<Ripple>,
    background: Color,
    from: Color,
    to: Color,
    color_since: Instant,
    scale_target: f32,
    radius_target: f32,
    selection_target: f32,
}
impl Focusable for State {
    fn is_focused(&self) -> bool {
        self.focused
    }
    fn focus(&mut self) {
        self.focused = true;
    }
    fn unfocus(&mut self) {
        self.focused = false;
        self.keyboard_pressed = false;
    }
}
struct Control<'a> {
    content: Element<'a, Message>,
    action: Option<Message>,
    styles: [button::Style; 4],
    kind: Kind,
}
fn index(status: button::Status) -> usize {
    match status {
        button::Status::Active => 0,
        button::Status::Hovered => 1,
        button::Status::Pressed => 2,
        button::Status::Disabled => 3,
    }
}
fn background(style: button::Style) -> Color {
    match style.background {
        Some(Background::Color(color)) => color,
        _ => Color::TRANSPARENT,
    }
}
pub(super) fn control<'a>(
    control: button::Button<'a, Message>,
    action: Option<Message>,
    style: impl Fn(button::Status) -> button::Style,
    kind: Kind,
) -> Element<'a, Message> {
    let styles = [
        style(button::Status::Active),
        style(button::Status::Hovered),
        style(button::Status::Pressed),
        style(button::Status::Disabled),
    ];
    let content = control
        .on_press_maybe(action.clone())
        .style(move |_, status| {
            let mut s = styles[index(status)];
            s.background = None;
            s.border.width = 0.;
            s.shadow = Shadow::default();
            if status == button::Status::Disabled {
                s.text_color.a *= 0.45;
            }
            s
        })
        .into();
    Element::new(Control {
        content,
        action,
        styles,
        kind,
    })
}
fn blend(a: Color, b: Color, t: f32) -> Color {
    crate::material::mix(a, b, t.clamp(0., 1.))
}
fn ease(x: f32) -> f32 {
    let (mut lo, mut hi) = (0., 1.);
    for _ in 0..12 {
        let t = (lo + hi) * 0.5;
        let at = 3. * (1. - t) * (1. - t) * t * 0.2 + t * t * t;
        if at < x {
            lo = t
        } else {
            hi = t
        }
    }
    let t = (lo + hi) * 0.5;
    3. * (1. - t) * t * t + t * t * t
}
impl Widget<Message, Theme, iced::Renderer> for Control<'_> {
    fn tag(&self) -> tree::Tag {
        tree::Tag::of::<State>()
    }
    fn state(&self) -> tree::State {
        let radius = self
            .kind
            .radius(self.styles[0].border.radius.top_left, false);
        let color = background(self.styles[0]);
        tree::State::new(State {
            pressed: false,
            keyboard_pressed: false,
            hovered: false,
            focused: false,
            keyboard_focus: true,
            scale: Spring::new(1.),
            radius: Spring::new(radius),
            selection: Spring::new(self.kind.selection()),
            last: Instant::now(),
            ripple: None,
            background: color,
            from: color,
            to: color,
            color_since: Instant::now(),
            scale_target: 1.,
            radius_target: radius,
            selection_target: self.kind.selection(),
        })
    }
    fn children(&self) -> Vec<Tree> {
        vec![Tree::new(self.content.as_widget())]
    }
    fn diff(&self, tree: &mut Tree) {
        tree.children[0].diff(self.content.as_widget());
    }
    fn size(&self) -> Size<Length> {
        self.content.as_widget().size()
    }
    fn size_hint(&self) -> Size<Length> {
        self.content.as_widget().size_hint()
    }
    fn layout(
        &mut self,
        tree: &mut Tree,
        r: &iced::Renderer,
        limits: &layout::Limits,
    ) -> layout::Node {
        self.content
            .as_widget_mut()
            .layout(&mut tree.children[0], r, limits)
    }
    fn update(
        &mut self,
        tree: &mut Tree,
        event: &Event,
        layout: Layout<'_>,
        cursor: mouse::Cursor,
        r: &iced::Renderer,
        clipboard: &mut dyn Clipboard,
        shell: &mut Shell<'_, Message>,
        viewport: &Rectangle,
    ) {
        let bounds = layout.bounds();
        let enabled = self.action.is_some();
        let state = tree.state.downcast_mut::<State>();
        let now = Instant::now();
        let over = cursor.is_over(bounds);
        match event {
            Event::Mouse(mouse::Event::ButtonPressed(mouse::Button::Left))
            | Event::Touch(iced::touch::Event::FingerPressed { .. }) => {
                if enabled && over && !shell.is_event_captured() {
                    state.pressed = true;
                    state.focused = true;
                    state.keyboard_focus = false;
                    if self.kind.ripple() {
                        state.ripple = Some(Ripple {
                            start: now,
                            point: cursor
                                .position_in(bounds)
                                .unwrap_or(Point::new(bounds.width / 2., bounds.height / 2.)),
                        });
                    }
                    shell.request_redraw();
                } else if !over {
                    state.focused = false;
                }
            }
            Event::Mouse(mouse::Event::ButtonReleased(mouse::Button::Left))
            | Event::Touch(iced::touch::Event::FingerLifted { .. }) => {
                state.pressed = false;
                shell.request_redraw();
            }
            Event::Mouse(mouse::Event::CursorLeft)
            | Event::Touch(iced::touch::Event::FingerLost { .. })
            | Event::Window(window::Event::Unfocused) => {
                state.pressed = false;
                state.keyboard_pressed = false;
                state.ripple = None;
                shell.request_redraw();
            }
            Event::Keyboard(iced::keyboard::Event::KeyPressed { key, repeat, .. }) => {
                state.keyboard_focus = true;
                if state.focused
                    && enabled
                    && !shell.is_event_captured()
                    && matches!(
                        key,
                        iced::keyboard::Key::Named(
                            iced::keyboard::key::Named::Enter | iced::keyboard::key::Named::Space
                        )
                    )
                {
                    if !repeat {
                        state.keyboard_pressed = true;
                        state.pressed = true;
                        if self.kind.ripple() {
                            state.ripple = Some(Ripple {
                                start: now,
                                point: Point::new(bounds.width / 2., bounds.height / 2.),
                            });
                        }
                    }
                    shell.capture_event();
                    shell.request_redraw();
                }
            }
            Event::Keyboard(iced::keyboard::Event::KeyReleased { key, .. }) => {
                if state.keyboard_pressed
                    && matches!(
                        key,
                        iced::keyboard::Key::Named(
                            iced::keyboard::key::Named::Enter | iced::keyboard::key::Named::Space
                        )
                    )
                {
                    state.keyboard_pressed = false;
                    state.pressed = false;
                    if state.focused {
                        if let Some(action) = &self.action {
                            shell.publish(action.clone());
                        }
                    }
                    shell.capture_event();
                    shell.request_redraw();
                }
            }
            _ => {}
        }
        if !enabled {
            state.pressed = false;
            state.keyboard_pressed = false;
            state.ripple = None;
            state.focused = false;
        }
        if state.hovered != over {
            state.hovered = over;
            if !over && state.pressed && !state.keyboard_pressed {
                state.pressed = false;
                state.ripple = None;
            }
            shell.request_redraw();
        }
        let status = if !enabled {
            button::Status::Disabled
        } else if state.pressed {
            button::Status::Pressed
        } else if over {
            button::Status::Hovered
        } else {
            button::Status::Active
        };
        let style = self.styles[index(status)];
        let target = background(style);
        if state.to != target {
            state.from = state.background;
            state.to = target;
            state.color_since = now;
            shell.request_redraw();
        }
        let targets = (
            self.kind.scale(state.pressed),
            self.kind
                .radius(style.border.radius.top_left, state.pressed),
            self.kind.selection(),
        );
        if targets
            != (
                state.scale_target,
                state.radius_target,
                state.selection_target,
            )
        {
            state.last = now;
            state.scale_target = targets.0;
            state.radius_target = targets.1;
            state.selection_target = targets.2;
        }
        let dt = now.duration_since(state.last).as_secs_f32().min(0.05);
        state.last = now;
        state.scale.step(self.kind.scale(state.pressed), dt);
        state.radius.step(
            self.kind
                .radius(style.border.radius.top_left, state.pressed),
            dt,
        );
        state.selection.step(self.kind.selection(), dt);
        state.background = blend(
            state.from,
            state.to,
            ease((now.duration_since(state.color_since).as_secs_f32() / 0.18).min(1.)),
        );
        if state
            .ripple
            .as_ref()
            .is_some_and(|v| now.duration_since(v.start) > Duration::from_millis(450))
        {
            state.ripple = None;
        }
        if state.scale.moving(self.kind.scale(state.pressed))
            || state.radius.moving(
                self.kind
                    .radius(style.border.radius.top_left, state.pressed),
            )
            || state.selection.moving(self.kind.selection())
            || state.ripple.is_some()
            || now.duration_since(state.color_since) < Duration::from_millis(180)
        {
            shell.request_redraw();
        }
        self.content.as_widget_mut().update(
            &mut tree.children[0],
            event,
            layout,
            cursor,
            r,
            clipboard,
            shell,
            viewport,
        );
    }
    fn draw(
        &self,
        tree: &Tree,
        r: &mut iced::Renderer,
        theme: &Theme,
        defaults: &renderer::Style,
        layout: Layout<'_>,
        cursor: mouse::Cursor,
        viewport: &Rectangle,
    ) {
        let state = tree.state.downcast_ref::<State>();
        let bounds = layout.bounds();
        if !bounds.intersects(viewport) {
            return;
        }
        let status = if self.action.is_none() {
            button::Status::Disabled
        } else if state.pressed {
            button::Status::Pressed
        } else if state.hovered {
            button::Status::Hovered
        } else {
            button::Status::Active
        };
        let mut style = self.styles[index(status)];
        if matches!(self.kind, Kind::Power { .. }) {
            style.border.radius = state.radius.value.max(0.).into();
        }
        let center = bounds.center();
        let scale = state.scale.value;
        let transform = Transformation::translate(center.x, center.y)
            * Transformation::scale(scale)
            * Transformation::translate(-center.x, -center.y);
        r.with_transformation(transform, |r| {
            match self.kind {
                Kind::Nav { palette, .. } => {
                    let mark = Rectangle {
                        x: bounds.center_x() - 30.,
                        y: bounds.y + 4.,
                        width: 60.,
                        height: 34.,
                    };
                    if state.hovered {
                        r.fill_quad(
                            renderer::Quad {
                                bounds: mark,
                                border: iced::border::rounded(40.),
                                ..Default::default()
                            },
                            palette.high,
                        );
                    }
                    let progress = state.selection.value.clamp(0., 1.1);
                    let width = 60. * (0.45 + 0.55 * progress);
                    r.fill_quad(
                        renderer::Quad {
                            bounds: Rectangle {
                                x: mark.center_x() - width / 2.,
                                width,
                                ..mark
                            },
                            border: iced::border::rounded(40.),
                            ..Default::default()
                        },
                        Color {
                            a: progress.min(1.),
                            ..palette.secondary
                        },
                    );
                }
                Kind::Switch { checked, palette } => {
                    let t = state.selection.value.clamp(0., 1.);
                    let track = Rectangle {
                        x: bounds.x,
                        y: bounds.center_y() - 16.,
                        width: 52.,
                        height: 32.,
                    };
                    r.fill_quad(
                        renderer::Quad {
                            bounds: track,
                            border: Border {
                                color: blend(palette.outline, palette.primary, t),
                                width: 2.,
                                radius: 32.0.into(),
                            },
                            ..Default::default()
                        },
                        blend(palette.highest, palette.primary, t),
                    );
                    let size = 16. + 8. * t;
                    let c = Point::new(
                        bounds.x + 16. + 20. * state.selection.value,
                        bounds.center_y(),
                    );
                    r.fill_quad(
                        renderer::Quad {
                            bounds: Rectangle {
                                x: c.x - size / 2.,
                                y: c.y - size / 2.,
                                width: size,
                                height: size,
                            },
                            border: iced::border::rounded(24.),
                            ..Default::default()
                        },
                        blend(palette.outline, palette.on_primary, t),
                    );
                    let _ = checked;
                }
                _ => {
                    if style.background.is_some() || style.border.width > 0. {
                        let mut color = state.background;
                        if self.action.is_none() {
                            color.a *= 0.45;
                        }
                        r.fill_quad(
                            renderer::Quad {
                                bounds,
                                border: style.border,
                                shadow: style.shadow,
                                snap: true,
                            },
                            color,
                        );
                    }
                }
            }
            self.content.as_widget().draw(
                &tree.children[0],
                r,
                theme,
                defaults,
                layout,
                cursor,
                viewport,
            );
            if let Some(ripple) = &state.ripple {
                let progress = (ripple.start.elapsed().as_secs_f32() / 0.45).clamp(0., 1.);
                let alpha = if progress < 0.4 {
                    0.14 * (progress / 0.4)
                } else {
                    0.14 * (1. - (progress - 0.4) / 0.6)
                };
                let color = style.text_color;
                r.fill_quad(
                    renderer::Quad {
                        bounds,
                        border: style.border,
                        shadow: Shadow::default(),
                        snap: true,
                    },
                    Color { a: alpha, ..color },
                );
            }
            if state.focused && state.keyboard_focus {
                let color = theme.palette().primary;
                r.fill_quad(
                    renderer::Quad {
                        bounds: Rectangle {
                            x: bounds.x - 3.,
                            y: bounds.y - 3.,
                            width: bounds.width + 6.,
                            height: bounds.height + 6.,
                        },
                        border: Border {
                            radius: style.border.radius,
                            width: 3.,
                            color,
                        },
                        ..Default::default()
                    },
                    Color::TRANSPARENT,
                );
            }
        });
    }
    fn mouse_interaction(
        &self,
        tree: &Tree,
        layout: Layout<'_>,
        cursor: mouse::Cursor,
        viewport: &Rectangle,
        r: &iced::Renderer,
    ) -> mouse::Interaction {
        self.content
            .as_widget()
            .mouse_interaction(&tree.children[0], layout, cursor, viewport, r)
    }
    fn operate(
        &mut self,
        tree: &mut Tree,
        layout: Layout<'_>,
        r: &iced::Renderer,
        operation: &mut dyn widget::Operation,
    ) {
        if self.action.is_some() {
            operation.focusable(None, layout.bounds(), tree.state.downcast_mut::<State>());
        }
        self.content
            .as_widget_mut()
            .operate(&mut tree.children[0], layout, r, operation)
    }
    fn overlay<'a>(
        &'a mut self,
        tree: &'a mut Tree,
        layout: Layout<'a>,
        r: &iced::Renderer,
        viewport: &Rectangle,
        offset: Vector,
    ) -> Option<overlay::Element<'a, Message, Theme, iced::Renderer>> {
        self.content
            .as_widget_mut()
            .overlay(&mut tree.children[0], layout, r, viewport, offset)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn spring_settles_and_reverses_without_a_jump() {
        let mut s = Spring::new(1.);
        for _ in 0..4 {
            s.step(0.94, 1. / 60.);
        }
        let pressed = s.value;
        s.step(1., 1. / 60.);
        assert!((s.value - pressed).abs() < 0.02);
        for _ in 0..90 {
            s.step(1., 1. / 60.);
        }
        assert!(!s.moving(1.));
    }
    #[test]
    fn motion_settles_after_a_hidden_window_gap() {
        let mut s = Spring::new(0.);
        s.step(1., 2.);
        assert!(!s.moving(1.));
    }
}
