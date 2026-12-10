use std::collections::HashMap;
use std::path::{Path, PathBuf};

use serde_json::{json, Map, Value};

use connections::{find_element, BoardName, Element, ElementKind, Rect, Reply, ToolContent, ToolDefinition, ToolProvider, ToolResult, Uuid};

use crate::image_card::{Failure, ImageFiles, ImageRecord, Inspected, Kind, Picture, Stored};
use crate::orchestrator::{is_inline_space, Orchestrator, Turn};
use crate::runner_tools::absolute;

/// The image tools: agents put pictures on the board (a screenshot, a chart) and see the
/// pixels of the images connected to them. A second instance, `VIDEO`, gives the same
/// tools for videos (`video_create`…), which share the images' record and files. What each
/// agent last heard of each image is kept by the orchestrator (`delivered_images`).
pub(crate) struct ImageTools {
    video: bool,
}

/// What a tool is given once the file it was pointed at is stored, or why it wasn't.
type Storing = Box<dyn FnOnce(&mut Turn, Result<Stored, String>) + Send>;

const NO_VIDEO_TOOLS: &str = "Videos can't be read on this host: it needs ffmpeg and ffprobe in its PATH.";

impl ImageTools {
    pub(crate) const IMAGE: Self = Self { video: false };
    pub(crate) const VIDEO: Self = Self { video: true };

    fn kind(&self) -> ElementKind {
        if self.video { ElementKind::video() } else { ElementKind::image() }
    }

    /// Tool prefix and argument name.
    fn word(&self) -> &'static str {
        if self.video { "video" } else { "image" }
    }

    fn title(&self) -> &'static str {
        if self.video { "Video" } else { "Image" }
    }

    fn element_argument(&self) -> Value {
        json!({"type": "string", "description": format!("Which connected {}, by name or id (as list_peers shows it). Needed only when several are connected.", self.word())})
    }

    fn path_argument(&self) -> Value {
        let description = if self.video {
            format!("The video file: absolute, with `~`, or relative to your worktree. MP4, MOV or M4V, up to {} MB.", ImageFiles::MAXIMUM_VIDEO_BYTES / 1024 / 1024)
        } else {
            "The picture file: absolute, with `~`, or relative to your worktree. Any image format, up to 20 MB.".to_string()
        };
        json!({"type": "string", "description": description})
    }

    fn width_argument(&self) -> Value {
        json!({"type": "number", "description": format!("The card's width in board points, {} to {}; its height follows the {}'s proportion.", ImageRecord::MINIMUM_WIDTH as i64, ImageRecord::MAXIMUM_WIDTH as i64, if self.video { "clip" } else { "picture" })})
    }
}

fn paths_argument(description: &str) -> Value {
    json!({"type": "array", "items": {"type": "string"}, "description": format!("{description} Each absolute, with `~`, or relative to your worktree; any image format, up to 20 MB.")})
}

/// The `width` argument: `None` when left out, or why it can't be used.
fn width(arguments: &Map<String, Value>) -> Result<Option<f64>, String> {
    let Some(value) = arguments.get("width") else { return Ok(None) };
    match value.as_f64() {
        Some(number) if (ImageRecord::MINIMUM_WIDTH..=ImageRecord::MAXIMUM_WIDTH).contains(&number) => Ok(Some(number.round())),
        _ => Err(format!("`width` is a number of points from {} to {}.", ImageRecord::MINIMUM_WIDTH as i64, ImageRecord::MAXIMUM_WIDTH as i64)),
    }
}

