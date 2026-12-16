//! Fixed hit targets, frame-driven interaction and selection in widget state.
//! Local redraws stop when settled; no application messages or network timers.
use super::*;
use crate::theme::{self, Spring, FILL, HOVER_EFFECT, PRESS, SELECTION};
use iced::advanced::Renderer as _;
use iced::advanced::{
    layout, mouse, overlay, renderer,
    widget::{self, operation::Focusable, tree, Tree},
    Clipboard, Layout, Shell, Widget,
};
use iced::{Background, Event, Length, Point, Rectangle, Vector};
use std::time::Instant;
#[derive(Clone, Copy)]
pub(super) enum Kind {
    Plain,
    Rounded,
    Segment,
    Disclosure {
        expanded: bool,
    },
    Card {
        selected: bool,
        palette: &'static Material,
    },
    Power {
        checked: bool,
    },
    Nav {
        active: bool,
        palette: &'static Material,
    },
    Switch {
        checked: bool,
        palette: &'static Material,
    },
}
impl Kind {
    fn selection(self) -> f32 {
        match self {
            Self::Nav { active, .. }
            | Self::Card {
                selected: active, ..
            } => f32::from(active),
            Self::Power { checked } | Self::Switch { checked, .. } => f32::from(checked),
            Self::Disclosure { expanded } => f32::from(expanded),
            _ => 0.,
        }
    }
}
struct State {
    pressed: bool,
    keyboard_pressed: bool,
    hovered: bool,
    focused: bool,
    keyboard_focus: bool,
    corners: Option<[Spring; 4]>,
    press: Spring,
    pressed_at: Option<Instant>,
    kind: std::mem::Discriminant<Kind>,
    entry: Option<String>,
    selection: Spring,
    layer: Spring,
    fill: [Spring; 4],
    last: Instant,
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
        if self.keyboard_pressed {
            self.pressed = false;
        }
        self.keyboard_pressed = false;
    }
}
struct Control<'a> {
    content: Element<'a, Message>,
    action: Option<Message>,
    style: button::Style,
    kind: Kind,
}
impl Control<'_> {
    fn entry(&self) -> Option<&str> {
        match &self.action {
            Some(Message::Select(id) | Message::CardMenu(id)) => Some(id),
            _ => None,
        }
    }
}

