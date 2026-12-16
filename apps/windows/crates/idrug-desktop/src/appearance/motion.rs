//! Transitions are local to the widget tree. Input changes the destination;
//! only redraws advance time and only completion sends a message to the app.
use super::*;
use iced::advanced::Renderer as _;
use iced::advanced::{
    layout, mouse, overlay, renderer,
    widget::{self, Tree},
    Clipboard, Layout, Shell, Widget,
};
use iced::{Event, Length, Rectangle, Vector};
use std::time::Instant;

#[derive(Clone, Copy, PartialEq, Eq)]
enum Layer {
    Body,
    Panel,
    Page(Page),
    Dialog,
    Notice(Instant),
    Details,
}

impl Layer {
    fn duration_ms(self, entering: bool) -> f32 {
        match (self, entering) {
            (Self::Page(_), true) => 245.,
            (Self::Page(_), false) => 110.,
            (Self::Dialog, true) => 255.,
            (Self::Dialog, false) => 175.,
            (Self::Notice(_), true) => 240.,
            (Self::Notice(_), false) => 165.,
            (Self::Details, true) => 260.,
            (Self::Details, false) => 205.,
            (Self::Panel, _) => 250.,
            (Self::Body, _) => 0.,
        }
    }

    fn offset(self, progress: f32) -> Vector {
        let travel = match self {
            Self::Details => return Vector::new(8. * (1. - progress).powi(3), 0.),
            Self::Dialog => 16.,
            Self::Notice(_) => 18.,
            // Same path in either direction, including a cancelled transition.
            Self::Page(_) => 8.,
            _ => 0.,
        };
        Vector::new(0., travel * (1. - progress).powi(3))
    }
}

fn smooth(t: f32) -> f32 {
    let t = t.clamp(0., 1.);
    t * t * (3. - 2. * t)
}

struct State {
    layer: Layer,
    progress: f32,
    last: Option<Instant>,
    completed: bool,
}

impl State {
    fn new(layer: Layer, progress: f32) -> Self {
        Self {
            layer,
            progress,
            last: None,
            completed: false,
        }
    }

    fn tick(&mut self, now: Instant, open: bool, animate: bool) -> bool {
        let target = f32::from(open);
        let duration = self.layer.duration_ms(open);
        if !animate || duration == 0. {
            self.progress = target;
        } else if let Some(last) = self.last {
            let advance = now.saturating_duration_since(last).as_secs_f32() * 1000. / duration;
            self.progress = if open {
                (self.progress + advance).min(1.)
            } else {
                (self.progress - advance).max(0.)
            };
        }
        let moving = self.progress != target;
        self.last = moving.then_some(now);
        if open {
            self.completed = false;
        }
        moving
    }
}

struct Surface<'a> {
    content: Element<'a, Message>,
    layer: Layer,
    open: bool,
    animate: bool,
    done: Option<Message>,
    color: Color,
}

pub(super) fn destination(
    content: Element<'_, Message>,
    page: Page,
    pending: Option<Page>,
    animate: bool,
    background: Color,
) -> Element<'_, Message> {
    Element::new(Surface {
        content,
        layer: Layer::Page(page),
        open: pending.is_none(),
        animate,
        done: pending.map(|_| Message::PageHidden(page)),
        color: background,
    })
}

pub(super) fn dialog(
    content: Element<'_, Message>,
    open: bool,
    animate: bool,
    color: Color,
) -> Element<'_, Message> {
    Element::new(Surface {
        content,
        layer: Layer::Dialog,
        open,
        animate,
        done: (!open).then_some(Message::ModalHidden),
        color,
    })
}

pub(super) fn notice(
    content: Element<'_, Message>,
    since: Instant,
    open: bool,
    animate: bool,
    color: Color,
) -> Element<'_, Message> {
    Element::new(Surface {
        content,
        layer: Layer::Notice(since),
        open,
        animate,
        done: (!open).then_some(Message::NoticeHidden(since)),
        color,
    })
}

pub(super) fn body(content: Element<'_, Message>, interactive: bool) -> Element<'_, Message> {
    Element::new(Surface {
        content,
        layer: Layer::Body,
        open: interactive,
        animate: false,
        done: None,
        color: Color::TRANSPARENT,
    })
}

pub(super) fn details(
    content: Element<'_, Message>,
    open: bool,
    animate: bool,
    color: Color,
) -> Element<'_, Message> {
    Element::new(Surface {
        content,
        layer: Layer::Details,
        open,
        animate,
        done: None,
        color,
    })
}

