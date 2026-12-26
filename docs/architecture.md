# Proposed Web Application Architecture for zighttp

> **Status: proposed.** This is a suggested way to structure a server-rendered web application on `zighttp`, not a set of rules. `zighttp` itself does not require any of it. Take what fits your project, and change what does not.
>
> This architecture carries forward the proven patterns from Pageless Web Forms (`cshttp`) and `rusthttp` into idiomatic Zig 0.17.1.

---

## Contents

1. Overview and principles
2. Project structure
3. Entry point and routing
4. Session and sign-in (`AppSession`)
5. API and JSON conventions
6. Composing HTML in Zig
7. Page template and static assets
8. JavaScript organisation
9. CSS organisation
10. Frontend to backend communication
11. Backend handlers and the HTTP-free core
12. Security baseline
13. Caching headers
14. Background tasks
15. Request lifecycle
16. Zig conventions for handlers

---

## 1. Overview and principles

**Server-rendered pages, composed directly in Zig.** Each request is answered by a handler that builds the complete HTML document in memory and writes it to `ctx.response`. There are no template files, no view engine, and no client-side SPA framework required. Pages become interactive with small external JavaScript files calling JSON or HTML-fragment endpoints.

| Principle | In practice |
|---|---|
| **One entry point** | Every dynamic request passes through one `route(ctx: *zighttp.HttpContext)` function |
| **Two routes per feature** | A page route (`/books`) that renders HTML, and an API route (`/bookapi`) that handles actions |
| **One handler per file** | `src/rh/book_page.zig`, `src/rh/book_api.zig` |
| **Thin handlers, HTTP-free core** | Handlers read request values and write responses; data access and business rules live in `src/repo/` with zero `HttpContext` dependency |
| **Short, synchronous handlers** | Any work predictably longer than ~5 to 10 seconds becomes a background job (§14) |
| **Explicit memory & errors** | Handlers use `errdefer`/`defer` and return `!void`; no hidden allocations or exceptions |

**Choose one access pattern per project.** `zighttp` supports explicit (`ctx: *zighttp.HttpContext`) and ambient (`Request.*` / `Response.*`) access. This guide uses the **explicit** pattern so every function signature clearly shows whether it touches HTTP state or allocator memory. The same architecture works with the ambient pattern; avoid mixing both arbitrarily in one codebase.

**Dependencies are the application's choice.** `zighttp` itself has zero external dependencies. Zig's standard library already includes `std.json` (JSON parsing/formatting), `std.crypto.hash.sha2.Sha256` (token hashing), and `std.crypto.random` (CSPRNG tokens), so you can build sessions and JSON APIs with zero extra packages.

---

## 2. Project structure

```text
build.zig
build.zig.zon
src/
    main.zig                 <-- server start-up and route()
    engine/                  <-- shared application plumbing
        config.zig           <-- settings loaded once at start-up
        api.zig              <-- JSON helpers, ApiError, Cache-Control decision
        guard.zig            <-- access checks (signed in, POST only)
        session.zig          <-- AppSession: ssid (RAM) / lsid (DB) cookies
        page_template.zig    <-- the HTML shell around every page
        static_asset.zig     <-- cache-busting <link>/<script> tags
        models.zig           <-- plain data structs (User, Book)
    rh/                      <-- request handlers: one per file
        home_page.zig
        login_page.zig
        book_page.zig        <-- page handler for /books
        book_api.zig         <-- API handler for /bookapi
        book_detail_page.zig <-- /book/{id}
        not_found_page.zig
    repo/                    <-- HTTP-free core: data access and business rules
        books.zig
        login_sessions.zig
wwwroot/                     <-- single static root (served only for /assets/)
    assets/                  <-- all public static folders live under /assets/
        css/    site.css, books.css, components/book-picker.css
        js/     site.js,  books.js,  components/book-picker.js
        images/ favicon.ico, logo.png
        acc/    (optional per-module subfolders: css/, js/, images/)
App_Data/                    <-- databases, uploads: never under wwwroot
```

**Naming:** Types are `PascalCase` (`Book`, `PageTemplate`); functions, fields, and files are `snake_case` (`book_page.zig`, `user_id`). Model field names match database columns and JSON keys so one name is used everywhere:

```zig
pub const Book = struct {
    id: u64,
    user_id: u64,
    title: []const u8,
};
```

---

## 3. Entry point and routing

`main.zig` starts the server and holds `route()`. Put **all** public static files (shared and per-module `css/`, `js/`, `images/`) inside one `/assets/` folder (`wwwroot/assets/`) and handle them with a **single `if` check** at the top of `route()`. Dynamic requests then skip filesystem lookups completely and go straight to the route branches.

