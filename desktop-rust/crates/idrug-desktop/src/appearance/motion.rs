//! Native destination transition using the legacy Material surface timing.
use super::*;
use iced::advanced::Renderer as _;
use iced::advanced::{
    layout, mouse, overlay, renderer,
    widget::{self, Tree},
    Clipboard, Layout, Shell, Widget,
};
use iced::{Event, Length, Point, Rectangle, Transformation, Vector};
struct Surface<'a> {
    content: Element<'a, Message>,
    scale: f32,
    opacity: f32,
    background: Color,
    interactive: bool,
    origin_top: bool,
    translate_y: f32,
    rounding: f32,
}
pub(super) fn destination(
    content: Element<'_, Message>,
    elapsed: f32,
    background: Color,
) -> Element<'_, Message> {
    let x = (elapsed / 0.26).clamp(0., 1.);
    let (mut low, mut high) = (0., 1.);
    for _ in 0..16 {
        let t = (low + high) * 0.5;
        let at = 3. * (1. - t) * (1. - t) * t * 0.05 + 3. * (1. - t) * t * t * 0.1 + t * t * t;
        if at < x {
            low = t
        } else {
            high = t
        }
    }
    let t = (low + high) * 0.5;
    let eased = 3. * (1. - t) * (1. - t) * t * 0.7 + 3. * (1. - t) * t * t + t * t * t;
    Element::new(Surface {
        content,
        scale: 0.96 + 0.04 * eased,
        opacity: (elapsed / 0.21).clamp(0., 1.),
        background,
        interactive: true,
        origin_top: true,
        translate_y: 0.,
        rounding: 0.,
    })
}
pub(super) fn departure(
    content: Element<'_, Message>,
    elapsed: f32,
    background: Color,
) -> Element<'_, Message> {
    Element::new(Surface {
        content,
        scale: 1.,
        opacity: 1. - (elapsed / 0.09).clamp(0., 1.),
        background,
        interactive: false,
        origin_top: true,
        translate_y: 0.,
        rounding: 0.,
    })
}
pub(super) fn inert(content: Element<'_, Message>) -> Element<'_, Message> {
    Element::new(Surface {
        content,
        scale: 1.,
        opacity: 1.,
        background: Color::TRANSPARENT,
        interactive: false,
        origin_top: false,
        translate_y: 0.,
        rounding: 0.,
    })
}
pub(super) fn dialog(
    content: Element<'_, Message>,
    elapsed: f32,
    background: Color,
) -> Element<'_, Message> {
    let t = (elapsed / 0.18).clamp(0.0, 1.0);
    // Material 3 Emphasized Decelerate curve
    let eased = 1.0 - (1.0 - t).powi(3);
    Element::new(Surface {
        content,
        scale: 0.97 + 0.03 * eased,
        opacity: (elapsed / 0.14).clamp(0.0, 1.0),
        background,
        interactive: true,
        origin_top: false,
        translate_y: 6.0 * (1.0 - eased),
        rounding: 28.,
    })
}
impl Widget<Message, Theme, iced::Renderer> for Surface<'_> {
    fn tag(&self) -> widget::tree::Tag {
        self.content.as_widget().tag()
    }
    fn state(&self) -> widget::tree::State {
        self.content.as_widget().state()
    }
    fn children(&self) -> Vec<Tree> {
        self.content.as_widget().children()
    }
    fn diff(&self, tree: &mut Tree) {
        self.content.as_widget().diff(tree)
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
        self.content.as_widget_mut().layout(tree, r, limits)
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
        if !self.interactive {
            return;
        }
        let cursor = self.cursor(cursor, layout.bounds());
        self.content
            .as_widget_mut()
            .update(tree, event, layout, cursor, r, clipboard, shell, viewport)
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
        let bounds = layout.bounds();
        let center = if self.origin_top {
            Point::new(bounds.center_x(), bounds.y)
        } else {
            bounds.center()
        };
        let transform = Transformation::translate(center.x, center.y + self.translate_y)
            * Transformation::scale(self.scale)
            * Transformation::translate(-center.x, -center.y);
        r.with_layer(*viewport, |r| {
            r.with_transformation(transform, |r| {
                self.content.as_widget().draw(
                    tree,
                    r,
                    theme,
                    style,
                    layout,
                    self.cursor(cursor, bounds),
                    viewport,
                );
                if self.opacity < 1. {
                    r.fill_quad(
                        renderer::Quad {
                            bounds,
                            border: iced::border::rounded(self.rounding),
                            ..Default::default()
                        },
                        Color {
                            a: 1. - self.opacity,
                            ..self.background
                        },
                    );
                }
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
        if !self.interactive {
            return mouse::Interaction::None;
        }
        self.content.as_widget().mouse_interaction(
            tree,
            layout,
            self.cursor(cursor, layout.bounds()),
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
        if self.interactive {
            self.content
                .as_widget_mut()
                .operate(tree, layout, r, operation)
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
        if !self.interactive {
            return None;
        }
        self.content
            .as_widget_mut()
            .overlay(tree, layout, r, viewport, offset)
    }
}
impl Surface<'_> {
    fn cursor(&self, cursor: mouse::Cursor, bounds: Rectangle) -> mouse::Cursor {
        match cursor {
            mouse::Cursor::Available(p) => {
                let c = if self.origin_top {
                    Point::new(bounds.center_x(), bounds.y)
                } else {
                    bounds.center()
                };
                mouse::Cursor::Available(Point::new(
                    c.x + (p.x - c.x) / self.scale,
                    c.y + (p.y - c.y - self.translate_y) / self.scale,
                ))
            }
            _ => cursor,
        }
    }
}
