//! A location has fixed geometry. Shape the labels and create the flag only
//! when it is on screen. The surrounding native buttons own input and focus.
use super::*;
use iced::advanced::{
    layout, mouse, overlay, renderer, widget::Tree, Clipboard, Layout, Shell, Widget,
};
use iced::{Event, Length, Rectangle, Renderer, Vector};
use std::cell::OnceCell;

struct Labels {
    view: Element<'static, Message>,
    tree: Tree,
    layout: layout::Node,
}

struct Face<F> {
    build: F,
    labels: OnceCell<Labels>,
}

pub(super) fn new(
    build: impl Fn() -> Element<'static, Message> + 'static,
) -> Element<'static, Message> {
    Element::new(Face {
        build,
        labels: OnceCell::new(),
    })
}

impl<F: Fn() -> Element<'static, Message>> Widget<Message, Theme, Renderer> for Face<F> {
    fn size(&self) -> Size<Length> {
        Size::new(Fill, Fill)
    }

    fn layout(&mut self, _: &mut Tree, _: &Renderer, limits: &layout::Limits) -> layout::Node {
        let size = limits.resolve(Fill, Fill, Size::ZERO);
        if self.labels.get().is_some_and(|l| l.layout.size() != size) {
            self.labels.take();
        }
        layout::Node::new(size)
    }

    fn draw(
        &self,
        _: &Tree,
        renderer: &mut Renderer,
        theme: &Theme,
        style: &renderer::Style,
        layout: Layout<'_>,
        cursor: mouse::Cursor,
        viewport: &Rectangle,
    ) {
        let bounds = layout.bounds();
        if !bounds.intersects(viewport) {
            return;
        }
        let labels = self.labels.get_or_init(|| {
            let mut view = (self.build)();
            let mut tree = Tree::new(view.as_widget());
            let limits = layout::Limits::new(bounds.size(), bounds.size());
            let layout = view.as_widget_mut().layout(&mut tree, renderer, &limits);
            Labels { view, tree, layout }
        });
        labels.view.as_widget().draw(
            &labels.tree,
            renderer,
            theme,
            style,
            Layout::with_offset(bounds.position() - iced::Point::ORIGIN, &labels.layout),
            cursor,
            viewport,
        );
    }

    fn update(
        &mut self,
        _: &mut Tree,
        event: &Event,
        layout: Layout<'_>,
        cursor: mouse::Cursor,
        renderer: &Renderer,
        clipboard: &mut dyn Clipboard,
        shell: &mut Shell<'_, Message>,
        viewport: &Rectangle,
    ) {
        let bounds = layout.bounds();
        if !bounds.intersects(viewport) {
            self.labels.take();
        } else if let Some(labels) = self.labels.get_mut() {
            labels.view.as_widget_mut().update(
                &mut labels.tree,
                event,
                Layout::with_offset(bounds.position() - iced::Point::ORIGIN, &labels.layout),
                cursor,
                renderer,
                clipboard,
                shell,
                viewport,
            );
        }
    }

    fn overlay<'a>(
        &'a mut self,
        _: &'a mut Tree,
        layout: Layout<'a>,
        renderer: &Renderer,
        viewport: &Rectangle,
        offset: Vector,
    ) -> Option<overlay::Element<'a, Message, Theme, Renderer>> {
        let labels = self.labels.get_mut()?;
        labels.view.as_widget_mut().overlay(
            &mut labels.tree,
            Layout::with_offset(
                layout.bounds().position() - iced::Point::ORIGIN,
                &labels.layout,
            ),
            renderer,
            viewport,
            offset,
        )
    }
}