```zig
const std = @import("std");
const zighttp = @import("zighttp");
const engine = @import("engine/mod.zig");
const rh = @import("rh/mod.zig");

pub fn main(init: std.process.Init) !void {
    try engine.config.init(init.gpa, init.io);

    var srv = try zighttp.HttpServer.bind(init.gpa, init.io, .{
        .bindings = &.{"127.0.0.1:8080"},
        .server_header = null, // omit Server fingerprint
        .log = zighttp.defaultLog,
    });
    try srv.run(route);
}

/// Single entry point: every request passes through here.
fn route(ctx: *zighttp.HttpContext) anyerror!void {
    var lower_buf: [256]u8 = undefined;
    const raw_path = ctx.request.path();
    const trimmed = std.mem.trimRight(u8, raw_path, "/");
    const path = if (trimmed.len <= lower_buf.len)
        std.ascii.lowerString(lower_buf[0..trimmed.len], trimmed)
    else
        trimmed;

    // 1. Single static file branch: all public folders live under /assets/
    if (std.mem.startsWith(u8, path, "/assets/")) {
        const has_version = ctx.request.queryString().get("v") != null;
        try ctx.response.setCacheControl(if (has_version)
            "public, max-age=31536000, immutable"
        else
            "public, no-cache");
        if (!zighttp.static_files.tryServe(ctx, "wwwroot")) {
            try rh.not_found_page.handle(ctx);
        }
        return;
    }

    // 2. Restore session for dynamic routes
    engine.session.restore(ctx); // ssid -> RAM, else lsid -> DB -> new ssid

    // 3. Application route dispatch
    if (path.len == 0 or std.mem.eql(u8, path, "/home")) {
        try rh.home_page.handle(ctx);
    } else if (std.mem.eql(u8, path, "/login")) {
        try rh.login_page.handle(ctx);
    } else if (std.mem.eql(u8, path, "/books")) {
        try rh.book_page.handle(ctx);
    } else if (std.mem.eql(u8, path, "/bookapi")) {
        try rh.book_api.handle(ctx);
    } else if (std.mem.eql(u8, path, "/favicon.ico")) {
        zighttp.static_files.serveFile(ctx, "wwwroot/assets/images/favicon.ico") catch try rh.not_found_page.handle(ctx);
    } else if (std.mem.startsWith(u8, path, "/book/")) {
        try rh.book_detail_page.handle(ctx, path[6..]);
    } else {
        try rh.not_found_page.handle(ctx);
    }

    try engine.api.applyCacheControl(ctx); // single place decides Cache-Control
}
```

* **Why one `/assets/` folder and one `if` check?** Grouping `css/`, `js/`, `images/`, and module folders (`acc/js/`, `hostel/css/`, etc.) under `wwwroot/assets/` means every dynamic request does **1 prefix check** (and zero disk `stat` calls), keeps one clear security boundary, and maps to a single `location /assets/` rule in Nginx or a CDN.
* **Normalise once:** Lowercase and trim the trailing slash so `/Books/` and `/books` match the same route.
* **Parameters in the path for page URLs:** `/book/42` rather than `/book?id=42`.
* **Before and after routing:** Put cross-cutting work (static assets and session restore before dispatch, `Cache-Control` after dispatch) directly in `route()`. No hidden middleware stack needed.

---

## 4. Session and sign-in (`AppSession`)

`zighttp` has no built-in session engine. Build a clean, process-local session layer using cookies, `std.Io.Mutex`, and a `std.StringHashMap`:

| Piece | Role |
|---|---|
| `ssid` cookie | Random 32-byte hex token (`std.crypto.random`), key into an in-memory `StringHashMap(SessionState)` guarded by `std.Io.Mutex` |
| `lsid` cookie | Optional "remember me" token. Only its **SHA-256 hash** (`std.crypto.hash.sha2.Sha256`) is stored in the database (`login_sessions`) |
| `restore(ctx)` | Fast path: `ssid` in RAM -> store `user_id` in `ctx.items`. Fallback: valid `lsid` -> look up user in DB, issue fresh `ssid` |
| Sliding expiry | Renewed only when less than 1/12 of the session window remains |
| Cookie flags | `http_only = true`, `same_site = .lax`, `secure = https` (check `X-Forwarded-Proto: https` behind Nginx/Caddy) |

```zig
pub fn newTokenHex(out: *[64]u8) []const u8 {
    var bytes: [32]u8 = undefined;
    std.crypto.random.bytes(&bytes);
    const hex = "0123456789abcdef";
    for (bytes, 0..) |b, i| {
        out[i * 2] = hex[b >> 4];
        out[i * 2 + 1] = hex[b & 0x0F];
    }
    return out[0..64];
}
```