impl<'a> ToolProvider<Turn<'a>> for ImageTools {
    fn instructions(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Option<String> {
        if self.video {
            return Some(format!(
                "Videos are clips on the user's board (MP4, MOV or M4V), kept apart from images. You hear in your context \
                 when one is connected to you, replaced or disconnected; video_read gives its size, length and {} \
                 frames sampled evenly through it. video_create puts a video file you made (a screen recording) on the \
                 board next to you, connected to you; video_replace swaps its clip, video_resize makes its card wider or \
                 narrower, video_remove takes it off the board. \
                 Give a file path; videos are never passed inline.",
                ImageFiles::READ_FRAMES
            ));
        }
        Some(
            "Images are pictures on the user's board. You hear in your context when one is connected to you, replaced \
             or disconnected; see its pixels with image_read. image_create puts a picture file you made (a screenshot, \
             a chart) on the board next to you, connected to you; image_replace swaps the picture of a connected image, \
             image_resize makes its card wider or narrower, image_remove takes one off the board. Several pictures that \
             belong together (the screens of a flow, variants to compare) make one gallery: image_create with `paths`, \
             or image_add onto a connected image; they stack on one card, and the user flips through them like slides \
             and marks them in one go. Give file paths; images are never passed inline. For videos use the video_ tools."
                .to_string(),
        )
    }

    fn tools(&self, _turn: &mut Turn<'a>, _caller: Uuid) -> Vec<ToolDefinition> {
        let (word, picture) = (self.word(), !self.video);
        let which = || {
            let mut properties = Map::new();
            properties.insert(word.to_string(), self.element_argument());
            properties
        };
        let mut read = which();
        if picture {
            read.insert("marks".into(), json!({"type": "string", "description": "The id of marks the user sent you on this image: the picture comes with those numbered areas drawn on it. Leave out for the picture as it is."}));
            read.insert("picture".into(), json!({"type": "integer", "description": "In a gallery, which picture, from 1 (the top one) up. Leave out for the top one."}));
        }
        let mut replaced = which();
        replaced.insert("path".into(), self.path_argument());
        replaced.insert("width".into(), self.width_argument());
        let mut resized = which();
        resized.insert("width".into(), self.width_argument());
        let mut created = Map::new();
        created.insert("path".into(), self.path_argument());
        if picture {
            created.insert("paths".into(), paths_argument("Several picture files for one gallery, in the order the user flips through them; instead of `path`."));
        }
        created.insert("name".into(), json!({"type": "string", "description": format!("Its title, e.g. `{}`. “{}” when left out.", if picture { "Login screen" } else { "Signup flow" }, self.title())}));
        created.insert("width".into(), self.width_argument());
        let mut added = which();
        added.insert("paths".into(), paths_argument("The picture files to stack under the ones it has, in order."));
        let mut tools = vec![
            ToolDefinition::with_schema(
                &format!("{word}_create"),
                if picture { "Puts a picture file on the board next to you, connected to you; several make one gallery." } else { "Puts a video file on the board next to you, connected to you. It never plays on its own." },
                json!({"type": "object", "properties": created, "required": if picture { json!([]) } else { json!(["path"]) }}),
            ),
            ToolDefinition::with_schema(
                &format!("{word}_read"),
                &if picture { "Shows you the pixels of a connected image.".to_string() } else { format!("Gives a connected video's size and length and {} frames sampled evenly through it.", ImageFiles::READ_FRAMES) },
                json!({"type": "object", "properties": read, "required": []}),
            ),
            ToolDefinition::with_schema(
                &format!("{word}_replace"),
                if picture { "Replaces the picture of a connected image with a file, keeping its card and name." } else { "Replaces the clip of a connected video with a file, keeping its card and name." },
                json!({"type": "object", "properties": replaced, "required": ["path"]}),
            ),
            ToolDefinition::with_schema(
                &format!("{word}_resize"),
                &format!("Makes the card of a connected {word} wider or narrower, keeping its proportion and place."),
                json!({"type": "object", "properties": resized, "required": ["width"]}),
            ),
            ToolDefinition::with_schema(&format!("{word}_remove"), &format!("Takes a connected {word} off the board."), json!({"type": "object", "properties": which(), "required": []})),
        ];
        if picture {
            tools.push(ToolDefinition::with_schema(
                "image_add",
                "Stacks more pictures on a connected image, making it a gallery the user flips through like slides.",
                json!({"type": "object", "properties": added, "required": ["paths"]}),
            ));
        }
        tools
    }

    fn call(&mut self, turn: &mut Turn<'a>, name: &str, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        let (word, video) = (self.word(), self.video);
        if name == format!("{word}_create") {
            return self.create(turn, arguments, caller, reply);
        }
        let element = match self.resolve(turn, arguments.get(word).and_then(Value::as_str), caller) {
            Ok(found) => found,
            Err(refusal) => return reply.send(ToolResult::error(refusal)),
        };
        let Some(record) = turn.image(element.id).cloned() else { return reply.send(ToolResult::error(format!("That {word} is gone."))) };
        let size = format!("{}×{}", record.pixel_size.width as i64, record.pixel_size.height as i64);
        match name.strip_prefix(word).unwrap_or(name) {
            "_add" if video => reply.send(ToolResult::error("Only pictures stack into a gallery.")),
            "_add" => {
                let stored = match self.store_pictures(turn, arguments, caller) {
                    Ok(stored) => stored,
                    Err(refusal) => return reply.send(ToolResult::error(refusal)),
                };
                let count = stored.len();
                turn.update_image(record.id, None, |image| image.stack.extend(stored.into_iter().map(Picture::from)));
                let total = record.stack.len() + 1 + count;
                reply.send(ToolResult::text(format!("Stacked {count} picture{} on “{}”; it is a gallery of {total}.", if count == 1 { "" } else { "s" }, record.name)))
            }
            "_read" if video => {
                let Some(tools) = turn.video_tools() else { return reply.send(ToolResult::error(NO_VIDEO_TOOLS)) };
                let data_folder = turn.data_folder.clone();
                // Off the main loop: ffmpeg takes its time.
                std::thread::spawn(move || {
                    let Some(frames) = ImageFiles::reading_video(&record.file, &data_folder, &tools) else {
                        return reply.send(ToolResult::error(format!("The video {} can't be read.", record.name)));
                    };
                    let (plural, verb) = if frames.len() == 1 { ("", "s") } else { ("s", "") };
                    let mut content = vec![ToolContent::Text(format!("{}, {size} pixels, {:.1} s. {} frame{plural} follow{verb}, each after the second it shows.", record.name, record.duration.unwrap_or(0.0), frames.len()))];
                    for (second, jpeg) in frames {
                        content.push(ToolContent::Text(format!("At {second:.2} s:")));
                        content.push(ToolContent::Image { data: jpeg, mime_type: "image/jpeg".into() });
                    }
                    reply.send(ToolResult::new(content))
                });
            }
            // shortcut: the marks' id is the marked copy's file name in the pictures folder, so any
            // agent that knows one can read it; keep a table of who was sent what if that matters.
            "_read" if arguments.get("marks").and_then(Value::as_str).is_some_and(|marks| !marks.trim().is_empty()) => {
                let marks = arguments.get("marks").and_then(Value::as_str).unwrap_or_default().trim();
                // A plain file name inside the pictures folder, never a path out of it.
                let plain = Path::new(marks).file_name().is_some_and(|name| name == marks) && marks != "..";
                reply.send(match plain.then(|| ImageFiles::reading(marks, &turn.data_folder)).flatten() {
                    Some((data, mime_type)) => ToolResult::new(vec![
                        ToolContent::Text(format!("{} with the user's marks drawn on it. The areas you were given are in the pixels of the picture itself, {size}.", record.name)),
                        ToolContent::Image { data, mime_type },
                    ]),
                    None => ToolResult::error(format!("There are no marks “{marks}”. See the picture without `marks`.")),
                })
            }
            "_read" => {
                let pictures = record.pictures();
                let number = arguments.get("picture").and_then(Value::as_u64).unwrap_or(1) as usize;
                let Some(picture) = number.checked_sub(1).and_then(|index| pictures.get(index)) else {
                    return reply.send(ToolResult::error(format!("“{}” has {} picture{}; `picture` is 1 to {}.", record.name, pictures.len(), if pictures.len() == 1 { "" } else { "s" }, pictures.len())));
                };
                let size = format!("{}×{}", picture.pixel_size.width as i64, picture.pixel_size.height as i64);
                let which = if pictures.len() == 1 { String::new() } else { format!(", picture {number} of {}", pictures.len()) };
                reply.send(match ImageFiles::reading(&picture.file, &turn.data_folder) {
                    Some((data, mime_type)) => ToolResult::new(vec![ToolContent::Text(format!("{}{which}, {size} pixels.", record.name)), ToolContent::Image { data, mime_type }]),
                    None => ToolResult::error(format!("The picture of {} can't be read.", record.name)),
                })
            }
            "_resize" => {
                let wide = match width(arguments) {
                    Ok(Some(wide)) => wide,
                    Ok(None) => return reply.send(ToolResult::error("Give the card's width with `width`.")),
                    Err(refusal) => return reply.send(ToolResult::error(refusal)),
                };
                let size = ImageRecord::card_size_wide(wide, record.pixel_size);
                turn.update_image(record.id, None, |image| image.frame.size = size);
                turn.image_frame_changed(record.id, record.frame);
                reply.send(ToolResult::text(format!("Resized “{}” to {}×{} points.", record.name, size.width as i64, size.height as i64)))
            }
            "_replace" => {
                let wide = match width(arguments) {
                    Ok(wide) => wide,
                    Err(refusal) => return reply.send(ToolResult::error(refusal)),
                };
                self.store_file(
                turn,
                arguments,
                caller,
                Box::new(move |turn: &mut Turn, stored: Result<Stored, String>| {
                    let stored = match stored {
                        Ok(stored) => stored,
                        Err(refusal) => return reply.send(ToolResult::error(refusal)),
                    };
                    // Removed while the file was copied: the copy goes too.
                    if turn.image(record.id).is_none() {
                        turn.remove_image_file(&stored.file);
                        return reply.send(ToolResult::error(format!("That {word} is gone.")));
                    }
                    let file = stored.file.clone();
                    turn.update_image(record.id, None, |image| {
                        image.file = stored.file;
                        image.pixel_size = stored.pixel_size;
                        image.duration = stored.duration;
                        image.frame.size = ImageRecord::card_size_wide(wide.unwrap_or(image.frame.width()), stored.pixel_size);
                    });
                    if let Some(delivered) = turn.delivered_images.get_mut(&(video, caller)) {
                        delivered.insert(record.id, (record.name.clone(), file));
                    }
                    reply.send(ToolResult::text(format!("Replaced the {} of “{}”.", if video { "clip" } else { "picture" }, record.name)))
                }),
                )
            }
            "_remove" => {
                let id = record.id;
                turn.remove_elements(
                    vec![id],
                    caller,
                    Box::new(move |turn, result| {
                        if !result.is_error {
                            if let Some(delivered) = turn.delivered_images.get_mut(&(video, caller)) {
                                delivered.remove(&id);
                            }
                        }
                        reply.send(result)
                    }),
                )
            }
            _ => reply.send(ToolResult::error(format!("Unknown tool “{name}”."))),
        }
    }

    /// One line per connected image the caller hasn't heard of as it is now: all of them when
    /// its session starts, then those connected, replaced or disconnected since. What the
    /// caller did itself isn't sent back.
    fn context(&mut self, turn: &mut Turn<'a>, caller: Uuid, event: &str) -> Option<String> {
        let key = (self.video, caller);
        let before = if event == "SessionStart" { HashMap::new() } else { turn.delivered_images.remove(&key).unwrap_or_default() };
        let mut now: HashMap<Uuid, (String, String)> = HashMap::new();
        let mut parts: Vec<String> = Vec::new();
        let (title, word) = (self.title(), self.word());
        for element in turn.bus.peers_of_kind(caller, &self.kind(), &turn.board) {
            let Some(record) = turn.image(element.id) else { continue };
            let current = (record.name.clone(), record.file.clone());
            now.insert(record.id, current.clone());
            let seen = before.get(&record.id);
            if seen == Some(&current) {
                continue;
            }
            let size = match record.stack.len() {
                0 => format!("{}×{}{}", record.pixel_size.width as i64, record.pixel_size.height as i64, record.duration.map(|duration| format!(", {duration:.1} s")).unwrap_or_default()),
                more => format!("a gallery of {} pictures; image_read's `picture` picks one", more + 1),
            };
            parts.push(match seen {
                Some(old) if old.1 != current.1 => format!("{title} “{}” has a new {} ({size}); see it with {word}_read.", record.name, if self.video { "clip" } else { "picture" }),
                Some(old) => format!("{title} “{}” is now called “{}”.", old.0, record.name),
                None => format!("{title} “{}” ({size}) is connected to you; see it with {word}_read.", record.name),
            });
        }
        parts.extend(before.iter().filter(|(id, _)| !now.contains_key(id)).map(|(_, gone)| format!("{title} “{}” is no longer connected to you.", gone.0)));
        turn.delivered_images.insert(key, now);
        (!parts.is_empty()).then(|| parts.join("\n"))
    }
}

impl ImageTools {
    fn create(&self, turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid, reply: Reply) {
        let (word, title, video) = (self.word(), self.title(), self.video);
        let only_agents = move || ToolResult::error(format!("Only agents on the board can add {word}s."));
        if turn.record(caller).is_none() {
            return reply.send(only_agents());
        }
        // The name first: a refused name must not leave a copied file behind.
        let trimmed = match BoardName::argument(arguments.get("name")) {
            Ok(name) => name.unwrap_or_default(),
            Err(error) => return reply.send(ToolResult::error(error.to_string())),
        };
        let wide = match width(arguments) {
            Ok(wide) => wide,
            Err(refusal) => return reply.send(ToolResult::error(refusal)),
        };
        let place = move |turn: &mut Turn, stored: Result<(Stored, Vec<Picture>), String>| {
            let (stored, stack) = match stored {
                Ok(stored) => stored,
                Err(refusal) => return reply.send(ToolResult::error(refusal)),
            };
            let Some(agent) = turn.record(caller).cloned() else {
                for file in std::iter::once(&stored.file).chain(stack.iter().map(|picture| &picture.file)) {
                    turn.remove_image_file(file);
                }
                return reply.send(only_agents());
            };
            let siblings = turn.images.iter().filter(|image| image.worktree == agent.worktree && image.organization_id() == agent.organization_id());
            let name = ImageRecord::unique_name(if trimmed.is_empty() { title } else { &trimmed }, siblings);
            let size = wide.map_or_else(|| ImageRecord::card_size(stored.pixel_size), |wide| ImageRecord::card_size_wide(wide, stored.pixel_size));
            let count = stack.len() + 1;
            let record = ImageRecord {
                id: Uuid::new(),
                worktree: agent.worktree.clone(),
                name: name.clone(),
                frame: Rect::at(turn.origin(&agent, size), size),
                file: stored.file,
                pixel_size: stored.pixel_size,
                organization: agent.organization,
                duration: stored.duration,
                stack,
            };
            let (id, file) = (record.id, record.file.clone());
            turn.insert_image(record, None);
            turn.made(id, caller);
            turn.connect(caller, id);
            turn.delivered_images.entry((video, caller)).or_default().insert(id, (name.clone(), file));
            reply.send(ToolResult::text(if count > 1 {
                format!("Added the gallery “{name}” of {count} pictures, connected to you.")
            } else {
                format!("Added {word} “{name}” ({}×{}), connected to you.", stored.pixel_size.width as i64, stored.pixel_size.height as i64)
            }))
        };
        // A gallery: the first picture on top, the rest stacked under it.
        if !video && arguments.get("paths").is_some_and(|paths| !paths.is_null()) {
            let stored = self.store_pictures(turn, arguments, caller).map(|mut stored| {
                let top = stored.remove(0);
                (top, stored.into_iter().map(Picture::from).collect())
            });
            return place(turn, stored);
        }
        self.store_file(
            turn,
            arguments,
            caller,
            Box::new(move |turn: &mut Turn, stored: Result<Stored, String>| place(turn, stored.map(|stored| (stored, Vec::new())))),
        )
    }

