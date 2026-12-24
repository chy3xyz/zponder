const std = @import("std");
const config = @import("config.zig");
const db = @import("db.zig");
const indexer = @import("indexer.zig");
const cache = @import("cache.zig");
const log = @import("log.zig");
const utils = @import("utils.zig");
const template = @import("template.zig");
const dashboard = @import("dashboard.zig");
const eb = @import("event_bus.zig");
const js_engine = @import("js_engine.zig");
const abi = @import("abi.zig");
const auth = @import("auth.zig");
const user_schema = @import("user_schema.zig");

const build_options = @import("build_options");

const MAX_CONCURRENT_CONNECTIONS = 256;
const MAX_SSE_CONNECTIONS: u32 = 64;
const MAX_BODY_SIZE = 1024 * 1024; // 1 MB

/// `/ready` 允许的最大区块滞后：容忍新出块瞬间 1~2 块未同步，避免 K8s readinessProbe 抖动。
pub const ready_max_lag: u64 = 2;

/// `current_block` 是下一个待同步区块（`cursorAfterBlock(done) = done + 1`），
/// 因此 `done == last_tip` 时 `current_block == last_tip + 1`（lag = 0）。
pub fn computeLag(current_block: u64, last_tip: u64) u64 {
    return if (current_block > last_tip) 0 else (last_tip - current_block) + 1;
}

/// 单个索引器的就绪判定：
/// - 处于 `.error_state` 或 `.replaying` 时一律未就绪；
/// - 若配置了 `end_block` 且已扫完闭区间（`current_block > end_block`），即使已停止也视为就绪；
/// - 否则必须处于 `.running`，且已拿到链尖（或游标已超过 `from_block`），且滞后不超过 `ready_max_lag`。
pub fn isIndexerReady(
    status: indexer.IndexerState,
    current_block: u64,
    last_tip: u64,
    from_block: u64,
    end_block: ?u64,
) bool {
    if (status == .error_state or status == .replaying) return false;
    if (end_block) |end_b| {
        if (current_block > end_b) return true;
    }
    if (status != .running) return false;
    if (last_tip == 0 and current_block <= from_block) return false;
    return computeLag(current_block, last_tip) <= ready_max_lag;
}

/// 探针路径免 Bearer token（供 Kubernetes liveness/readinessProbe 及负载均衡探测）。
pub fn isPublicProbePath(path: []const u8) bool {
    return std.mem.eql(u8, path, "/health") or
        std.mem.eql(u8, path, "/ready") or
        std.mem.eql(u8, path, "/api/v1/ready");
}

fn routeAllowedForHttp(api_token: []const u8, path: []const u8, head_buffer: []const u8) bool {
    if (isPublicProbePath(path)) return true;
    return auth.routeAllowed(api_token, false, path, head_buffer);
}

/// `0` 表示这一方向不限时。单测传入 undefined io 时必须走这条，不能碰时钟。
fn httpIoTimeout(ms: u32) std.Io.Timeout {
    if (ms == 0) return .none;
    return .{
        .duration = .{
            .raw = .fromMilliseconds(@as(i64, ms)),
            .clock = .awake,
        },
    };
}

/// 连接线程自己的超时。和 RPC、WSS 的 threadlocal 分开，避免互相清掉。
threadlocal var http_io_inner: std.Io = undefined;
threadlocal var http_io_read_timeout: std.Io.Timeout = .none;
threadlocal var http_io_write_timeout: std.Io.Timeout = .none;

pub fn installHttpIoTimeouts(base: std.Io, vtable_slot: *std.Io.VTable, read_ms: u32, write_ms: u32) std.Io {
    const read_to = httpIoTimeout(read_ms);
    const write_to = httpIoTimeout(write_ms);
    if (read_to == .none and write_to == .none) return base;
    http_io_inner = base;
    http_io_read_timeout = read_to;
    http_io_write_timeout = write_to;
    vtable_slot.* = base.vtable.*;
    vtable_slot.operate = httpTimedNetOperate;
    return .{ .userdata = base.userdata, .vtable = vtable_slot };
}

fn httpTimedNetOperate(userdata: ?*anyopaque, operation: std.Io.Operation) std.Io.Cancelable!std.Io.Operation.Result {
    const inner = std.Io{ .userdata = userdata, .vtable = http_io_inner.vtable };
    switch (operation) {
        .net_write => |o| {
            if (http_io_write_timeout == .none) return inner.operate(operation);
            return .{ .net_write = timedNetWrite(o, http_io_write_timeout) };
        },
        else => {},
    }
    const timeout: std.Io.Timeout = switch (operation) {
        .net_read, .net_receive => http_io_read_timeout,
        .net_send => http_io_write_timeout,
        else => return inner.operate(operation),
    };
    if (timeout == .none) return inner.operate(operation);
    return inner.operateTimeout(operation, timeout) catch |err| switch (err) {
        error.Timeout => return httpNetTimeoutResult(operation),
        error.ConcurrencyUnavailable => return inner.operate(operation),
        else => |e| return e,
    };
}

/// `poll(POLLOUT)` 只保证发送缓冲区还有空位，阻塞 `sendmsg` 写大块时仍会等满整个块。
/// 这里用 `MSG_DONTWAIT` 先写能进缓冲区的部分，满了再按剩余时间 `poll`。
fn timedNetWrite(o: std.Io.Operation.NetWrite, timeout: std.Io.Timeout) std.Io.Operation.NetWrite.Error!usize {
    const wait_ms: i64 = switch (timeout) {
        .duration => |d| @max(0, d.raw.toMilliseconds()),
        else => 0,
    };
    const chunk = firstNetWriteChunk(o);
    if (chunk.len == 0) return 0;

    const deadline = monoMs() + wait_ms;
    const flags: u32 = std.c.MSG.DONTWAIT | std.c.MSG.NOSIGNAL;
    const old_fl = std.c.fcntl(o.socket_handle, std.c.F.GETFL, @as(c_int, 0));
    const nb_bit: c_int = @bitCast(std.c.O{ .NONBLOCK = true });
    if (old_fl >= 0 and (old_fl & nb_bit) == 0) {
        _ = std.c.fcntl(o.socket_handle, std.c.F.SETFL, old_fl | nb_bit);
    }
    defer if (old_fl >= 0 and (old_fl & nb_bit) == 0) {
        _ = std.c.fcntl(o.socket_handle, std.c.F.SETFL, old_fl);
    };
    while (true) {
        const rc = std.c.send(o.socket_handle, chunk.ptr, chunk.len, flags);
        switch (std.c.errno(rc)) {
            .SUCCESS => return @intCast(rc),
            .INTR => continue,
            .AGAIN => {
                const remain = deadline - monoMs();
                if (remain <= 0) return error.ConnectionTimedOut;
                var pfd = [1]std.c.pollfd{.{
                    .fd = o.socket_handle,
                    .events = std.c.POLL.OUT | std.c.POLL.ERR,
                    .revents = 0,
                }};
                const poll_ms: c_int = @intCast(@min(remain, @as(i64, std.math.maxInt(c_int))));
                const prc = std.c.poll(&pfd, 1, poll_ms);
                switch (std.c.errno(prc)) {
                    .SUCCESS => if (prc == 0) return error.ConnectionTimedOut,
                    .INTR => continue,
                    else => return error.Unexpected,
                }
            },
            .CONNRESET => return error.ConnectionResetByPeer,
            .PIPE, .NOTCONN => return error.SocketUnconnected,
            .TIMEDOUT => return error.ConnectionTimedOut,
            .NOBUFS, .NOMEM => return error.SystemResources,
            .NETDOWN => return error.NetworkDown,
            .NETUNREACH => return error.NetworkUnreachable,
            .HOSTUNREACH => return error.HostUnreachable,
            else => return error.Unexpected,
        }
    }
}

fn firstNetWriteChunk(o: std.Io.Operation.NetWrite) []const u8 {
    if (o.header.len > 0) return o.header;
    if (o.data.len == 0) return &.{};
    for (o.data[0 .. o.data.len - 1]) |bytes| {
        if (bytes.len > 0) return bytes;
    }
    if (o.splat == 0) return &.{};
    return o.data[o.data.len - 1];
}

fn httpNetTimeoutResult(operation: std.Io.Operation) std.Io.Operation.Result {
    return switch (operation) {
        .net_read => .{ .net_read = error.ConnectionTimedOut },
        .net_write => .{ .net_write = error.ConnectionTimedOut },
        .net_receive => .{ .net_receive = .{ error.ConnectionTimedOut, 0 } },
        .net_send => .{ .net_send = .{ error.ConnectionTimedOut, 0 } },
        else => unreachable,
    };
}

fn monoMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(std.c.CLOCK.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn pkParam(table: user_schema.Table, pk: []const u8) db.SqlValue {
    for (table.columns) |col| {
        if (!col.primary_key) continue;
        if (std.mem.eql(u8, col.sql_type, "INTEGER")) {
            if (std.fmt.parseInt(i64, pk, 10)) |n| return .{ .integer = n } else |_| {}
        }
        break;
    }
    return .{ .text = pk };
}

fn appendJsonString(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), s: []const u8) !void {
    try buf.append(alloc, '"');
    for (s) |c| switch (c) {
        '"' => try buf.appendSlice(alloc, "\\\""),
        '\\' => try buf.appendSlice(alloc, "\\\\"),
        '\n' => try buf.appendSlice(alloc, "\\n"),
        '\r' => try buf.appendSlice(alloc, "\\r"),
        '\t' => try buf.appendSlice(alloc, "\\t"),
        else => if (c < 0x20) {
            try buf.print(alloc, "\\u{x:0>4}", .{c});
        } else {
            try buf.append(alloc, c);
        },
    };
    try buf.append(alloc, '"');
}

fn appendSqlJson(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), value: db.SqlValue) !void {
    switch (value) {
        .null => try buf.appendSlice(alloc, "null"),
        .integer => |n| try buf.print(alloc, "{d}", .{n}),
        .float => |n| try buf.print(alloc, "{d}", .{n}),
        .text => |t| try appendJsonString(alloc, buf, t),
        .blob => |b| {
            try buf.append(alloc, '"');
            for (b) |byte| try buf.print(alloc, "{x:0>2}", .{byte});
            try buf.append(alloc, '"');
        },
    }
}

fn appendQueryRowJson(alloc: std.mem.Allocator, buf: *std.ArrayList(u8), row: db.QueryRow) !void {
    try buf.append(alloc, '{');
    for (row.names, row.values, 0..) |name, value, i| {
        if (i > 0) try buf.append(alloc, ',');
        try appendJsonString(alloc, buf, name);
        try buf.append(alloc, ':');
        try appendSqlJson(alloc, buf, value);
    }
    try buf.append(alloc, '}');
}

/// URL 解码查询参数值（调用者负责释放返回值）
fn urlDecodeAlloc(alloc: std.mem.Allocator, input: []const u8) std.mem.Allocator.Error![]u8 {
    const buf = try alloc.dupe(u8, input);
    const decoded = std.Uri.percentDecodeInPlace(@constCast(buf));
    if (decoded.len == buf.len) return buf;
    const result = try alloc.dupe(u8, decoded);
    alloc.free(buf);
    return result;
}

/// `/events/:contract/:event` 的查询参数。tx_hash / address 是 dupe 出的所有权切片，
/// 由 `deinit` 释放；null = 未提供，空串 = 提供了空值（两者 SQL 语义不同）。
const EventQueryParams = struct {
    block_from: ?u64 = null,
    block_to: ?u64 = null,
    tx_hash: ?[]const u8 = null,
    address: ?[]const u8 = null,
    limit: u32 = 100,
    offset: u32 = 0,
    order_desc: bool = true,

    fn deinit(self: *EventQueryParams, alloc: std.mem.Allocator) void {
        if (self.tx_hash) |t| alloc.free(t);
        if (self.address) |a| alloc.free(a);
        self.* = .{};
    }
};

/// 解析 query string（不含 `?`）。重复参数后者生效：先 dupe 成功再释放旧值，
/// 这样 dupe 失败（由 errdefer 统一回收）时不会留下陈旧指针或泄漏。
fn parseEventQueryParams(alloc: std.mem.Allocator, query: []const u8) !EventQueryParams {
    var params = EventQueryParams{};
    errdefer params.deinit(alloc);

    var param_it = std.mem.splitSequence(u8, query, "&");
    while (param_it.next()) |param| {
        var kv = std.mem.splitSequence(u8, param, "=");
        const key = kv.next() orelse continue;
        const val = kv.next() orelse continue;

        const decoded = urlDecodeAlloc(alloc, val) catch continue;
        defer alloc.free(decoded);

        if (std.mem.eql(u8, key, "block_from")) {
            params.block_from = std.fmt.parseInt(u64, decoded, 10) catch null;
        } else if (std.mem.eql(u8, key, "block_to")) {
            params.block_to = std.fmt.parseInt(u64, decoded, 10) catch null;
        } else if (std.mem.eql(u8, key, "tx_hash")) {
            const dup = try alloc.dupe(u8, decoded);
            if (params.tx_hash) |old| alloc.free(old);
            params.tx_hash = dup;
        } else if (std.mem.eql(u8, key, "address")) {
            const dup = try alloc.dupe(u8, decoded);
            if (params.address) |old| alloc.free(old);
            params.address = dup;
        } else if (std.mem.eql(u8, key, "limit")) {
            params.limit = std.fmt.parseInt(u32, decoded, 10) catch 100;
            if (params.limit > 1000) params.limit = 1000;
        } else if (std.mem.eql(u8, key, "offset")) {
            params.offset = std.fmt.parseInt(u32, decoded, 10) catch 0;
        } else if (std.mem.eql(u8, key, "order")) {
            params.order_desc = !std.mem.eql(u8, decoded, "asc");
        }
    }
    return params;
}