Handlers check the active user from `ctx.items` without re-parsing cookies:

```zig
const user_id = engine.session.currentUserId(ctx) orelse {
    try ctx.response.redirect("/login");
    return;
};
```

---

## 5. API and JSON conventions

* **Keys are `snake_case`**, matching struct fields and database columns.
* **One response envelope:** `{ "success": true, "message": "...", "data": {...}, "items": [...] }`. Frontend JavaScript always branches on `data.success`.
* **Standard library JSON:** Zig's `std.json.Stringify.valueAlloc` serialises structs directly without third-party dependencies.

```zig
pub const ApiError = struct {
    status: u16,
    message: []const u8,
};

pub fn writeJson(ctx: *zighttp.HttpContext, value: anytype) !void {
    try ctx.response.setContentType("application/json; charset=utf-8");
    const json = try std.json.Stringify.valueAlloc(ctx.allocator, value, .{});
    defer ctx.allocator.free(json);
    try ctx.response.write(json);
}

pub fn writeSuccess(ctx: *zighttp.HttpContext, message: []const u8) !void {
    try writeJson(ctx, .{ .success = true, .message = message });
}

pub fn writeError(ctx: *zighttp.HttpContext, status: u16, message: []const u8) !void {
    ctx.response.status_code = status;
    try writeJson(ctx, .{ .success = false, .message = message });
}
```

---

## 6. Composing HTML in Zig

Zig's multiline string literals (`\\`) require **no escaping of double quotes**, keeping HTML clean and readable.

Work in **two phases**:
1. **Collect and encode** all dynamic values (`zighttp.utility.htmlEncode` / `htmlAttributeEncode`).
2. **Compose** the HTML in one readable `std.fmt.allocPrint` or `ArrayList(u8)` block.

```zig
// Phase 1: collect and encode
const title = try zighttp.utility.htmlEncode(ctx.allocator, book.title);
defer ctx.allocator.free(title);
const status = if (book.stock == 0) "Sold out" else if (book.stock < 5) "Low stock" else "In stock";

// Phase 2: compose in one block
const card = try std.fmt.allocPrint(ctx.allocator,
    \\<div class="card-book" data-id="{d}">
    \\    <strong>{s}</strong><br>
    \\    Status: {s}
    \\    <button type="button" class="btn-edit">Edit</button>
    \\</div>
, .{ book.id, title, status });
defer ctx.allocator.free(card);
```

**Split only around control flow** (loops, `if`/`switch`), appending into a single `std.ArrayList(u8)`:

```zig
pub fn renderBookList(allocator: std.mem.Allocator, books: []const Book) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    try out.appendSlice(allocator, "<div class=\"book-list\">\n");
    for (books) |book| {
        const title = try zighttp.utility.htmlEncode(allocator, book.title);
        defer allocator.free(title);
        const item = try std.fmt.allocPrint(allocator,
            \\  <div class="card-book" data-id="{d}">
            \\    <strong>{s}</strong>
            \\    <button type="button" class="btn-delete">Delete</button>
            \\  </div>
            \\
        , .{ book.id, title });
        defer allocator.free(item);
        try out.appendSlice(allocator, item);
    }
    try out.appendSlice(allocator, "</div>");
    return out.toOwnedSlice(allocator);
}
```

| Rule | Detail |
|---|---|
| String forms | Use Zig multiline `\\` strings for HTML blocks (no `\"` noise) |
| Encoding | Text: `htmlEncode`; attributes: `htmlAttributeEncode`; inside `<script>`: `std.json.Stringify.valueAlloc` |
| Literal braces | Inside `std.fmt`, write `{{` and `}}` for literal `{` and `}` |
| Buttons | Every JS-triggered `<button>` declares `type="button"` so it never accidentally submits a `<form>` |
| Accessibility | Semantic HTML; `aria-label` or `aria-labelledby` on inputs and icon buttons |
| Separation | Never insert raw user markup; use `data-` attributes and delegated JS listeners instead of inline `onclick` |

---

## 7. Page template and static assets

### `PageTemplate`: the shared HTML shell

One struct renders `<head>`, shared CSS/JS, navigation bar, `<main>`, and page-specific `extra_head` / `extra_foot` slots:

