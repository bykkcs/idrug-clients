//! Native Lucide plus: three disjoint primitives avoid SVG atlas resampling.
use iced::advanced::{layout, mouse, renderer, widget::Tree, Layout, Widget};
use iced::{border, Color, Element, Length, Rectangle, Size};

struct Plus {
    color: Color,
    size: f32,
}

pub fn native_plus<Message: 'static>(color: Color, size: f32) -> Element<'static, Message> {
    Element::new(Plus { color, size })
}

impl<Message, Theme, R: renderer::Renderer> Widget<Message, Theme, R> for Plus {
    fn size(&self) -> Size<Length> {
        Size::new(Length::Fixed(self.size), Length::Fixed(self.size))
    }

    fn layout(&mut self, _: &mut Tree, _: &R, limits: &layout::Limits) -> layout::Node {
        layout::Node::new(limits.resolve(
            Length::Fixed(self.size),
            Length::Fixed(self.size),
            Size::new(self.size, self.size),
        ))
    }

    fn draw(
        &self,
        _: &Tree,
        renderer: &mut R,
        _: &Theme,
        _: &renderer::Style,
        layout: Layout<'_>,
        _: mouse::Cursor,
        viewport: &Rectangle,
    ) {
        let bounds = layout.bounds();
        let Some(clip) = bounds.intersection(viewport) else {
            return;
        };
        // Match SVG viewBox 0 0 24 24, stroke 1.8 and round caps at 5..19.
        let scale = bounds.width.min(bounds.height) / 24.;
        let center = bounds.center();
        let stroke = 1.8 * scale;
        let radius = stroke / 2.;
        let arm = 7. * scale;
        let left = center.x - arm - radius;
        let top = center.y - arm - radius;
        let horizontal = Rectangle {
            x: left,
            y: center.y - radius,
            width: 2. * (arm + radius),
            height: stroke,
        };
        let upper = Rectangle {
            x: center.x - radius,
            y: top,
            width: stroke,
            height: arm,
        };
        let lower = Rectangle {
            x: center.x - radius,
            y: center.y + radius,
            width: stroke,
            height: arm,
        };
        let top_caps = border::Radius {
            top_left: radius,
            top_right: radius,
            bottom_left: 0.,
            bottom_right: 0.,
        };
        let bottom_caps = border::Radius {
            top_left: 0.,
            top_right: 0.,
            bottom_left: radius,
            bottom_right: radius,
        };
        renderer.with_layer(clip, |renderer| {
            for (bounds, rounding) in [
                (horizontal, border::Radius::from(radius)),
                (upper, top_caps),
                (lower, bottom_caps),
            ] {
                renderer.fill_quad(
                    renderer::Quad {
                        bounds,
                        border: border::rounded(rounding),
                        // Independent snapping could shift arms off the common center.
                        snap: false,
                        ..Default::default()
                    },
                    self.color,
                );
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use iced::advanced::image;
    use iced::{Background, Point, Transformation};

    #[derive(Default)]
    struct Recorder(Vec<(renderer::Quad, Background)>);
    // Deliberately implements neither SVG nor text rendering.
    impl renderer::Renderer for Recorder {
        fn start_layer(&mut self, _: Rectangle) {}
        fn end_layer(&mut self) {}
        fn start_transformation(&mut self, _: Transformation) {}
        fn end_transformation(&mut self) {}
        fn fill_quad(&mut self, quad: renderer::Quad, background: impl Into<Background>) {
            self.0.push((quad, background.into()));
        }
        fn reset(&mut self, _: Rectangle) {}
        fn allocate_image(
            &mut self,
            _: &image::Handle,
            _: impl FnOnce(Result<image::Allocation, image::Error>) + Send + 'static,
        ) {
            panic!("native plus must not allocate images");
        }
    }

    fn close(actual: f32, expected: f32) {
        assert!((actual - expected).abs() < 0.0001, "{actual} != {expected}");
    }

    #[test]
    fn native_plus_is_centered_disjoint_and_preserves_alpha() {
        for size in [18., 38.] {
            for origin in [Point::ORIGIN, Point::new(103.25, 71.375)] {
                for alpha in [0., 0.45, 1.] {
                    let color = Color::from_rgba8(12, 34, 56, alpha);
                    let mut plus = Plus { color, size };
                    let mut recorder = Recorder::default();
                    let node = <Plus as Widget<(), (), Recorder>>::layout(
                        &mut plus,
                        &mut Tree::empty(),
                        &recorder,
                        &layout::Limits::new(Size::ZERO, Size::new(100., 100.)),
                    )
                    .move_to(origin);
                    assert_eq!(node.bounds().size(), Size::new(size, size));
                    <Plus as Widget<(), (), Recorder>>::draw(
                        &plus,
                        &Tree::empty(),
                        &mut recorder,
                        &(),
                        &renderer::Style::default(),
                        Layout::new(&node),
                        mouse::Cursor::Unavailable,
                        &Rectangle::with_size(Size::new(1000., 1000.)),
                    );
                    assert_eq!(recorder.0.len(), 3);
                    let [horizontal, upper, lower] = recorder.0.as_slice() else {
                        unreachable!()
                    };
                    let center = node.bounds().center();
                    let scale = size / 24.;
                    let radius = 0.9 * scale;
                    for (quad, background) in &recorder.0 {
                        assert_eq!(*background, Background::Color(color));
                        assert!(!quad.snap);
                    }
                    close(horizontal.0.bounds.center_x(), center.x);
                    close(horizontal.0.bounds.center_y(), center.y);
                    close(horizontal.0.bounds.width, 15.8 * scale);
                    close(horizontal.0.bounds.height, 1.8 * scale);
                    for quad in [&upper.0, &lower.0] {
                        close(quad.bounds.center_x(), center.x);
                        close(quad.bounds.width, 1.8 * scale);
                        close(quad.bounds.height, 7. * scale);
                    }
                    close(upper.0.bounds.y, center.y - 7.9 * scale);
                    close(
                        lower.0.bounds.y + lower.0.bounds.height,
                        center.y + 7.9 * scale,
                    );
                    close(
                        upper.0.bounds.y + upper.0.bounds.height,
                        horizontal.0.bounds.y,
                    );
                    close(
                        lower.0.bounds.y,
                        horizontal.0.bounds.y + horizontal.0.bounds.height,
                    );
                    close(horizontal.0.border.radius.top_left, radius);
                    close(upper.0.border.radius.top_left, radius);
                    close(upper.0.border.radius.bottom_left, 0.);
                    close(lower.0.border.radius.top_left, 0.);
                    close(lower.0.border.radius.bottom_left, radius);
                }
            }
        }
    }
}