/// 事件查询缓存键。自由文本维度（合约/事件/tx_hash/address）一律加长度前缀，
/// 因为 tx_hash 与 address 可含 `:`，直接拼接会让不同过滤条件得到同一个键；
/// `*set` 标记是否提供了该参数 —— 长度前缀区分不了 null 与空串，而两者 SQL 语义不同。
/// 单射论证：字段顺序与标签固定，数值/布尔/标记字段不含 `:`，自由文本字段先读十进制
/// 长度再读恰好该长度的字节，故任意两个不同参数元组必得不同键。
fn buildEventCacheKey(
    alloc: std.mem.Allocator,
    contract_name: []const u8,
    event_name: []const u8,
    block_from: ?u64,
    block_to: ?u64,
    tx_hash: ?[]const u8,
    address: ?[]const u8,
    limit: u32,
    offset: u32,
    order_desc: bool,
) ![]u8 {
    const tx: []const u8 = tx_hash orelse "";
    const ad: []const u8 = address orelse "";
    return std.fmt.allocPrint(alloc, "c={d}:{s}:e={d}:{s}:bf={?d}:bt={?d}:txset={d}:tx={d}:{s}:adset={d}:ad={d}:{s}:l={d}:o={d}:od={}", .{
        contract_name.len,
        contract_name,
        event_name.len,
        event_name,
        block_from,
        block_to,
        @intFromBool(tx_hash != null),
        tx.len,
        tx,
        @intFromBool(address != null),
        ad.len,
        ad,
        limit,
        offset,
        order_desc,
    });
}

/// 校验 `/pages/:name` 的页面名，仅允许 `[A-Za-z0-9_-]`，防止路径穿越。
pub fn isSafePageName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

/// 构造自定义查询 `/queries/:name` 的无碰撞缓存键（所有维度带十进制长度前缀）。
pub fn buildQueryCacheKey(
    alloc: std.mem.Allocator,
    query_name: []const u8,
    param_names: []const []const u8,
    param_values: []const []const u8,
) ![]u8 {
    var cache_key_buf = std.ArrayList(u8).empty;
    errdefer cache_key_buf.deinit(alloc);
    try cache_key_buf.print(alloc, "q:{d}:{s}:", .{ query_name.len, query_name });
    const n = @min(param_names.len, param_values.len);
    for (0..n) |idx| {
        const k = param_names[idx];
        const v = param_values[idx];
        try cache_key_buf.print(alloc, "{d}:{s}={d}:{s}:", .{ k.len, k, v.len, v });
    }
    return try cache_key_buf.toOwnedSlice(alloc);
}

/// 序列化一条 SSE 事件的 `data:` 载荷（不含 `event:` 前缀与结尾空行）。
/// `contract_address` 与事件表列名一致（REST `/events` 返回的行也是这个键）。
/// 所有字符串字段均经 `utils.jsonEscapeString` 转义，防止不可信链上字符串导致 JSON 注入或 SSE 帧分裂。
fn writeSsePayload(w: *std.Io.Writer, ev: *const eb.Event) !void {
    try w.writeAll("{\"contract\":\"");
    try utils.jsonEscapeString(w, ev.contract_name);
    try w.writeAll("\",\"contract_address\":\"");
    try utils.jsonEscapeString(w, ev.contract_address);
    try w.print("\",\"block_number\":{d},\"block_timestamp\":{d},\"tx_hash\":\"", .{
        ev.block_number,
        ev.block_timestamp,
    });
    try utils.jsonEscapeString(w, ev.tx_hash);
    try w.print("\",\"log_index\":{d},\"fields\":{{", .{ev.log_index});
    for (ev.fields, 0..) |f, i| {
        if (i > 0) try w.writeByte(',');
        try w.writeByte('"');
        try utils.jsonEscapeString(w, f.name);
        try w.writeAll("\":\"");
        try utils.jsonEscapeString(w, f.value);
        try w.writeByte('"');
    }
    try w.writeAll("}}");
}

/// 将事件名安全写入 SSE `event:` 行，剥离 CR/LF/控制字符，防止帧分裂注入。
fn writeSanitizedSseEventName(w: *std.Io.Writer, name: []const u8) !void {
    for (name) |ch| {
        if (ch >= 0x20 and ch != 0x7f) {
            try w.writeByte(ch);
        }
    }
}

/// 根据配置的 CORS 白名单与请求头解析允许的 `Access-Control-Allow-Origin` 值。
pub fn resolveCorsOrigin(origins: []const []const u8, head_buffer: []const u8) []const u8 {
    if (origins.len == 0) return "*";
    if (origins.len == 1) return origins[0];

    const origin_hdr = extractOriginHeader(head_buffer);
    if (origin_hdr.len > 0) {
        for (origins) |o| {
            if (std.mem.eql(u8, o, origin_hdr)) return o;
        }
    }
    return origins[0];
}

/// 全局令牌桶速率限制器
const RateLimiter = struct {
    mutex: std.atomic.Mutex = .unlocked,
    tokens: f64,
    last_update_ms: i64,
    rate_per_sec: f64,
    burst: f64,

    pub fn init(rate_per_sec: f64, burst: f64) RateLimiter {
        return .{
            .tokens = burst,
            .last_update_ms = 0,
            .rate_per_sec = rate_per_sec,
            .burst = burst,
        };
    }

    /// 尝试获取一个令牌。返回 true 表示允许，false 表示应拒绝（429）。
    pub fn allow(self: *RateLimiter, now_ms: i64) bool {
        while (!self.mutex.tryLock()) {
            std.atomic.spinLoopHint();
        }
        defer self.mutex.unlock();

        if (self.rate_per_sec <= 0) return true;

        if (self.last_update_ms > 0) {
            const elapsed_sec = @as(f64, @floatFromInt(now_ms - self.last_update_ms)) / 1000.0;
            self.tokens = @min(self.burst, self.tokens + elapsed_sec * self.rate_per_sec);
        }
        self.last_update_ms = now_ms;

        if (self.tokens >= 1.0) {
            self.tokens -= 1.0;
            return true;
        }
        return false;
    }
};