    /// The pictures at `paths` (or the one at `path`), stored in order; none are kept when one is refused.
    fn store_pictures(&self, turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid) -> Result<Vec<Stored>, String> {
        let paths: Vec<&str> = match arguments.get("paths") {
            Some(Value::Array(paths)) => paths.iter().map(|path| path.as_str().ok_or_else(|| "`paths` is a list of file paths.".to_string())).collect::<Result<_, _>>()?,
            Some(Value::Null) | None => arguments.get("path").and_then(Value::as_str).into_iter().collect(),
            Some(_) => return Err("`paths` is a list of file paths.".into()),
        };
        if paths.is_empty() {
            return Err("Give the picture files with `paths`.".into());
        }
        let mut stored: Vec<Stored> = Vec::new();
        for path in paths {
            match self.store_picture(turn, path, caller) {
                Ok(picture) => stored.push(picture),
                Err(refusal) => {
                    for picture in &stored {
                        turn.remove_image_file(&picture.file);
                    }
                    return Err(refusal);
                }
            }
        }
        Ok(stored)
    }

    /// The file at `path`, resolved against the caller's worktree and inspected once.
    fn inspect(&self, turn: &Turn, path: &str, caller: Uuid) -> Result<(PathBuf, Inspected), String> {
        let path = path.trim_matches(is_inline_space);
        if path.is_empty() {
            return Err(format!("Give the {}'s file with `path`.", if self.video { "video" } else { "picture" }));
        }
        let worktree = turn.record(caller).map(|record| record.worktree.clone()).unwrap_or_else(|| std::env::current_dir().unwrap_or_default().to_string_lossy().into_owned());
        let path = absolute(path, &worktree);
        let file = ImageFiles::inspect(&path).map_err(|failure| refusal(&failure, &path, self.video))?;
        // Each medium takes only its own files, so the agent's choice of tool is the card it
        // gets. The kind comes from the resolved file, decided once.
        let video = file.kind == Kind::Video;
        if video != self.video {
            let shown = path.display();
            return Err(if video { format!("{shown} is a video; put it on the board with video_create.") } else { format!("{shown} isn't a video; pictures go on the board with image_create.") });
        }
        Ok((path, file))
    }

