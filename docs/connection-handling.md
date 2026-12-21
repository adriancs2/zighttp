# How zighttp Handles Connections

*...and why it protects your web app from floods.*

[<- Back to README](../README.md)

---

## Contents

1. [The short version](#1-the-short-version)
2. [The cast: who does what](#2-the-cast-who-does-what)
3. [A day in the life of a connection](#3-a-day-in-the-life-of-a-connection)
4. [What the waiting room buys you (and what it does not)](#4-what-the-waiting-room-buys-you-and-what-it-does-not)
5. [When requests flood in](#5-when-requests-flood-in)
6. [The workers are a dam](#6-the-workers-are-a-dam)
7. [How a server collapses from the inside out](#7-how-a-server-collapses-from-the-inside-out)
8. [The fix: long work becomes a background job](#8-the-fix-long-work-becomes-a-background-job)
9. [Questions that come up (async, SSE, background workers)](#9-questions-that-come-up-async-sse-background-workers)
10. [Tuning cheat sheet](#10-tuning-cheat-sheet)

---

## 1. The short version

* `zighttp` has **64 workers** (by default). A worker is an OS thread that reads a ready request, runs your handler synchronously, and sends the response.
* A connection that is **waiting for the client** (between clicks, after a user walks away, or while a slow client trickles in headers) **does not hold a worker**. It waits in a **parking lot** watched by one thread via `WSAPoll` (Windows) or `poll` (Linux/macOS).
* 64 workers can therefore serve hundreds or thousands of open connections, as long as each request's handler work is short.
* The 64-worker limit is also a **dam**: no matter how many requests arrive, at most 64 run inside your application at once. That protects your CPU, database, and external APIs from being flooded.
* If the dam fills up, the cause is almost always **inside your app**: something takes too long. Widening the front gate does not make slow work finish sooner; making the work shorter, or moving it to a background job, does.

---

## 2. The cast: who does what

```text
                     +------------------------------------------+
 browsers --connect->|  ACCEPTOR      takes new TCP connections |
                     +--------------------+---------------------+
                                          v
                     +------------------------------------------+
                     |  PARKING LOT   1 thread, watches every   |<----------+
                     |                waiting socket (WSAPoll / |           |
                     |                poll) + UDP loopback wake |           |
                     +--------------------+---------------------+           |
                                          | "bytes ready!"                  | keep-alive:
                                          v                                 | returns to
                     +------------------------------------------+           | wait for the
                     |  WORKERS (64)  read request -> run your  |-----------+ next click
                     |                handler -> send response  |
                     +------------------------------------------+
```

| Who | Threads | Job |
|---|---|---|
| **Acceptor** | 1 per binding | Accepts new TCP connections (`src/server/http_server.zig`), enforces `max_connections` (`503`), and hands sockets to the parking lot. |
| **Parking lot** | 1 | Holds every idle or trickling connection (`src/server/parking.zig`). Watches all parked sockets plus a loopback UDP waker via `WSAPoll`/`poll` (`src/server/poller.zig`). Sends ready sockets to the worker queue and closes expired ones (`408` if partial headers arrived). |
| **Workers** | 64 (`workers`) | Pop a ready connection from `WorkQueue`, parse the request, run your handler, write the response, and return keep-alive connections to the parking lot (`src/server/connection.zig`). |
| **Your handler** | Runs on a worker | Plain synchronous Zig: `fn route(ctx: *zighttp.HttpContext) !void` or ambient `fn route() !void`. |

Think of a government office: the **doorman** (acceptor) lets people in. The **waiting room** (parking lot) has one attendant watching all seats; nobody occupies a clerk while still filling out their form. When a form is ready, the next free **clerk** (worker) serves it and sends the visitor back to the waiting room in case they have another request.

---

## 3. A day in the life of a connection

### Example 1: a visitor clicks around, then leaves

```text
time      what happens                                           who holds the connection
-------   ----------------------------------------------------   ------------------------
0.000 s   Browser connects.                                      acceptor -> parking lot
0.002 s   Browser sends "GET /products".                         parking lot sees bytes
0.002 s   Worker #7 reads request, runs handler (3 ms), writes.  worker #7
0.005 s   Keep-alive: worker #7 is free immediately.             parking lot
          ... user reads page for 4 seconds ...                  parking lot (0 workers!)
4.005 s   User clicks "GET /products/42".                        parking lot sees bytes
4.005 s   Worker #22 serves it (4 ms), returns it to wait.       parking lot
9.009 s   keep_alive_timeout_ms (5 s) passes: closed cleanly.    closed
```

Workers held this connection for **7 ms out of 9 seconds**.

### Example 2: silent or slowloris clients

* **Silent client:** Connects and sends nothing. Stays in the parking lot until `header_timeout_ms` (10 s) expires, then is closed. **Zero worker threads used.**
* **Slowloris client:** Sends headers a few bytes at a time. Each fragment is read in microseconds and parked again. If the full head does not arrive within `header_timeout_ms`, the client receives `408 Request Timeout` and is closed.
* **Without parking (`park_idle_connections = false`):** Each worker keeps its connection for its full lifetime (simpler, no OS poll loop, but idle visitors occupy workers).

---

## 4. What the waiting room buys you (and what it does not)

* **What it removes:** The cost of *waiting for the client* (idle keep-alive, slow networks, abandoned tabs). Even with only 2 workers and 14 idle connections open, new requests are answered immediately (verified in `tests/server_tests.zig`).
* **What it cannot remove:** The cost of *your handler's real work*.

```text
requests completed per second  =  workers  /  seconds of work per request

64 workers,  0.005 s per request  ->  12,800 req/s
64 workers,  0.200 s per request  ->     320 req/s
64 workers, 10.000 s per request  ->     6.4 req/s
```

**Opening the front gate wider does not make work finish sooner.** Whatever takes 10 seconds still takes 10 seconds, whether the server is synchronous or asynchronous, has 64 workers or 64,000 open connections. The front gate decides how many people can *wait*; the work decides how fast they are *served*.

---

## 5. When requests flood in

Suppose a page takes 10 seconds to generate and arrives at 20 requests/sec while capacity is 6.4 requests/sec (`64 / 10`):

* The backlog grows by **13.6 requests every second**.
* With `zighttp`, the queue forms **in front of the 64 workers**: your app keeps working at steady full speed on 64 requests at a time.
* With an unbounded asynchronous server, the flood collects **inside your app**: thousands of requests all in progress simultaneously, competing for the same CPU, database, and external APIs.

---

## 6. The workers are a dam

### 6.1 Protecting the CPU
Real computation (generating reports, resizing images, compression) needs CPU cores. With a 64-worker dam, jobs get real CPU slices and finish promptly. Without a dam, 2,000 jobs fight over 8 cores, memory fills with half-finished work, and nobody finishes on time.

### 6.2 Protecting your database and external APIs
Even when a handler is mostly *waiting* on a database or third-party API, the downstream system is not infinite:

* A database has a limited connection pool and a limited number of queries it can run well at once. **If the database offers 128 connections, then even on an asynchronous server accepting thousands of requests, that 128-connection pool simply becomes the new dam.** Pushing 2,000 simultaneous queries through makes every query slow, locks tables longer, and can bring down other apps sharing that database.
* External APIs have rate limits; flooding them gets you throttled (`429`) or billed.
* **If a flood does not hit your app, it hits whatever your app calls.**

---

## 7. How a server collapses from the inside out

```text
   1. App is slow (CPU, DB, or external API overloaded)
        |
        v
   2. Requests take longer -> more pile up concurrently
        |
        v
   3. Browser spins with no feedback -> users click Refresh; clients retry
        |
        v
   4. More requests arrive while server still computes abandoned work
        |
        +-----> back to 1, worse every cycle (congestive collapse)
```

### `max_connections`: the spillway
When total open connections reach `max_connections` (default 10,000), new connections immediately receive `HTTP/1.1 503 Service Unavailable` and close without touching a worker. An instant "busy, try again" is far kinder than a 2-minute frozen spinner.

### A full dam is a signal
If workers stay saturated, `zighttp` is doing its job and telling you something inside your app is slow:

| Symptom | Where to look |
|---|---|
| CPU at 100% | Heavy computation in a handler: cache it or move it to a background job |
| CPU low, requests slow | Waiting on DB queries (missing indexes?), external API, or a `Mutex` |
| Only some routes slow | Profile that specific handler |

---

## 8. The fix: long work becomes a background job

**Rule of thumb:** Any task that predictably takes longer than **5 to 10 seconds** (for example: 1 s DB query + 2.5 s PDF generation + 2.5 s cloud storage upload) should not run inside an HTTP request. Split it into three pieces:

```text
 browser                    HTTP worker (microseconds)       background workers (e.g. 4)
 -------                    --------------------------       ---------------------------
 POST /report/start  -----> create job #17 in tracker
                            push #17 to bounded queue  ----> worker takes #17, runs the
 <-- 202 {"id":17}          returns immediately              6-10 s of real work
 connection free

 every 2 s:
 GET /report/status?id=17 -> read tracker #17                updates progress 30% -> 60%
 <-- {"progress":30}         returns in microseconds
```

* Keep the background pool **fixed** (sized to your CPU cores or downstream limit) with a **bounded queue** (return `503` if full). Never spawn unbounded `std.Thread.spawn` threads per request.
* Check the job owner on every status request, and expire old completed jobs from an in-memory tracker.

---

## 9. Questions that come up (async, SSE, background workers)

### "Do background jobs use up my 64 HTTP workers?"
**No.** Background workers are separate threads started at launch:

```text
1 acceptor + 1 parking lot + 64 HTTP workers + 4 background workers
                              ^ short requests  ^ long jobs only
```

Starting a job or polling its status uses an HTTP worker for microseconds, leaving all 64 HTTP workers free for normal traffic even when all background workers are 100% busy.

### "Shouldn't I just use an async framework instead?"

Use an async server if your app relies heavily on **Server-Sent Events (SSE), WebSockets, or hundreds/thousands of simultaneous long-lived streams** (chat, live dashboards), or if it fans out I/O across many independent downstreams at very high concurrency. Each open SSE stream in `zighttp` holds one HTTP worker thread until the stream closes, so an application built around many concurrent SSE streams is the wrong fit for `zighttp` and belongs on an async server.

For normal web requests and slow multi-step tasks (such as a database query, PDF generation, and cloud upload taking more than 5 seconds), good UX already pushes you to return `202` ("in progress") immediately and run the work in a background worker, **even in an async framework**. Once the HTTP layer only queues the job and answers short status polls, sync and async behave essentially the same: both finish the HTTP request in microseconds and free the worker right away.

Async makes *waiting* cheaper. It does not make *work* faster, and it does not come with a dam by default. Whatever model you choose, the engineering questions are the same: how long does the work take, what downstream limit does it depend on, and where does the queue form when demand exceeds capacity?

---

## 10. Tuning cheat sheet

| Situation | Recommendation |
|---|---|
| Normal website, fast handlers (< 100 ms) | Defaults (`workers = 64`, `park_idle_connections = true`) are fine |
| Many idle keep-alive visitors | Defaults are fine: idle sockets sit in the parking lot |
| Handlers mostly *wait* on DB/APIs that have spare capacity | Raise `workers` (e.g. 128 to 256) |
| Handlers do heavy *CPU* work | More HTTP workers will not help; move to a background pool sized to CPU cores |
| Any task > 5 to 10 seconds | Background job (`202`) + status polling ([§8](#8-the-fix-long-work-becomes-a-background-job)) |
| Behind Nginx / Caddy / IIS reverse proxy | Defaults are fine; proxy terminates TLS and holds browser connections |
| Cap total open sockets lower | Lower `max_connections`; excess gets `503` |
| Thousands of concurrent SSE / WebSocket streams | Use an async event-loop server (or route `/events` to a dedicated async service) |
| Simplest possible thread-per-connection model | Set `park_idle_connections = false` |

---

[<- Back to README](../README.md)