/// HTTP 服务器
pub const Server = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    config: *const config.HttpConfig,
    database: *db.Client,
    cache: *cache.Cache,
    indexers: []*indexer.Indexer,
    queries: []const config.QueryConfig,
    dashboards: []const config.DashboardConfig,
    event_bus: *eb.EventBus,
    js: ?*js_engine.JsEngine,
    user_tables: []const user_schema.Table = &.{},
    configured_contracts: []const config.ContractConfig = &.{},
    configured_templates: []const config.TemplateConfig = &.{},
    listen_socket: ?std.Io.net.Server,
    thread: ?std.Thread,
    running: std.atomic.Value(bool),
    active_connections: std.atomic.Value(u32),
    active_sse_connections: std.atomic.Value(u32),
    rate_limiter: RateLimiter,

    pub fn init(
        alloc: std.mem.Allocator,
        io: std.Io,
        cfg: *const config.HttpConfig,
        database: *db.Client,
        c: *cache.Cache,
        indexers: []*indexer.Indexer,
        queries: []const config.QueryConfig,
        dashboards: []const config.DashboardConfig,
        bus: *eb.EventBus,
        js: ?*js_engine.JsEngine,
    ) Server {
        const rps = @as(f64, @floatFromInt(cfg.rate_limit_rps orelse 0));
        const burst = @as(f64, @floatFromInt(cfg.rate_limit_burst orelse 0));
        return .{
            .alloc = alloc,
            .io = io,
            .config = cfg,
            .database = database,
            .cache = c,
            .indexers = indexers,
            .queries = queries,
            .dashboards = dashboards,
            .event_bus = bus,
            .js = js,
            .user_tables = &.{},
            .listen_socket = null,
            .thread = null,
            .running = std.atomic.Value(bool).init(false),
            .active_connections = std.atomic.Value(u32).init(0),
            .active_sse_connections = std.atomic.Value(u32).init(0),
            .rate_limiter = RateLimiter.init(rps, if (burst > 0) burst else rps),
        };
    }

    pub fn deinit(self: *Server) void {
        self.stop();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
        // 等待所有连接处理线程结束（最多 5 秒）
        var wait_ms: u32 = 0;
        while (self.active_connections.load(.monotonic) > 0 and wait_ms < 5000) {
            std.Io.sleep(self.io, std.Io.Duration.fromMilliseconds(10), .real) catch {};
            wait_ms += 10;
        }
        if (self.active_connections.load(.monotonic) > 0) {
            log.warn("HTTP 优雅退出超时，仍有 {d} 个活跃连接", .{self.active_connections.load(.monotonic)});
        }
    }

    pub fn setUserTables(self: *Server, tables: []const user_schema.Table) void {
        self.user_tables = tables;
    }

    /// 注入只读 API 模式（`zponder serve`）的合约与模板元数据，使 `/events`、`/contracts`、`/schema` 在无索引器线程时仍可正常工作。
    pub fn setConfiguredSchemas(self: *Server, contracts: []const config.ContractConfig, templates: []const config.TemplateConfig) void {
        self.configured_contracts = contracts;
        self.configured_templates = templates;
    }

    pub fn start(self: *Server) !void {
        if (self.running.load(.monotonic)) return;

        const addr_str = try std.fmt.allocPrint(self.alloc, "{s}:{d}", .{ self.config.host, self.config.port });
        defer self.alloc.free(addr_str);
        const addr = try std.Io.net.IpAddress.parseLiteral(addr_str);

        self.listen_socket = try addr.listen(self.io, .{ .kernel_backlog = 128 });
        self.running.store(true, .monotonic);
        self.thread = try std.Thread.spawn(.{}, Server.runLoop, .{self});
        log.info("HTTP 服务已启动: http://{s}:{d}", .{ self.config.host, self.config.port });
        if (self.config.api_token.len > 0) {
            log.info("HTTP 鉴权已启用（GET /health、/ready、/api/v1/ready 与 CORS 预检除外）", .{});
        }
    }

    pub fn stop(self: *Server) void {
        self.running.store(false, .monotonic);
        if (self.listen_socket) |*s| {
            s.deinit(self.io);
            self.listen_socket = null;
        }
    }

    fn runLoop(self: *Server) void {
        var server = self.listen_socket.?;

        while (self.running.load(.monotonic)) {
            const stream = server.accept(self.io) catch |e| {
                if (self.running.load(.monotonic)) {
                    log.warn("accept 失败: {any}", .{e});
                }
                continue;
            };

            // 限制并发连接数，防止 OOM
            const current = self.active_connections.load(.monotonic);
            if (current >= MAX_CONCURRENT_CONNECTIONS) {
                log.warn("并发连接数已达上限 ({d})，拒绝新连接", .{MAX_CONCURRENT_CONNECTIONS});
                stream.close(self.io);
                continue;
            }
            _ = self.active_connections.fetchAdd(1, .monotonic);

            // 每个连接独立线程处理（简单线程池）
            const t = std.Thread.spawn(.{}, handleConnectionTracked, .{ self, stream }) catch |e| {
                log.warn("spawn worker 失败: {any}", .{e});
                _ = self.active_connections.fetchSub(1, .monotonic);
                stream.close(self.io);
                continue;
            };
            t.detach();
        }
    }

    fn handleConnectionTracked(self: *Server, stream: std.Io.net.Stream) void {
        defer _ = self.active_connections.fetchSub(1, .monotonic);
        handleConnection(self, stream);
    }

    fn handleConnection(self: *Server, stream: std.Io.net.Stream) void {
        defer stream.close(self.io);

        // 空闲连接停在读请求上，慢客户端停在写响应上。0 保持原来的阻塞读写真。
        var timed_vtable: std.Io.VTable = undefined;
        const conn_io = installHttpIoTimeouts(self.io, &timed_vtable, self.config.read_timeout_ms, self.config.write_timeout_ms);

        var read_buf: [65536]u8 = undefined;
        var write_buf: [65536]u8 = undefined;
        var stream_reader = stream.reader(conn_io, &read_buf);
        var stream_writer = stream.writer(conn_io, &write_buf);
        var http_server = std.http.Server.init(&stream_reader.interface, &stream_writer.interface);

        while (self.running.load(.monotonic)) {
            var request = http_server.receiveHead() catch |e| {
                if (e != error.EndOfStream) {
                    log.debug("HTTP 请求接收失败: {any}", .{e});
                }
                break;
            };

            self.handleRequest(&request) catch |e| {
                log.warn("请求处理失败: {any}", .{e});
                request.respond("Internal Server Error", .{ .status = .internal_server_error }) catch {};
            };

            if (!request.head.keep_alive) break;
        }
    }

    /// 尝试匹配 ponder.http 注册的 JS 动态路由；命中则响应并返回 true。
    fn tryDynamicRoute(self: *Server, request: *std.http.Server.Request, target: []const u8, method: std.http.Method) !bool {
        const js = self.js orelse return false;
        const jm: js_engine.HttpMethod = switch (method) {
            .GET => .get,
            .POST => .post,
            .PUT => .put,
            .DELETE => .delete,
            else => return false,
        };
        const qs_idx = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        const path = target[0..qs_idx];
        const qs = if (qs_idx < target.len) target[qs_idx + 1 ..] else "";

        // 读取请求体（POST/PUT 场景传给 JS handler 的 c.req.body()）
        var body_buf: [4096]u8 = undefined;
        var body_storage: std.ArrayList(u8) = .empty;
        defer body_storage.deinit(self.alloc);
        var req_body: []const u8 = "";
        if ((method == .POST or method == .PUT) and (request.head.content_length orelse 0) > 0) {
            const body_reader = request.server.reader.bodyReader(&body_buf, request.head.transfer_encoding, request.head.content_length);
            var writer = std.Io.Writer.Allocating.init(self.alloc);
            defer writer.deinit();
            _ = body_reader.stream(&writer.writer, std.Io.Limit.limited(MAX_BODY_SIZE)) catch 0;
            body_storage = writer.toArrayList();
            req_body = body_storage.items;
        }

        var resp = js.handleHttpRequest(jm, path, qs, req_body) orelse return false;
        defer self.alloc.free(resp.body);
        defer {
            for (resp.headers.items) |h| self.alloc.free(h);
            resp.headers.deinit(self.alloc);
        }

        const content_type = switch (resp.content_type) {
            .json => "application/json; charset=utf-8",
            .text => "text/plain; charset=utf-8",
        };

        // 组装响应头：Content-Type + CORS + 自定义 headers（过滤非法字符防 CRLF 注入）
        var extra: std.ArrayList(std.http.Header) = .empty;
        defer extra.deinit(self.alloc);
        try extra.append(self.alloc, .{ .name = "Content-Type", .value = content_type });
        try extra.append(self.alloc, .{ .name = "Access-Control-Allow-Origin", .value = self.corsOrigin(request) });
        var i: usize = 0;
        while (i + 1 < resp.headers.items.len) : (i += 2) {
            const hname = resp.headers.items[i];
            const hval = resp.headers.items[i + 1];
            if (!js_engine.JsEngine.isSafeHeaderName(hname) or !js_engine.JsEngine.isSafeHeaderValue(hval)) continue;
            try extra.append(self.alloc, .{ .name = hname, .value = hval });
        }

        const safe_status: std.http.Status = if (resp.status >= 100 and resp.status <= 599)
            @enumFromInt(@as(u10, @intCast(resp.status)))
        else
            .internal_server_error;

        try request.respond(resp.body, .{
            .status = safe_status,
            .extra_headers = extra.items,
        });
        return true;
    }

    fn handleRequest(self: *Server, request: *std.http.Server.Request) !void {
        const target = request.head.target;
        const method = request.head.method;

        // 速率限制
        if (self.config.rate_limit_rps) |rps| {
            _ = rps;
            const now = std.Io.Timestamp.now(self.io, .real).toMilliseconds();
            if (!self.rate_limiter.allow(now)) {
                try self.sendJson(request, "{\"error\":\"Too Many Requests\"}", .too_many_requests);
                return;
            }
        }

        // 限制请求体大小
        if (request.head.content_length) |cl| {
            if (cl > MAX_BODY_SIZE) {
                try self.sendJson(request, "{\"error\":\"Payload Too Large\"}", .payload_too_large);
                return;
            }
        }

        // CORS 预检请求（浏览器预检不带 Authorization）
        if (method == .OPTIONS) {
            try self.sendCorsResponse(request, .no_content);
            return;
        }

        const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        const path = target[0..path_end];
        if (!routeAllowedForHttp(self.config.api_token, path, request.head_buffer)) {
            try self.sendJson(request, "{\"error\":\"Unauthorized\"}", .unauthorized);
            return;
        }

        // ponder.http 动态路由（JS 注册的 handler）优先
        if (try self.tryDynamicRoute(request, target, method)) {
            return;
        }

        if (method == .GET and (std.mem.eql(u8, target, "/dashboards") or std.mem.startsWith(u8, target, "/dashboards/"))) {
            try self.handleDashboard(request);
        } else if (method == .GET and std.mem.startsWith(u8, target, "/pages/")) {
            try self.handlePage(request);
        } else if (method == .GET and (std.mem.eql(u8, target, "/") or std.mem.eql(u8, target, "/kline"))) {
            try self.handlePagePath(request, "pages/kline.html");
        } else if (method == .GET and std.mem.eql(u8, target, "/health")) {
            try self.handleHealth(request);
        } else if (method == .GET and (std.mem.eql(u8, path, "/ready") or std.mem.eql(u8, path, "/api/v1/ready"))) {
            try self.handleReady(request);
        } else if (method == .GET and std.mem.eql(u8, target, "/sync_state")) {
            try self.handleSyncState(request);
        } else if (method == .GET and std.mem.startsWith(u8, target, "/user/")) {
            try self.handleUser(request);
        } else if (method == .GET and std.mem.startsWith(u8, target, "/events/")) {
            try self.handleEvents(request);
        } else if (method == .GET and std.mem.eql(u8, target, "/contracts")) {
            try self.handleContracts(request);
        } else if (method == .GET and std.mem.startsWith(u8, target, "/balance/")) {
            try self.handleBalance(request);
        } else if (method == .GET and std.mem.eql(u8, target, "/schema")) {
            try self.handleSchema(request);
        } else if (method == .GET and std.mem.eql(u8, target, "/cache/stats")) {
            try self.handleCacheStats(request);
        } else if (method == .GET and std.mem.eql(u8, target, "/metrics")) {
            try self.handleMetrics(request);
        } else if (method == .GET and std.mem.eql(u8, target, "/version")) {
            try self.handleVersion(request);
        } else if (method == .POST and std.mem.eql(u8, target, "/replay")) {
            try self.handleReplay(request);
        } else if (method == .GET and std.mem.startsWith(u8, target, "/queries/")) {
            try self.handleQuery(request);
        } else if (method == .GET and (std.mem.eql(u8, target, "/stream") or std.mem.eql(u8, target, "/api/v1/stream"))) {
            try self.handleStream(request);
        } else {
            try self.sendJson(request, "{\"error\":\"Not Found\"}", .not_found);
        }
    }

    /// 根据配置和请求的 Origin 头返回允许的 CORS origin
    fn corsOrigin(self: *Server, request: *std.http.Server.Request) []const u8 {
        return resolveCorsOrigin(self.config.cors_origins, request.head_buffer);
    }

    fn sendCorsResponse(self: *Server, request: *std.http.Server.Request, status: std.http.Status) !void {
        const origin = self.corsOrigin(request);
        try request.respond("", .{
            .status = status,
            .extra_headers = &.{
                .{ .name = "Access-Control-Allow-Origin", .value = origin },
                .{ .name = "Access-Control-Allow-Methods", .value = "GET, POST, OPTIONS" },
                .{ .name = "Access-Control-Allow-Headers", .value = "Content-Type, Authorization" },
            },
        });
    }

    fn sendJson(self: *Server, request: *std.http.Server.Request, body: []const u8, status: std.http.Status) !void {
        const origin = self.corsOrigin(request);
        try request.respond(body, .{
            .status = status,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "application/json" },
                .{ .name = "Access-Control-Allow-Origin", .value = origin },
            },
        });
    }

    fn handleSyncState(self: *Server, request: *std.http.Server.Request) !void {
        var buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer buf.deinit();

        try buf.writer.writeAll("[");
        for (self.indexers, 0..) |idx, i| {
            if (i > 0) try buf.writer.writeByte(',');
            const status_str = switch (idx.getStatus()) {
                .running => "running",
                .stopped => "stopped",
                .error_state => "error",
                .replaying => "replaying",
            };
            try buf.writer.writeAll("{\"name\":\"");
            try utils.jsonEscapeString(&buf.writer, idx.contract.name);
            try buf.writer.writeAll("\",\"address\":\"");
            try utils.jsonEscapeString(&buf.writer, idx.contract.address);
            try buf.writer.print("\",\"current_block\":{},\"status\":\"{s}\"}}", .{ idx.getCurrentBlock(), status_str });
        }
        try buf.writer.writeAll("]");

        var list = buf.toArrayList();
        defer list.deinit(self.alloc);
        try self.sendJson(request, list.items, .ok);
    }

    fn handleBalance(self: *Server, request: *std.http.Server.Request) !void {
        const prefix = "/balance/";
        const rest = request.head.target[prefix.len..];

        var path_it = std.mem.splitSequence(u8, rest, "/");
        const contract_name = path_it.next() orelse "";
        const account_address = path_it.next() orelse "";

        if (contract_name.len == 0 or account_address.len == 0) {
            try self.sendJson(request, "{\"error\":\"invalid path, use /balance/:contract/:account\"}", .bad_request);
            return;
        }

        // 查找合约地址
        var contract_address: []const u8 = "";
        for (self.indexers) |idx| {
            if (std.mem.eql(u8, idx.contract.name, contract_name)) {
                contract_address = idx.contract.address;
                break;
            }
        }
        if (contract_address.len == 0) {
            try self.sendJson(request, "{\"error\":\"contract not found\"}", .not_found);
            return;
        }

        // URL 解码账户地址
        const decoded_account = urlDecodeAlloc(self.alloc, account_address) catch |e| {
            log.warn("URL 解码 account 失败: {any}", .{e});
            try self.sendJson(request, "{\"error\":\"invalid account address\"}", .bad_request);
            return;
        };
        defer self.alloc.free(decoded_account);

        if (self.database.getAccountBalance(contract_address, decoded_account)) |balance| {
            defer if (balance) |b| self.alloc.free(b);
            if (balance) |b| {
                var buf: std.Io.Writer.Allocating = .init(self.alloc);
                defer buf.deinit();
                try buf.writer.writeAll("{\"contract\":\"");
                try utils.jsonEscapeString(&buf.writer, contract_name);
                try buf.writer.writeAll("\",\"account\":\"");
                try utils.jsonEscapeString(&buf.writer, decoded_account);
                try buf.writer.writeAll("\",\"balance\":\"");
                try utils.jsonEscapeString(&buf.writer, b);
                try buf.writer.writeAll("\"}");
                var list = buf.toArrayList();
                defer list.deinit(self.alloc);
                try self.sendJson(request, list.items, .ok);
            } else {
                try self.sendJson(request, "{\"error\":\"account not found\"}", .not_found);
            }
        } else |e| {
            log.err("查询余额失败: {any}", .{e});
            try self.sendJson(request, "{\"error\":\"query failed\"}", .internal_server_error);
        }
    }

    fn handleEvents(self: *Server, request: *std.http.Server.Request) !void {
        const prefix = "/events/";
        const rest = request.head.target[prefix.len..];

        const path_only = if (std.mem.indexOf(u8, rest, "?")) |qs| rest[0..qs] else rest;
        var path_it = std.mem.splitSequence(u8, path_only, "/");
        const contract_name = path_it.next() orelse "";
        const event_name = path_it.next() orelse "";

        if (contract_name.len == 0 or event_name.len == 0) {
            try self.sendJson(request, "{\"error\":\"invalid path, use /events/:contract/:event\"}", .bad_request);
            return;
        }

        // 白名单校验：只允许已配置合约和事件（正常模式走运行中 indexers；serve 模式回退只读配置元数据）
        var found_contract = false;
        var found_event = false;
        var matched_indexer: ?*indexer.Indexer = null;
        var matched_state_key_buf: [160]u8 = undefined;
        var matched_state_key: ?[]const u8 = null;

        for (self.indexers) |idx| {
            if (std.mem.eql(u8, idx.contract.name, contract_name)) {
                found_contract = true;
                matched_indexer = idx;
                for (idx.contract.events) |evt| {
                    if (std.mem.eql(u8, evt, event_name)) {
                        found_event = true;
                        break;
                    }
                }
                break;
            }
        }
        if (!found_contract) {
            for (self.configured_contracts) |cc| {
                if (std.mem.eql(u8, cc.name, contract_name)) {
                    found_contract = true;
                    matched_state_key = cc.address;
                    for (cc.events) |evt| {
                        if (std.mem.eql(u8, evt, event_name)) {
                            found_event = true;
                            break;
                        }
                    }
                    break;
                }
            }
        }
        if (!found_contract) {
            for (self.configured_templates) |tc| {
                if (std.mem.eql(u8, tc.name, contract_name)) {
                    found_contract = true;
                    matched_state_key = std.fmt.bufPrint(&matched_state_key_buf, "template:{s}", .{tc.name}) catch null;
                    for (tc.events) |evt| {
                        if (std.mem.eql(u8, evt, event_name)) {
                            found_event = true;
                            break;
                        }
                    }
                    break;
                }
            }
        }
        if (!found_contract or !found_event) {
            try self.sendJson(request, "{\"error\":\"contract or event not configured\"}", .not_found);
            return;
        }

        // 解析查询参数
        const query = if (std.mem.indexOf(u8, request.head.target, "?")) |qs| request.head.target[qs + 1 ..] else "";
        var params = try parseEventQueryParams(self.alloc, query);
        defer params.deinit(self.alloc);

        // 计算当前同步区块：serve 模式从 DB sync_state 读取实时水位，避免缓存停在 block=0 导致脏读
        var use_cache = false;
        var current_sync_block: u64 = 0;
        if (matched_indexer) |idx| {
            current_sync_block = idx.getCurrentBlock();
            use_cache = true;
        } else if (matched_state_key) |sk| {
            if (self.database.getSyncState(sk) catch null) |st| {
                current_sync_block = st.last_synced_block;
                self.database.alloc.free(st.contract_address);
                self.database.alloc.free(st.status);
                use_cache = true;
            }
        }

        const cache_key = try buildEventCacheKey(self.alloc, contract_name, event_name, params.block_from, params.block_to, params.tx_hash, params.address, params.limit, params.offset, params.order_desc);
        defer self.alloc.free(cache_key);

        if (use_cache) {
            if (self.cache.get(cache_key, current_sync_block)) |cached| {
                try self.sendJson(request, cached, .ok);
                return;
            }
        }

        const result = self.database.queryEventLogs(
            contract_name, event_name,
            params.block_from, params.block_to, params.tx_hash,
            params.address,
            params.limit, params.offset, params.order_desc,
        ) catch |e| {
            log.warn("查询事件日志失败 {s}.{s}: {any}", .{ contract_name, event_name, e });
            try self.sendJson(request, "{\"error\":\"query failed\"}", .internal_server_error);
            return;
        };
        defer self.alloc.free(result);

        if (use_cache) {
            self.cache.put(cache_key, result, current_sync_block) catch |e| {
                log.debug("缓存写入失败: {any}", .{e});
            };
        }

        try self.sendJson(request, result, .ok);
    }

    fn handleContracts(self: *Server, request: *std.http.Server.Request) !void {
        var buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer buf.deinit();

        try buf.writer.writeAll("[");
        if (self.indexers.len > 0) {
            for (self.indexers, 0..) |idx, i| {
                if (i > 0) try buf.writer.writeByte(',');
                try buf.writer.writeAll("{\"name\":\"");
                try utils.jsonEscapeString(&buf.writer, idx.contract.name);
                try buf.writer.writeAll("\",\"address\":\"");
                try utils.jsonEscapeString(&buf.writer, idx.contract.address);
                try buf.writer.writeAll("\",\"abi_path\":\"");
                try utils.jsonEscapeString(&buf.writer, idx.contract.abi_path);
                try buf.writer.print("\",\"from_block\":{d},\"events\":[", .{idx.contract.from_block});
                for (idx.contract.events, 0..) |evt, j| {
                    if (j > 0) try buf.writer.writeByte(',');
                    try buf.writer.writeByte('"');
                    try utils.jsonEscapeString(&buf.writer, evt);
                    try buf.writer.writeByte('"');
                }
                try buf.writer.writeAll("]}");
            }
        } else {
            var emitted: usize = 0;
            for (self.configured_contracts) |cc| {
                if (emitted > 0) try buf.writer.writeByte(',');
                emitted += 1;
                try buf.writer.writeAll("{\"name\":\"");
                try utils.jsonEscapeString(&buf.writer, cc.name);
                try buf.writer.writeAll("\",\"address\":\"");
                try utils.jsonEscapeString(&buf.writer, cc.address);
                try buf.writer.writeAll("\",\"abi_path\":\"");
                try utils.jsonEscapeString(&buf.writer, cc.abi_path);
                try buf.writer.print("\",\"from_block\":{d},\"events\":[", .{cc.from_block});
                for (cc.events, 0..) |evt, j| {
                    if (j > 0) try buf.writer.writeByte(',');
                    try buf.writer.writeByte('"');
                    try utils.jsonEscapeString(&buf.writer, evt);
                    try buf.writer.writeByte('"');
                }
                try buf.writer.writeAll("]}");
            }
            for (self.configured_templates) |tc| {
                if (emitted > 0) try buf.writer.writeByte(',');
                emitted += 1;
                try buf.writer.writeAll("{\"name\":\"");
                try utils.jsonEscapeString(&buf.writer, tc.name);
                try buf.writer.writeAll("\",\"address\":\"\",\"abi_path\":\"");
                try utils.jsonEscapeString(&buf.writer, tc.abi_path);
                try buf.writer.print("\",\"from_block\":{d},\"events\":[", .{tc.from_block});
                for (tc.events, 0..) |evt, j| {
                    if (j > 0) try buf.writer.writeByte(',');
                    try buf.writer.writeByte('"');
                    try utils.jsonEscapeString(&buf.writer, evt);
                    try buf.writer.writeByte('"');
                }
                try buf.writer.writeAll("]}");
            }
        }
        try buf.writer.writeAll("]");

        var list = buf.toArrayList();
        defer list.deinit(self.alloc);
        try self.sendJson(request, list.items, .ok);
    }

    fn handleUser(self: *Server, request: *std.http.Server.Request) !void {
        const target = request.head.target;
        const path_end = std.mem.indexOfScalar(u8, target, '?') orelse target.len;
        const path = target[0..path_end];
        const prefix = "/user/";
        if (path.len <= prefix.len or !std.mem.startsWith(u8, path, prefix)) {
            try self.sendJson(request, "{\"error\":\"invalid path, use /user/:table/:pk\"}", .bad_request);
            return;
        }
        const rest = path[prefix.len..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse {
            try self.sendJson(request, "{\"error\":\"invalid path, use /user/:table/:pk\"}", .bad_request);
            return;
        };
        const table_name = rest[0..slash];
        const pk_raw = rest[slash + 1 ..];
        if (table_name.len == 0 or pk_raw.len == 0 or std.mem.indexOfScalar(u8, pk_raw, '/') != null) {
            try self.sendJson(request, "{\"error\":\"invalid path, use /user/:table/:pk\"}", .bad_request);
            return;
        }
        const table = user_schema.find(self.user_tables, table_name) orelse {
            try self.sendJson(request, "{\"error\":\"Not Found\"}", .not_found);
            return;
        };
        const pk = urlDecodeAlloc(self.alloc, pk_raw) catch {
            try self.sendJson(request, "{\"error\":\"invalid pk\"}", .bad_request);
            return;
        };
        defer self.alloc.free(pk);

        const sql = user_schema.selectByPkSql(self.alloc, table.*) catch {
            try self.sendJson(request, "{\"error\":\"table has no primary key\"}", .bad_request);
            return;
        };
        defer self.alloc.free(sql);

        const rows = self.database.ponderQuery(sql, &.{pkParam(table.*, pk)}) catch |e| {
            log.warn("用户表 {s} 查询失败: {any}", .{ table_name, e });
            try self.sendJson(request, "{\"error\":\"query execution failed\"}", .internal_server_error);
            return;
        };
        defer self.database.freeQueryRows(rows);
        if (rows.len == 0) {
            try self.sendJson(request, "{\"error\":\"Not Found\"}", .not_found);
            return;
        }

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        try appendQueryRowJson(self.alloc, &buf, rows[0]);
        try self.sendJson(request, buf.items, .ok);
    }

    fn handleSchema(self: *Server, request: *std.http.Server.Request) !void {
        var buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer buf.deinit();

        try buf.writer.writeAll("{\"endpoints\":[");
        try buf.writer.writeAll("{\"path\":\"/health\",\"method\":\"GET\",\"description\":\"服务健康检查\"},");
        try buf.writer.writeAll("{\"path\":\"/ready\",\"method\":\"GET\",\"description\":\"就绪探针（所有索引器追上链尖返回 200，否则 503）\"},");
        try buf.writer.writeAll("{\"path\":\"/sync_state\",\"method\":\"GET\",\"description\":\"获取所有合约同步状态\"},");
        try buf.writer.writeAll("{\"path\":\"/contracts\",\"method\":\"GET\",\"description\":\"列出所有监听合约\"},");
        try buf.writer.writeAll("{\"path\":\"/schema\",\"method\":\"GET\",\"description\":\"API 自动生成文档\"},");
        try buf.writer.writeAll("{\"path\":\"/cache/stats\",\"method\":\"GET\",\"description\":\"缓存统计\"},");
        try buf.writer.writeAll("{\"path\":\"/metrics\",\"method\":\"GET\",\"description\":\"Prometheus 指标\"},");
        try buf.writer.writeAll("{\"path\":\"/version\",\"method\":\"GET\",\"description\":\"版本信息\"},");
        try buf.writer.writeAll("{\"path\":\"/queries/:name\",\"method\":\"GET\",\"description\":\"执行自定义 SQL 查询\"},");
        try buf.writer.writeAll("{\"path\":\"/stream\",\"method\":\"GET\",\"description\":\"Server-Sent Events (SSE) 实时事件推流\"},");
        try buf.writer.writeAll("{\"path\":\"/user/:table/:pk\",\"method\":\"GET\",\"description\":\"按主键查询 user_ 表\"},");
        try buf.writer.writeAll("{\"path\":\"/events/:contract/:event\",\"method\":\"GET\",\"description\":\"查询事件日志\",\"params\":[");
        try buf.writer.writeAll("{\"name\":\"block_from\",\"type\":\"integer\",\"optional\":true,\"description\":\"起始区块\"},");
        try buf.writer.writeAll("{\"name\":\"block_to\",\"type\":\"integer\",\"optional\":true,\"description\":\"结束区块\"},");
        try buf.writer.writeAll("{\"name\":\"tx_hash\",\"type\":\"string\",\"optional\":true,\"description\":\"交易哈希过滤\"},");
        try buf.writer.writeAll("{\"name\":\"limit\",\"type\":\"integer\",\"optional\":true,\"default\":100,\"max\":1000,\"description\":\"返回条数\"},");
        try buf.writer.writeAll("{\"name\":\"offset\",\"type\":\"integer\",\"optional\":true,\"default\":0,\"description\":\"分页偏移\"},");
        try buf.writer.writeAll("{\"name\":\"order\",\"type\":\"string\",\"optional\":true,\"default\":\"desc\",\"enum\":[\"asc\",\"desc\"],\"description\":\"排序方向\"}]},");
        try buf.writer.writeAll("{\"path\":\"/replay\",\"method\":\"POST\",\"description\":\"重放指定区块范围\"}");
        try buf.writer.writeAll("],\"contracts\":[");
        if (self.indexers.len > 0) {
            for (self.indexers, 0..) |idx, i| {
                if (i > 0) try buf.writer.writeByte(',');
                try buf.writer.print("{{\"name\":\"{s}\",\"address\":\"{s}\",\"events\":[", .{ idx.contract.name, idx.contract.address });
                for (idx.contract.events, 0..) |evt, j| {
                    if (j > 0) try buf.writer.writeByte(',');
                    try buf.writer.print("\"{s}\"", .{evt});
                }
                try buf.writer.writeAll("]}");
            }
        } else {
            var emitted: usize = 0;
            for (self.configured_contracts) |cc| {
                if (emitted > 0) try buf.writer.writeByte(',');
                emitted += 1;
                try buf.writer.print("{{\"name\":\"{s}\",\"address\":\"{s}\",\"events\":[", .{ cc.name, cc.address });
                for (cc.events, 0..) |evt, j| {
                    if (j > 0) try buf.writer.writeByte(',');
                    try buf.writer.print("\"{s}\"", .{evt});
                }
                try buf.writer.writeAll("]}");
            }
            for (self.configured_templates) |tc| {
                if (emitted > 0) try buf.writer.writeByte(',');
                emitted += 1;
                try buf.writer.print("{{\"name\":\"{s}\",\"address\":\"\",\"events\":[", .{tc.name});
                for (tc.events, 0..) |evt, j| {
                    if (j > 0) try buf.writer.writeByte(',');
                    try buf.writer.print("\"{s}\"", .{evt});
                }
                try buf.writer.writeAll("]}");
            }
        }
        try buf.writer.writeAll("]}");

        var list = buf.toArrayList();
        defer list.deinit(self.alloc);
        try self.sendJson(request, list.items, .ok);
    }

    fn handleCacheStats(self: *Server, request: *std.http.Server.Request) !void {
        const stats = self.cache.stats();
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        try buf.print(self.alloc,
            "{{\"cached_entries\":{d},\"total_bytes\":{d}}}",
            .{ stats.count, stats.total_bytes },
        );
        try self.sendJson(request, buf.items, .ok);
    }

    fn lag(idx: *indexer.Indexer) ?u64 {
        const tip = idx.last_tip.load(.monotonic);
        // Indexer 的 last_tip 是 u64，0 是这里唯一能识别的“尚无 tip”哨兵。
        if (tip == 0) return null;
        const cur = idx.getCurrentBlock();
        return if (tip > cur) tip - cur else 0;
    }

    fn handleMetrics(self: *Server, request: *std.http.Server.Request) !void {
        var buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer buf.deinit();

        const stats = self.cache.stats();

        try buf.writer.print(
            "# HELP zponder_cache_entries 缓存条目数\n" ++
            "# TYPE zponder_cache_entries gauge\n" ++
            "zponder_cache_entries {d}\n" ++
            "# HELP zponder_cache_bytes 缓存占用字节数\n" ++
            "# TYPE zponder_cache_bytes gauge\n" ++
            "zponder_cache_bytes {d}\n" ++
            "# HELP zponder_indexers 索引器数量\n" ++
            "# TYPE zponder_indexers gauge\n" ++
            "zponder_indexers {d}\n" ++
            "# HELP zponder_dead_letters raw_logs 中尚未处理的日志数\n" ++
            "# TYPE zponder_dead_letters gauge\n" ++
            "zponder_dead_letters {d}\n",
            .{ stats.count, stats.total_bytes, self.indexers.len, self.database.countRawLogs() catch 0 },
        );

        // RPC 请求/错误计数（所有索引器共享同一 RPC 客户端）
        if (self.indexers.len > 0) {
            const rpc = self.indexers[0].rpc;
            try buf.writer.print(
                "# HELP zponder_rpc_requests_total RPC 请求总数\n" ++
                "# TYPE zponder_rpc_requests_total counter\n" ++
                "zponder_rpc_requests_total {d}\n" ++
                "# HELP zponder_rpc_errors_total RPC 错误总数\n" ++
                "# TYPE zponder_rpc_errors_total counter\n" ++
                "zponder_rpc_errors_total {d}\n",
                .{ rpc.total_requests.load(.monotonic), rpc.total_errors.load(.monotonic) },
            );
        }

        // 业务投影（ponder.db）写入失败计数
        if (self.js) |js| {
            try buf.writer.print(
                "# HELP zponder_projection_errors_total ponder.db 投影写入失败总数\n" ++
                "# TYPE zponder_projection_errors_total counter\n" ++
                "zponder_projection_errors_total {d}\n",
                .{js.projectionErrorCount()},
            );
        }

        for (self.indexers) |idx| {
            const status = idx.getStatus();
            const status_str = switch (status) {
                .running => @as(u8, 1),
                .stopped => @as(u8, 0),
                .error_state => @as(u8, 2),
                .replaying => @as(u8, 3),
            };
            const current_block = idx.getCurrentBlock();
            const lag_blocks = lag(idx) orelse 0;
            try buf.writer.print(
                "# HELP zponder_indexer_current_block 索引器当前区块\n" ++
                "# TYPE zponder_indexer_current_block gauge\n" ++
                "zponder_indexer_current_block{{contract=\"{s}\"}} {d}\n" ++
                "# HELP zponder_indexer_status 索引器状态码\n" ++
                "# TYPE zponder_indexer_status gauge\n" ++
                "zponder_indexer_status{{contract=\"{s}\"}} {d}\n" ++
                "# HELP zponder_indexer_lag 同步滞后块数（tip - 当前）\n" ++
                "# TYPE zponder_indexer_lag gauge\n" ++
                "zponder_indexer_lag{{contract=\"{s}\"}} {d}\n" ++
                // 只新增 running；标签沿用既有的 contract，不再另起一套 name 标签
                // （否则同一指标会出现 contract=/name= 两条重复序列）。
                "# HELP zponder_indexer_running 索引器是否正在运行\n" ++
                "# TYPE zponder_indexer_running gauge\n" ++
                "zponder_indexer_running{{contract=\"{s}\"}} {d}\n",
                .{
                    idx.contract.name, current_block,
                    idx.contract.name, status_str,
                    idx.contract.name, lag_blocks,
                    idx.contract.name, @intFromBool(status == .running),
                },
            );
        }

        var list = buf.toArrayList();
        defer list.deinit(self.alloc);
        const origin = self.corsOrigin(request);
        try request.respond(list.items, .{
            .status = .ok,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/plain; charset=utf-8" },
                .{ .name = "Access-Control-Allow-Origin", .value = origin },
            },
        });
    }

    fn handleHealth(self: *Server, request: *std.http.Server.Request) !void {
        var buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer buf.deinit();

        const cache_stats = self.cache.stats();
        var ready = true;
        for (self.indexers) |idx| {
            if (idx.getStatus() != .running) ready = false;
        }

        try buf.writer.print("{{\"status\":\"ok\",\"ready\":{},\"dead_letters\":{d},\"indexers\":[", .{ ready, self.database.countRawLogs() catch 0 });
        for (self.indexers, 0..) |idx, i| {
            if (i > 0) try buf.writer.writeByte(',');
            const status_str = switch (idx.getStatus()) {
                .running => "running",
                .stopped => "stopped",
                .error_state => "error",
                .replaying => "replaying",
            };
            try buf.writer.writeAll("{\"name\":\"");
            try utils.jsonEscapeString(&buf.writer, idx.contract.name);
            try buf.writer.print(
                "\",\"current_block\":{d},\"status\":\"{s}\",\"lag_blocks\":",
                .{ idx.getCurrentBlock(), status_str },
            );
            if (lag(idx)) |lag_blocks| {
                try buf.writer.print("{d}}}", .{lag_blocks});
            } else {
                try buf.writer.writeAll("null}");
            }
        }
        try buf.writer.print(
            "],\"cache\":{{\"entries\":{d},\"bytes\":{d}}}}}",
            .{ cache_stats.count, cache_stats.total_bytes },
        );

        var list = buf.toArrayList();
        defer list.deinit(self.alloc);
        try self.sendJson(request, list.items, .ok);
    }

    fn handleReady(self: *Server, request: *std.http.Server.Request) !void {
        if (self.indexers.len == 0) {
            try self.sendJson(request, "{\"ready\":true,\"mode\":\"serve\",\"indexers\":[]}", .ok);
            return;
        }

        var items_buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer items_buf.deinit();

        var all_ready = true;
        for (self.indexers, 0..) |idx, i| {
            if (i > 0) try items_buf.writer.writeByte(',');
            const status = idx.getStatus();
            const status_str = switch (status) {
                .running => "running",
                .stopped => "stopped",
                .error_state => "error",
                .replaying => "replaying",
            };
            const cur = idx.getCurrentBlock();
            const tip = idx.last_tip.load(.monotonic);
            const finished_end_block = if (idx.contract.end_block) |end_b| cur > end_b else false;
            const idx_lag = if (finished_end_block) 0 else computeLag(cur, tip);
            const idx_ready = isIndexerReady(status, cur, tip, idx.contract.from_block, idx.contract.end_block);
            if (!idx_ready) all_ready = false;

            try items_buf.writer.writeAll("{\"name\":\"");
            try utils.jsonEscapeString(&items_buf.writer, idx.contract.name);
            try items_buf.writer.print(
                "\",\"status\":\"{s}\",\"current_block\":{d},\"tip\":{d},\"lag\":{d},\"ready\":{}}}",
                .{ status_str, cur, tip, idx_lag, idx_ready },
            );
        }

        var buf: std.Io.Writer.Allocating = .init(self.alloc);
        defer buf.deinit();
        try buf.writer.print("{{\"ready\":{},\"indexers\":[{s}]}}", .{ all_ready, items_buf.written() });

        var list = buf.toArrayList();
        defer list.deinit(self.alloc);
        const http_status: std.http.Status = if (all_ready) .ok else .service_unavailable;
        try self.sendJson(request, list.items, http_status);
    }

    /// 模板变量 (返回值由调用方负责 deinit)
    fn buildTemplateVars(self: *Server) !template.VarMap {
        var vars = try template.VarMap.init(self.alloc, 5);
        errdefer vars.deinit(self.alloc);

        try vars.putOwned(self.alloc, 0, "API", try std.fmt.allocPrint(self.alloc, "http://{s}:{d}", .{ self.config.host, self.config.port }));
        try vars.putOwned(self.alloc, 1, "VERSION", try std.fmt.allocPrint(self.alloc, "{s} ({s})", .{ build_options.version, build_options.git_commit }));

        // 合约列表
        var cb = std.ArrayList(u8).empty;
        try cb.appendSlice(self.alloc, "[");
        for (self.indexers, 0..) |idx, i| {
            if (i > 0) try cb.appendSlice(self.alloc, ",");
            try cb.print(self.alloc, "{{\"name\":\"{s}\",\"address\":\"{s}\",\"block\":{}}}", .{
                idx.contract.name, idx.contract.address, idx.getCurrentBlock(),
            });
        }
        try cb.appendSlice(self.alloc, "]");
        try vars.putOwned(self.alloc, 2, "CONTRACTS", cb.items);

        // 同步状态
        var sb = std.ArrayList(u8).empty;
        try sb.appendSlice(self.alloc, "[");
        for (self.indexers, 0..) |idx, i| {
            if (i > 0) try sb.appendSlice(self.alloc, ",");
            try sb.print(self.alloc, "{{\"name\":\"{s}\",\"block\":{},\"state\":\"syncing\"}}", .{ idx.contract.name, idx.getCurrentBlock() });
        }
        try sb.appendSlice(self.alloc, "]");
        try vars.putOwned(self.alloc, 3, "SYNC_STATE", sb.items);

        const cs = self.cache.stats();
        try vars.putOwned(self.alloc, 4, "CACHE_STATS", try std.fmt.allocPrint(self.alloc, "{{\"entries\":{},\"bytes\":{}}}", .{ cs.count, cs.total_bytes }));

        return vars;
    }

    fn deinitTemplateVars(self: *Server, v: *template.VarMap) void {
        for (v.values) |val| self.alloc.free(val);
        for (v.keys) |key| self.alloc.free(key);
        v.deinit(self.alloc);
    }

    fn handleDashboard(self: *Server, request: *std.http.Server.Request) !void {
        // 重定向到静态页面，由 HTMX 拉取数据
        const prefix = "/dashboards/";
        const name = if (request.head.target.len >= prefix.len)
            request.head.target[prefix.len..]
        else
            "";

        if (name.len == 0) {
            var buf: std.Io.Writer.Allocating = .init(self.alloc);
            defer buf.deinit();
            try buf.writer.writeAll("[");
            for (self.dashboards, 0..) |d, i| {
                if (i > 0) try buf.writer.writeByte(',');
                try buf.writer.writeAll("{\"name\":\"");
                try utils.jsonEscapeString(&buf.writer, d.name);
                try buf.writer.writeAll("\",\"title\":\"");
                try utils.jsonEscapeString(&buf.writer, d.title);
                try buf.writer.print("\",\"widgets\":{d}}}", .{d.widgets.len});
            }
            try buf.writer.writeAll("]");
            var list = buf.toArrayList();
            defer list.deinit(self.alloc);
            try self.sendJson(request, list.items, .ok);
            return;
        }

        // Serve static dashboard page with template vars
        try self.handlePagePath(request, "pages/dashboard.html");
    }

    fn handlePage(self: *Server, request: *std.http.Server.Request) !void {
        const prefix = "/pages/";
        const raw_name = request.head.target[prefix.len..];
        const page_name = if (std.mem.indexOfScalar(u8, raw_name, '?')) |q| raw_name[0..q] else raw_name;
        if (page_name.len == 0) {
            try self.sendJson(request, "{\"error\":\"usage: /pages/:name\"}", .bad_request);
            return;
        }
        if (!isSafePageName(page_name)) {
            try self.sendJson(request, "{\"error\":\"invalid page name\"}", .bad_request);
            return;
        }
        var path_buf: [512]u8 = undefined;
        const file_path = try std.fmt.bufPrint(&path_buf, "pages/{s}.html", .{page_name});
        try self.handlePagePath(request, file_path);
    }

    fn handlePagePath(self: *Server, request: *std.http.Server.Request, file_path: []const u8) !void {
        const raw = std.Io.Dir.cwd().readFileAlloc(self.io, file_path, self.alloc, .limited(256 * 1024)) catch {
            try self.sendJson(request, "{\"error\":\"page not found\"}", .not_found);
            return;
        };
        defer self.alloc.free(raw);

        var vars = self.buildTemplateVars() catch template.VarMap{ .keys = &.{}, .values = &.{} };
        defer {
            for (vars.keys) |k| self.alloc.free(k);
            for (vars.values) |v| self.alloc.free(v);
            vars.deinit(self.alloc);
        }

        const rendered = template.render(self.alloc, self.io, raw, vars) catch raw;
        defer if (rendered.ptr != raw.ptr) self.alloc.free(rendered);

        try request.respond(rendered, .{
            .status = .ok,
            .extra_headers = &.{
                .{ .name = "Content-Type", .value = "text/html; charset=utf-8" },
                .{ .name = "Access-Control-Allow-Origin", .value = self.corsOrigin(request) },
            },
        });
    }

    fn handleVersion(self: *Server, request: *std.http.Server.Request) !void {
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.alloc);
        try buf.print(self.alloc,
            "{{\"version\":\"{s}\",\"commit\":\"{s}\",\"zig_version\":\"{s}\"}}",
            .{ build_options.version, build_options.git_commit, @import("builtin").zig_version_string },
        );
        try self.sendJson(request, buf.items, .ok);
    }

    fn handleReplay(self: *Server, request: *std.http.Server.Request) !void {
        // 解析查询参数（简化版 replay）
        const query_start = std.mem.indexOf(u8, request.head.target, "?");
        var contract_name: []const u8 = "";
        var contract_name_owned = false;
        var from_block: u64 = 0;
        var to_block: u64 = 0;

        if (query_start) |qs| {
            const query = request.head.target[qs + 1 ..];
            var param_it = std.mem.splitSequence(u8, query, "&");
            while (param_it.next()) |param| {
                var kv = std.mem.splitSequence(u8, param, "=");
                const key = kv.next() orelse continue;
                const val = kv.next() orelse continue;

                const decoded = urlDecodeAlloc(self.alloc, val) catch continue;
                defer self.alloc.free(decoded);

                if (std.mem.eql(u8, key, "contract")) {
                    contract_name = try self.alloc.dupe(u8, decoded);
                    contract_name_owned = true;
                } else if (std.mem.eql(u8, key, "from_block")) {
                    from_block = std.fmt.parseInt(u64, decoded, 10) catch 0;
                } else if (std.mem.eql(u8, key, "to_block")) {
                    to_block = std.fmt.parseInt(u64, decoded, 10) catch 0;
                }
            }
        }
        defer if (contract_name_owned) self.alloc.free(contract_name);

        if (contract_name.len == 0 or from_block == 0) {
            try self.sendJson(request, "{\"error\":\"missing contract or from_block\"}", .bad_request);
            return;
        }

        var found = false;
        for (self.indexers) |idx| {
            if (std.mem.eql(u8, idx.contract.name, contract_name)) {
                idx.setReplay(from_block, to_block) catch |e| {
                    log.err("重放失败 {s}: {any}", .{ contract_name, e });
                    try self.sendJson(request, "{\"error\":\"replay failed\"}", .internal_server_error);
                    return;
                };
                found = true;
                break;
            }
        }

        if (!found) {
            try self.sendJson(request, "{\"error\":\"contract not found\"}", .not_found);
            return;
        }

        try self.sendJson(request, "{\"status\":\"replaying\"}", .ok);
    }

    fn handleStream(self: *Server, request: *std.http.Server.Request) !void {
        // SSE 长连接单独限流，防止占满全部 HTTP 并发槽位导致 REST API 拒绝服务
        var cur = self.active_sse_connections.load(.monotonic);
        while (true) {
            if (cur >= MAX_SSE_CONNECTIONS) {
                try self.sendJson(request, "{\"error\":\"Too many SSE subscribers\"}", .service_unavailable);
                return;
            }
            if (self.active_sse_connections.cmpxchgWeak(cur, cur + 1, .acq_rel, .monotonic)) |actual| {
                cur = actual;
            } else {
                break;
            }
        }
        defer _ = self.active_sse_connections.fetchSub(1, .monotonic);

        const origin = self.corsOrigin(request);

        var stream_buf: [4096]u8 = undefined;
        var bw = try request.respondStreaming(&stream_buf, .{
            .respond_options = .{
                .status = .ok,
                .extra_headers = &.{
                    .{ .name = "Content-Type", .value = "text/event-stream" },
                    .{ .name = "Cache-Control", .value = "no-cache" },
                    .{ .name = "Access-Control-Allow-Origin", .value = origin },
                },
            },
        });

        // connected 握手消息
        bw.writer.writeAll("retry: 3000\n\nevent: connected\ndata: {\"status\":\"connected\",\"service\":\"zponder SSE real-time stream\"}\n\n") catch {};
        bw.writer.flush() catch {};
        bw.flush() catch {};

        // 订阅事件总线
        const sub = try self.event_bus.subscribe();
        defer {
            self.event_bus.unsubscribe(sub);
            sub.deinit();
        }

        // 循环推送事件；客户端断开时 writeAll/flush 报错退出
        while (true) {
            var ev = sub.next(self.io) orelse break;
            defer ev.deinit(self.alloc);

            var out: std.Io.Writer.Allocating = .init(self.alloc);
            defer out.deinit();
            out.writer.writeAll("event: ") catch continue;
            writeSanitizedSseEventName(&out.writer, ev.event_name) catch continue;
            out.writer.writeAll("\ndata: ") catch continue;
            writeSsePayload(&out.writer, &ev) catch continue;
            out.writer.writeAll("\n\n") catch continue;

            bw.writer.writeAll(out.written()) catch break;
            bw.writer.flush() catch break;
            bw.flush() catch break;
        }
    }

    // ========================================================================
    // 自定义 SQL 查询 (config-driven)
    // ========================================================================
    fn handleQuery(self: *Server, request: *std.http.Server.Request) !void {
        const prefix = "/queries/";
        const rest = request.head.target[prefix.len..];
        const query_name = if (std.mem.indexOf(u8, rest, "?")) |qs| rest[0..qs] else rest;

        if (query_name.len == 0) {
            try self.sendJson(request, "{\"error\":\"missing query name, use /queries/:name\"}", .bad_request);
            return;
        }

        // 查找配置的查询定义
        var query_cfg: ?*const config.QueryConfig = null;
        for (self.queries) |*q| {
            if (std.mem.eql(u8, q.name, query_name)) {
                query_cfg = q;
                break;
            }
        }
        const qc = query_cfg orelse {
            try self.sendJson(request, "{\"error\":\"query not found\"}", .not_found);
            return;
        };

        if (self.database.backend_type == .rocksdb) {
            try self.sendJson(request, "{\"error\":\"SQL queries require SQLite or PostgreSQL backend\"}", .bad_request);
            return;
        }


        // 解析查询参数
        var param_values = std.ArrayList([]const u8).empty;
        defer {
            for (param_values.items) |v| self.alloc.free(v);
            param_values.deinit(self.alloc);
        }
        var param_names = std.ArrayList([]const u8).empty;
        defer param_names.deinit(self.alloc);

        const query_start = std.mem.indexOf(u8, request.head.target, "?");
        if (query_start) |qs| {
            const query = request.head.target[qs + 1 ..];
            var param_it = std.mem.splitSequence(u8, query, "&");
            while (param_it.next()) |param| {
                var kv = std.mem.splitSequence(u8, param, "=");
                const key = kv.next() orelse continue;
                const val = kv.next() orelse continue;
                const decoded = urlDecodeAlloc(self.alloc, val) catch continue;

                // 检查是否为配置的参数
                var matched = false;
                for (qc.params) |p| {
                    if (std.mem.eql(u8, key, p.name)) {
                        try param_names.append(self.alloc, p.name);
                        try param_values.append(self.alloc, decoded);
                        matched = true;
                        break;
                    }
                }
                if (!matched) self.alloc.free(decoded);
            }
        }

        // 补全未提供的参数（使用默认值）
        for (qc.params) |p| {
            var found = false;
            for (param_names.items) |n| {
                if (std.mem.eql(u8, n, p.name)) { found = true; break; }
            }
            if (!found) {
                try param_names.append(self.alloc, p.name);
                try param_values.append(self.alloc, try self.alloc.dupe(u8, p.default_value));
            }
        }

        // 转换 SQL：将 $param_name 替换为后端口占位符
        var translated_sql = std.ArrayList(u8).empty;
        defer translated_sql.deinit(self.alloc);
        var i: usize = 0;
        while (i < qc.sql.len) {
            if (qc.sql[i] == '$' and i + 1 < qc.sql.len) {
                // 尝试匹配参数名
                const rest_sql = qc.sql[i + 1 ..];
                var param_idx: ?usize = null;
                var name_len: usize = 0;
                for (param_names.items, 0..) |name, pi| {
                    if (std.mem.startsWith(u8, rest_sql, name)) {
                        // 确保是单词边界
                        const after = i + 1 + name.len;
                        if (after >= qc.sql.len or !std.ascii.isAlphanumeric(qc.sql[after]) and qc.sql[after] != '_') {
                            param_idx = pi;
                            name_len = name.len;
                            break;
                        }
                    }
                }
                if (param_idx) |pi| {
                    if (self.database.backend_type == .postgresql) {
                        try translated_sql.print(self.alloc, "${d}", .{pi + 1});
                    } else {
                        try translated_sql.append(self.alloc, '?');
                    }
                    i += 1 + name_len;
                    continue;
                }
            }
            try translated_sql.append(self.alloc, qc.sql[i]);
            i += 1;
        }

        // 缓存键（长度前缀编码，防止参数值含 `:` 导致跨参数缓存碰撞）
        const cache_key = try buildQueryCacheKey(self.alloc, query_name, param_names.items, param_values.items);
        defer self.alloc.free(cache_key);

        // 缓存检查
        var current_sync_block: u64 = 0;
        for (self.indexers) |idx| {
            const b = idx.getCurrentBlock();
            if (b > current_sync_block) current_sync_block = b;
        }
        if (self.cache.get(cache_key, current_sync_block)) |cached| {
            try self.sendJson(request, cached, .ok);
            return;
        }

        // 执行查询
        const result = self.database.execQuery(
            translated_sql.items,
            param_names.items,
            param_values.items,
        ) catch |e| {
            log.warn("自定义查询 {s} 失败: {any}", .{ query_name, e });
            try self.sendJson(request, "{\"error\":\"query execution failed\"}", .internal_server_error);
            return;
        };
        defer self.alloc.free(result);

        // 写入缓存
        _ = self.cache.put(cache_key, result, current_sync_block) catch {
            log.debug("查询缓存写入失败: {s}", .{query_name});
        };

        try self.sendJson(request, result, .ok);
    }
};

