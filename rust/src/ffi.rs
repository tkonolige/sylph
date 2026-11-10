use anyhow::{anyhow, Result};
use crossbeam_channel::{unbounded, Receiver, Sender, TryRecvError};
use mlua::prelude::*;
use mlua::{UserData, Value};
use std::thread;

use super::matcher::*;
use std::collections::HashMap;

#[derive(Debug)]
enum Command {
    Query {
        query: String,
        context: String,
        num_results: usize,
        id: usize,
    },
    // Pass more lines to a query. Carries the id of the query it belongs to:
    // lines from a provider that has been superseded must not reach a newer
    // query.
    Feed {
        id: usize,
        lines: Vec<OwnedLine>,
    },
    // Mark a given string as chosen, increases score for this string
    Update(String),
    // Finish this query, return results
    Done {
        id: usize,
    },
    // Abandon a query. Nothing is published for it.
    Cancel {
        id: usize,
    },
}

/// Wakes the lua side by writing one byte to the notification pipe. The
/// descriptor belongs to the lua side; this only ever borrows it, and a failed
/// write is not an error:
///
/// - a full pipe is already readable, so a wakeup is pending anyway;
/// - a closed pipe means nobody is waiting for results anymore.
#[cfg(unix)]
fn notify(fd: i32) {
    use std::io::Write;
    use std::os::unix::io::FromRawFd;

    if fd < 0 {
        return;
    }
    // ManuallyDrop: closing the file would close a descriptor we do not own.
    let mut file = std::mem::ManuallyDrop::new(unsafe { std::fs::File::from_raw_fd(fd) });
    let _ = file.write_all(b"\x01");
}

#[cfg(not(unix))]
fn notify(_fd: i32) {}

/// Wakes the lua side when the worker goes away (shutdown or panic), so a
/// pending query cannot wait forever for a result that will never arrive.
struct NotifyOnDrop(i32);

impl Drop for NotifyOnDrop {
    fn drop(&mut self) {
        notify(self.0);
    }
}

/// Hands results to the lua side on the main loop.
struct Publisher {
    result_send: Sender<(usize, Result<Vec<Match>>)>,
    notify_fd: i32,
}

impl Publisher {
    /// Publishes a result. The receiver may be gone when the plugin is shutting
    /// down, in which case there is nothing left to do.
    fn publish(&self, id: usize, result: Result<Vec<Match>>) {
        let _ = self.result_send.send((id, result));
        notify(self.notify_fd);
    }
}

/// Runs one query to completion on the worker thread.
///
/// Input is processed in bounded chunks so that new commands are picked up
/// between them. Commands tagged with a different query id belong to a
/// superseded provider and are dropped, which keeps a slow provider from
/// feeding lines into a newer query.
///
/// Returns the command that should be handled by the outer loop because it
/// abandons this query (a newer query, or an update); `None` means the query is
/// finished, cancelled, or the lua side went away.
fn run_query(
    matcher: &mut Matcher,
    command_recv: &Receiver<Command>,
    publisher: &Publisher,
    query: String,
    context: String,
    num_results: usize,
    id: usize,
) -> Option<Command> {
    let mut inc_matcher = matcher.incremental_match(query, context, num_results as u64);

    loop {
        // Keep up with the lines fed so far. Progress::Done only means the
        // matcher has caught up with the input, not that the query is finished:
        // the query is only complete once the Done command arrives.
        if let Err(err) = inc_matcher.process(10000) {
            publisher.publish(id, Err(err));
            return None;
        }

        // Wait for the next command that concerns this query.
        loop {
            let cmd = match command_recv.recv() {
                Ok(cmd) => cmd,
                Err(_) => return None,
            };
            match cmd {
                c @ Command::Query { .. } => return Some(c),
                c @ Command::Update(_) => return Some(c),
                Command::Feed { id: feed_id, lines } if feed_id == id => {
                    inc_matcher.feed_lines(lines);
                    break; // more work, keep processing
                }
                Command::Done { id: done_id } if done_id == id => {
                    // Finalize without blocking: keep processing while no
                    // newer command is waiting.
                    loop {
                        match inc_matcher.process(10000) {
                            Err(err) => {
                                publisher.publish(id, Err(err));
                                return None;
                            }
                            Ok(Progress::Done(results)) => {
                                publisher.publish(id, Ok(results));
                                return None;
                            }
                            Ok(Progress::Working) => {}
                        }

                        match command_recv.try_recv() {
                            Ok(c @ Command::Query { .. }) => return Some(c),
                            Ok(c @ Command::Update(_)) => return Some(c),
                            Ok(Command::Cancel { id: cancel_id }) if cancel_id == id => {
                                return None
                            }
                            // Includes a Feed for this query: providers must not
                            // feed after done, so it is dropped.
                            Ok(_) => {}
                            Err(TryRecvError::Empty) => {}
                            Err(TryRecvError::Disconnected) => return None,
                        }
                    }
                }
                Command::Cancel { id: cancel_id } if cancel_id == id => return None,
                _ => {} // command for a superseded query
            }
        }
    }
}