```zig
pub const PageTemplate = struct {
    title: []const u8,
    description: []const u8 = "",
    body_class: []const u8 = "",
    extra_head: []const u8 = "",
    extra_foot: []const u8 = "",

    pub fn render(self: PageTemplate, ctx: *zighttp.HttpContext, body: []const u8) ![]u8 {
        const a = ctx.allocator;
        const title = try zighttp.utility.htmlEncode(a, self.title);
        defer a.free(title);
        const desc = try zighttp.utility.htmlAttributeEncode(a, self.description);
        defer a.free(desc);
        const site_css = try static_asset.css(ctx, "/assets/css/site.css");
        defer a.free(site_css);
        const site_js = try static_asset.script(ctx, "/assets/js/site.js");
        defer a.free(site_js);

        return std.fmt.allocPrint(a,
            \\<!DOCTYPE html>
            \\<html lang="en">
            \\<head>
            \\  <meta charset="utf-8">
            \\  <meta name="viewport" content="width=device-width, initial-scale=1">
            \\  <title>{s}</title>
            \\  <meta name="description" content="{s}">
            \\  {s}
            \\  {s}
            \\</head>
            \\<body class="{s}">
            \\  <main class="container">
            \\{s}
            \\  </main>
            \\  {s}
            \\  {s}
            \\</body>
            \\</html>
        , .{ title, desc, site_css, self.extra_head, self.body_class, body, site_js, self.extra_foot });
    }
};
```

### `static_asset`: automatic cache-busting

Append `?v=<file mtime seconds>` to every CSS and JS tag using `std.Io.Dir.cwd().statFile(ctx.io, path, .{})`. Do not memoise the timestamp in a static map so editing a CSS or JS file on disk invalidates browser caches immediately without restarting the server.

---

## 8. JavaScript organisation

1. **Data islands only inline:** Pass server values to JavaScript through a tiny `<script>` block serialised with `std.json.Stringify.valueAlloc`. Never hand-build JS string literals. No inline functions or logic.
2. **Behaviour in external files:** Load `/assets/js/site.js`, `/assets/js/<page>.js`, and `/assets/js/components/<name>.js` via `static_asset.script(..., defer)`.
3. **File scope:**
   - `/assets/js/site.js`: app-wide helpers (`apiPost`, `apiPostText`); guard element lookups (`if (!el) return;`).
   - `/assets/js/<page>.js`: one page's behaviour.
   - `/assets/js/components/<name>.js`: reusable widgets scoped to a mount element with `destroy()`.
4. **Print documents:** Routes intended for printing or headless PDF generation should be pure static HTML with no JavaScript.

---

## 9. CSS organisation

1. **App-wide (`/assets/css/site.css`):** Reset, layout, palette, navigation bar, footer.
2. **Page-specific (`/assets/css/<page>.css`):** Scoped under the page's body class (`.page-books .card { ... }`).
3. **Component (`/assets/css/components/<name>.css`):** Scoped by component prefix (`.bookpicker-item`).
4. **Dynamic values:** Emit CSS custom properties in a small inline `<style>:root {{ --brand: #ea580c; }}</style>` block; keep rules in `.css` files.
5. **Print documents:** Use a self-contained `<style>` block in `<head>` so printing never waits on external fetches.

---

## 10. Frontend to backend communication

Mutating calls send `FormData` with an `action` field to the feature's API route. `zighttp` parses both multipart and URL-encoded bodies into `ctx.request.form()` automatically:

```javascript
async function apiPost(url, formData) {
    const res = await fetch(url, { method: 'POST', body: formData });
    if (!res.ok && res.status !== 400 && res.status !== 404) throw new Error('Server error ' + res.status);
    return await res.json();
}

async function apiPostText(url, formData) {
    const res = await fetch(url, { method: 'POST', body: formData });
    if (!res.ok) throw new Error('Server error ' + res.status);
    return await res.text();
}
```

For server-rendered lists, an action (`action=get-html`) can return a pre-rendered HTML fragment using the exact same Zig `renderBookList` function used on initial page render, so initial load and dynamic refreshes always produce identical markup.

---

## 11. Backend handlers and the HTTP-free core

### Action dispatcher

One API handler per feature reads `ctx.request.item("action")` and dispatches:

```zig
pub fn handle(ctx: *zighttp.HttpContext) !void {
    const action = ctx.request.item("action") orelse "";
    if (std.ascii.eqlIgnoreCase(action, "get-html")) {
        try getHtml(ctx);
    } else if (std.ascii.eqlIgnoreCase(action, "save")) {
        try save(ctx);
    } else if (std.ascii.eqlIgnoreCase(action, "delete")) {
        try delete(ctx);
    } else {
        try api.writeError(ctx, 400, "Unknown action");
    }
}
```

### Thin handlers, HTTP-free `src/repo/`