/// 从原始 HTTP 头缓冲区中提取 Origin 头值（大小写不敏感）
fn extractOriginHeader(head_buffer: []const u8) []const u8 {
    var it = std.mem.splitSequence(u8, head_buffer, "\r\n");
    _ = it.next(); // 跳过请求行
    while (it.next()) |line| {
        if (line.len == 0) break;
        if (std.ascii.startsWithIgnoreCase(line, "Origin:")) {
            var val = line["Origin:".len..];
            // 跳过前导空格
            while (val.len > 0 and val[0] == ' ') val = val[1..];
            return val;
        }
    }
    return "";
}

// ============================================================================
// 单元测试
// ============================================================================

test "HTTP 读写超时为 0 时保持关闭" {
    try std.testing.expect(httpIoTimeout(0) == .none);
    switch (httpIoTimeout(200)) {
        .duration => |d| try std.testing.expectEqual(@as(i64, 200), d.raw.toMilliseconds()),
        else => return error.TestUnexpectedResult,
    }
}

test "HTTP 读超时切断只连接不发请求的客户端" {
    const alloc = std.testing.allocator;
    var backend = std.Io.Threaded.init(alloc, .{});
    defer backend.deinit();
    const io = backend.io();

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);

    var cfg = config.HttpConfig{
        .host = "127.0.0.1",
        .port = 0,
        .read_timeout_ms = 200,
        .write_timeout_ms = 200,
        .max_body_size = 1024,
        .cors_origins = &.{},
        .rate_limit_rps = null,
        .rate_limit_burst = null,
        .api_token = "",
    };
    var srv: Server = undefined;
    srv.io = io;
    srv.config = &cfg;
    srv.running = std.atomic.Value(bool).init(true);

    var done = std.atomic.Value(bool).init(false);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(listen: *std.Io.net.Server, http: *Server, flag: *std.atomic.Value(bool)) void {
            const stream = listen.accept(http.io) catch {
                flag.store(true, .release);
                return;
            };
            http.handleConnection(stream);
            flag.store(true, .release);
        }
    }.run, .{ &server, &srv, &done });

    const client_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(server.socket.address.getPort()) };
    const client = try client_addr.connect(io, .{ .mode = .stream });
    const started = monoMs();
    while (!done.load(.acquire) and monoMs() - started < 3000) {
        std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
    }
    const elapsed = monoMs() - started;
    client.close(io);
    worker.join();
    try std.testing.expect(done.load(.acquire));
    try std.testing.expect(elapsed >= 100);
    try std.testing.expect(elapsed < 2000);
}