/// The background follows verified tunnel state. The controls and status
/// text remain live even when the highlight is off or fading.
pub(super) fn panel(
    content: Element<'_, Message>,
    connected: bool,
    animate: bool,
) -> Element<'_, Message> {
    Element::new(Surface {
        content,
        layer: Layer::Panel,
        open: connected,
        animate,
        done: None,
        color: Color::TRANSPARENT,
    })
}

impl Surface<'_> {
    fn visible(&self, state: &State) -> bool {
        matches!(self.layer, Layer::Body | Layer::Panel | Layer::Details) || state.progress > 0.
    }
    fn interactive(&self, state: &State) -> bool {
        self.layer == Layer::Panel
            || (self.open && (self.layer == Layer::Body || state.progress >= 0.25))
    }

    fn translation(&self, progress: f32, renderer: &iced::Renderer) -> Vector {
        // The CPU renderer can reuse stationary text across the fade instead
        // of rasterizing every glyph of a scrolling page at subpixel offsets.
        if matches!(self.layer, Layer::Page(_) | Layer::Dialog)
            && matches!(renderer, iced::Renderer::Secondary(_))
        {
            Vector::ZERO
        } else {
            self.layer.offset(progress)
        }
    }
}

impl Widget<Message, Theme, iced::Renderer> for Surface<'_> {
    fn tag(&self) -> widget::tree::Tag {
        widget::tree::Tag::of::<State>()
    }

    fn state(&self) -> widget::tree::State {
        let initial = match self.layer {
            Layer::Body | Layer::Page(_) => 1.,
            Layer::Details | Layer::Panel => f32::from(self.open),
            _ => f32::from(!self.animate),
        };
        widget::tree::State::new(State::new(self.layer, initial))
    }

    fn children(&self) -> Vec<Tree> {
        vec![Tree::new(self.content.as_widget())]
    }

    fn diff(&self, tree: &mut Tree) {
        let state = tree.state.downcast_mut::<State>();
        if state.layer != self.layer {
            // Keep the frame of the window, but not a previous page's scroll,
            // keyboard focus or partially pressed controls.
            *state = State::new(self.layer, f32::from(!self.animate));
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
        let state = tree.state.downcast_mut::<State>();
        if let Event::Window(window::Event::RedrawRequested(now)) = event {
            if state.tick(*now, self.open, self.animate) {
                frame::next(shell, *now);
            }
            if state.progress == 0. && !state.completed {
                if let Some(done) = &self.done {
                    state.completed = true;
                    shell.publish(done.clone());
                    return;
                }
            }
        }
        if !self.interactive(state) {
            return;
        }
        let offset = self.translation(state.progress, r);
        let cursor = cursor - offset;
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
        style: &renderer::Style,
        layout: Layout<'_>,
        cursor: mouse::Cursor,
        viewport: &Rectangle,
    ) {
        #[cfg(feature = "motion-lab")]
        if matches!(self.layer, Layer::Page(_)) {
            crate::motion_lab::frame();
        }
        let state = tree.state.downcast_ref::<State>();
        if !self.visible(state) {
            return;
        }
        let bounds = layout.bounds();
        let p = state.progress;
        let offset = self.translation(p, r);
        let cursor = if self.interactive(state) {
            cursor - offset
        } else {
            mouse::Cursor::Unavailable
        };
        let draw = |r: &mut iced::Renderer, clip: &Rectangle| {
            self.content
                .as_widget()
                .draw(&tree.children[0], r, theme, style, layout, cursor, clip);
        };
        if self.layer == Layer::Details {
            // Keep the footer's two small layers at the same indices even at
            // rest. Otherwise the software compositor diffs every following
            // location against its neighbour on the first and last frame.
            if let Some(clip) = bounds.intersection(viewport) {
                r.with_layer(clip, |r| {
                    if p > 0. {
                        r.with_translation(offset, |r| draw(r, &clip));
                    }
                });
                r.with_layer(clip, |r| {
                    if p > 0. && p < 1. {
                        r.fill_quad(
                            renderer::Quad {
                                bounds,
                                ..Default::default()
                            },
                            self.color.scale_alpha(1. - smooth(p)),
                        );
                    }
                });
            }
            return;
        }
        if self.layer == Layer::Panel {
            let m = Material::palette(theme.palette().background.r > 0.5);
            let fill = crate::theme::mix(m.surface_container, m.primary_container, smooth(p));
            r.fill_quad(
                renderer::Quad {
                    bounds,
                    border: m.framed(fill, shape::PANEL).border,
                    snap: false,
                    ..Default::default()
                },
                fill,
            );
            draw(r, viewport);
            return;
        }
        if self.layer == Layer::Dialog {
            // On the CPU compositing the whole window once per frame also
            // repaints every row behind the dialog. Keep the scrim stationary
            // there and animate only the actual dialog surface.
            let scrim = match r {
                iced::Renderer::Secondary(_) => 0.52,
                _ => 0.52 * smooth(p),
            };
            r.fill_quad(
                renderer::Quad {
                    bounds: *viewport,
                    ..Default::default()
                },
                Color::BLACK.scale_alpha(scrim),
            );
        }
        if self.layer == Layer::Body || p == 1. {
            draw(r, viewport);
            return;
        }
        // Render the surface first, followed by its content. A solid
        // rectangular mask would be visible around rounded corners.
        let (radius, shell_end) = match self.layer {
            Layer::Dialog => (shape::DIALOG, 0.25),
            Layer::Notice(_) => (shape::LARGE, 0.25),
            _ => (0., 0.),
        };
        let cover = renderer::Quad {
            bounds,
            border: iced::border::rounded(radius),
            snap: false,
            ..Default::default()
        };
        // Cover the complete path, keeping the clip stable at both ends.
        // A temporary viewport-sized layer invalidates the whole window.
        let travel = self.layer.offset(0.);
        let Some(clip) = bounds.union(&(bounds + travel)).intersection(viewport) else {
            return;
        };
        let alpha = if p < shell_end {
            smooth(p / shell_end)
        } else {
            // A stationary surface can keep the same layer order at rest
            // and during its fade. Inserting a temporary parent clip would
            // force the software renderer to invalidate every child layer.
            if offset == Vector::ZERO {
                draw(r, viewport);
            } else {
                r.with_layer(clip, |r| r.with_translation(offset, |r| draw(r, viewport)));
            }
            1. - smooth((p - shell_end) / (1. - shell_end))
        };
        // A separate top layer keeps the mask above text and nested clips
        // on both the GPU compositor and the software renderer.
        r.with_layer(clip, |r| {
            r.with_translation(offset, |r| {
                r.fill_quad(cover, self.color.scale_alpha(alpha))
            });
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
        let state = tree.state.downcast_ref::<State>();
        if !self.interactive(state) {
            return mouse::Interaction::None;
        }
        self.content.as_widget().mouse_interaction(
            &tree.children[0],
            layout,
            cursor - self.translation(state.progress, r),
            viewport,
            r,
        )
    }

    fn operate(
        &mut self,
        tree: &mut Tree,
        layout: Layout<'_>,
        r: &iced::Renderer,
        operation: &mut dyn widget::Operation,
    ) {
        // Focus requests for a newly opened editor must work on its first frame.
        if self.open || self.layer == Layer::Panel {
            self.content
                .as_widget_mut()
                .operate(&mut tree.children[0], layout, r, operation)
        }
    }

    fn overlay<'a>(
        &'a mut self,
        tree: &'a mut Tree,
        layout: Layout<'a>,
        r: &iced::Renderer,
        viewport: &Rectangle,
        offset: Vector,
    ) -> Option<overlay::Element<'a, Message, Theme, iced::Renderer>> {
        let state = tree.state.downcast_ref::<State>();
        if !self.interactive(state) || (self.layer != Layer::Panel && state.progress < 1.) {
            return None;
        }
        self.content
            .as_widget_mut()
            .overlay(&mut tree.children[0], layout, r, viewport, offset)
    }
}

