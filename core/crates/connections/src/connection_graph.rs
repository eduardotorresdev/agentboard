use serde::{Deserialize, Serialize};

use crate::{Point, Uuid};

/// A side of a card, where a line may attach. On the wire, its number.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(into = "u8", try_from = "u8")]
pub enum Side {
    Top = 0,
    Right = 1,
    Bottom = 2,
    Left = 3,
}

impl Side {
    pub const ALL: [Side; 4] = [Side::Top, Side::Right, Side::Bottom, Side::Left];
}

impl From<Side> for u8 {
    fn from(side: Side) -> u8 {
        side as u8
    }
}

impl TryFrom<u8> for Side {
    type Error = String;

    fn try_from(value: u8) -> Result<Self, String> {
        Side::ALL.get(value as usize).copied().ok_or_else(|| format!("no side {value}"))
    }
}

/// A cable tie: a point of the board that gathers lines, which all pass through it. Each line
/// carries the ties it passes, so a tie lasts as long as a line it holds. Whole board points.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub struct CableTie {
    pub id: Uuid,
    pub x: i64,
    pub y: i64,
}

impl CableTie {
    pub fn point(&self) -> Point {
        Point::new(self.x as f64, self.y as f64)
    }
}

/// A line between two board elements. Undirected: messages travel both ways.
#[derive(Clone, Debug, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Connection {
    pub id: Uuid,
    pub a: Uuid,
    pub b: Uuid,
    /// The sides the user drew the line from and to; none lets the router pick.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub a_side: Option<Side>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub b_side: Option<Side>,
    /// The cable ties it passes through, on the way from `a` to `b`.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub ties: Vec<CableTie>,
}

impl Connection {
    pub fn new(a: Uuid, b: Uuid) -> Self {
        Self { id: Uuid::new(), a, b, a_side: None, b_side: None, ties: Vec::new() }
    }

    pub fn touches(&self, element: Uuid) -> bool {
        self.a == element || self.b == element
    }

    /// The element at the other end from `element`, or none when it isn't an end.
    pub fn other(&self, element: Uuid) -> Option<Uuid> {
        if element == self.a {
            Some(self.b)
        } else if element == self.b {
            Some(self.a)
        } else {
            None
        }
    }

    pub fn joins(&self, x: Uuid, y: Uuid) -> bool {
        (self.a == x && self.b == y) || (self.a == y && self.b == x)
    }

    /// Passes the line through `tie`, between the two stops where that is the shortest detour.
    /// `place` is where an element is, when it is known.
    fn pass(&mut self, tie: CableTie, place: impl Fn(Uuid) -> Option<Point>) {
        let mut stops = vec![place(self.a)];
        stops.extend(self.ties.iter().map(|tie| Some(tie.point())));
        stops.push(place(self.b));
        let leg = |from: Option<Point>, to: Option<Point>| from.zip(to).map_or(0.0, |(from, to)| (to.x - from.x).hypot(to.y - from.y));
        let at = Some(tie.point());
        let detour = |index: &usize| leg(stops[*index], at) + leg(at, stops[index + 1]) - leg(stops[*index], stops[index + 1]);
        let index = (0..=self.ties.len()).min_by(|x, y| detour(x).total_cmp(&detour(y))).unwrap_or(0);
        self.ties.insert(index, tie);
    }
}

/// Which elements are connected, in the order the connections were made (earlier ones get
/// first pick of the board's routes).
#[derive(Clone, Debug, Default, PartialEq, Eq, Hash)]
pub struct ConnectionGraph {
    connections: Vec<Connection>,
}

impl ConnectionGraph {
    pub fn new(connections: Vec<Connection>) -> Self {
        Self { connections }
    }

    pub fn connections(&self) -> &[Connection] {
        &self.connections
    }

    pub fn connection_between(&self, x: Uuid, y: Uuid) -> Option<&Connection> {
        self.connections.iter().find(|connection| connection.joins(x, y))
    }

    /// Elements one line away from `element`, in connection order.
    pub fn peers(&self, element: Uuid) -> Vec<Uuid> {
        self.connections.iter().filter_map(|connection| connection.other(element)).collect()
    }

    /// Adds a line between `x` and `y`, attached to the given sides. None for a
    /// self-connection or one that exists.
    pub fn connect(&mut self, x: Uuid, y: Uuid, sides: (Option<Side>, Option<Side>)) -> Option<Connection> {
        let connection = Connection { a_side: sides.0, b_side: sides.1, ..Connection::new(x, y) };
        self.add(connection.clone()).then_some(connection)
    }

    /// Adds `connection` as it is (drawn elsewhere, with its id). False for a
    /// self-connection or one between elements already connected.
    pub fn add(&mut self, connection: Connection) -> bool {
        if connection.a == connection.b || self.connection_between(connection.a, connection.b).is_some() {
            return false;
        }
        self.connections.push(connection);
        true
    }

    /// Puts `tie` where it says, holding exactly `lines`: it is made, moved, given lines and
    /// relieved of them this way, and holding none it is gone. The apps show a drag with the same
    /// rule (Swift's `setTie`).
    pub fn set_tie(&mut self, tie: CableTie, lines: &[Uuid], place: impl Fn(Uuid) -> Option<Point>) {
        for connection in &mut self.connections {
            connection.ties.retain(|other| other.id != tie.id);
            if lines.contains(&connection.id) {
                connection.pass(tie, &place);
            }
        }
    }

    pub fn disconnect(&mut self, id: Uuid) {
        self.connections.retain(|connection| connection.id != id);
    }

    /// Drops every line touching `element`.
    pub fn remove(&mut self, element: Uuid) {
        self.connections.retain(|connection| !connection.touches(element));
    }
}