test "HTTP 写超时切断不读取响应的对端" {
    const alloc = std.testing.allocator;
    var backend = std.Io.Threaded.init(alloc, .{});
    defer backend.deinit();
    const io = backend.io();

    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    var release = std.atomic.Value(bool).init(false);
    const holder = try std.Thread.spawn(.{}, struct {
        fn run(listen: *std.Io.net.Server, io_: std.Io, release_: *std.atomic.Value(bool)) void {
            const stream = listen.accept(io_) catch return;
            defer stream.close(io_);
            var waited_ms: u32 = 0;
            while (!release_.load(.acquire) and waited_ms < 3000) : (waited_ms += 20) {
                std.Io.sleep(io_, .fromMilliseconds(20), .awake) catch return;
            }
        }
    }.run, .{ &server, io, &release });
    defer {
        release.store(true, .release);
        server.deinit(io);
        holder.join();
    }

    const client_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(server.socket.address.getPort()) };
    const client = try client_addr.connect(io, .{ .mode = .stream });
    defer client.close(io);

    var timed_vtable: std.Io.VTable = undefined;
    const conn_io = installHttpIoTimeouts(io, &timed_vtable, 0, 200);
    var sndbuf: c_int = 16384;
    _ = std.c.setsockopt(client.socket.handle, std.c.SOL.SOCKET, std.c.SO.SNDBUF, &sndbuf, @sizeOf(c_int));
    var write_buf: [4096]u8 = undefined;
    var stream_writer = client.writer(conn_io, &write_buf);
    var chunk: [262144]u8 = undefined;
    @memset(&chunk, 'a');

    const started = monoMs();
    var saw_err = false;
    for (0..128) |_| {
        stream_writer.interface.writeAll(&chunk) catch {
            saw_err = true;
            break;
        };
    }
    const elapsed = monoMs() - started;
    try std.testing.expect(saw_err);
    try std.testing.expect(elapsed >= 100);
    try std.testing.expect(elapsed < 2000);
}