struct Spinner {
    handle: svg::Handle,
    color: Color,
}

pub(super) fn spinner(handle: svg::Handle, color: Color) -> Element<'static, Message> {
    Element::new(Spinner { handle, color })
}
impl Widget<Message, Theme, iced::Renderer> for Spinner {
    fn tag(&self) -> widget::tree::Tag {
        widget::tree::Tag::of::<Instant>()
    }
    fn state(&self) -> widget::tree::State {
        widget::tree::State::new(Instant::now())
    }
    fn size(&self) -> Size<Length> {
        Size::new(48.into(), 48.into())
    }
    fn layout(
        &mut self,
        _: &mut Tree,
        _: &iced::Renderer,
        limits: &layout::Limits,
    ) -> layout::Node {
        layout::Node::new(limits.resolve(48., 48., Size::ZERO))
    }
    fn update(
        &mut self,
        _: &mut Tree,
        event: &Event,
        layout: Layout<'_>,
        _: mouse::Cursor,
        _: &iced::Renderer,
        _: &mut dyn Clipboard,
        shell: &mut Shell<'_, Message>,
        viewport: &Rectangle,
    ) {
        if let Event::Window(window::Event::RedrawRequested(now)) = event {
            if layout.bounds().intersects(viewport) {
                frame::next(shell, *now);
            }
        }
    }
    fn draw(
        &self,
        tree: &Tree,
        r: &mut iced::Renderer,
        _: &Theme,
        _: &renderer::Style,
        layout: Layout<'_>,
        _: mouse::Cursor,
        viewport: &Rectangle,
    ) {
        use iced::advanced::svg::{Renderer as _, Svg};
        let bounds = layout.bounds();
        if let Some(clip) = bounds.intersection(viewport) {
            let angle = tree
                .state
                .downcast_ref::<Instant>()
                .elapsed()
                .as_secs_f64()
                .fract() as f32
                * std::f32::consts::TAU;
            r.draw_svg(
                Svg {
                    handle: self.handle.clone(),
                    color: Some(self.color),
                    rotation: iced::Radians(angle),
                    opacity: 1.,
                },
                bounds,
                clip,
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn transitions_use_elapsed_time_and_settle_at_every_refresh_rate() {
        let start = Instant::now();
        for layer in [
            Layer::Page(Page::Settings),
            Layer::Dialog,
            Layer::Notice(start),
            Layer::Panel,
            Layer::Details,
        ] {
            for hz in [30, 60, 90, 120, 144, 165, 240] {
                for entering in [true, false] {
                    let mut state = State::new(layer, f32::from(!entering));
                    assert!(state.tick(start, entering, true));
                    let duration = layer.duration_ms(entering) as f64 / 1000.;
                    let frames = (duration * hz as f64).ceil() as usize;
                    for i in 1..=frames + 1 {
                        let time = Duration::from_secs_f64(i as f64 / hz as f64);
                        let before = state.progress;
                        let moving = state.tick(start + time, entering, true);
                        assert!((0. ..=1.).contains(&state.progress));
                        assert!(if entering {
                            state.progress >= before
                        } else {
                            state.progress <= before
                        });
                        let expected = (time.as_secs_f64() / duration).min(1.) as f32;
                        let expected = if entering { expected } else { 1. - expected };
                        assert!((state.progress - expected).abs() < 0.00001);
                        if !moving {
                            break;
                        }
                    }
                    assert_eq!(state.progress, f32::from(entering));
                    assert!(state.last.is_none());
                    assert!(!state.tick(start + Duration::from_secs(60), entering, true));
                }
            }
        }
    }

    #[test]
    fn repeated_layout_and_retargeting_at_the_same_instant_never_jump() {
        let start = Instant::now();
        let mid = start + Duration::from_millis(95);
        for layer in [
            Layer::Page(Page::Connections),
            Layer::Details,
            Layer::Dialog,
        ] {
            let mut s = State::new(layer, 0.);
            assert!(s.tick(start, true, true));
            assert!(s.tick(mid, true, true));
            let before = (s.progress, layer.offset(s.progress));
            assert!(s.tick(mid, true, true));
            assert!(s.tick(mid, false, true));
            assert_eq!(before, (s.progress, layer.offset(s.progress)));
            assert!(!s.tick(mid + Duration::from_secs(1), false, true));
            assert_eq!(s.progress, 0.);
            assert!(s.tick(mid + Duration::from_secs(3600), true, true));
            assert_eq!(s.progress, 0.);
            assert!(!s.tick(mid + Duration::from_secs(3600), true, false));
            assert_eq!(s.progress, 1.);
        }
    }

    #[test]
    fn overlays_keep_underlying_widget_state_but_page_switches_reset_the_child() {
        let content = |page| destination(space().into(), page, None, true, Color::BLACK);
        let element = content(Page::Connections);
        let mut tree = Tree::new(element.as_widget());
        tree.state.downcast_mut::<State>().progress = 0.7;
        tree.diff(content(Page::Connections).as_widget());
        assert_eq!(tree.state.downcast_ref::<State>().progress, 0.7);
        tree.diff(content(Page::Settings).as_widget());
        assert_eq!(tree.state.downcast_ref::<State>().progress, 0.);
        let first = body(space().into(), true);
        let mut tree = Tree::new(first.as_widget());
        tree.state.downcast_mut::<State>().completed = true;
        tree.diff(body(space().into(), false).as_widget());
        assert!(tree.state.downcast_ref::<State>().completed);
    }
}
