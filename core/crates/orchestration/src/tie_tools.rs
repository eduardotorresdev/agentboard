use serde_json::{json, Map, Value};

use connections::{CableTie, Connection, Reply, ToolDefinition, ToolProvider, ToolResult, Uuid};

use crate::orchestrator::Turn;
use crate::removal_tools::on_board;

/// `tie_lines` and `untie_lines`: an agent gathers its own lines with cable ties, to tidy the
/// board. It never moves another's line: a tie holding one stays where it is.
pub(crate) struct TieTools;

/// The cable ties of the caller's board, each with the lines it holds.
pub(crate) fn cable_ties(turn: &Turn, caller: Uuid) -> Vec<(CableTie, Vec<Connection>)> {
    let ids: Vec<Uuid> = turn.bus.elements_on_board_of(caller, &turn.board).iter().map(|element| element.id).collect();
    let mut ties: Vec<(CableTie, Vec<Connection>)> = Vec::new();
    for line in turn.bus.graph().connections().iter().filter(|line| ids.contains(&line.a) && ids.contains(&line.b)) {
        for tie in &line.ties {
            match ties.iter_mut().find(|(known, _)| known.id == tie.id) {
                Some((_, held)) => held.push(line.clone()),
                None => ties.push((*tie, vec![line.clone()])),
            }
        }
    }
    ties
}

/// The caller's lines to the elements `arguments["to"]` names; none when it names none.
fn own_lines(turn: &Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<Vec<Uuid>, String> {
    let mut lines = Vec::new();
    for address in arguments.get("to").and_then(Value::as_array).into_iter().flatten() {
        let peer = on_board(turn, Some(address), caller)?;
        let line = turn.bus.graph().connection_between(caller, peer.id).ok_or_else(|| format!("“{}” isn't connected to you; you can only tie your own lines.", peer.name))?;
        lines.push(line.id);
    }
    Ok(lines)
}

fn coordinate(arguments: &Map<String, Value>, key: &str) -> Result<Option<i64>, String> {
    let Some(value) = arguments.get(key) else { return Ok(None) };
    value.as_f64().filter(|number| number.abs() <= 1_000_000.0).map(|number| Some(number.round() as i64)).ok_or_else(|| format!("`{key}` is a number of board points."))
}

/// The tie of the caller's board that `arguments["tie"]` names.
fn named(turn: &Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<(CableTie, Vec<Connection>), String> {
    let id = arguments.get("tie").and_then(Value::as_str).and_then(|id| Uuid::parse(id.trim()));
    cable_ties(turn, caller).into_iter().find(|(tie, _)| Some(tie.id) == id).ok_or_else(|| "No such cable tie on your board; element_layout lists them.".to_string())
}

fn tie(turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<String, String> {
    let mut lines = own_lines(turn, arguments, caller)?;
    let (x, y) = (coordinate(arguments, "x")?, coordinate(arguments, "y")?);
    let tie = if arguments.contains_key("tie") {
        let (old, held) = named(turn, arguments, caller)?;
        let moved = CableTie { x: x.unwrap_or(old.x), y: y.unwrap_or(old.y), ..old };
        if moved != old && held.iter().any(|line| !line.touches(caller)) {
            return Err("That tie also holds lines that aren't yours, so it stays where it is. Leave out `x` and `y` to add your lines to it, or make your own.".into());
        }
        if moved == old && lines.is_empty() {
            return Err("Give `to` to add lines to the tie, `x` and `y` to move it.".into());
        }
        lines.extend(held.iter().map(|line| line.id));
        moved
    } else {
        let (Some(x), Some(y)) = (x, y) else { return Err("Give `x` and `y`: where the new tie goes, in board points.".into()) };
        if lines.is_empty() {
            return Err("Give `to`: the elements your lines go to, by name or id.".into());
        }
        CableTie { id: Uuid::new(), x, y }
    };
    lines.sort();
    lines.dedup();
    turn.set_tie(tie, &lines);
    Ok(format!("The tie at x {}, y {} holds {} line{} (id: {}).", tie.x, tie.y, lines.len(), if lines.len() == 1 { "" } else { "s" }, tie.id))
}

fn untie(turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<String, String> {
    let chosen = own_lines(turn, arguments, caller)?;
    let (tie, held) = named(turn, arguments, caller)?;
    let (free, kept): (Vec<_>, Vec<_>) = held.iter().partition(|line| line.touches(caller) && (chosen.is_empty() || chosen.contains(&line.id)));
    if free.is_empty() {
        return Err("That tie holds none of those lines of yours.".into());
    }
    let kept: Vec<Uuid> = kept.iter().map(|line| line.id).collect();
    turn.set_tie(tie, &kept);
    Ok(if kept.is_empty() { "Released your lines; the tie held no others and is gone.".into() } else { format!("Released your lines; the tie still holds {}.", kept.len()) })
}

impl<'a> ToolProvider<Turn<'a>> for TieTools {
    fn tools(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Vec<ToolDefinition> {
        let id = json!({"type": "string", "description": "The tie's id, as element_layout shows it."});
        let to = |what: &str| json!({"type": "array", "items": {"type": "string"}, "description": format!("{what}, each by the element at its other end: a name or id, as list_peers shows it.")});
        vec![
            ToolDefinition::with_schema(
                "tie_lines",
                "Gathers lines of yours with a cable tie: a point of the board they all pass through, so they run together as one \
                 bundle. Only lines that end at you. Without `tie` it makes one at `x`, `y`; with `tie` it adds your lines to it, \
                 moves it, or both (a tie that also holds others' lines stays put). A line can pass several ties: use two or \
                 more to lead a bundle around cards. Place them on empty canvas; board_screenshot shows the result.",
                json!({"type": "object", "properties": {
                    "to": to("Your lines to gather"),
                    "tie": id,
                    "x": {"type": "number", "description": "Where the tie goes, in board points."},
                    "y": {"type": "number", "description": "Where the tie goes, in board points."},
                }}),
            ),
            ToolDefinition::with_schema(
                "untie_lines",
                "Takes your lines out of a cable tie; they stay connected. A tie left with no line goes away.",
                json!({"type": "object", "properties": {"tie": id, "to": to("Only these lines of yours; all of them when left out")}, "required": ["tie"]}),
            ),
        ]
    }

    fn call(&mut self, turn: &mut Turn<'a>, name: &str, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        let result = if name == "tie_lines" { tie(turn, arguments, caller) } else { untie(turn, arguments, caller) };
        reply.send(result.map_or_else(ToolResult::error, ToolResult::text));
    }
}