/// Object holding a matcher running in a separate thread
pub struct ThreadedMatcher {
    command_ch: Sender<Command>,
    result_ch: Receiver<(usize, Result<Vec<Match>>)>,
    command_num: usize,
    alread_recvd: HashMap<usize, Result<Vec<Match>>>,
}

impl ThreadedMatcher {
    /// `notify_fd` is the write end of a pipe owned by the lua side (or -1).
    fn new(notify_fd: i32) -> Self {
        let (command_send, command_recv) = unbounded();
        let (result_send, result_recv) = unbounded::<(usize, Result<Vec<Match>>)>();
        thread::spawn(move || {
            let publisher = Publisher {
                result_send,
                notify_fd,
            };
            let _wake_on_exit = NotifyOnDrop(notify_fd);

            let mut matcher = match Matcher::new() {
                Ok(matcher) => matcher,
                Err(err) => {
                    eprintln!("{}", err);
                    publisher.publish(0, Err(err));
                    return;
                }
            };

            // Commands that abandon the active query are re-dispatched here.
            let mut requeue: Option<Command> = None;
            loop {
                let cmd = match requeue.take() {
                    Some(cmd) => cmd,
                    None => match command_recv.recv() {
                        Ok(cmd) => cmd,
                        // the lua side dropped the matcher
                        Err(_) => return,
                    },
                };
                match cmd {
                    Command::Query {
                        query,
                        context,
                        num_results,
                        id,
                    } => {
                        requeue = run_query(
                            &mut matcher,
                            &command_recv,
                            &publisher,
                            query,
                            context,
                            num_results,
                            id,
                        );
                    }
                    Command::Update(path) => matcher.update(&path),
                    // no active query: a superseded provider feeding or
                    // finishing late
                    Command::Feed { .. } | Command::Done { .. } | Command::Cancel { .. } => {}
                }
            }
        });
        ThreadedMatcher {
            command_ch: command_send,
            result_ch: result_recv,
            command_num: 0,
            alread_recvd: HashMap::new(),
        }
    }

    fn query<L: Line>(&mut self, query: &str, context: &str, num_results: usize) -> usize {
        self.command_num += 1;
        let _ = self.command_ch.send(Command::Query {
            query: query.to_string(),
            context: context.to_string(),
            num_results,
            id: self.command_num,
        });
        self.command_num
    }

    fn feed<L: Line>(&mut self, id: usize, lines: &[L]) {
        let _ = self.command_ch.send(Command::Feed {
            id,
            lines: lines
                .iter()
                .map(|l| OwnedLine {
                    path: l.path().to_string(),
                    line: l.line().to_string(),
                })
                .collect(),
        });
    }

    fn done(&mut self, id: usize) {
        let _ = self.command_ch.send(Command::Done { id });
    }

    fn cancel(&mut self, id: usize) {
        let _ = self.command_ch.send(Command::Cancel { id });
    }