    /// A picture file stored at once.
    fn store_picture(&self, turn: &Turn, path: &str, caller: Uuid) -> Result<Stored, String> {
        let (path, file) = self.inspect(turn, path, caller)?;
        ImageFiles::store_picture(&file, &turn.data_folder).map_err(|failure| refusal(&failure, &path, false))
    }

    /// The file at `path`, stored with `ImageFiles`: a picture at once, a video on a thread of
    /// its own, `then` hearing of it back on the main loop.
    fn store_file(&self, turn: &mut Turn, arguments: &Map<String, Value>, caller: Uuid, then: Storing) {
        let path = arguments.get("path").and_then(Value::as_str).unwrap_or("");
        if !self.video {
            let stored = self.store_picture(turn, path, caller);
            return then(turn, stored);
        }
        let (path, file) = match self.inspect(turn, path, caller) {
            Ok(found) => found,
            Err(refusal) => return then(turn, Err(refusal)),
        };
        let (tools, data_folder, handle) = (turn.video_tools(), turn.data_folder.clone(), turn.handle.clone());
        std::thread::spawn(move || {
            let stored = ImageFiles::store_video(&file, &data_folder, tools.as_ref()).map_err(|failure| refusal(&failure, &path, true));
            handle.post(move |orchestrator: &mut Orchestrator, server| then(&mut orchestrator.turn(server), stored));
        });
    }