test "urlDecodeAlloc basic" {
    const alloc = std.testing.allocator;
    {
        const decoded = try urlDecodeAlloc(alloc, "hello%20world");
        defer alloc.free(decoded);
        try std.testing.expectEqualStrings("hello world", decoded);
    }
    {
        const decoded = try urlDecodeAlloc(alloc, "0xabc%3Ddef");
        defer alloc.free(decoded);
        try std.testing.expectEqualStrings("0xabc=def", decoded);
    }
    {
        // 无编码时返回原样
        const decoded = try urlDecodeAlloc(alloc, "plain");
        defer alloc.free(decoded);
        try std.testing.expectEqualStrings("plain", decoded);
    }
}

test "extractOriginHeader" {
    const buf = "GET /events/test/Transfer HTTP/1.1\r\nHost: localhost\r\nOrigin: http://example.com\r\n\r\n";
    const origin = extractOriginHeader(buf);
    try std.testing.expectEqualStrings("http://example.com", origin);

    const buf2 = "GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n";
    const origin2 = extractOriginHeader(buf2);
    try std.testing.expectEqualStrings("", origin2);
}

test "RateLimiter token bucket" {
    var rl = RateLimiter.init(10.0, 5.0);
    const now: i64 = 1000;

    // 初始有 burst 个令牌
    try std.testing.expect(rl.allow(now));
    try std.testing.expect(rl.allow(now));
    try std.testing.expect(rl.allow(now));
    try std.testing.expect(rl.allow(now));
    try std.testing.expect(rl.allow(now));
    // 第 6 个应被拒绝
    try std.testing.expect(!rl.allow(now));

    // 100ms 后恢复 1 个令牌 (10 tokens/sec = 1 token/100ms)
    try std.testing.expect(rl.allow(now + 100));
    try std.testing.expect(!rl.allow(now + 100));
}

test "RateLimiter zero rate means unlimited" {
    var rl = RateLimiter.init(0.0, 0.0);
    try std.testing.expect(rl.allow(1000));
    try std.testing.expect(rl.allow(1000));
}

test "parseEventQueryParams 解析 /events 查询参数" {
    const alloc = std.testing.allocator;

    {
        // 默认值
        var p = try parseEventQueryParams(alloc, "");
        defer p.deinit(alloc);
        try std.testing.expect(p.block_from == null);
        try std.testing.expect(p.block_to == null);
        try std.testing.expect(p.tx_hash == null);
        try std.testing.expect(p.address == null);
        try std.testing.expectEqual(@as(u32, 100), p.limit);
        try std.testing.expectEqual(@as(u32, 0), p.offset);
        try std.testing.expect(p.order_desc);
    }
    {
        // 标量参数：limit 夹紧、order=asc
        var p = try parseEventQueryParams(alloc, "block_from=5&block_to=9&limit=2000&offset=3&order=asc");
        defer p.deinit(alloc);
        try std.testing.expectEqual(@as(?u64, 5), p.block_from);
        try std.testing.expectEqual(@as(?u64, 9), p.block_to);
        try std.testing.expectEqual(@as(u32, 1000), p.limit);
        try std.testing.expectEqual(@as(u32, 3), p.offset);
        try std.testing.expect(!p.order_desc);
    }
    {
        // address 透传 + URL 解码；空串是"已提供地址"而非"未提供"
        var p = try parseEventQueryParams(alloc, "address=0xA%3Aad%3Db");
        defer p.deinit(alloc);
        try std.testing.expect(p.address != null);
        try std.testing.expectEqualStrings("0xA:ad=b", p.address.?);

        var q = try parseEventQueryParams(alloc, "address=");
        defer q.deinit(alloc);
        try std.testing.expect(q.address != null);
        try std.testing.expectEqualStrings("", q.address.?);
    }
    {
        // 重复参数后者生效，且前一次的 dupe 必须被释放（testing allocator 会报泄漏）
        var p = try parseEventQueryParams(alloc, "address=a&address=b&tx_hash=t1&tx_hash=t2");
        defer p.deinit(alloc);
        try std.testing.expectEqualStrings("b", p.address.?);
        try std.testing.expectEqualStrings("t2", p.tx_hash.?);
    }
    {
        // 未知键忽略；含 ':' 的值（百分号编码）原样进参数
        var p = try parseEventQueryParams(alloc, "nope=1&tx_hash=a%3Aad");
        defer p.deinit(alloc);
        try std.testing.expectEqualStrings("a:ad", p.tx_hash.?);
        try std.testing.expect(p.address == null);
    }
    {
        // 审查给出的两个撞键请求：解析后字段切分不同（旧拼接格式会得到同一个键）
        var p = try parseEventQueryParams(alloc, "tx_hash=a%3Aad%3Db&address=c");
        defer p.deinit(alloc);
        try std.testing.expectEqualStrings("a:ad=b", p.tx_hash.?);
        try std.testing.expectEqualStrings("c", p.address.?);

        var q = try parseEventQueryParams(alloc, "tx_hash=a&address=b%3Aad%3Dc");
        defer q.deinit(alloc);
        try std.testing.expectEqualStrings("a", q.tx_hash.?);
        try std.testing.expectEqualStrings("b:ad=c", q.address.?);
    }
}