    fn get_result(&mut self, command_num: usize) -> Option<Result<Vec<Match>>> {
        if let Some(result) = self.alread_recvd.remove(&command_num) {
            return Some(result);
        }
        loop {
            match self.result_ch.try_recv() {
                Ok((0, result)) => return Some(result),
                Ok((id, result)) if id == command_num => return Some(result),
                // results of superseded queries are of no interest
                Ok((id, _)) if id < command_num => {}
                Ok((id, result)) => {
                    // keep it for the query that asked for it
                    self.alread_recvd.insert(id, result);
                    return Some(Err(anyhow!("expired command")));
                }
                Err(TryRecvError::Empty) => return None,
                Err(TryRecvError::Disconnected) => {
                    return Some(Err(anyhow!("Processing thread has died")))
                }
            }
        }
    }

    fn update(&self, path: &str) {
        self.command_ch
            .send(Command::Update(path.to_string()))
            .unwrap();
    }
}

impl FromLua for OwnedLine {
    fn from_lua(value: Value, _: &Lua) -> mlua::Result<Self> {
        match value {
            Value::Table(tbl) => {
                let line = tbl.get("line")?;
                let path = match tbl.get("location")? {
                    Value::Table(loc_tbl) => loc_tbl.get("path"),
                    x => Err(mlua::Error::FromLuaConversionError {
                        from: x.type_name(),
                        to: "location".to_string(),
                        message: Some("expected table".to_string()),
                    }),
                }?;
                Ok(OwnedLine { path, line })
            }
            _ => Err(mlua::Error::FromLuaConversionError {
                from: value.type_name(),
                to: "OwnedLine".to_string(),
                message: Some("expected table".to_string()),
            }),
        }
    }
}

impl IntoLua for Match {
    fn into_lua(self, lua: &Lua) -> mlua::Result<Value> {
        let x = vec![
            ("index", self.index.into_lua(lua)?),
            ("score", self.score.into_lua(lua)?),
            ("context_score", self.context_score.into_lua(lua)?),
            ("query_score", self.query_score.into_lua(lua)?),
            ("frequency_score", self.frequency_score.into_lua(lua)?),
        ];
        lua.create_table_from(x.into_iter())
            .map(|x| Value::Table(x))
    }
}

impl UserData for ThreadedMatcher {
    fn add_methods<'lua, M: LuaUserDataMethods<Self>>(methods: &mut M) {
        methods.add_method_mut("query", |_, this, vals| {
            let (query, context, num_results): (String, String, usize) = vals;
            let command_num = this.query::<OwnedLine>(&query, &context, num_results);
            Ok(command_num)
        });
        methods.add_method_mut("feed", |_, this, vals: (usize, Vec<OwnedLine>)| {
            let (id, lines) = vals;
            this.feed::<OwnedLine>(id, &lines);
            Ok(())
        });
        methods.add_method_mut("done", |_, this, id: usize| {
            this.done(id);
            Ok(())
        });
        methods.add_method_mut("cancel", |_, this, id: usize| {
            this.cancel(id);
            Ok(())
        });
        methods.add_method_mut("get_result", |lua, this, vals| {
            let (command_num,) = vals;
            match this.get_result(command_num) {
                None => Ok((Value::Nil, Value::Nil)),
                Some(Ok(mtchs)) => Ok((mtchs.into_lua(lua)?, Value::Nil)),
                Some(Err(err)) => Ok((Value::Nil, err.to_string().into_lua(lua)?)),
            }
        });
        methods.add_method("update", |_, this, s| {
            let s: String = s;
            this.update(&s);
            Ok(())
        });
    }
}

fn threaded_matcher(_: &Lua, notify_fd: Option<i32>) -> LuaResult<ThreadedMatcher> {
    Ok(ThreadedMatcher::new(notify_fd.unwrap_or(-1)))
}

#[lua_module]
fn filter(lua: &Lua) -> LuaResult<LuaTable> {
    let exports = lua.create_table()?;
    exports.set("threaded_matcher", lua.create_function(threaded_matcher)?)?;
    Ok(exports)
}