    fn resolve(&self, turn: &Turn, name: Option<&str>, caller: Uuid) -> Result<Element, String> {
        let word = self.word();
        let images = turn.bus.peers_of_kind(caller, &self.kind(), &turn.board);
        if images.is_empty() {
            return Err(format!("No {word} is connected to you. Add one with {word}_create, or ask the user to connect one by drawing a line between it and your card."));
        }
        let names = || images.iter().map(|image| image.name.as_str()).collect::<Vec<_>>().join(", ");
        if let Some(name) = name.map(|name| name.trim_matches(is_inline_space)).filter(|name| !name.is_empty()) {
            return find_element(name, &images).cloned().ok_or_else(|| format!("No {word} named “{name}” is connected to you. Connected: {}.", names()));
        }
        match images.as_slice() {
            [only] => Ok(only.clone()),
            _ => Err(format!("Several {word}s are connected; say which with `{word}`: {}.", names())),
        }
    }
}

/// Why the file at `path` wasn't stored, for the agent.
fn refusal(failure: &Failure, path: &Path, video: bool) -> String {
    let path = path.display();
    match failure {
        Failure::NotAFile => format!("{path} isn't a regular file (a folder, a device or a pipe)."),
        Failure::TooLarge => format!("{path} is larger than {} MB.", if video { ImageFiles::MAXIMUM_VIDEO_BYTES / 1024 / 1024 } else { 20 }),
        Failure::NotPlayable => format!("{path} isn't a video the board can play; use MP4, MOV or M4V."),
        Failure::NotAnImage => format!("{path} isn't an image."),
        Failure::Missing => format!("There is no file at {path}."),
        Failure::NoVideoTools => NO_VIDEO_TOOLS.to_string(),
        Failure::Other(error) => format!("{path} couldn't be stored: {error}"),
    }
}
