//! Shape the whole line once. Native text keeps kerning, ligatures and
//! combining marks intact when the window moves between display scales.
use super::*;

pub(super) fn heading(
    value: impl Into<String>,
    size: f32,
    line_height: f32,
) -> Element<'static, Message> {
    text(value.into())
        .font(semibold())
        .size(size)
        .line_height(line_height)
        .into()
}
