use serde::{Deserialize, Serialize};

use connections::{Rect, Uuid};

use crate::cards::default_organization;

/// What a sketch item is (Swift's `SketchItem.Kind`).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum SketchKind {
    Pen,
    Highlighter,
    Rect,
    Ellipse,
    Diamond,
    Triangle,
    Star,
    Line,
    Arrow,
    Text,
    Frame,
}

impl SketchKind {
    pub fn name(self) -> &'static str {
        match self {
            Self::Pen => "pen",
            Self::Highlighter => "highlighter",
            Self::Rect => "rect",
            Self::Ellipse => "ellipse",
            Self::Diamond => "diamond",
            Self::Triangle => "triangle",
            Self::Star => "star",
            Self::Line => "line",
            Self::Arrow => "arrow",
            Self::Text => "text",
            Self::Frame => "frame",
        }
    }
}

/// A freehand stroke, shape, arrow or label the user drew on the board, under the cards.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct SketchItem {
    pub id: Uuid,
    pub worktree: String,
    pub kind: SketchKind,
    /// Board points as `[x, y]`. A pen stroke is its polyline; a rectangle, ellipse or arrow is
    /// its two corners (start, end); a label is its top left corner.
    pub points: Vec<[f64; 2]>,
    /// A palette name, resolved to a color by the board.
    pub color: String,
    /// The line width in board points; a label's font size.
    pub width: f64,
    /// A label's text; empty for the rest.
    pub text: String,
    /// Drawing order: higher draws on top.
    pub z: f64,
    /// The organization it was drawn in; none belongs to the default one.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub organization: Option<Uuid>,
    /// Radians clockwise around the center of its bounds; none is none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rotation: Option<f64>,
    /// A shape's fill ("semi", "solid"); none is none.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fill: Option<String>,
    /// How its line is drawn ("dashed", "dotted", "draw"); none is solid.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub dash: Option<String>,
    /// The element (card or sketch item) an arrow's start or end is attached to and follows.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start: Option<Uuid>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub end: Option<Uuid>,
    /// The group it moves and selects with.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub group: Option<Uuid>,
    /// A locked item can't be selected, moved or erased until unlocked.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub locked: Option<bool>,
}

impl SketchItem {
    pub fn organization_id(&self) -> Uuid {
        self.organization.unwrap_or(default_organization())
    }

    /// At least one point, every one a finite board point (listings turn them into integers).
    pub fn is_valid(&self) -> bool {
        !self.points.is_empty() && self.points.iter().all(|[x, y]| x.abs() <= 1e9 && y.abs() <= 1e9) && self.width.is_finite() && self.z.is_finite() && self.rotation.unwrap_or(0.0).abs() <= 1000.0
    }

    /// The box its points span.
    pub fn bounds(&self) -> Rect {
        let xs = self.points.iter().map(|point| point[0]);
        let ys = self.points.iter().map(|point| point[1]);
        let (min_x, max_x) = (xs.clone().fold(f64::INFINITY, f64::min), xs.fold(f64::NEG_INFINITY, f64::max));
        let (min_y, max_y) = (ys.clone().fold(f64::INFINITY, f64::min), ys.fold(f64::NEG_INFINITY, f64::max));
        Rect::new(min_x, min_y, max_x - min_x, max_y - min_y)
    }

    /// The item as `element_layout` lists it; Swift's `LayoutTools.sketchLine` writes the same.
    pub fn layout_line(&self) -> String {
        let point = |point: Option<&[f64; 2]>| point.map_or("(0, 0)".to_string(), |[x, y]| format!("({}, {})", *x as i64, *y as i64));
        let attached = |id: Option<Uuid>| id.map(|id| format!(" (attached to id {id})")).unwrap_or_default();
        let group = self.group.map(|id| format!(", group {id}")).unwrap_or_default();
        let head = format!("- {} (id: {}, {}{group}): ", self.kind.name(), self.id, self.color);
        let box_ = self.bounds();
        let place = match self.kind {
            SketchKind::Text => format!("at ({}, {})", box_.min_x() as i64, box_.min_y() as i64),
            SketchKind::Arrow | SketchKind::Line => {
                format!("from {}{} to {}{}", point(self.points.first()), attached(self.start), point(self.points.last()), attached(self.end))
            }
            _ => format!("x {}, y {}, width {}, height {}", box_.min_x() as i64, box_.min_y() as i64, box_.width() as i64, box_.height() as i64),
        };
        let rotation = match self.rotation {
            Some(rotation) if rotation != 0.0 => format!(", rotated {}°", (rotation * 180.0 / std::f64::consts::PI).round() as i64),
            _ => String::new(),
        };
        let text = if self.text.is_empty() { String::new() } else { format!(", {} “{}”", if self.kind == SketchKind::Frame { "name" } else { "text" }, self.text) };
        format!("{head}{place}{rotation}{text}")
    }
}
