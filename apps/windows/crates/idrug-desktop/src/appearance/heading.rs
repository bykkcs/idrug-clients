//! CSS heading tracking (-.025em) with native shaping and original glyphs.
//! Iced plain Text does not expose letter spacing. Never stretch font bitmaps.
use super::*;
use iced::advanced::{
    layout, mouse, renderer, text as native,
    widget::{tree, Tree},
    Layout, Widget,
};
use iced::{Length, Point, Rectangle};
use native::Paragraph;
struct Heading {
    content: String,
    size: f32,
    line_height: f32,
}
struct State<P> {
    glyphs: Vec<(P, f32)>,
    width: f32,
    key: (String, f32, f32),
}
pub(super) fn heading(
    value: impl Into<String>,
    size: f32,
    line_height: f32,
) -> Element<'static, Message> {
    Element::new(Heading {
        content: value.into(),
        size,
        line_height,
    })
}
impl<R> Widget<Message, Theme, R> for Heading
where
    R: native::Renderer<Font = Font>,
{
    fn tag(&self) -> tree::Tag {
        tree::Tag::of::<State<R::Paragraph>>()
    }
    fn state(&self) -> tree::State {
        tree::State::new(State::<R::Paragraph> {
            glyphs: vec![],
            width: 0.,
            key: (String::new(), 0., 0.),
        })
    }
    fn size(&self) -> Size<Length> {
        Size::new(Length::Shrink, Length::Shrink)
    }
    fn layout(&mut self, tree: &mut Tree, _: &R, limits: &layout::Limits) -> layout::Node {
        let state = tree.state.downcast_mut::<State<R::Paragraph>>();
        if state.key != (self.content.clone(), self.size, self.line_height) {
            let full =
                R::Paragraph::with_text(format(self.content.as_str(), self.size, self.line_height));
            state.glyphs.clear();
            let tracking = self.size * -0.025;
            for (index, glyph) in self.content.chars().enumerate() {
                let point = full.grapheme_position(0, index).unwrap_or_default();
                state.glyphs.push((
                    R::Paragraph::with_text(format(
                        glyph.to_string().as_str(),
                        self.size,
                        self.line_height,
                    )),
                    point.x + index as f32 * tracking,
                ));
            }
            state.width = (full.min_width()
                + self.content.chars().count().saturating_sub(1) as f32 * tracking)
                .max(0.);
            state.key = (self.content.clone(), self.size, self.line_height);
        }
        layout::Node::new(limits.resolve(
            Length::Shrink,
            Length::Shrink,
            Size::new(state.width, self.size * self.line_height),
        ))
    }
    fn draw(
        &self,
        tree: &Tree,
        renderer: &mut R,
        _: &Theme,
        style: &renderer::Style,
        layout: Layout<'_>,
        _: mouse::Cursor,
        viewport: &Rectangle,
    ) {
        let state = tree.state.downcast_ref::<State<R::Paragraph>>();
        let bounds = layout.bounds();
        let Some(clip) = bounds.intersection(viewport) else {
            return;
        };
        renderer.with_layer(clip, |renderer| {
            for (glyph, x) in &state.glyphs {
                renderer.fill_paragraph(
                    glyph,
                    Point::new(bounds.x + x, bounds.y),
                    style.text_color,
                    clip,
                );
            }
        });
    }
    fn operate(
        &mut self,
        _: &mut Tree,
        layout: Layout<'_>,
        _: &R,
        operation: &mut dyn iced::advanced::widget::Operation,
    ) {
        operation.text(None, layout.bounds(), &self.content);
    }
}

fn format(content: &str, size: f32, line_height: f32) -> native::Text<&str> {
    native::Text {
        content,
        bounds: Size::INFINITE,
        size: size.into(),
        line_height: native::LineHeight::Relative(line_height),
        font: medium(),
        align_x: native::Alignment::Left,
        align_y: alignment::Vertical::Top,
        shaping: native::Shaping::Advanced,
        wrapping: native::Wrapping::None,
    }
}
