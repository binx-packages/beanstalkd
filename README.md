# beanstalkd

A [Beanstalkd](https://beanstalkd.github.io) client for [BinX](https://github.com/binx-lang/compiler), written in BinX.

```sh
binx add github.com/binx-packages/beanstalkd
```

```
import beanstalkd

fn main() -> ! {
  let q = beanstalkd.connect("beanstalk://localhost:11300")?

  // A producer puts jobs in a tube...
  q.put("emails", "\{\"to\": \"ana@example.com\"}")?

  // ...and a worker takes them, one at a time.
  q.watch(["emails"])?
  match q.reserve_within(5_000)? {
    some(job) -> {
      print(job.text())
      q.delete(job.id)?
    }
    none -> print("nothing in 5 seconds")
  }

  q.close()
}
```

What it does, in short:

- **Every command of the protocol**: put, reserve (with a time limit, or a job by its id), delete, release, bury, touch, kick, peek, the counters (`stats`), the tubes, pausing a tube.
- **Names checked before they're sent**: a tube's name can never add a second command.
- **A pool** that many processes share, for putting and looking, and **`acquire`** for a worker's own connection.
- **Time limits**, and **tracing** for OpenTelemetry.
- **Failures with a kind** (`NotFound` for a job that isn't there, `Unavailable` for a server out of memory or draining...).
- Tested against **Beanstalkd 1.12 and 1.13**, with every line of the package run by the tests.

An example that uses most of it: [examples/emails.bx](examples/emails.bx).

## Contents

- [Connecting](#connecting)
- [Putting jobs](#putting-jobs)
- [Working on jobs](#working-on-jobs)
- [Looking](#looking)
- [The pool](#the-pool)
- [Time limits](#time-limits)
- [Failures](#failures)
- [Tracing](#tracing)
- [Compared with Go and Rust](#compared-with-go-and-rust)
- [Server versions](#server-versions)
- [Tests](#tests)
- [License](#license)

## Connecting

`beanstalkd.connect(url) -> beanstalkd.Conn!` takes an address:

```
beanstalk://host:port?timeout=5000&connect_timeout=5
```

The port is 11300 unless said, `host:port` alone works too, and an IPv6 address goes in brackets (`beanstalk://[::1]:11300`).

| Setting | Means |
|---|---|
| `timeout` | Milliseconds to wait for each answer; 0 (the default) waits as long as it takes |
| `connect_timeout` | Seconds to wait for the connection; 0 (the default) is the system's limit |

`q.close()` closes the connection: the jobs it reserved go back to their tubes at once. Beanstalkd has no passwords and no TLS: keep it on a private network.

## Putting jobs

```
let id = q.put("emails", body)?                                     // the usual settings
let id = q.put_with("emails", body, beanstalkd.settings().with_priority(1).delay(30_000))?
let id = q.put_bytes("images", raw)?                                // a body that isn't text
```

A job's settings:

| Setting | Means | Default |
|---|---|---|
| `with_priority(p)` | 0 is the most urgent, up to 4294967295 | 1024 |
| `delay(ms)` | How long before it's ready | 0 |
| `time_to_run(ms)` | How long a worker may hold it before Beanstalkd gives it to another | 60 seconds |

Times are in milliseconds, as everywhere in BinX, and rounded up to the whole seconds Beanstalkd counts (a time to run is at least 1 second).

## Working on jobs

A worker watches the tubes it takes jobs from, then reserves them one at a time. A reserved job belongs to the connection that reserved it.

```
q.watch(["emails", "sms"])?            // these tubes, and only these

while true {
  let job = q.reserve()?               // waits as long as it takes
  match send(job.text()) {
    ok -> q.delete(job.id)?            // done
    err(_) -> q.bury(job.id, 1024)?    // aside, to look at later
  }
}
```

| Function | Does |
|---|---|
| `q.watch(tubes)` | Takes jobs from these tubes, and only these (`default` too only if listed). |
| `q.watched()` | The tubes it takes jobs from. |
| `q.reserve()` | The next job, waiting as long as it takes. |
| `q.reserve_within(ms)` | The next job, or `none` if none came in time. |
| `q.reserve_job(id)` | That job itself, whatever its state, or `none` (Beanstalkd 1.12 and later). |
| `q.delete(id)` | Done with it: deleted. |
| `q.release(id, priority, delay_ms)` | Back to its tube, to be tried again (after a delay: a simple backoff). |
| `q.bury(id, priority)` | Aside until it's kicked: for jobs that keep failing. |
| `q.touch(id)` | More time: its time to run starts again. |
| `job.id`, `job.text()`, `job.body` | Its id, its body as text, its body as Bytes. |

When a worker holds a job whose time is nearly up, `reserve` fails with `Conflict` and the field `code` set to `DEADLINE_SOON`: touch the job, or finish it.

## Looking

| Function | Gives |
|---|---|
| `q.peek(id)` | A job by its id, without reserving it, or `none`. |
| `q.peek_ready(tube)`, `q.peek_delayed(tube)`, `q.peek_buried(tube)` | The next job of that kind in the tube, or `none`. |
| `q.kick(tube, bound)` | Moves up to `bound` jobs back to ready (buried ones if there are any, delayed ones otherwise): how many moved. |
| `q.kick_job(id)` | Moves one buried or delayed job back to ready. |
| `q.stats()` | The server's counters, as a `Map[String, String]` (`current-jobs-ready`, `version`...). |
| `q.stats_job(id)` | A job's state (`state`, `tube`, `pri`, `time-left`, `reserves`...), or `none`. |
| `q.stats_tube(tube)` | A tube's counters, or `none` if it doesn't exist. |
| `q.tubes()` | Every tube. |
| `q.pause_tube(tube, ms)` | No jobs from that tube for a while. |

Looking at a tube's jobs (`peek_ready` and the like, `kick`) or putting one in it makes the tube exist, as in Beanstalkd itself.

## The pool

```
let q = beanstalkd.pool("beanstalk://localhost:11300", 10)?
spawn handle(q, request)    // each process puts with q as usual
```

A pool is shared by many processes: each call borrows one of up to `size` real connections and gives it back. A connection that comes back broken is closed and replaced, and one held by a process that crashes is closed, so the jobs it reserved go back to their tubes. The first connection opens at once, so a wrong address fails right away.

A reserved job belongs to one connection, so `watch` and `reserve` are refused on the pool. A worker takes a connection of its own with `q.acquire()`, and gives it back with `close()`; it comes back to the pool watching `default` alone, as a new connection would.

```
let w = q.acquire()?
w.watch(["emails"])?
let job = w.reserve()?
...
w.close()
```

## Time limits

`timeout` in the address, or `q.with_timeout(ms)` for a copy of the connection, is how long the server has to take a command, and then to answer it. Past it the call fails with `Unavailable`, and the connection can't be used again, since a late answer would be taken for the next command's. `reserve_within(ms)` waits its own time on top of that, and `reserve()` waits as long as it takes.

## Failures

| Kind | When |
|---|---|
| `NotFound` | No such job, or another connection holds it; no such tube (`pause_tube`). |
| `Invalid` | A tube's name, a priority, a time or an address that isn't right, a job bigger than the server takes (`beanstalkd -z`), `watch` or `reserve` on a pool. |
| `Conflict` | `DEADLINE_SOON`: a job this connection holds is nearly out of time. |
| `Unavailable` | The server is out of memory (a put or release then buries the job: its id is in the field `id`), draining, unreachable, closed the connection, or didn't answer in time. |
| `Failed` | Anything else: an answer this client doesn't know, or the server's internal error. |

The server's own word is in the field `code` (`BURIED`, `DRAINING`, `OUT_OF_MEMORY`...).

## Tracing

`q.traced(start, end)` gives a copy of the connection (or pool) that reports each command, with OpenTelemetry's attribute names: `messaging.system` (`beanstalkd`), `messaging.operation.name` (`put`, `reserve`, `delete`...), `messaging.destination.name` (the tube, when there's one), `server.address` and `server.port`. `end` gets `messaging.message.id` when the answer names a job, and `error.type` and `error.message` when it failed. The [observe](https://github.com/binx-packages/observe) package turns them into spans.

## Compared with Go and Rust

| | beanstalkd | [go-beanstalk](https://github.com/beanstalkd/go-beanstalk) (Go) | [beanstalkc](https://crates.io/crates/beanstalkc) (Rust) |
|---|---|---|---|
| Every command (put, reserve, delete, release, bury, touch, kick, peek, stats, pause) | ✅ | ✅ | ✅ |
| `reserve-job` (1.12) | ✅ | ✅ | ❌ |
| Watching a set of tubes | ✅ `watch` | ✅ `TubeSet` | ✅ `watch`, `ignore` |
| Time limits per answer | ✅ | ❌ (for connecting only) | ❌ (for connecting only) |
| Tube names checked before sending | ✅ | ✅ | ❌ |
| A new connection after one breaks | ✅ (the pool replaces it) | ❌ | ✅ `reconnect` |
| A pool shared by processes | ✅ | ❌ | ❌ |
| Jobs given back when a holder crashes | ✅ (the pool closes its connection) | ❌ | ❌ |
| Tracing (OpenTelemetry) | ✅ | ❌ | ❌ |
| Unix sockets | ❌ (not in BinX's `net` yet) | ✅ (`Dial("unix", path)`) | ❌ |

## Server versions

The package speaks Beanstalkd's text protocol, the same since 1.0. To keep working with versions that don't exist yet, it reads every answer the protocol names and says clearly when one is new to it. Its tests run against Beanstalkd 1.12 and 1.13 (the latest) on every change, and once a week even when nothing changed.

## Tests

```sh
./test.sh                                 # Beanstalkd 1.13
BEANSTALKD_VERSION=1.12 ./test.sh         # the other one
./test.sh --all                           # both, one after the other
```

`test.sh` starts the server in Docker, runs every test with coverage, then runs [examples/emails.bx](examples/emails.bx). Less than 100% of the package's lines run is a failure. What a healthy server never answers (out of memory, draining, an answer the protocol doesn't name, a server that stops answering) is checked against pretend servers (`tests/wire_test.bx`).

## License

Apache License, Version 2.0: see [LICENSE](LICENSE) and [NOTICE](NOTICE).