fn channels(c: Color) -> [f32; 4] {
    [c.r, c.g, c.b, c.a]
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
    style: button::Style,
    kind: Kind,
) -> Element<'a, Message> {
    // The outer widget paints the entire surface. The inner button only
    // needs a text color, not a second background, border and shadow.
    let text_color = style.text_color;
    let content = control
        .on_press_maybe(action.clone())
        .style(move |_, status| button::Style {
            text_color: if status == button::Status::Disabled {
                text_color.scale_alpha(0.45)
            } else {
                text_color
            },
            ..Default::default()
        })
        .into();
    Element::new(Control {
        content,
        action,
        style,
        kind,
    })
}
fn blend(a: Color, b: Color, t: f32) -> Color {
    crate::theme::mix(a, b, t.clamp(0., 1.))
}
impl Widget<Message, Theme, iced::Renderer> for Control<'_> {
    fn tag(&self) -> tree::Tag {
        tree::Tag::of::<State>()
    }
    fn state(&self) -> tree::State {
        tree::State::new(State {
            pressed: false,
            keyboard_pressed: false,
            hovered: false,
            focused: false,
            keyboard_focus: true,
            corners: None,
            press: Spring::new(0.),
            pressed_at: None,
            kind: std::mem::discriminant(&self.kind),
            entry: self.entry().map(str::to_owned),
            selection: Spring::new(self.kind.selection()),
            layer: Spring::new(0.),
            fill: channels(background(self.style)).map(Spring::new),
            last: Instant::now(),
        })
    }
    fn children(&self) -> Vec<Tree> {
        vec![Tree::new(self.content.as_widget())]
    }
    fn diff(&self, tree: &mut Tree) {
        let state = tree.state.downcast_ref::<State>();
        if state.kind != std::mem::discriminant(&self.kind)
            || state.entry.as_deref() != self.entry()
        {
            // A reordered subscription can place a different card under the
            // pointer while pressed. Never hand a pending click to that card.
            tree.state = self.state();
            tree.children = self.children();
        } else {
            tree.children[0].diff(self.content.as_widget());
        }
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
        let over = cursor.is_over(bounds) && cursor.is_over(*viewport);
        match event {
            Event::Mouse(mouse::Event::ButtonPressed(mouse::Button::Left))
            | Event::Touch(iced::touch::Event::FingerPressed { .. }) => {
                if enabled && over && !shell.is_event_captured() {
                    state.pressed = true;
                    state.pressed_at = Some(Instant::now());
                    state.focused = true;
                    state.keyboard_focus = false;
                    shell.request_redraw();
                } else if !over {
                    state.focused = false;
                }
            }
            Event::Mouse(mouse::Event::ButtonReleased(mouse::Button::Left))
            | Event::Touch(iced::touch::Event::FingerLifted { .. }) => {
                if state.pressed {
                    state.pressed = false;
                    shell.request_redraw();
                }
            }
            Event::Mouse(mouse::Event::CursorLeft)
            | Event::Touch(iced::touch::Event::FingerLost { .. })
            | Event::Window(window::Event::Unfocused) => {
                state.pressed = false;
                state.keyboard_pressed = false;
                state.pressed_at = None;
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
                        state.pressed_at = Some(Instant::now());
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
            state.pressed_at = None;
            state.focused = false;
        }
        if state.hovered != over {
            state.hovered = over;
            if !over && state.pressed && !state.keyboard_pressed {
                state.pressed = false;
            }
            shell.request_redraw();
        }
        if let Event::Window(window::Event::RedrawRequested(now)) = event {
            let dt = now.saturating_duration_since(state.last).as_secs_f32();
            state.last = *now;
            // Keep the visual contact visible for a quick click without
            // delaying the action or changing the clickable rectangle.
            let contact = state.pressed_at.is_some_and(|start| {
                now.saturating_duration_since(start) < Duration::from_millis(64)
            });
            if !contact {
                state.pressed_at = None;
            }
            let pressed = state.pressed || contact;
            let layer = if !enabled {
                0.
            } else if pressed {
                theme::PRESSED
            } else if state.focused && state.keyboard_focus {
                theme::FOCUS
            } else if over {
                theme::HOVER
            } else {
                0.
            };
            let mut moving = state.layer.advance(layer, dt, HOVER_EFFECT);
            let mut radius = self.style.border.radius;
            if let Kind::Power { checked } = self.kind {
                radius = (if checked { 44. } else { shape::PANEL }).into();
            }
            let rest = [
                radius.top_left,
                radius.top_right,
                radius.bottom_right,
                radius.bottom_left,
            ]
            .map(|r| r.min(bounds.height.min(bounds.width) * 0.5));
            let corners = state.corners.get_or_insert_with(|| rest.map(Spring::new));
            for (corner, normal) in corners.iter_mut().zip(rest) {
                moving |= corner.advance(normal, dt, theme::CORNER);
            }
            moving |= state
                .selection
                .advance(self.kind.selection(), dt, SELECTION);
            moving |= state.press.advance(
                f32::from(pressed),
                dt,
                if pressed { PRESS } else { SELECTION },
            );
            for (channel, target) in state.fill.iter_mut().zip(channels(background(self.style))) {
                moving |= channel.advance(target, dt, FILL);
            }
            if (moving || contact) && bounds.intersects(viewport) {
                frame::next(shell, *now);
            }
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
        let mut style = self.style;
        let press = state.press.value.clamp(0., 1.);
        let selected = state.selection.value.clamp(0., 1.);
        let inset = match self.kind {
            Kind::Power { .. } => 2.5,
            Kind::Card { .. } => 1.,
            Kind::Nav { .. } | Kind::Switch { .. } => 0.,
            _ => 1.25,
        } * press;
        let original = bounds;
        let bounds = Rectangle {
            x: bounds.x + inset,
            y: bounds.y + inset,
            width: (bounds.width - 2. * inset).max(0.),
            height: (bounds.height - 2. * inset).max(0.),
        };
        if let Some(corners) = state.corners {
            let [top_left, top_right, bottom_right, bottom_left] = corners.map(|s| {
                (s.value * (1. - 0.20 * press)).clamp(0., bounds.height.min(bounds.width) * 0.5)
            });
            style.border.radius = iced::border::Radius {
                top_left,
                top_right,
                bottom_right,
                bottom_left,
            };
        }
        if let Kind::Card { palette, .. } = self.kind {
            let hover = (state.layer.value / theme::HOVER).clamp(0., 1.);
            let idle = blend(palette.edge(), palette.outline, hover * 0.75);
            style.border.color = blend(idle, palette.primary, selected);
            style.border.width = 1. + 0.5 * selected;
        }
        match self.kind {
            Kind::Nav { palette, .. } => {
                let mark = Rectangle {
                    x: bounds.center_x() - 30.,
                    y: bounds.y + 4.,
                    width: 60.,
                    height: 34.,
                };
                let progress = selected;
                let width = 60. * (0.65 + 0.35 * progress) - 3. * press;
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
                        ..palette.secondary_container
                    },
                );
            }
            Kind::Switch { palette, .. } => {
                let t = selected;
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
                    blend(palette.surface_container_highest, palette.primary, t),
                );
                let size = 16. + 8. * t + 2. * press;
                let c = Point::new(bounds.x + 16. + 20. * t, bounds.center_y());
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
            }
            _ => {
                if style.background.is_some() || style.border.width > 0. {
                    let [red, g, b, a] = state.fill.map(|s| s.value.clamp(0., 1.));
                    let mut color = Color { r: red, g, b, a };
                    if self.action.is_none() {
                        color.a *= 0.45;
                    }
                    r.fill_quad(
                        renderer::Quad {
                            bounds,
                            border: style.border,
                            shadow: style.shadow,
                            snap: false,
                        },
                        color,
                    );
                }
            }
        }
        if state.layer.value > 0. {
            let (layer_bounds, radius) = match self.kind {
                Kind::Nav { .. } => (
                    Rectangle {
                        x: bounds.center_x() - 30.,
                        y: bounds.y + 4.,
                        width: 60.,
                        height: 34.,
                    },
                    17.0.into(),
                ),
                Kind::Switch { .. } => (
                    Rectangle {
                        x: bounds.x,
                        y: bounds.center_y() - 16.,
                        width: 52.,
                        height: 32.,
                    },
                    16.0.into(),
                ),
                _ => (bounds, style.border.radius),
            };
            r.fill_quad(
                renderer::Quad {
                    bounds: layer_bounds,
                    border: Border {
                        radius,
                        ..Default::default()
                    },
                    ..Default::default()
                },
                Color {
                    a: state.layer.value,
                    ..style.text_color
                },
            );
        }
        if matches!(self.kind, Kind::Disclosure { .. }) {
            use iced::advanced::svg::{Renderer as _, Svg};
            let icon = Rectangle {
                x: original.x + original.width - 22.,
                y: original.center_y() - 8.,
                width: 16.,
                height: 16.,
            };
            if let Some(clip) = icon.intersection(viewport) {
                r.draw_svg(
                    Svg {
                        handle: icons::handle("down", 1.8),
                        color: Some(style.text_color),
                        rotation: iced::Radians(std::f32::consts::PI * selected),
                        opacity: 1.,
                    },
                    icon,
                    clip,
                );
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
        if state.focused && state.keyboard_focus {
            let bounds = original;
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
    fn pressing_a_card_never_selects_the_entry_reordered_into_its_place() {
        let palette = Material::palette(false);
        let card = |id: &str| {
            control(
                button(space()),
                Some(Message::Select(id.into())),
                palette.button(false, false),
                Kind::Card {
                    selected: false,
                    palette,
                },
            )
        };
        let mut tree = Tree::new(card("fi").as_widget());
        tree.state.downcast_mut::<State>().pressed = true;
        tree.diff(card("fi").as_widget());
        assert!(tree.state.downcast_ref::<State>().pressed);
        tree.diff(card("auto").as_widget());
        let next = tree.state.downcast_ref::<State>();
        assert!(!next.pressed && !next.keyboard_pressed);
        assert_eq!(next.entry.as_deref(), Some("auto"));
    }
}