test "buildEventCacheKey 单射：任意两个不同请求产生不同键" {
    const alloc = std.testing.allocator;

    const Case = struct {
        label: []const u8,
        tx: ?[]const u8 = null,
        addr: ?[]const u8 = null,
        limit: u32 = 100,
        offset: u32 = 0,
        desc: bool = true,
        bf: ?u64 = null,
        bt: ?u64 = null,
    };
    const cases = [_]Case{
        .{ .label = "无地址" },
        .{ .label = "空地址（模板行）", .addr = "" },
        .{ .label = "地址 0xAAAA", .addr = "0xAAAA" },
        .{ .label = "地址 0xaaaa（大小写不同 = 不同过滤条件）", .addr = "0xaaaa" },
        .{ .label = "空 tx_hash", .tx = "" },
        .{ .label = "tx_hash 含冒号 A", .tx = "a:ad=b", .addr = "c" },
        .{ .label = "tx_hash 含冒号 B（旧拼接格式下与上一行撞键）", .tx = "a", .addr = "b:ad=c" },
        .{ .label = "limit 不同", .addr = "0xAAAA", .limit = 101 },
        .{ .label = "offset 不同", .addr = "0xAAAA", .offset = 1 },
        .{ .label = "order 不同", .addr = "0xAAAA", .desc = false },
        .{ .label = "block_from 不同", .addr = "0xAAAA", .bf = 7 },
        .{ .label = "block_to 不同", .addr = "0xAAAA", .bt = 7 },
    };

    var keys: [cases.len][]u8 = undefined;
    for (cases, 0..) |c, i| {
        keys[i] = try buildEventCacheKey(alloc, "curve", "Transfer", c.bf, c.bt, c.tx, c.addr, c.limit, c.offset, c.desc);
    }
    defer for (keys) |k| alloc.free(k);

    for (cases, 0..) |a, i| {
        for (cases, 0..) |b, j| {
            if (i >= j) continue;
            if (std.mem.eql(u8, keys[i], keys[j])) {
                std.debug.print("撞键: [{s}] 与 [{s}] 同为 {s}\n", .{ a.label, b.label, keys[i] });
                return error.EventCacheKeyCollision;
            }
        }
    }

    // 正向对照：完全相同的参数必须得到完全相同的键（缓存仍能命中）
    const k1 = try buildEventCacheKey(alloc, "curve", "Transfer", null, null, "a", "0xAAAA", 100, 0, true);
    defer alloc.free(k1);
    const k2 = try buildEventCacheKey(alloc, "curve", "Transfer", null, null, "a", "0xAAAA", 100, 0, true);
    defer alloc.free(k2);
    try std.testing.expectEqualStrings(k1, k2);
}

test "?address= 解析结果透传到 queryEventLogs" {
    const alloc = std.testing.allocator;

    const cfg = db.DatabaseConfig{ .db_type = "sqlite", .db_name = ":memory:", .wal_mode = true, .busy_timeout_ms = 5000, .max_connections = 10 };
    var client = try db.Client.init(alloc, &cfg);
    defer client.deinit();
    try client.migrate();

    const evt = abi.AbiEvent{ .name = "Transfer", .inputs = &.{.{ .name = "value", .type = "uint256", .indexed = false }}, .signature = std.mem.zeroes([32]u8) };
    var events = try alloc.alloc(abi.AbiEvent, 1);
    events[0] = evt;
    defer alloc.free(events);
    const ac = abi.AbiContract{ .events = events, .functions = &.{} };
    try client.autoMigrateContract("curve", &ac, &.{"Transfer"}, "");
    const fields = [_]db.DecodedField{.{ .name = "value", .value = "7" }};
    _ = try client.insertEventLog("curve", "Transfer", &fields, 10, "0xt1", 0, "0xA");
    _ = try client.insertEventLog("curve", "Transfer", &fields, 11, "0xt2", 0, "0xB");

    // 真实请求形态：/events/curve/Transfer?address=0xB&limit=50
    var p = try parseEventQueryParams(alloc, "address=0xB&limit=50");
    defer p.deinit(alloc);

    const json_str = try client.queryEventLogs("curve", "Transfer", p.block_from, p.block_to, p.tx_hash, p.address, p.limit, p.offset, p.order_desc);
    defer alloc.free(json_str);

    try std.testing.expect(std.mem.indexOf(u8, json_str, "0xB") != null);
    try std.testing.expect(std.mem.indexOf(u8, json_str, "0xA") == null);
}

fn httpBodyForTest(alloc: std.mem.Allocator, io: std.Io, srv: *Server, target: []const u8) ![]u8 {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);

    srv.running.store(true, .monotonic);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(listen: *std.Io.net.Server, http: *Server) void {
            const stream = listen.accept(http.io) catch return;
            http.handleConnection(stream);
        }
    }.run, .{ &listener, srv });
    var worker_live = true;
    defer if (worker_live) worker.join();

    const client_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(listener.socket.address.getPort()) };
    const client = try client_addr.connect(io, .{ .mode = .stream });
    var client_live = true;
    defer if (client_live) client.close(io);

    var request_buf: [1024]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "GET {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{target});
    var write_buf: [1024]u8 = undefined;
    var writer = client.writer(io, &write_buf);
    try writer.interface.writeAll(request);
    try writer.interface.flush();

    var response: std.ArrayList(u8) = .empty;
    defer response.deinit(alloc);
    var read_buf: [4096]u8 = undefined;
    while (true) {
        const n = std.c.recv(client.socket.handle, read_buf[0..].ptr, read_buf.len, 0);
        if (n == 0) break;
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return error.HttpReadFailed;
        }
        try response.appendSlice(alloc, read_buf[0..@intCast(n)]);
    }

    client.close(io);
    client_live = false;
    worker.join();
    worker_live = false;

    const body_start = std.mem.indexOf(u8, response.items, "\r\n\r\n") orelse return error.HttpResponseMissingBody;
    return alloc.dupe(u8, response.items[body_start + 4 ..]);
}

test "SSE 载荷含 block_timestamp 与 tx_hash/log_index" {
    const alloc = std.testing.allocator;
    const fields = [_]db.DecodedField{ .{ .name = "value", .value = "1" }, .{ .name = "to", .value = "0xBB" } };
    const ev = eb.Event{
        .contract_name = "curve",
        .event_name = "Transfer",
        .contract_address = "0xCLONE",
        .block_number = 5,
        .block_timestamp = 1700000123,
        .tx_hash = "0xTX",
        .log_index = 4,
        .fields = @constCast(&fields),
    };

    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeSsePayload(&out.writer, &ev);

    try std.testing.expectEqualStrings(
        "{\"contract\":\"curve\",\"contract_address\":\"0xCLONE\",\"block_number\":5,\"block_timestamp\":1700000123,\"tx_hash\":\"0xTX\",\"log_index\":4,\"fields\":{\"value\":\"1\",\"to\":\"0xBB\"}}",
        out.written(),
    );
}