Keep database queries and business rules in `src/repo/` with **no `HttpContext` parameter**. That keeps them reusable from background jobs and CLI tools, and testable directly via `zig build test` without opening a socket.

Handlers themselves are also testable in memory with `zighttp.HttpContext.fromRaw(std.testing.allocator, std.testing.io, raw_bytes)`.

---

## 12. Security baseline

* **Mutations by POST only** with `SameSite=Lax` session cookies (add a CSRF token for high-risk actions).
* **Row ownership:** Always scope queries by owner (`WHERE id = ? AND user_id = ?`). Answer `404` when ownership fails so other users' IDs are not confirmed.
* **Encode all output** (§6); never interpolate raw user input.
* **Uploads:**
  1. Store outside `wwwroot/` (e.g. `App_Data/uploads/`).
  2. Allow only known file extensions.
  3. Generate random stored filenames (`newTokenHex` + extension); never use client filenames as disk paths (`PostedFile.safeFileName()` is for display only).
  4. Configure `ServerOptions.max_body_bytes` to the largest upload you accept.
* **Secrets & databases** live in `App_Data/`, never under `wwwroot/`.
* **Hash persistent tokens** (`lsid`) with SHA-256 before storing.

---

## 13. Caching headers

| Response | `Cache-Control` | Paired with |
| :--- | :--- | :--- |
| Public-facing HTML pages | `no-cache` | `ETag` (hash of rendered HTML) -> `If-None-Match` answered with `304 Not Modified` |
| Versioned static files (`.css`, `.js` with `?v=...`) and images | `public, max-age=31536000, immutable` | Versioned URLs via `StaticAsset` (`?v=timestamp`) |
| Unversioned static files (e.g., `/favicon.ico`, direct images) | `public, no-cache` | Revalidates on change while allowing public caching |
| Admin pages, APIs, dynamic forms, 404s, redirects | `no-store` | (none) |

Decide `Cache-Control` in **one place** at the end of `route()`: public pages opt in by setting a flag in `ctx.items`; everything else defaults to `no-store`.

Set `ServerOptions.server_header = null` if you want to omit the `Server: zighttp` header.

---

## 14. Background tasks

Work taking longer than ~5 to 10 seconds (heavy reports, PDF generation, cloud uploads) should not hold an HTTP worker:

1. **Task tracker:** `id -> { status, progress, result, owner_id }` protected by `std.Io.Mutex` (or a database table when jobs must survive restarts).
2. **Fixed pool of background threads** reading from a bounded queue; answer `503 Service Unavailable` when the queue is full.
3. **Two tiny endpoints:** `POST /report/start` queues the job and returns `202 Accepted` in microseconds; `GET /report/status?id=...` is polled every few seconds.

Always copy request values into the job struct before queueing; never pass `*HttpContext` to a background thread. See [How zighttp Handles Connections (§8)](https://github.com/adriancs2/zighttp/blob/main/docs/connection-handling.md#8-the-fix-long-work-becomes-a-background-job).

---

## 15. Request lifecycle

```text
HTTP request
  |
  v
zighttp server: parse (RFC 9112), limits, keep-alive (see connection-handling.md)
  |
route(ctx)                                              src/main.zig
  |
  +---> Static files (single check: /assets/ -> tryServe under wwwroot + ETag / 304 / Range 206)
  |
  +---> session.restore(ctx)           ssid -> RAM; else lsid -> DB -> new ssid
  |
  +---> match path -> handler                           src/rh/*.zig
  |       |
  |       +---> page handler:  guard -> collect & encode -> PageTemplate.render -> write
  |       |
  |       +---> API handler:   action -> guard -> validate -> authorise row -> repo -> JSON/HTML
  |
  +---> api.applyCacheControl(ctx)     no-cache for public pages, no-store otherwise
  |
  v
zighttp completes response (Content-Length or chunked) -> keep-alive (park) or close
```

---

## 16. Zig conventions for handlers

* **Always pair allocations with `defer` / `errdefer`:** Or create a per-request `std.heap.ArenaAllocator` inside your handler for temporary HTML strings (`defer arena.deinit()`) so complex page rendering is fast and leak-free.
* **Never panic on untrusted input:** Use `std.fmt.parseInt(...) catch 0` or return a `400` JSON error instead of `catch unreachable`.
* **Do not hold a `Mutex` across slow I/O:** Copy what you need under the lock, unlock immediately, then do network/disk work.
* **Keep handlers short:** Throughput is `workers / handler time`; move long work to a dedicated background worker pool (§14).

---

Repository: https://github.com/adriancs2/zighttp