test "health 与 metrics 暴露索引器就绪状态和同步滞后" {
    const alloc = std.testing.allocator;
    var backend = std.Io.Threaded.init(alloc, .{});
    defer backend.deinit();
    const io = backend.io();

    const db_cfg = db.DatabaseConfig{ .db_type = "sqlite", .db_name = ":memory:", .wal_mode = true, .busy_timeout_ms = 5000, .max_connections = 10 };
    var database = try db.Client.init(alloc, &db_cfg);
    defer database.deinit();
    try database.migrate();
    try database.insertRawLog("0xa", 100, "0xdead", 0, "[]", "0x", "测试死信", "0xa");

    var query_cache = cache.Cache.init(alloc, 16, 1024);
    defer query_cache.deinit();
    var bus = eb.EventBus.init(alloc);
    defer bus.deinit();

    const rpc_cfg = config.RpcConfig{
        .url = "http://127.0.0.1:1",
        .retry_count = 0,
        .retry_delay_ms = 0,
        .request_timeout_ms = 0,
        .max_concurrent = 1,
    };
    var rpc = @import("eth_rpc.zig").Client.init(alloc, io, &rpc_cfg);
    defer rpc.deinit();

    const alpha_cfg = config.ContractConfig{
        .name = "alpha",
        .address = "0xa",
        .abi_path = "",
        .events = &.{},
        .from_block = 0,
        .start_block = null,
        .poll_interval_ms = null,
        .max_reorg_depth = null,
        .block_batch_size = null,
        .filters = &.{},
    };
    const beta_cfg = config.ContractConfig{
        .name = "beta",
        .address = "0xb",
        .abi_path = "",
        .events = &.{},
        .from_block = 0,
        .start_block = null,
        .poll_interval_ms = null,
        .max_reorg_depth = null,
        .block_batch_size = null,
        .filters = &.{},
    };
    var indexers: [2]indexer.Indexer = undefined;
    for (&indexers, [_]*const config.ContractConfig{ &alpha_cfg, &beta_cfg }) |*idx, contract_cfg| {
        idx.contract = contract_cfg;
        idx.rpc = &rpc;
        idx.state = std.atomic.Value(indexer.IndexerState).init(.running);
    }
    indexers[0].current_block = std.atomic.Value(u64).init(100);
    indexers[0].last_tip = std.atomic.Value(u64).init(105);
    indexers[1].current_block = std.atomic.Value(u64).init(90);
    indexers[1].last_tip = std.atomic.Value(u64).init(80);
    var indexer_ptrs = [_]*indexer.Indexer{ &indexers[0], &indexers[1] };

    var http_cfg = config.HttpConfig{
        .host = "127.0.0.1",
        .port = 0,
        .read_timeout_ms = 0,
        .write_timeout_ms = 0,
        .max_body_size = 1024,
        .cors_origins = &.{},
        .rate_limit_rps = null,
        .rate_limit_burst = null,
        .api_token = "",
    };
    var srv = Server.init(alloc, io, &http_cfg, &database, &query_cache, &indexer_ptrs, &.{}, &.{}, &bus, null);
    defer srv.deinit();

    const ready_body = try httpBodyForTest(alloc, io, &srv, "/health");
    defer alloc.free(ready_body);
    try std.testing.expectEqualStrings(
        "{\"status\":\"ok\",\"ready\":true,\"dead_letters\":1,\"indexers\":[{\"name\":\"alpha\",\"current_block\":100,\"status\":\"running\",\"lag_blocks\":5},{\"name\":\"beta\",\"current_block\":90,\"status\":\"running\",\"lag_blocks\":0}],\"cache\":{\"entries\":0,\"bytes\":0}}",
        ready_body,
    );

    indexers[1].state.store(.stopped, .monotonic);
    indexers[1].last_tip.store(0, .monotonic);
    const not_ready_body = try httpBodyForTest(alloc, io, &srv, "/health");
    defer alloc.free(not_ready_body);
    try std.testing.expectEqualStrings(
        "{\"status\":\"ok\",\"ready\":false,\"dead_letters\":1,\"indexers\":[{\"name\":\"alpha\",\"current_block\":100,\"status\":\"running\",\"lag_blocks\":5},{\"name\":\"beta\",\"current_block\":90,\"status\":\"stopped\",\"lag_blocks\":null}],\"cache\":{\"entries\":0,\"bytes\":0}}",
        not_ready_body,
    );

    const metrics_body = try httpBodyForTest(alloc, io, &srv, "/metrics");
    defer alloc.free(metrics_body);
    try std.testing.expect(std.mem.indexOf(u8, metrics_body, "zponder_indexer_current_block{contract=\"alpha\"} 100\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, metrics_body, "zponder_indexer_lag{contract=\"alpha\"} 5\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, metrics_body, "zponder_indexer_running{contract=\"alpha\"} 1\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, metrics_body, "zponder_indexer_current_block{contract=\"beta\"} 90\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, metrics_body, "zponder_indexer_lag{contract=\"beta\"} 0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, metrics_body, "zponder_indexer_running{contract=\"beta\"} 0\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, metrics_body, "zponder_dead_letters 1\n") != null);
    // 不允许再出现 name= 标签的重复序列
    try std.testing.expect(std.mem.indexOf(u8, metrics_body, "{name=") == null);
}

fn httpRawResponseForTest(alloc: std.mem.Allocator, io: std.Io, srv: *Server, target: []const u8) ![]u8 {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);

    srv.running.store(true, .monotonic);
    const worker = try std.Thread.spawn(.{}, struct {
        fn run(listen: *std.Io.net.Server, http: *Server) void {
            const stream = listen.accept(http.io) catch return;
            http.handleConnection(stream);
        }
    }.run, .{ &listener, srv });
    var worker_live = true;
    defer if (worker_live) worker.join();

    const client_addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(listener.socket.address.getPort()) };
    const client = try client_addr.connect(io, .{ .mode = .stream });
    var client_live = true;
    defer if (client_live) client.close(io);

    var request_buf: [1024]u8 = undefined;
    const request = try std.fmt.bufPrint(&request_buf, "GET {s} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n", .{target});
    var write_buf: [1024]u8 = undefined;
    var writer = client.writer(io, &write_buf);
    try writer.interface.writeAll(request);
    try writer.interface.flush();

    var response: std.ArrayList(u8) = .empty;
    defer response.deinit(alloc);
    var read_buf: [4096]u8 = undefined;
    while (true) {
        const n = std.c.recv(client.socket.handle, read_buf[0..].ptr, read_buf.len, 0);
        if (n == 0) break;
        if (n < 0) {
            if (std.c.errno(n) == .INTR) continue;
            return error.HttpReadFailed;
        }
        try response.appendSlice(alloc, read_buf[0..@intCast(n)]);
    }

    client.close(io);
    client_live = false;
    worker.join();
    worker_live = false;

    return response.toOwnedSlice(alloc);
}

test "computeLag 与 isIndexerReady 边界覆盖" {
    // computeLag：current_block 是下一个待同步块
    try std.testing.expectEqual(@as(u64, 0), computeLag(101, 100));
    try std.testing.expectEqual(@as(u64, 0), computeLag(105, 100));
    try std.testing.expectEqual(@as(u64, 1), computeLag(100, 100));
    try std.testing.expectEqual(@as(u64, 2), computeLag(99, 100));
    try std.testing.expectEqual(@as(u64, 3), computeLag(98, 100));
    try std.testing.expectEqual(@as(u64, 500), computeLag(501, 1000));

    // 初始状态：last_tip == 0 且尚未推进
    try std.testing.expect(!isIndexerReady(.running, 0, 0, 0, null));
    try std.testing.expect(!isIndexerReady(.running, 100, 0, 100, null));
    try std.testing.expect(!isIndexerReady(.running, 50, 0, 100, null));

    // 历史回填：lag = 500 -> false
    try std.testing.expect(!isIndexerReady(.running, 501, 1000, 0, null));

    // 容忍滞后范围内（ready_max_lag == 2）
    try std.testing.expect(isIndexerReady(.running, 101, 100, 0, null)); // lag = 0
    try std.testing.expect(isIndexerReady(.running, 100, 100, 0, null)); // lag = 1
    try std.testing.expect(isIndexerReady(.running, 99, 100, 0, null)); // lag = 2
    try std.testing.expect(!isIndexerReady(.running, 98, 100, 0, null)); // lag = 3

    // 非 running 状态一律未就绪
    try std.testing.expect(!isIndexerReady(.replaying, 101, 100, 0, null));
    try std.testing.expect(!isIndexerReady(.error_state, 101, 100, 0, null));
    try std.testing.expect(!isIndexerReady(.stopped, 101, 100, 0, null));

    // 配置了 end_block：扫完闭区间后即使 stopped 也算就绪；未扫完或 error/replaying 仍未就绪
    try std.testing.expect(isIndexerReady(.stopped, 201, 1000, 100, 200));
    try std.testing.expect(!isIndexerReady(.stopped, 200, 1000, 100, 200));
    try std.testing.expect(!isIndexerReady(.replaying, 201, 1000, 100, 200));
    try std.testing.expect(!isIndexerReady(.error_state, 201, 1000, 100, 200));
}

test "ready 探针路径在配置 api_token 时免 Bearer 鉴权" {
    const no_auth = "GET /ready HTTP/1.1\r\nHost: localhost\r\n\r\n";
    try std.testing.expect(routeAllowedForHttp("secret", "/ready", no_auth));
    try std.testing.expect(routeAllowedForHttp("secret", "/api/v1/ready", no_auth));
    try std.testing.expect(routeAllowedForHttp("secret", "/health", no_auth));
    try std.testing.expect(!routeAllowedForHttp("secret", "/readyz", no_auth));
    try std.testing.expect(!routeAllowedForHttp("secret", "/sync_state", no_auth));
}

test "GET /ready 与 /api/v1/ready 状态码、serve 模式与鉴权豁免" {
    const alloc = std.testing.allocator;
    var backend = std.Io.Threaded.init(alloc, .{});
    defer backend.deinit();
    const io = backend.io();

    const db_cfg = db.DatabaseConfig{ .db_type = "sqlite", .db_name = ":memory:", .wal_mode = true, .busy_timeout_ms = 5000, .max_connections = 10 };
    var database = try db.Client.init(alloc, &db_cfg);
    defer database.deinit();
    try database.migrate();

    var query_cache = cache.Cache.init(alloc, 16, 1024);
    defer query_cache.deinit();
    var bus = eb.EventBus.init(alloc);
    defer bus.deinit();

    var http_cfg = config.HttpConfig{
        .host = "127.0.0.1",
        .port = 0,
        .read_timeout_ms = 0,
        .write_timeout_ms = 0,
        .max_body_size = 1024,
        .cors_origins = &.{},
        .rate_limit_rps = null,
        .rate_limit_burst = null,
        .api_token = "probe-secret",
    };

    // 1. 只读 serve 模式（0 个索引器）：免鉴权且返回 200
    var serve_srv = Server.init(alloc, io, &http_cfg, &database, &query_cache, &.{}, &.{}, &.{}, &bus, null);
    defer serve_srv.deinit();

    const serve_resp = try httpRawResponseForTest(alloc, io, &serve_srv, "/ready");
    defer alloc.free(serve_resp);
    try std.testing.expect(std.mem.startsWith(u8, serve_resp, "HTTP/1.1 200 OK\r\n"));
    const serve_body_pos = std.mem.indexOf(u8, serve_resp, "\r\n\r\n").?;
    try std.testing.expectEqualStrings(
        "{\"ready\":true,\"mode\":\"serve\",\"indexers\":[]}",
        serve_resp[serve_body_pos + 4 ..],
    );

    const v1_resp = try httpRawResponseForTest(alloc, io, &serve_srv, "/api/v1/ready");
    defer alloc.free(v1_resp);
    try std.testing.expect(std.mem.startsWith(u8, v1_resp, "HTTP/1.1 200 OK\r\n"));

    // 同配置下非探针端点仍需鉴权
    const unauth_resp = try httpRawResponseForTest(alloc, io, &serve_srv, "/sync_state");
    defer alloc.free(unauth_resp);
    try std.testing.expect(std.mem.startsWith(u8, unauth_resp, "HTTP/1.1 401 Unauthorized\r\n"));

    // 2. 多索引器模式：全部就绪 200，任一滞后或停止 503
    const rpc_cfg = config.RpcConfig{
        .url = "http://127.0.0.1:1",
        .retry_count = 0,
        .retry_delay_ms = 0,
        .request_timeout_ms = 0,
        .max_concurrent = 1,
    };
    var rpc = @import("eth_rpc.zig").Client.init(alloc, io, &rpc_cfg);
    defer rpc.deinit();

    const alpha_cfg = config.ContractConfig{
        .name = "alpha",
        .address = "0xa",
        .abi_path = "",
        .events = &.{},
        .from_block = 0,
        .start_block = null,
        .poll_interval_ms = null,
        .max_reorg_depth = null,
        .block_batch_size = null,
        .filters = &.{},
    };
    const beta_cfg = config.ContractConfig{
        .name = "beta\"q",
        .address = "0xb",
        .abi_path = "",
        .events = &.{},
        .from_block = 0,
        .start_block = null,
        .poll_interval_ms = null,
        .max_reorg_depth = null,
        .block_batch_size = null,
        .filters = &.{},
    };
    var indexers: [2]indexer.Indexer = undefined;
    for (&indexers, [_]*const config.ContractConfig{ &alpha_cfg, &beta_cfg }) |*idx, contract_cfg| {
        idx.contract = contract_cfg;
        idx.rpc = &rpc;
        idx.state = std.atomic.Value(indexer.IndexerState).init(.running);
    }
    indexers[0].current_block = std.atomic.Value(u64).init(101);
    indexers[0].last_tip = std.atomic.Value(u64).init(100);
    indexers[1].current_block = std.atomic.Value(u64).init(99);
    indexers[1].last_tip = std.atomic.Value(u64).init(100);
    var indexer_ptrs = [_]*indexer.Indexer{ &indexers[0], &indexers[1] };

    var srv = Server.init(alloc, io, &http_cfg, &database, &query_cache, &indexer_ptrs, &.{}, &.{}, &bus, null);
    defer srv.deinit();

    const ok_resp = try httpRawResponseForTest(alloc, io, &srv, "/ready");
    defer alloc.free(ok_resp);
    try std.testing.expect(std.mem.startsWith(u8, ok_resp, "HTTP/1.1 200 OK\r\n"));
    const ok_body_pos = std.mem.indexOf(u8, ok_resp, "\r\n\r\n").?;
    try std.testing.expectEqualStrings(
        "{\"ready\":true,\"indexers\":[{\"name\":\"alpha\",\"status\":\"running\",\"current_block\":101,\"tip\":100,\"lag\":0,\"ready\":true},{\"name\":\"beta\\\"q\",\"status\":\"running\",\"current_block\":99,\"tip\":100,\"lag\":2,\"ready\":true}]}",
        ok_resp[ok_body_pos + 4 ..],
    );

    // 任一索引器滞后超过 ready_max_lag -> 503
    indexers[1].current_block.store(95, .monotonic);
    const lag_resp = try httpRawResponseForTest(alloc, io, &srv, "/api/v1/ready");
    defer alloc.free(lag_resp);
    try std.testing.expect(std.mem.startsWith(u8, lag_resp, "HTTP/1.1 503 Service Unavailable\r\n"));
    const lag_body_pos = std.mem.indexOf(u8, lag_resp, "\r\n\r\n").?;
    try std.testing.expectEqualStrings(
        "{\"ready\":false,\"indexers\":[{\"name\":\"alpha\",\"status\":\"running\",\"current_block\":101,\"tip\":100,\"lag\":0,\"ready\":true},{\"name\":\"beta\\\"q\",\"status\":\"running\",\"current_block\":95,\"tip\":100,\"lag\":6,\"ready\":false}]}",
        lag_resp[lag_body_pos + 4 ..],
    );
}

test "serve 模式通过 setConfiguredSchemas 支持 /contracts 与 /events 查询" {
    const alloc = std.testing.allocator;
    var backend = std.Io.Threaded.init(alloc, .{});
    defer backend.deinit();
    const io = backend.io();

    const db_cfg = db.DatabaseConfig{ .db_type = "sqlite", .db_name = ":memory:", .wal_mode = true, .busy_timeout_ms = 5000, .max_connections = 4 };
    var database = try db.Client.init(alloc, &db_cfg);
    defer database.deinit();
    try database.migrate();

    const abi_json =
        \\[{"type":"event","name":"Transfer","inputs":[{"name":"from","type":"address","indexed":true},{"name":"to","type":"address","indexed":true},{"name":"value","type":"uint256","indexed":false}]}]
    ;
    var abi_contract = try abi.parseAbiJson(alloc, abi_json);
    defer abi_contract.deinit(alloc);
    try database.autoMigrateContract("usdc", &abi_contract, &.{"Transfer"}, "0x1111");
    _ = try database.insertEventLog("usdc", "Transfer", &.{
        .{ .name = "from", .value = "0xaaa" },
        .{ .name = "to", .value = "0xbbb" },
        .{ .name = "value", .value = "100" },
    }, 10, "0xtx1", 0, "0x1111");

    var query_cache = cache.Cache.init(alloc, 16, 1024);
    defer query_cache.deinit();
    var bus = eb.EventBus.init(alloc);
    defer bus.deinit();

    var http_cfg = config.HttpConfig{
        .host = "127.0.0.1",
        .port = 0,
        .read_timeout_ms = 0,
        .write_timeout_ms = 0,
        .max_body_size = 1024,
        .cors_origins = &.{},
        .rate_limit_rps = null,
        .rate_limit_burst = null,
        .api_token = "",
    };
    const contracts = [_]config.ContractConfig{.{
        .name = "usdc",
        .address = "0x1111",
        .abi_path = "",
        .events = &.{"Transfer"},
        .from_block = 1,
        .start_block = null,
        .poll_interval_ms = null,
        .max_reorg_depth = null,
        .block_batch_size = null,
        .filters = &.{},
    }};

    var srv = Server.init(alloc, io, &http_cfg, &database, &query_cache, &.{}, &.{}, &.{}, &bus, null);
    srv.setConfiguredSchemas(&contracts, &.{});
    defer srv.deinit();

    const c_resp = try httpRawResponseForTest(alloc, io, &srv, "/contracts");
    defer alloc.free(c_resp);
    try std.testing.expect(std.mem.startsWith(u8, c_resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, c_resp, "\"name\":\"usdc\"") != null);

    const e_resp = try httpRawResponseForTest(alloc, io, &srv, "/events/usdc/Transfer?limit=5");
    defer alloc.free(e_resp);
    try std.testing.expect(std.mem.startsWith(u8, e_resp, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, e_resp, "0xtx1") != null);
}

test "安全回归: /pages 拒绝路径穿越、SSE 载荷转义防帧分裂、query 缓存键无碰撞" {
    const alloc = std.testing.allocator;

    // 1. 页面名路径穿越拦截
    try std.testing.expect(isSafePageName("dashboard"));
    try std.testing.expect(isSafePageName("kline_v2-beta"));
    try std.testing.expect(!isSafePageName(""));
    try std.testing.expect(!isSafePageName("../config"));
    try std.testing.expect(!isSafePageName("a/b"));
    try std.testing.expect(!isSafePageName("a\\b"));
    try std.testing.expect(!isSafePageName(".."));

    // 2. SSE 载荷转义：含引号和双换行的链上字符串不能破坏 JSON 或分裂 SSE 帧
    var fields = [_]db.DecodedField{
        .{ .name = "msg", .value = "hi\",\"fake\":1\n\nevent: pwn\ndata: {}" },
    };
    const ev = eb.Event{
        .contract_name = "Token",
        .contract_address = "0x0000000000000000000000000000000000000001",
        .event_name = "Note\r\nevent: spoof",
        .block_number = 10,
        .block_timestamp = 1700000000,
        .tx_hash = "0xabc",
        .log_index = 0,
        .fields = &fields,
    };
    var sse_buf: std.Io.Writer.Allocating = .init(alloc);
    defer sse_buf.deinit();
    try writeSanitizedSseEventName(&sse_buf.writer, ev.event_name);
    try std.testing.expect(std.mem.indexOfScalar(u8, sse_buf.written(), '\n') == null);
    try std.testing.expect(std.mem.indexOfScalar(u8, sse_buf.written(), '\r') == null);

    var payload_buf: std.Io.Writer.Allocating = .init(alloc);
    defer payload_buf.deinit();
    try writeSsePayload(&payload_buf.writer, &ev);
    try std.testing.expect(std.mem.indexOfScalar(u8, payload_buf.written(), '\n') == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload_buf.written(), .{});
    defer parsed.deinit();
    const f_obj = parsed.value.object.get("fields").?.object;
    try std.testing.expect(f_obj.get("fake") == null);
    try std.testing.expectEqualStrings(fields[0].value, f_obj.get("msg").?.string);

    // 3. 自定义查询缓存键抗冒号碰撞
    const k1 = try buildQueryCacheKey(alloc, "q", &.{ "a", "b" }, &.{ "x:y", "z" });
    defer alloc.free(k1);
    const k2 = try buildQueryCacheKey(alloc, "q", &.{ "a", "b" }, &.{ "x", "y:z" });
    defer alloc.free(k2);
    try std.testing.expect(!std.mem.eql(u8, k1, k2));
}
