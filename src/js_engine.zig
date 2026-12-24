const std = @import("std");
const c = @import("c");
const log = @import("log.zig");
const db = @import("db.zig");
const projection = @import("projection.zig");
const abi = @import("abi.zig");
const eth_rpc = @import("eth_rpc.zig");
const chain_clients = @import("chain_clients.zig");
const config = @import("config.zig");
const utils = @import("utils.zig");

/// JS undefined 值（立即数，无堆分配）。
/// 注意：c.JS_UNDEFINED 宏在 Zig 0.17 的 zeroInit 有兼容问题，手动构造；
/// 不能用 JS_NewInt32(0)，那会返回 int 0 而非 undefined，破坏 === undefined 判断。
fn jsUndefined(ctx: ?*c.JSContext) c.JSValue {
    _ = ctx;
    return .{ .u = .{ .int32 = 0 }, .tag = @as(i64, c.JS_TAG_UNDEFINED) };
}

/// JS null 值（同 JS_UNDEFINED，c.JS_NULL 宏在 Zig 0.17 有 zeroInit 兼容问题）
fn jsNull(ctx: ?*c.JSContext) c.JSValue {
    _ = ctx;
    return .{ .u = .{ .int32 = 0 }, .tag = @as(i64, c.JS_TAG_NULL) };
}

/// 抛出 JS TypeError（错误文案），返回值供 C 回调直接 return
fn throwDbError(ctx: ?*c.JSContext, err: anyerror) c.JSValue {
    var buf: [160]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "ponder.db 执行失败: {s}", .{@errorName(err)}) catch
        "ponder.db 执行失败";
    const len = if (msg.len < buf.len) msg.len else buf.len - 1;
    buf[len] = 0;
    return c.JS_ThrowTypeError(ctx, "%s", @as([*c]const u8, buf[0..len :0].ptr));
}

/// 抛出 JS InternalError（RPC / ABI 执行失败），返回值供 C 回调直接 return
fn throwRpcError(ctx: ?*c.JSContext, prefix: []const u8, err: anyerror) c.JSValue {
    var buf: [200]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "{s}: {s}", .{ prefix, @errorName(err) }) catch
        "ponder.rpc.call failed";
    const len = if (msg.len < buf.len) msg.len else buf.len - 1;
    buf[len] = 0;
    return c.JS_ThrowInternalError(ctx, "%s", @as([*c]const u8, buf[0..len :0].ptr));
}

/// JS 值 -> SqlValue；text 需要 JS_ToCStringLen 的所有权，记录在 out_cstr 由调用方释放。
/// blob 借 JS ArrayBuffer 缓冲（调用期间 JS 值存活即可），不复制。
fn jsToSqlValue(ctx: ?*c.JSContext, val: c.JSValue, out_cstr: *?[*c]const u8) ?db.SqlValue {
    out_cstr.* = null;
    if (c.JS_IsNull(val) or c.JS_IsUndefined(val)) return .null;
    if (c.JS_IsBool(val)) {
        const b = c.JS_ToBool(ctx, val);
        return .{ .integer = if (b > 0) 1 else 0 };
    }
    if (c.JS_IsNumber(val)) {
        var d: f64 = 0;
        if (c.JS_ToFloat64(ctx, &d, val) < 0) return null;
        // 整数值且 i64 范围内走 INTEGER，避免 SQLite 全部存成 REAL
        if (@floor(d) == d and d >= -9223372036854775808.0 and d < 9223372036854775808.0) {
            return .{ .integer = @intFromFloat(d) };
        }
        if (std.math.isNan(d) or std.math.isInf(d)) return null;
        return .{ .float = d };
    }
    if (c.JS_IsString(val)) {
        var len: usize = 0;
        const cstr = c.JS_ToCStringLen(ctx, &len, val) orelse return null;
        out_cstr.* = cstr;
        return .{ .text = std.mem.span(cstr)[0..len] };
    }
    // ArrayBuffer -> BLOB
    if (c.JS_IsObject(val)) {
        var size: usize = 0;
        const buf = c.JS_GetArrayBuffer(ctx, &size, val);
        if (buf != null) {
            _ = c.JS_GetException(ctx); // 非 ArrayBuffer 时清理可能的异常
            return .{ .blob = @as([*]const u8, @ptrCast(buf))[0..size] };
        }
        _ = c.JS_GetException(ctx);
    }
    return null;
}

/// SqlValue -> JS 值（text/blob 拷贝进 JS 堆）
fn sqlValueToJs(ctx: ?*c.JSContext, v: db.SqlValue) c.JSValue {
    return switch (v) {
        .null => jsNull(ctx),
        .integer => |i| c.JS_NewInt64(ctx, i),
        .float => |f| c.JS_NewFloat64(ctx, f),
        .text => |t| c.JS_NewStringLen(ctx, t.ptr, t.len),
        .blob => |b| c.JS_NewArrayBufferCopy(ctx, b.ptr, b.len),
    };
}

/// ponder.http 路由（Hono-like 最小实现）
pub const HttpRoute = struct {
    method: HttpMethod,
    path: []const u8,
    handler: c.JSValue,
};

pub const HttpMethod = enum { get, post, put, delete };

pub const ContentType = enum { json, text };

/// handleHttpRequest 的响应（body 由调用者 free）
pub const HttpResponse = struct {
    body: []u8,
    content_type: ContentType,
    status: u16 = 200,
    headers: std.ArrayList([]const u8) = .empty,
};

/// HTTP 请求上下文（供 c.req.param/query/body 回调读取）
const HttpRequestCtx = struct {
    params: std.StringHashMap([]const u8),
    query: std.StringHashMap([]const u8),
    body: []const u8,
};

/// middleware 分发上下文（handleHttpRequest 期间有效）
const DispatchCtx = struct {
    c_obj: c.JSValue,
    next_fn: c.JSValue,
    middlewares: []const c.JSValue,
    final_handler: c.JSValue,
    index: usize,
};

pub const JsEngine = struct {
    alloc: std.mem.Allocator,
    io: std.Io,
    rt: ?*c.JSRuntime,
    ctx: ?*c.JSContext,
    // event_name -> handler 函数（JS_DupValue 保持引用，避免被 GC）
    handlers: std.StringHashMap(c.JSValue),
    // ponder.http 路由表
    http_routes: std.ArrayList(HttpRoute),
    // ponder.http middleware 链（use 注册）
    http_middlewares: std.ArrayList(c.JSValue),
    // 当前 HTTP 请求上下文（handleHttpRequest 期间有效，供 C 回调读取）
    current_req: ?*const HttpRequestCtx = null,
    // 当前 middleware 分发上下文
    dispatch_ctx: ?*DispatchCtx = null,
    // ponder.db 写库客户端（由 main 注入；RocksDB 后端调用时抛错）
    db_client: ?*db.Client = null,
    // ponder.rpc 默认客户端与多链池（由 main 注入）
    rpc_client: ?*eth_rpc.Client = null,
    rpc_pool: ?*chain_clients.Pool = null,
    rpc_chains: []const config.ChainConfig = &.{},
    // 当前派发中的事件/区块上下文（ponder.rpc.call 自动绑定历史块号与链名）
    current_event_block: ?u64 = null,
    current_event_chain: []const u8 = "",
    // 投影错误计数（JS handler 写库失败），供 /metrics 读取
    projection_errors: std.atomic.Value(u64) = std.atomic.Value(u64).init(0),
    // 当前响应的 content type / status / headers（c.json/c.text/c.status/c.header 设置）
    current_content_type: ContentType = .json,
    current_status: u16 = 200,
    current_headers: std.ArrayList([]const u8) = .empty,
    // handler 的返回值（middleware 链可能不 return，需独立记录）
    final_response: ?c.JSValue = null,
    // QuickJS runtime 非线程安全；多索引器线程并发触发需串行化
    mutex: std.atomic.Mutex = .unlocked,

    pub fn init(alloc: std.mem.Allocator, io: std.Io) !*JsEngine {
        const engine = try alloc.create(JsEngine);
        const rt = c.JS_NewRuntime() orelse return error.JsRuntimeFailed;
        // 限制 QuickJS 堆内存（128 MB）与调用栈（1 MB），防止脚本异常递归或 OOM DoS
        c.JS_SetMemoryLimit(rt, 128 * 1024 * 1024);
        c.JS_SetMaxStackSize(rt, 1024 * 1024);
        const ctx = c.JS_NewContext(rt) orelse {
            c.JS_FreeRuntime(rt);
            return error.JsContextFailed;
        };

        engine.* = .{
            .alloc = alloc,
            .io = io,
            .rt = rt,
            .ctx = ctx,
            .handlers = std.StringHashMap(c.JSValue).init(alloc),
            .http_routes = .empty,
            .http_middlewares = .empty,
        };
        // 存 engine 指针供 C 回调取回
        c.JS_SetRuntimeOpaque(rt, engine);
        try engine.injectPonder();
        return engine;
    }

    pub fn deinit(self: *JsEngine) void {
        // 释放已注册 handler 的引用
        var it = self.handlers.iterator();
        while (it.next()) |entry| {
            self.alloc.free(entry.key_ptr.*);
            if (self.ctx) |ctx| c.JS_FreeValue(ctx, entry.value_ptr.*);
        }
        self.handlers.deinit();
        // 释放 http 路由
        for (self.http_routes.items) |*r| {
            self.alloc.free(r.path);
            if (self.ctx) |ctx| c.JS_FreeValue(ctx, r.handler);
        }
        self.http_routes.deinit(self.alloc);
        // 释放 middleware
        for (self.http_middlewares.items) |*m| {
            if (self.ctx) |ctx| c.JS_FreeValue(ctx, m.*);
        }
        self.http_middlewares.deinit(self.alloc);
        if (self.ctx) |ctx| c.JS_FreeContext(ctx);
        if (self.rt) |rt| c.JS_FreeRuntime(rt);
        self.alloc.destroy(self);
    }

    /// 注入 ponder.db 的数据库客户端（main 启动时调用一次）
    pub fn setDb(self: *JsEngine, client: *db.Client) void {
        self.db_client = client;
    }

    /// 注入 ponder.rpc 的默认 RPC 客户端
    pub fn setRpc(self: *JsEngine, client: *eth_rpc.Client) void {
        self.rpc_client = client;
    }

    /// 注入 ponder.rpc 的多链 RPC 客户端池
    pub fn setRpcPool(self: *JsEngine, pool: *chain_clients.Pool, chains: []const config.ChainConfig) void {
        self.rpc_pool = pool;
        self.rpc_chains = chains;
    }

    /// 已注册的事件 handler 数量（>0 时才需要为事件解析链上时间戳）
    pub fn handlerCount(self: *JsEngine) usize {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();
        return self.handlers.count();
    }

    /// 投影失败累计数（供 /metrics 暴露）
    pub fn projectionErrorCount(self: *JsEngine) u64 {
        return self.projection_errors.load(.monotonic);
    }

    /// 注入全局 ponder 对象 + ponder.on(event, handler)
    fn injectPonder(self: *JsEngine) !void {
        const ctx = self.ctx orelse return error.NoContext;
        const global = c.JS_GetGlobalObject(ctx);
        defer c.JS_FreeValue(ctx, global);

        const ponder = c.JS_NewObject(ctx);
        const on_fn = c.JS_NewCFunction2(ctx, ponderOnCallback, "on", 2, 0, 0);
        _ = c.JS_SetPropertyStr(ctx, ponder, "on", on_fn);

        // ponder.db（业务投影）：exec(sql, ...params) / query(sql, ...params)
        const db_obj = c.JS_NewObject(ctx);
        const db_exec_fn = c.JS_NewCFunction2(ctx, dbExecCallback, "exec", 1, 0, 0);
        const db_query_fn = c.JS_NewCFunction2(ctx, dbQueryCallback, "query", 1, 0, 0);
        _ = c.JS_SetPropertyStr(ctx, db_obj, "exec", db_exec_fn);
        _ = c.JS_SetPropertyStr(ctx, db_obj, "query", db_query_fn);
        _ = c.JS_SetPropertyStr(ctx, ponder, "db", db_obj);

        // ponder.http（Hono-like）：.use/.get/.post/.put/.delete(path, handler)
        const http_obj = c.JS_NewObject(ctx);
        const use_fn = c.JS_NewCFunction2(ctx, httpUseCallback, "use", 1, 0, 0);
        const get_fn = c.JS_NewCFunction2(ctx, httpGetCallback, "get", 2, 0, 0);
        const post_fn = c.JS_NewCFunction2(ctx, httpPostCallback, "post", 2, 0, 0);
        const put_fn = c.JS_NewCFunction2(ctx, httpPutCallback, "put", 2, 0, 0);
        const del_fn = c.JS_NewCFunction2(ctx, httpDeleteCallback, "delete", 2, 0, 0);
        _ = c.JS_SetPropertyStr(ctx, http_obj, "use", use_fn);
        _ = c.JS_SetPropertyStr(ctx, http_obj, "get", get_fn);
        _ = c.JS_SetPropertyStr(ctx, http_obj, "post", post_fn);
        _ = c.JS_SetPropertyStr(ctx, http_obj, "put", put_fn);
        _ = c.JS_SetPropertyStr(ctx, http_obj, "delete", del_fn);
        _ = c.JS_SetPropertyStr(ctx, ponder, "http", http_obj);

        // ponder.rpc（历史区块 eth_call + 持久化缓存）：call(to, signature, args?, options?)
        const rpc_obj = c.JS_NewObject(ctx);
        const rpc_call_fn = c.JS_NewCFunction2(ctx, rpcCallCallback, "call", 2, 0, 0);
        _ = c.JS_SetPropertyStr(ctx, rpc_obj, "call", rpc_call_fn);
        _ = c.JS_SetPropertyStr(ctx, ponder, "rpc", rpc_obj);

        _ = c.JS_SetPropertyStr(ctx, global, "ponder", ponder);
        // 注意：JS_SetPropertyStr 接管 val 所有权，on_fn/ponder 等无需（也不能）再 FreeValue
    }

    /// ponder.on(event, handler) 的 C 回调：注册 handler
    fn ponderOnCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        if (argc < 2) return jsUndefined(ctx);
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));

        const event_val = argv[0];
        const handler_val = argv[1];
        if (!c.JS_IsString(event_val) or !c.JS_IsFunction(ctx, handler_val)) return jsUndefined(ctx);

        const evt_cstr = c.JS_ToCString(ctx, event_val) orelse return jsUndefined(ctx);
        defer c.JS_FreeCString(ctx, evt_cstr);
        const evt_name = std.mem.span(evt_cstr);

        engine.registerHandler(evt_name, handler_val);
        return jsUndefined(ctx);
    }

    /// ponder.db.exec(sql, ...params)
    fn dbExecCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        return dbCallImpl(ctx, argc, argv, false);
    }

    /// ponder.db.query(sql, ...params)
    fn dbQueryCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        return dbCallImpl(ctx, argc, argv, true);
    }

    /// ponder.db 调用共享实现（exec/query），参数化绑定，不拼接 SQL。
    fn dbCallImpl(ctx: ?*c.JSContext, argc: c_int, argv: [*c]c.JSValue, is_query: bool) c.JSValue {
        const rt = c.JS_GetRuntime(ctx);
        const opaque_ptr = c.JS_GetRuntimeOpaque(rt) orelse return c.JS_ThrowTypeError(ctx, "ponder.db 未初始化");
        const engine = @as(*JsEngine, @ptrCast(@alignCast(opaque_ptr)));
        const client = engine.db_client orelse return c.JS_ThrowTypeError(ctx, "ponder.db 未注入数据库客户端");
        if (client.backend_type == .rocksdb) {
            return c.JS_ThrowTypeError(ctx, "ponder.db 需要 SQL 后端（当前为 rocksdb，无 SQL 支持）");
        }
        if (argc < 1 or !c.JS_IsString(argv[0])) {
            return c.JS_ThrowTypeError(ctx, "ponder.db 第一个参数必须是 SQL 字符串");
        }

        var sql_len: usize = 0;
        const sql_cstr = c.JS_ToCStringLen(ctx, &sql_len, argv[0]) orelse return jsUndefined(ctx);
        defer c.JS_FreeCString(ctx, sql_cstr);
        const sql = std.mem.span(sql_cstr)[0..sql_len];

        const nparams: usize = if (argc > 1) @intCast(argc - 1) else 0;
        const params = engine.alloc.alloc(db.SqlValue, nparams) catch
            return c.JS_ThrowTypeError(ctx, "ponder.db 参数分配失败");
        defer engine.alloc.free(params);
        // text 参数的 C 字符串由 QuickJS 分配，语句执行完统一释放
        const cstrs = engine.alloc.alloc(?[*c]const u8, nparams) catch
            return c.JS_ThrowTypeError(ctx, "ponder.db 参数分配失败");
        defer {
            for (cstrs) |cs| {
                if (cs) |p| c.JS_FreeCString(ctx, p);
            }
            engine.alloc.free(cstrs);
        }
        for (0..nparams) |i| {
            params[i] = jsToSqlValue(ctx, argv[i + 1], &cstrs[i]) orelse
                return c.JS_ThrowTypeError(ctx, "ponder.db 不支持的参数类型（number/string/boolean/null/ArrayBuffer）");
        }

        if (is_query) {
            const rows = client.ponderQuery(sql, params) catch |e| {
                engine.recordProjectionError(sql, e);
                return throwDbError(ctx, e);
            };
            defer client.freeQueryRows(rows);
            const arr = c.JS_NewArray(ctx);
            for (rows, 0..) |row, ri| {
                const obj = c.JS_NewObject(ctx);
                for (row.names, row.values) |name, val| {
                    const name_z = engine.alloc.dupeSentinel(u8, name, 0) catch continue;
                    defer engine.alloc.free(name_z);
                    _ = c.JS_SetPropertyStr(ctx, obj, name_z.ptr, sqlValueToJs(ctx, val));
                }
                _ = c.JS_SetPropertyUint32(ctx, arr, @intCast(ri), obj);
            }
            return arr;
        }

        // 重组只能删掉带 block_number 的投影行，拦掉就地 UPDATE 和缺块号的写入。
        projection.checkWrite(sql) catch {
            return c.JS_ThrowTypeError(ctx, "投影只能插入带 block_number 的行，不能 UPDATE；DELETE 必须带 block_number。");
        };

        const changes = client.ponderExec(sql, params) catch |e| {
            engine.recordProjectionError(sql, e);
            return throwDbError(ctx, e);
        };
        return c.JS_NewInt64(ctx, @intCast(changes));
    }

    /// 记录一次投影失败（日志 + 计数），不中断索引
    fn recordProjectionError(self: *JsEngine, sql: []const u8, e: anyerror) void {
        _ = self.projection_errors.fetchAdd(1, .monotonic);
        log.err("投影写入失败 ({s}): {any}", .{ @errorName(e), e });
        log.err("  失败 SQL: {s}", .{sql});
    }

    /// 按链名解析 RPC 客户端：优先 rpc_pool，缺省回退 rpc_client
    fn resolveRpcClient(self: *JsEngine, chain_name: []const u8, explicit_chain: bool) error{ NoRpcClient, UnknownChain }!*eth_rpc.Client {
        if (self.rpc_pool) |pool| {
            if (pool.client(self.rpc_chains, chain_name)) |client| {
                return client;
            } else |_| {
                if (explicit_chain) return error.UnknownChain;
            }
        }
        if (self.rpc_client) |client| return client;
        return error.NoRpcClient;
    }

    /// ponder.rpc.call(to, signature, args?, options?)
    fn rpcCallCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        const rt = c.JS_GetRuntime(ctx);
        const opaque_ptr = c.JS_GetRuntimeOpaque(rt) orelse return c.JS_ThrowTypeError(ctx, "ponder.rpc 未初始化");
        const engine = @as(*JsEngine, @ptrCast(@alignCast(opaque_ptr)));

        if (argc < 2 or !c.JS_IsString(argv[0]) or !c.JS_IsString(argv[1])) {
            return c.JS_ThrowTypeError(ctx, "ponder.rpc.call requires (to: string, signature: string, args?, options?)");
        }

        var to_len: usize = 0;
        const to_cstr = c.JS_ToCStringLen(ctx, &to_len, argv[0]) orelse return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid 'to' address");
        defer c.JS_FreeCString(ctx, to_cstr);
        const to = std.mem.span(to_cstr)[0..to_len];
        if (to.len == 0) {
            return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: 'to' must be a non-empty string");
        }

        var sig_len: usize = 0;
        const sig_cstr = c.JS_ToCStringLen(ctx, &sig_len, argv[1]) orelse return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid 'signature'");
        defer c.JS_FreeCString(ctx, sig_cstr);
        const signature = std.mem.span(sig_cstr)[0..sig_len];
        if (signature.len == 0) {
            return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: 'signature' must be a non-empty string");
        }

        // 解析可选 args 数组
        var call_args = std.ArrayList([]const u8).empty;
        defer {
            for (call_args.items) |s| engine.alloc.free(s);
            call_args.deinit(engine.alloc);
        }
        if (argc >= 3 and !c.JS_IsNull(argv[2]) and !c.JS_IsUndefined(argv[2])) {
            if (!c.JS_IsArray(argv[2])) {
                return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: 'args' must be an array");
            }
            var arr_len: i64 = 0;
            if (c.JS_GetLength(ctx, argv[2], &arr_len) < 0 or arr_len < 0) {
                return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid 'args' length");
            }
            const count: usize = @intCast(arr_len);
            for (0..count) |i| {
                const elem = c.JS_GetPropertyUint32(ctx, argv[2], @intCast(i));
                defer c.JS_FreeValue(ctx, elem);
                const arg_str: []const u8 = blk: {
                    if (c.JS_IsString(elem)) {
                        var elen: usize = 0;
                        const ecstr = c.JS_ToCStringLen(ctx, &elen, elem) orelse
                            return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid string arg");
                        defer c.JS_FreeCString(ctx, ecstr);
                        break :blk engine.alloc.dupe(u8, std.mem.span(ecstr)[0..elen]) catch
                            return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
                    } else if (c.JS_IsBool(elem)) {
                        const b = c.JS_ToBool(ctx, elem);
                        break :blk engine.alloc.dupe(u8, if (b > 0) "1" else "0") catch
                            return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
                    } else if (c.JS_IsNumber(elem)) {
                        var d: f64 = 0;
                        if (c.JS_ToFloat64(ctx, &d, elem) < 0 or std.math.isNan(d) or std.math.isInf(d)) {
                            return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid numeric arg");
                        }
                        if (d >= 0 and @floor(d) == d and d < 18446744073709551616.0) {
                            const u: u64 = @intFromFloat(d);
                            break :blk std.fmt.allocPrint(engine.alloc, "0x{x}", .{u}) catch
                                return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
                        }
                        var elen: usize = 0;
                        const ecstr = c.JS_ToCStringLen(ctx, &elen, elem) orelse
                            return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid numeric arg");
                        defer c.JS_FreeCString(ctx, ecstr);
                        break :blk engine.alloc.dupe(u8, std.mem.span(ecstr)[0..elen]) catch
                            return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
                    } else {
                        return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: args elements must be string, number, or boolean");
                    }
                };
                call_args.append(engine.alloc, arg_str) catch {
                    engine.alloc.free(arg_str);
                    return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
                };
            }
        }

        // 解析可选 options 对象: { blockNumber?, returnType?, chain? }
        var block_number: ?u64 = engine.current_event_block;
        var return_type_owned: ?[]u8 = null;
        defer if (return_type_owned) |s| engine.alloc.free(s);
        var return_type: []const u8 = "uint256";
        var chain_owned: ?[]u8 = null;
        defer if (chain_owned) |s| engine.alloc.free(s);
        var explicit_chain = false;

        if (argc >= 4 and !c.JS_IsNull(argv[3]) and !c.JS_IsUndefined(argv[3])) {
            const opts = argv[3];
            if (!c.JS_IsObject(opts) or c.JS_IsArray(opts)) {
                return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: 'options' must be an object");
            }

            // options.blockNumber
            const bn_val = c.JS_GetPropertyStr(ctx, opts, "blockNumber");
            defer c.JS_FreeValue(ctx, bn_val);
            if (c.JS_IsNull(bn_val)) {
                block_number = null;
            } else if (!c.JS_IsUndefined(bn_val)) {
                if (c.JS_IsString(bn_val)) {
                    var blen: usize = 0;
                    const bcstr = c.JS_ToCStringLen(ctx, &blen, bn_val) orelse
                        return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid options.blockNumber");
                    defer c.JS_FreeCString(ctx, bcstr);
                    const bstr = std.mem.span(bcstr)[0..blen];
                    if (std.mem.eql(u8, bstr, "latest")) {
                        block_number = null;
                    } else {
                        return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: options.blockNumber must be a non-negative integer or 'latest'");
                    }
                } else if (c.JS_IsNumber(bn_val)) {
                    var d: f64 = 0;
                    if (c.JS_ToFloat64(ctx, &d, bn_val) < 0 or std.math.isNan(d) or std.math.isInf(d) or d < 0 or @floor(d) != d or d >= 18446744073709551616.0) {
                        return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: options.blockNumber must be a non-negative integer");
                    }
                    block_number = @intFromFloat(d);
                } else {
                    return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: options.blockNumber must be a non-negative integer or 'latest'");
                }
            }

            // options.returnType
            const rt_val = c.JS_GetPropertyStr(ctx, opts, "returnType");
            defer c.JS_FreeValue(ctx, rt_val);
            if (!c.JS_IsUndefined(rt_val) and !c.JS_IsNull(rt_val)) {
                if (!c.JS_IsString(rt_val)) {
                    return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: options.returnType must be a string");
                }
                var rlen: usize = 0;
                const rcstr = c.JS_ToCStringLen(ctx, &rlen, rt_val) orelse
                    return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid options.returnType");
                defer c.JS_FreeCString(ctx, rcstr);
                const rstr = std.mem.trim(u8, std.mem.span(rcstr)[0..rlen], " \t");
                if (rstr.len > 0) {
                    return_type_owned = engine.alloc.dupe(u8, rstr) catch
                        return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
                    return_type = return_type_owned.?;
                }
            }

            // options.chain
            const ch_val = c.JS_GetPropertyStr(ctx, opts, "chain");
            defer c.JS_FreeValue(ctx, ch_val);
            if (!c.JS_IsUndefined(ch_val) and !c.JS_IsNull(ch_val)) {
                if (!c.JS_IsString(ch_val)) {
                    return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: options.chain must be a string");
                }
                var clen: usize = 0;
                const ccstr = c.JS_ToCStringLen(ctx, &clen, ch_val) orelse
                    return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid options.chain");
                defer c.JS_FreeCString(ctx, ccstr);
                chain_owned = engine.alloc.dupe(u8, std.mem.span(ccstr)[0..clen]) catch
                    return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
                explicit_chain = true;
            }
        }

        if (!utils.isValidAddress(to)) {
            return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: invalid contract address");
        }

        // 构造小写地址用于缓存键，编码 calldata
        const to_lower = engine.alloc.alloc(u8, to.len) catch
            return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
        defer engine.alloc.free(to_lower);
        for (to, 0..) |ch, idx| to_lower[idx] = std.ascii.toLower(ch);

        const data = abi.encodeFunctionCall(engine.alloc, signature, call_args.items) catch |e| {
            return throwRpcError(ctx, "ponder.rpc.call encode failed", e);
        };
        defer engine.alloc.free(data);

        // 先解析链名并校验未知显式链，避免未知链意外命中其它链缓存
        const chain_name = if (chain_owned) |ch| ch else engine.current_event_chain;
        const cache_chain: []const u8 = if (chain_name.len > 0)
            chain_name
        else if (engine.rpc_chains.len > 0)
            engine.rpc_chains[0].name
        else
            "";
        if (explicit_chain) {
            _ = engine.resolveRpcClient(chain_name, true) catch |e| switch (e) {
                error.UnknownChain => return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: unknown chain"),
                error.NoRpcClient => return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: no RPC client configured"),
            };
        }

        // 历史区块查 call_cache：命中则零 RPC 立即返回（含链名隔离，避免多链同地址同块串缓存）
        var cache_key: ?[]u8 = null;
        defer if (cache_key) |k| engine.alloc.free(k);
        if (block_number) |bn| {
            if (engine.db_client) |dbc| {
                cache_key = (if (cache_chain.len > 0)
                    std.fmt.allocPrint(engine.alloc, "{s}:{s}:{s}:{s}:{d}", .{ cache_chain, to_lower, data, return_type, bn })
                else
                    std.fmt.allocPrint(engine.alloc, "{s}:{s}:{s}:{d}", .{ to_lower, data, return_type, bn })) catch
                    return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
                if (dbc.getCachedCall(cache_key.?) catch null) |cached| {
                    defer dbc.alloc.free(cached);
                    return c.JS_NewStringLen(ctx, cached.ptr, cached.len);
                }
            }
        }

        // 缓存未命中：解析 RPC 客户端并执行 eth_call
        const rpc = engine.resolveRpcClient(chain_name, explicit_chain) catch |e| switch (e) {
            error.UnknownChain => return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: unknown chain"),
            error.NoRpcClient => return c.JS_ThrowTypeError(ctx, "ponder.rpc.call: no RPC client configured"),
        };

        const result_hex = rpc.ethCall(to, data, block_number) catch |e| {
            return throwRpcError(ctx, "ponder.rpc.call eth_call failed", e);
        };
        defer rpc.alloc.free(result_hex);

        const decoded = blk: {
            if (std.mem.eql(u8, return_type, "raw")) {
                break :blk engine.alloc.dupe(u8, result_hex) catch
                    return c.JS_ThrowInternalError(ctx, "ponder.rpc.call: out of memory");
            }
            if (return_type.len >= 2 and return_type[0] == '(' and return_type[return_type.len - 1] == ')') {
                break :blk abi.decodeCallResult(engine.alloc, return_type, result_hex) catch |e|
                    return throwRpcError(ctx, "ponder.rpc.call decode failed", e);
            }
            break :blk abi.decodeSingleOutput(engine.alloc, return_type, result_hex) catch |e|
                return throwRpcError(ctx, "ponder.rpc.call decode failed", e);
        };
        defer engine.alloc.free(decoded);

        if (cache_key) |k| {
            if (engine.db_client) |dbc| {
                dbc.setCachedCall(k, decoded, block_number.?) catch |e| {
                    log.warn("ponder.rpc.call 写入缓存失败: {any}", .{e});
                };
            }
        }

        return c.JS_NewStringLen(ctx, decoded.ptr, decoded.len);
    }

    /// ponder.http.get(path, handler) 回调
    fn httpGetCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        return httpRouteCallback(ctx, argc, argv, .get);
    }

    /// ponder.http.post(path, handler) 回调
    fn httpPostCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        return httpRouteCallback(ctx, argc, argv, .post);
    }

    /// ponder.http.put(path, handler) 回调
    fn httpPutCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        return httpRouteCallback(ctx, argc, argv, .put);
    }

    /// ponder.http.delete(path, handler) 回调
    fn httpDeleteCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        return httpRouteCallback(ctx, argc, argv, .delete);
    }

    /// ponder.http.use(middleware) 回调
    fn httpUseCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        if (argc < 1) return jsUndefined(ctx);
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        const mw = argv[0];
        if (!c.JS_IsFunction(ctx, mw)) return jsUndefined(ctx);
        engine.http_middlewares.append(engine.alloc, c.JS_DupValue(ctx, mw)) catch {};
        return jsUndefined(ctx);
    }

    /// next()：middleware 洋葱模型，前进到下一个处理器
    fn nextCallback(ctx: ?*c.JSContext, this_val: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        _ = argc;
        _ = argv;
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        const d = engine.dispatch_ctx orelse return jsUndefined(ctx);
        d.index += 1;
        if (d.index < d.middlewares.len) {
            var args = [_]c.JSValue{ d.c_obj, d.next_fn };
            return c.JS_Call(ctx, d.middlewares[d.index], this_val, 2, &args);
        }
        // 最终 handler：记录返回值（middleware 可能不 return，需独立传递）
        var harg = [_]c.JSValue{d.c_obj};
        const r = c.JS_Call(ctx, d.final_handler, this_val, 1, &harg);
        if (engine.final_response) |fr| c.JS_FreeValue(ctx, fr);
        engine.final_response = c.JS_DupValue(ctx, r);
        return r;
    }

    /// 校验 HTTP 响应头名，防止 CRLF / 冒号注入。
    pub fn isSafeHeaderName(name: []const u8) bool {
        if (name.len == 0 or name.len > 128) return false;
        for (name) |ch| {
            if (ch <= 0x20 or ch >= 0x7f or ch == ':') return false;
        }
        return true;
    }

    /// 校验 HTTP 响应头值，禁止 CR/LF/NUL 防止响应拆分。
    pub fn isSafeHeaderValue(val: []const u8) bool {
        if (val.len > 4096) return false;
        for (val) |ch| {
            if (ch == '\r' or ch == '\n' or ch == 0) return false;
        }
        return true;
    }

    /// c.status(code)：设置响应状态码
    fn cStatusCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        if (argc >= 1) {
            var code: i32 = 0;
            if (c.JS_ToInt32(ctx, &code, argv[0]) == 0 and code >= 100 and code <= 599) {
                engine.current_status = @intCast(code);
            }
        }
        return jsUndefined(ctx);
    }

    /// c.header(name, value)：设置响应头
    fn cHeaderCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        if (argc < 2) return jsUndefined(ctx);
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        const name_cstr = c.JS_ToCString(ctx, argv[0]) orelse return jsUndefined(ctx);
        defer c.JS_FreeCString(ctx, name_cstr);
        const val_cstr = c.JS_ToCString(ctx, argv[1]) orelse return jsUndefined(ctx);
        defer c.JS_FreeCString(ctx, val_cstr);
        const name = std.mem.span(name_cstr);
        const val = std.mem.span(val_cstr);
        if (!isSafeHeaderName(name) or !isSafeHeaderValue(val)) {
            log.warn("ponder.http 拒绝非法响应头（可能包含 CR/LF 或非法头名）", .{});
            return jsUndefined(ctx);
        }
        const name_copy = engine.alloc.dupe(u8, name) catch return jsUndefined(ctx);
        const val_copy = engine.alloc.dupe(u8, val) catch {
            engine.alloc.free(name_copy);
            return jsUndefined(ctx);
        };
        engine.current_headers.append(engine.alloc, name_copy) catch {
            engine.alloc.free(name_copy);
            engine.alloc.free(val_copy);
            return jsUndefined(ctx);
        };
        engine.current_headers.append(engine.alloc, val_copy) catch {
            _ = engine.current_headers.pop();
            engine.alloc.free(name_copy);
            engine.alloc.free(val_copy);
            return jsUndefined(ctx);
        };
        return jsUndefined(ctx);
    }

    fn httpRouteCallback(ctx: ?*c.JSContext, argc: c_int, argv: [*c]c.JSValue, method: HttpMethod) c.JSValue {
        if (argc < 2) return jsUndefined(ctx);
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));

        const path_val = argv[0];
        const handler_val = argv[1];
        if (!c.JS_IsString(path_val) or !c.JS_IsFunction(ctx, handler_val)) return jsUndefined(ctx);

        const path_cstr = c.JS_ToCString(ctx, path_val) orelse return jsUndefined(ctx);
        defer c.JS_FreeCString(ctx, path_cstr);
        const path = std.mem.span(path_cstr);

        engine.registerHttpRoute(method, path, handler_val);
        return jsUndefined(ctx);
    }

    fn registerHttpRoute(self: *JsEngine, method: HttpMethod, path: []const u8, handler_val: c.JSValue) void {
        const ctx = self.ctx orelse return;
        const path_copy = self.alloc.dupe(u8, path) catch return;
        self.http_routes.append(self.alloc, .{
            .method = method,
            .path = path_copy,
            .handler = c.JS_DupValue(ctx, handler_val),
        }) catch {
            self.alloc.free(path_copy);
        };
    }

    /// c.req.param(name) 回调
    fn reqParamCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        if (argc < 1) return jsUndefined(ctx);
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        const name_cstr = c.JS_ToCString(ctx, argv[0]) orelse return jsUndefined(ctx);
        defer c.JS_FreeCString(ctx, name_cstr);
        const name = std.mem.span(name_cstr);

        if (engine.current_req) |req| {
            if (req.params.get(name)) |v| {
                return c.JS_NewStringLen(ctx, v.ptr, v.len);
            }
        }
        return jsUndefined(ctx);
    }

    /// c.req.query(name) 回调
    fn reqQueryCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        if (argc < 1) return jsUndefined(ctx);
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        const name_cstr = c.JS_ToCString(ctx, argv[0]) orelse return jsUndefined(ctx);
        defer c.JS_FreeCString(ctx, name_cstr);
        const name = std.mem.span(name_cstr);

        if (engine.current_req) |req| {
            if (req.query.get(name)) |v| {
                return c.JS_NewStringLen(ctx, v.ptr, v.len);
            }
        }
        return jsUndefined(ctx);
    }

    /// c.json(obj)：把 obj JSON 序列化后作为响应体返回
    fn cJsonCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        engine.current_content_type = .json;

        const global = c.JS_GetGlobalObject(ctx);
        defer c.JS_FreeValue(ctx, global);
        const json_obj = c.JS_GetPropertyStr(ctx, global, "JSON");
        defer c.JS_FreeValue(ctx, json_obj);
        const stringify = c.JS_GetPropertyStr(ctx, json_obj, "stringify");
        defer c.JS_FreeValue(ctx, stringify);

        var target = if (argc >= 1) argv[0] else jsUndefined(ctx);
        // JSON.stringify(target)
        return c.JS_Call(ctx, stringify, jsUndefined(ctx), 1, &target);
    }

    /// c.text(str)：直接返回字符串作为响应体
    fn cTextCallback(ctx: ?*c.JSContext, _: c.JSValue, argc: c_int, argv: [*c]c.JSValue) callconv(.c) c.JSValue {
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        engine.current_content_type = .text;

        if (argc < 1) return jsUndefined(ctx);
        return c.JS_DupValue(ctx, argv[0]);
    }

    /// c.req.body()：返回请求体字符串
    fn reqBodyCallback(ctx: ?*c.JSContext, _: c.JSValue, _: c_int, _: [*c]c.JSValue) callconv(.c) c.JSValue {
        const rt = c.JS_GetRuntime(ctx);
        const engine = @as(*JsEngine, @ptrCast(@alignCast(c.JS_GetRuntimeOpaque(rt) orelse return jsUndefined(ctx))));
        if (engine.current_req) |req| {
            if (req.body.len > 0) {
                return c.JS_NewStringLen(ctx, req.body.ptr, req.body.len);
            }
        }
        return jsUndefined(ctx);
    }

    fn registerHandler(self: *JsEngine, event_name: []const u8, handler_val: c.JSValue) void {
        const ctx = self.ctx orelse return;
        const key = self.alloc.dupe(u8, event_name) catch return;
        // 替换同名 handler（先释放旧的）
        if (self.handlers.getPtr(event_name)) |old| {
            c.JS_FreeValue(ctx, old.*);
            old.* = c.JS_DupValue(ctx, handler_val);
            self.alloc.free(key);
        } else {
            self.handlers.put(key, c.JS_DupValue(ctx, handler_val)) catch {
                self.alloc.free(key);
            };
        }
    }

    /// 事件触发入口（indexer 线程）：查找匹配 handler 并执行。
    /// 返回 false 表示 handler 抛错，调用方回滚本条事件后再试。
    pub fn handleEvent(self: *JsEngine, contract_name: []const u8, event_name: []const u8, fields: []const db.DecodedField, block_number: u64, block_timestamp: u64, contract_address: []const u8, tx_hash: []const u8, log_index: u64) bool {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();

        const ctx = self.ctx orelse return true;

        // 匹配 "Contract:Event" 或 "Event" 两种写法
        const full_key_buf = std.fmt.allocPrint(self.alloc, "{s}:{s}", .{ contract_name, event_name }) catch return true;
        defer self.alloc.free(full_key_buf);

        const handler = self.handlers.get(full_key_buf) orelse self.handlers.get(event_name) orelse return true;

        // 构造 event 对象: { contractAddress, args: {field: value}, block: { number, timestamp } }
        var event_obj = c.JS_NewObject(ctx);
        defer c.JS_FreeValue(ctx, event_obj);
        const args_obj = c.JS_NewObject(ctx);
        for (fields) |f| {
            const v = c.JS_NewStringLen(ctx, f.value.ptr, f.value.len);
            // JS_SetPropertyStr 需要 null 结尾 key，f.name 不保证
            const name_z = self.alloc.dupeSentinel(u8, f.name, 0) catch {
                c.JS_FreeValue(ctx, v);
                continue;
            };
            defer self.alloc.free(name_z);
            // JS_SetPropertyStr 接管 v 所有权，无需再 FreeValue
            _ = c.JS_SetPropertyStr(ctx, args_obj, name_z.ptr, v);
        }
        _ = c.JS_SetPropertyStr(ctx, event_obj, "args", args_obj);
        const ca = c.JS_NewStringLen(ctx, contract_address.ptr, contract_address.len);
        _ = c.JS_SetPropertyStr(ctx, event_obj, "contractAddress", ca);
        // 交易位置：与 contractAddress 一样是扁平字段。投影表拿它当主键
        // （tx_hash + log_index 唯一确定一条日志），才能跳区块浏览器。
        const th = c.JS_NewStringLen(ctx, tx_hash.ptr, tx_hash.len);
        _ = c.JS_SetPropertyStr(ctx, event_obj, "transactionHash", th);
        const li = c.JS_NewInt64(ctx, @intCast(log_index));
        _ = c.JS_SetPropertyStr(ctx, event_obj, "logIndex", li);
        // 这是 Ponder 兼容别名，便于从 Ponder 迁移的 handler 直接用
        // event.transaction.hash / event.log.logIndex。
        const transaction_obj = c.JS_NewObject(ctx);
        const transaction_hash = c.JS_NewStringLen(ctx, tx_hash.ptr, tx_hash.len);
        _ = c.JS_SetPropertyStr(ctx, transaction_obj, "hash", transaction_hash);
        _ = c.JS_SetPropertyStr(ctx, event_obj, "transaction", transaction_obj);
        const log_obj = c.JS_NewObject(ctx);
        const nested_log_index = c.JS_NewInt64(ctx, @intCast(log_index));
        _ = c.JS_SetPropertyStr(ctx, log_obj, "logIndex", nested_log_index);
        _ = c.JS_SetPropertyStr(ctx, event_obj, "log", log_obj);
        const block_obj = c.JS_NewObject(ctx);
        const bn = c.JS_NewInt64(ctx, @intCast(block_number));
        _ = c.JS_SetPropertyStr(ctx, block_obj, "number", bn);
        const bts = c.JS_NewInt64(ctx, @intCast(block_timestamp));
        _ = c.JS_SetPropertyStr(ctx, block_obj, "timestamp", bts);
        _ = c.JS_SetPropertyStr(ctx, event_obj, "block", block_obj);

        const prev_block = self.current_event_block;
        self.current_event_block = block_number;
        defer self.current_event_block = prev_block;

        // 调用 handler(event)
        const result = c.JS_Call(ctx, handler, jsUndefined(ctx), 1, &event_obj);
        // handler 抛错不中断索引，但必须可见，并且告诉调用方回滚这条事件。
        var ok = true;
        if (c.JS_IsException(result)) {
            ok = false;
            const exc = c.JS_GetException(ctx);
            const str = c.JS_ToCString(ctx, exc);
            if (str != null) {
                defer c.JS_FreeCString(ctx, str);
                log.err("JS handler 异常 ({s}:{s} @ block {d}): {s}", .{ contract_name, event_name, block_number, str });
            }
            c.JS_FreeValue(ctx, exc);
            _ = self.projection_errors.fetchAdd(1, .monotonic);
        }
        c.JS_FreeValue(ctx, result);

        // 驱动 async handler 的 pending jobs（有限次，避免长任务阻塞索引）
        var job_ctx: ?*c.JSContext = null;
        var i: usize = 0;
        while (i < 100) : (i += 1) {
            const ret = c.JS_ExecutePendingJob(self.rt, &job_ctx);
            if (ret < 0) break;
            if (ret == 0) break;
        }
        return ok;
    }

    /// 区块间隔触发入口（[[blocks]]）：查找 "{name}:block" handler 并执行。
    /// 传入 { block: { number, timestamp, hash }, chain }，执行期间自动绑定 current_event_block 与 current_event_chain。
    pub fn dispatchBlock(self: *JsEngine, name: []const u8, block_number: u64, timestamp: u64, block_hash: []const u8, chain: []const u8) !void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();

        const ctx = self.ctx orelse return error.NoContext;

        const key = try std.fmt.allocPrint(self.alloc, "{s}:block", .{name});
        defer self.alloc.free(key);

        const handler = self.handlers.get(key) orelse return;

        var event_obj = c.JS_NewObject(ctx);
        defer c.JS_FreeValue(ctx, event_obj);

        const block_obj = c.JS_NewObject(ctx);
        _ = c.JS_SetPropertyStr(ctx, block_obj, "number", c.JS_NewInt64(ctx, @intCast(block_number)));
        _ = c.JS_SetPropertyStr(ctx, block_obj, "timestamp", c.JS_NewInt64(ctx, @intCast(timestamp)));
        _ = c.JS_SetPropertyStr(ctx, block_obj, "hash", c.JS_NewStringLen(ctx, block_hash.ptr, block_hash.len));
        _ = c.JS_SetPropertyStr(ctx, event_obj, "block", block_obj);
        _ = c.JS_SetPropertyStr(ctx, event_obj, "chain", c.JS_NewStringLen(ctx, chain.ptr, chain.len));

        const prev_block = self.current_event_block;
        const prev_chain = self.current_event_chain;
        self.current_event_block = block_number;
        self.current_event_chain = chain;
        defer {
            self.current_event_block = prev_block;
            self.current_event_chain = prev_chain;
        }

        const result = c.JS_Call(ctx, handler, jsUndefined(ctx), 1, &event_obj);
        var had_error = false;
        if (c.JS_IsException(result)) {
            had_error = true;
            const exc = c.JS_GetException(ctx);
            const str = c.JS_ToCString(ctx, exc);
            if (str != null) {
                defer c.JS_FreeCString(ctx, str);
                log.err("JS block handler 异常 ({s}:block @ block {d}): {s}", .{ name, block_number, str });
            }
            c.JS_FreeValue(ctx, exc);
            _ = self.projection_errors.fetchAdd(1, .monotonic);
        }
        c.JS_FreeValue(ctx, result);

        var job_ctx: ?*c.JSContext = null;
        var i: usize = 0;
        while (i < 100) : (i += 1) {
            const ret = c.JS_ExecutePendingJob(self.rt, &job_ctx);
            if (ret <= 0) break;
        }

        if (had_error) return error.JsHandlerException;
    }

    /// HTTP 动态路由入口：匹配 ponder.http 注册的路由并执行 handler。
    /// 返回 alloc 的响应体（调用者 free）；null 表示无匹配路由。
    pub fn handleHttpRequest(self: *JsEngine, method: HttpMethod, path: []const u8, query_string: []const u8, req_body: []const u8) ?HttpResponse {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();

        const ctx = self.ctx orelse return null;

        // 匹配路由并捕获路径参数
        var params = std.StringHashMap([]const u8).init(self.alloc);
        defer {
            var it = params.iterator();
            while (it.next()) |e| self.alloc.free(e.key_ptr.*);
            params.deinit();
        }
        const route = matchRoute(self.alloc, self.http_routes.items, method, path, &params) orelse return null;

        // 解析 query string 到 map
        var query = std.StringHashMap([]const u8).init(self.alloc);
        defer {
            var it = query.iterator();
            while (it.next()) |e| {
                self.alloc.free(e.key_ptr.*);
                self.alloc.free(e.value_ptr.*);
            }
            query.deinit();
        }
        parseQueryString(self.alloc, query_string, &query);

        // 构造 c 对象：{ req: { param, query, body }, json, text }
        var c_obj = c.JS_NewObject(ctx);
        defer c.JS_FreeValue(ctx, c_obj);
        const req_obj = c.JS_NewObject(ctx);
        const param_fn = c.JS_NewCFunction2(ctx, reqParamCallback, "param", 1, 0, 0);
        const query_fn = c.JS_NewCFunction2(ctx, reqQueryCallback, "query", 1, 0, 0);
        const body_fn = c.JS_NewCFunction2(ctx, reqBodyCallback, "body", 0, 0, 0);
        _ = c.JS_SetPropertyStr(ctx, req_obj, "param", param_fn);
        _ = c.JS_SetPropertyStr(ctx, req_obj, "query", query_fn);
        _ = c.JS_SetPropertyStr(ctx, req_obj, "body", body_fn);
        _ = c.JS_SetPropertyStr(ctx, c_obj, "req", req_obj);
        const json_fn = c.JS_NewCFunction2(ctx, cJsonCallback, "json", 1, 0, 0);
        const text_fn = c.JS_NewCFunction2(ctx, cTextCallback, "text", 1, 0, 0);
        const status_fn = c.JS_NewCFunction2(ctx, cStatusCallback, "status", 1, 0, 0);
        const header_fn = c.JS_NewCFunction2(ctx, cHeaderCallback, "header", 2, 0, 0);
        _ = c.JS_SetPropertyStr(ctx, c_obj, "json", json_fn);
        _ = c.JS_SetPropertyStr(ctx, c_obj, "text", text_fn);
        _ = c.JS_SetPropertyStr(ctx, c_obj, "status", status_fn);
        _ = c.JS_SetPropertyStr(ctx, c_obj, "header", header_fn);

        // 设置当前请求上下文（供 c.req.param/query/body 回调读取）
        var req_ctx = HttpRequestCtx{ .params = params, .query = query, .body = req_body };
        self.current_req = &req_ctx;
        defer self.current_req = null;
        // 重置响应状态（每请求独立）
        self.current_content_type = .json;
        self.current_status = 200;
        for (self.current_headers.items) |h| self.alloc.free(h);
        self.current_headers.clearRetainingCapacity();

        // middleware 洋葱链：use 注册的中间件依次执行，next() 前进
        const next_fn = c.JS_NewCFunction2(ctx, nextCallback, "next", 0, 0, 0);
        defer c.JS_FreeValue(ctx, next_fn);
        var disp = DispatchCtx{
            .c_obj = c_obj,
            .next_fn = next_fn,
            .middlewares = self.http_middlewares.items,
            .final_handler = route.handler,
            .index = 0,
        };
        self.dispatch_ctx = &disp;
        defer self.dispatch_ctx = null;

        // 重置最终响应（handler 的返回值独立于 middleware 链传递）
        if (self.final_response) |fr| c.JS_FreeValue(ctx, fr);
        self.final_response = null;

        // 调用第一个 middleware（或无 middleware 时直接调 handler）
        var mw_args = [_]c.JSValue{ c_obj, next_fn };
        const result = if (disp.middlewares.len > 0)
            c.JS_Call(ctx, disp.middlewares[0], jsUndefined(ctx), 2, &mw_args)
        else blk: {
            const r = c.JS_Call(ctx, disp.final_handler, jsUndefined(ctx), 1, &c_obj);
            self.final_response = c.JS_DupValue(ctx, r);
            break :blk r;
        };
        defer c.JS_FreeValue(ctx, result);

        // 驱动 async pending jobs
        var job_ctx: ?*c.JSContext = null;
        var i: usize = 0;
        while (i < 100) : (i += 1) {
            const ret = c.JS_ExecutePendingJob(self.rt, &job_ctx);
            if (ret <= 0) break;
        }

        // 最终响应：handler 的返回值（middleware 可能不 return）
        const resp_val = self.final_response orelse result;

        if (c.JS_IsException(resp_val)) {
            // handler 抛异常 → 500
            const exc = c.JS_GetException(ctx);
            const exc_cstr = c.JS_ToCString(ctx, exc) orelse null;
            c.JS_FreeValue(ctx, exc);
            defer if (exc_cstr) |s| c.JS_FreeCString(ctx, s);
            const msg_body = if (exc_cstr) |s|
                (self.alloc.dupe(u8, std.mem.span(s)) catch return null)
            else
                (self.alloc.dupe(u8, "Internal Server Error") catch return null);
            return HttpResponse{
                .body = msg_body,
                .content_type = .text,
                .status = 500,
                .headers = self.takeCurrentHeaders(),
            };
        }
        // 返回值是字符串（c.json/c.text 的结果）或 undefined
        if (!c.JS_IsString(resp_val)) return null;
        const body_cstr = c.JS_ToCString(ctx, resp_val) orelse return null;
        defer c.JS_FreeCString(ctx, body_cstr);
        const body_dup = self.alloc.dupe(u8, std.mem.span(body_cstr)) catch return null;
        return HttpResponse{
            .body = body_dup,
            .content_type = self.current_content_type,
            .status = self.current_status,
            .headers = self.takeCurrentHeaders(),
        };
    }

    /// 转移当前响应头到返回值（move 语义，调用者负责 free）
    fn takeCurrentHeaders(self: *JsEngine) std.ArrayList([]const u8) {
        const h = self.current_headers;
        self.current_headers = .empty;
        return h;
    }

    fn matchRoute(alloc: std.mem.Allocator, routes: []const HttpRoute, method: HttpMethod, path: []const u8, params: *std.StringHashMap([]const u8)) ?*const HttpRoute {
        for (routes) |*r| {
            if (r.method != method) continue;
            if (matchPath(alloc, r.path, path, params)) return r;
        }
        return null;
    }

    fn matchPath(alloc: std.mem.Allocator, pattern: []const u8, path: []const u8, params: *std.StringHashMap([]const u8)) bool {
        var p_it = std.mem.splitScalar(u8, pattern, '/');
        var a_it = std.mem.splitScalar(u8, path, '/');
        while (true) {
            const p_seg = p_it.next();
            const a_seg = a_it.next();
            if (p_seg == null and a_seg == null) return true;
            if (p_seg == null or a_seg == null) return false;
            const p = p_seg.?;
            const a = a_seg.?;
            if (p.len > 0 and p[0] == ':') {
                const key = p[1..];
                if (params.get(key) == null) {
                    params.put(alloc.dupe(u8, key) catch return false, a) catch return false;
                }
            } else if (!std.mem.eql(u8, p, a)) {
                return false;
            }
        }
    }

    fn parseQueryString(alloc: std.mem.Allocator, qs: []const u8, map: *std.StringHashMap([]const u8)) void {
        var it = std.mem.splitScalar(u8, qs, '&');
        while (it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=') orelse pair.len;
            const key = pair[0..eq];
            const val = if (eq < pair.len) pair[eq + 1 ..] else "";
            if (map.get(key) != null) continue;
            const k = alloc.dupe(u8, key) catch continue;
            const v = alloc.dupe(u8, val) catch {
                alloc.free(k);
                continue;
            };
            map.put(k, v) catch {
                alloc.free(k);
                alloc.free(v);
            };
        }
    }

    /// 执行 JavaScript 脚本代码
    pub fn evalScript(self: *JsEngine, script_code: []const u8, filename: []const u8) !void {
        while (!self.mutex.tryLock()) std.atomic.spinLoopHint();
        defer self.mutex.unlock();

        const ctx = self.ctx orelse return error.NoContext;
        // QuickJS 契约要求 JS_Eval 的 input 必须在 input[input_len] 处有 '\0' 终止符；
        // 直接传非 NUL 切片在 ReleaseFast 下会越界读到堆上相邻字节并触发随机 SyntaxError。
        const code_z = try self.alloc.dupeSentinel(u8, script_code, 0);
        defer self.alloc.free(code_z);
        const fn_z = try self.alloc.dupeSentinel(u8, filename, 0);
        defer self.alloc.free(fn_z);

        const val = c.JS_Eval(ctx, code_z.ptr, code_z.len, fn_z.ptr, c.JS_EVAL_TYPE_GLOBAL);
        if (c.JS_IsException(val)) {
            const exception_val = c.JS_GetException(ctx);
            const str = c.JS_ToCString(ctx, exception_val);
            if (str != null) {
                defer c.JS_FreeCString(ctx, str);
                log.err("JS 执行异常 ({s}): {s}", .{ filename, str });
            }
            c.JS_FreeValue(ctx, exception_val);
            return error.JsEvalException;
        }
        c.JS_FreeValue(ctx, val);
    }

    /// 从文件加载并执行 JS Handler 脚本
    pub fn loadScriptFile(self: *JsEngine, file_path: []const u8) !void {
        const contents = std.Io.Dir.cwd().readFileAlloc(self.io, file_path, self.alloc, .limited(1024 * 1024)) catch |err| {
            log.warn("JS Handler 脚本读取失败 {s}: {any}", .{ file_path, err });
            return;
        };
        defer self.alloc.free(contents);

        // 提前判定编码：否则只有 QuickJS 那句 "invalid UTF-8 sequence"，
        // 既看不出是加载失败还是哪份脚本，也看不出该怎么修。
        if (!std.unicode.utf8ValidateSlice(contents)) {
            log.err("JS Handler 脚本 {s} 不是合法 UTF-8：QuickJS 只会报 invalid UTF-8 sequence。请将文件转为 UTF-8（如: iconv -f GBK -t UTF-8 文件）", .{file_path});
        }

        try self.evalScript(contents, file_path);
        log.info("成功编译并运行原生 QuickJS Handler 脚本: {s}", .{file_path});
    }

    /// 自动扫描并加载指定目录下的所有 .js 脚本文件
    pub fn loadDirectory(self: *JsEngine, dir_path: []const u8) !void {
        var dir = std.Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch |err| {
            log.warn("JS Handler 目录打开失败 {s}: {any}", .{ dir_path, err });
            return;
        };
        defer dir.close(self.io);

        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (entry.kind != .file) continue;
            if (!std.mem.endsWith(u8, entry.name, ".js")) continue;
            const full_path = try std.fmt.allocPrint(self.alloc, "{s}/{s}", .{ dir_path, entry.name });
            defer self.alloc.free(full_path);
            self.loadScriptFile(full_path) catch {};
        }
    }
};

test "js engine ponder.on 注册与事件触发" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    // 注册 handler：把收到的 block.number 存到全局变量
    try engine.evalScript(
        \\var received = null;
        \\ponder.on("Transfer", function(event) { received = event.block.number; });
    , "test.js");

    // 触发事件（Contract:Event 与 Event 两种写法都应匹配）
    const fields = [_]db.DecodedField{.{ .name = "value", .value = "100" }};
    _ = engine.handleEvent("dai", "Transfer", &fields, 123, 1700000000, "0xDAI", "0xhash1", 1);

    // 验证 handler 被调用
    try engine.evalScript("if (received !== 123) throw new Error('handler not called: ' + received);", "check.js");
}

test "js engine ponder.on Contract:Event 全名匹配" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\var hit = 0;
        \\ponder.on("Dai:Transfer", function(event) { hit = event.args.value; });
    , "test.js");

    const fields = [_]db.DecodedField{.{ .name = "value", .value = "0x64" }};
    _ = engine.handleEvent("Dai", "Transfer", &fields, 1, 1700000000, "0xDAI", "0xhash2", 2);

    try engine.evalScript("if (hit !== '0x64') throw new Error('not hit: ' + hit);", "check.js");
}

test "js engine ponder.http 动态路由" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\ponder.http.get("/api/token/:address", function(c) {
        \\  const address = c.req.param("address");
        \\  const q = c.req.query("name");
        \\  return c.json({ address: address, name: q });
        \\});
    , "routes.js");

    const resp = engine.handleHttpRequest(.get, "/api/token/0x123", "name=alice", "").?;
    defer alloc.free(resp.body);
    try std.testing.expectEqual(ContentType.json, resp.content_type);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "0x123") != null);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "alice") != null);

    // 无匹配路由返回 null
    try std.testing.expect(engine.handleHttpRequest(.get, "/nope", "", "") == null);
}

test "js engine ponder.http c.text 与 body" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\ponder.http.post("/echo", function(c) { return c.text(c.req.body()); });
    , "routes.js");

    const resp = engine.handleHttpRequest(.post, "/echo", "", "hello-body").?;
    defer alloc.free(resp.body);
    try std.testing.expectEqual(ContentType.text, resp.content_type);
    try std.testing.expectEqualStrings("hello-body", resp.body);
}

test "js engine ponder.http middleware 洋葱模型" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\var order = [];
        \\ponder.http.use(function(c, next) { order.push("a1"); next(); order.push("a2"); });
        \\ponder.http.use(function(c, next) { order.push("b1"); next(); order.push("b2"); });
        \\ponder.http.get("/x", function(c) { order.push("h"); return c.text("ok"); });
    , "mw.js");

    const resp = engine.handleHttpRequest(.get, "/x", "", "").?;
    defer alloc.free(resp.body);
    try std.testing.expectEqualStrings("ok", resp.body);

    // 验证洋葱顺序：a1 -> b1 -> h -> b2 -> a2
    try engine.evalScript(
        "if (order.join(',') !== 'a1,b1,h,b2,a2') throw new Error('order=' + order.join(','));",
        "check.js",
    );
}

test "js engine ponder.http status 与 header" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\ponder.http.get("/notfound", function(c) {
        \\  c.status(404);
        \\  c.header("X-Custom", "yes");
        \\  return c.json({ error: "nope" });
        \\});
    , "routes.js");

    var resp = engine.handleHttpRequest(.get, "/notfound", "", "").?;
    defer {
        alloc.free(resp.body);
        for (resp.headers.items) |h| alloc.free(h);
        resp.headers.deinit(alloc);
    }
    try std.testing.expectEqual(@as(u16, 404), resp.status);
    try std.testing.expectEqual(@as(usize, 2), resp.headers.items.len);
    try std.testing.expectEqualStrings("X-Custom", resp.headers.items[0]);
    try std.testing.expectEqualStrings("yes", resp.headers.items[1]);
}

test "js engine ponder.http handler 异常返回 500" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\ponder.http.get("/boom", function(c) { throw new Error("kaboom"); });
    , "routes.js");

    var resp = engine.handleHttpRequest(.get, "/boom", "", "").?;
    defer {
        alloc.free(resp.body);
        for (resp.headers.items) |h| alloc.free(h);
        resp.headers.deinit(alloc);
    }
    try std.testing.expectEqual(@as(u16, 500), resp.status);
    try std.testing.expect(std.mem.indexOf(u8, resp.body, "kaboom") != null);
}

test {
    _ = projection;
}

test "js engine ponder.db 投影写库与查询" {
    const alloc = std.testing.allocator;
    const cfg = db.DatabaseConfig{ .db_type = "sqlite", .db_name = ":memory:", .wal_mode = true, .busy_timeout_ms = 5000, .max_connections = 10 };
    var client = try db.Client.init(alloc, &cfg);
    defer client.deinit();
    try client.migrate();

    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();
    engine.setDb(&client);

    try engine.evalScript(
        \\ponder.db.exec("CREATE TABLE proj_t (block_number INTEGER NOT NULL, v TEXT);");
        \\var n = ponder.db.exec("INSERT INTO proj_t (block_number, v) VALUES (?, ?);", 7, "abc");
        \\if (n !== 1) throw new Error("changes=" + n);
        \\var rows = ponder.db.query("SELECT block_number, v FROM proj_t WHERE block_number = ?;", 7);
        \\if (rows.length !== 1) throw new Error("rows=" + rows.length);
        \\if (rows[0].v !== "abc") throw new Error("v=" + rows[0].v);
        \\if (rows[0].block_number !== 7) throw new Error("bn=" + rows[0].block_number);
        \\var empty = ponder.db.query("SELECT * FROM proj_t WHERE block_number = ?;", 999);
        \\if (empty.length !== 0) throw new Error("empty=" + empty.length);
        \\var nul = ponder.db.query("SELECT NULL AS x;");
        \\if (nul[0].x !== null) throw new Error("null=" + nul[0].x);
    , "db.js");
}

test "js engine ponder.db 未注入客户端与 SQL 错误均抛异常" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    // 未注入 db：调用抛 JS 异常（可被 handler catch）
    try engine.evalScript(
        \\var caught = false;
        \\try { ponder.db.exec("SELECT 1;"); } catch (e) { caught = true; }
        \\if (!caught) throw new Error("expected throw without db client");
    , "nodb.js");

    // 注入后 SQL 语法错误同样抛异常而非崩溃
    const cfg = db.DatabaseConfig{ .db_type = "sqlite", .db_name = ":memory:", .wal_mode = true, .busy_timeout_ms = 5000, .max_connections = 10 };
    var client = try db.Client.init(alloc, &cfg);
    defer client.deinit();
    engine.setDb(&client);
    try engine.evalScript(
        \\var caught2 = false;
        \\try { ponder.db.exec("THIS IS NOT SQL;"); } catch (e) { caught2 = true; }
        \\if (!caught2) throw new Error("expected throw on bad SQL");
    , "badsql.js");
    try std.testing.expect(engine.projectionErrorCount() >= 1);
}

test "js engine event.block.timestamp 注入" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\var ts = null;
        \\ponder.on("Transfer", function(event) { ts = event.block.timestamp; });
    , "test.js");

    const fields = [_]db.DecodedField{.{ .name = "value", .value = "1" }};
    _ = engine.handleEvent("dai", "Transfer", &fields, 5, 1700000123, "0xDAI", "0xhash3", 3);

    try engine.evalScript("if (ts !== 1700000123) throw new Error('ts=' + ts);", "check.js");
}

test "js engine event.contractAddress 注入" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\var ca = null;
        \\ponder.on("Transfer", function(event) { ca = event.contractAddress; });
    , "test.js");

    const fields = [_]db.DecodedField{.{ .name = "value", .value = "1" }};
    _ = engine.handleEvent("curve", "Transfer", &fields, 5, 1700000123, "0xCLONE", "0xhash", 0);

    try engine.evalScript("if (ca !== '0xCLONE') throw new Error('ca=' + ca);", "check.js");
}

test "js engine event.transactionHash / logIndex 注入" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\var th = null, li = null;
        \\ponder.on("Transfer", function(event) {
        \\  th = event.transactionHash;
        \\  li = event.logIndex;
        \\});
    , "test.js");

    const fields = [_]db.DecodedField{.{ .name = "value", .value = "1" }};
    const tx = "0xabc0000000000000000000000000000000000000000000000000000000000001";
    _ = engine.handleEvent("curve", "Transfer", &fields, 5, 1700000123, "0xCLONE", tx, 7);

    try engine.evalScript(
        \\if (th !== "0xabc0000000000000000000000000000000000000000000000000000000000001") throw new Error('th=' + th);
        \\if (li !== 7) throw new Error('li=' + li);
    , "check.js");
}

test "js engine event.transaction.hash / log.logIndex Ponder 嵌套别名" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\var nested_th = null, nested_li = null, flat_th = null, flat_li = null;
        \\ponder.on("Transfer", function(event) {
        \\  nested_th = event.transaction.hash;
        \\  nested_li = event.log.logIndex;
        \\  flat_th = event.transactionHash;
        \\  flat_li = event.logIndex;
        \\});
    , "test.js");

    const fields = [_]db.DecodedField{.{ .name = "value", .value = "1" }};
    const tx = "0xabc0000000000000000000000000000000000000000000000000000000000001";
    _ = engine.handleEvent("curve", "Transfer", &fields, 5, 1700000123, "0xCLONE", tx, 7);

    try engine.evalScript(
        \\if (nested_th !== "0xabc0000000000000000000000000000000000000000000000000000000000001") throw new Error('nested_th=' + nested_th);
        \\if (nested_li !== 7) throw new Error('nested_li=' + nested_li);
        \\if (flat_th !== nested_th) throw new Error('flat_th=' + flat_th);
        \\if (flat_li !== nested_li) throw new Error('flat_li=' + flat_li);
    , "check.js");
}

test "js engine ponder.rpc.call 参数校验与未配置 RPC 抛错" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\function expectThrows(fn, label) {
        \\  var threw = false;
        \\  try { fn(); } catch (e) { threw = true; }
        \\  if (!threw) throw new Error("expected throw: " + label);
        \\}
        \\expectThrows(function() { ponder.rpc.call(); }, "no args");
        \\expectThrows(function() { ponder.rpc.call("0x1234"); }, "missing signature");
        \\expectThrows(function() { ponder.rpc.call(123, "decimals()"); }, "non-string to");
        \\expectThrows(function() { ponder.rpc.call("0x1234", 456); }, "non-string signature");
        \\expectThrows(function() { ponder.rpc.call("", "decimals()"); }, "empty to");
        \\expectThrows(function() { ponder.rpc.call("0x1234", ""); }, "empty signature");
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()", "not-array"); }, "non-array args");
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()", [], "not-obj"); }, "non-object options");
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()", [], { blockNumber: -1 }); }, "negative blockNumber");
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()", [], { blockNumber: "pending" }); }, "bad blockNumber string");
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()", [], { returnType: 123 }); }, "non-string returnType");
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()", [], { chain: 123 }); }, "non-string chain");
        \\// 合法参数但未注入 RPC 客户端
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()"); }, "missing rpc client");
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()", [], { blockNumber: "latest" }); }, "latest missing rpc");
        \\expectThrows(function() { ponder.rpc.call("0x1234", "decimals()", [], { blockNumber: null }); }, "null blockNumber missing rpc");
    , "rpc_validate.js");
}

test "js engine ponder.rpc.call 命中 call_cache 零 RPC 且自动绑定事件历史区块" {
    const alloc = std.testing.allocator;
    const db_cfg = db.DatabaseConfig{
        .db_type = "sqlite",
        .db_name = ":memory:",
        .wal_mode = true,
        .busy_timeout_ms = 5000,
        .max_connections = 10,
    };
    var db_client = try db.Client.init(alloc, &db_cfg);
    defer db_client.deinit();
    try db_client.migrate();

    var rpc_cfg = eth_rpc.RpcConfig{
        .url = "",
        .retry_count = 0,
        .retry_delay_ms = 0,
        .request_timeout_ms = 0,
        .max_concurrent = 1,
    };
    var rpc_client = eth_rpc.Client.init(alloc, undefined, &rpc_cfg);
    defer rpc_client.deinit();

    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();
    engine.setDb(&db_client);
    engine.setRpc(&rpc_client);

    const token_upper = "0x6B175474E89094C44Da98b954EedeAC495271d0F";
    const token_lower = "0x6b175474e89094c44da98b954eedeac495271d0f";
    const holder = "0x1111111111111111111111111111111111111111";

    // 预填充 balanceOf(address) 在块 42000 的 uint256 与 raw 两条缓存，验证 returnType 隔离
    const bal_data = try abi.encodeFunctionCall(alloc, "balanceOf(address)", &.{holder});
    defer alloc.free(bal_data);
    const key_uint = try std.fmt.allocPrint(alloc, "{s}:{s}:uint256:42000", .{ token_lower, bal_data });
    defer alloc.free(key_uint);
    try db_client.setCachedCall(key_uint, "999000000", 42000);

    const key_raw = try std.fmt.allocPrint(alloc, "{s}:{s}:raw:42000", .{ token_lower, bal_data });
    defer alloc.free(key_raw);
    try db_client.setCachedCall(key_raw, "0x000000000000000000000000000000000000000000000000000000003b8b87c0", 42000);

    // 1. 直接显式传 blockNumber 命中缓存（含大小写归一化与 returnType 区分）
    try engine.evalScript(
        \\var direct_uint = ponder.rpc.call(
        \\  "0x6B175474E89094C44Da98b954EedeAC495271d0F",
        \\  "balanceOf(address)",
        \\  ["0x1111111111111111111111111111111111111111"],
        \\  { blockNumber: 42000 }
        \\);
        \\if (direct_uint !== "999000000") throw new Error("direct_uint=" + direct_uint);
        \\var direct_raw = ponder.rpc.call(
        \\  "0x6B175474E89094C44Da98b954EedeAC495271d0F",
        \\  "balanceOf(address)",
        \\  ["0x1111111111111111111111111111111111111111"],
        \\  { blockNumber: 42000, returnType: "raw" }
        \\);
        \\if (direct_raw !== "0x000000000000000000000000000000000000000000000000000000003b8b87c0") throw new Error("direct_raw=" + direct_raw);
    , "rpc_cache_direct.js");

    // 2. 在 ponder.on handler 内省略 blockNumber，自动绑定 event.block.number (42000)
    try engine.evalScript(
        \\var from_event = null;
        \\ponder.on("Vault:Deposit", function(event) {
        \\  from_event = ponder.rpc.call(
        \\    "0x6B175474E89094C44Da98b954EedeAC495271d0F",
        \\    "balanceOf(address)",
        \\    ["0x1111111111111111111111111111111111111111"]
        \\  );
        \\});
    , "rpc_cache_event.js");

    const fields = [_]db.DecodedField{.{ .name = "amount", .value = "100" }};
    const ok = engine.handleEvent("Vault", "Deposit", &fields, 42000, 1700000000, token_upper, "0xtx1", 0);
    try std.testing.expect(ok);
    try std.testing.expectEqual(@as(?u64, null), engine.current_event_block);

    try engine.evalScript(
        \\if (from_event !== "999000000") throw new Error("from_event=" + from_event);
    , "rpc_cache_check.js");

    // 零 RPC 请求
    try std.testing.expectEqual(@as(u64, 0), rpc_client.total_requests.load(.monotonic));
}

test "js engine dispatchBlock 触发 block handler 并自动绑定历史区块" {
    const alloc = std.testing.allocator;
    const db_cfg = db.DatabaseConfig{
        .db_type = "sqlite",
        .db_name = ":memory:",
        .wal_mode = true,
        .busy_timeout_ms = 5000,
        .max_connections = 10,
    };
    var db_client = try db.Client.init(alloc, &db_cfg);
    defer db_client.deinit();
    try db_client.migrate();

    var rpc_cfg = eth_rpc.RpcConfig{
        .url = "",
        .retry_count = 0,
        .retry_delay_ms = 0,
        .request_timeout_ms = 0,
        .max_concurrent = 1,
    };
    var rpc_client = eth_rpc.Client.init(alloc, undefined, &rpc_cfg);
    defer rpc_client.deinit();

    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();
    engine.setDb(&db_client);
    engine.setRpc(&rpc_client);

    // 预填充 latestAnswer() 在块 55500 的缓存（含链名 ethereum 隔离），并同时写入 bsc 链的不同值验证不会串缓存
    const oracle_addr = "0x5f4ec3df9cbd43714fe2740f5e3616155c5b8419";
    const price_data = try abi.encodeFunctionCall(alloc, "latestAnswer()", &.{});
    defer alloc.free(price_data);
    const cache_key = try std.fmt.allocPrint(alloc, "ethereum:{s}:{s}:int256:55500", .{ oracle_addr, price_data });
    defer alloc.free(cache_key);
    try db_client.setCachedCall(cache_key, "250000000000", 55500);
    const bsc_key = try std.fmt.allocPrint(alloc, "bsc:{s}:{s}:int256:55500", .{ oracle_addr, price_data });
    defer alloc.free(bsc_key);
    try db_client.setCachedCall(bsc_key, "999000000000", 55500);

    try engine.evalScript(
        \\var got = null;
        \\ponder.on("MyInterval:block", function(event) {
        \\  var price = ponder.rpc.call(
        \\    "0x5f4eC3Df9cbd43714FE2740f5E3616155c5b8419",
        \\    "latestAnswer()",
        \\    [],
        \\    { returnType: "int256" }
        \\  );
        \\  got = {
        \\    number: event.block.number,
        \\    timestamp: event.block.timestamp,
        \\    hash: event.block.hash,
        \\    chain: event.chain,
        \\    price: price
        \\  };
        \\});
    , "block_handler.js");

    // 未注册名称应静默无操作
    try engine.dispatchBlock("OtherInterval", 1, 1700000000, "0x00", "ethereum");

    // 触发已注册的 MyInterval:block
    try engine.dispatchBlock("MyInterval", 55500, 1700055500, "0xdeadbeef", "ethereum");

    // 执行后上下文应被恢复
    try std.testing.expectEqual(@as(?u64, null), engine.current_event_block);
    try std.testing.expectEqualStrings("", engine.current_event_chain);
    try std.testing.expectEqual(@as(u64, 0), rpc_client.total_requests.load(.monotonic));

    try engine.evalScript(
        \\if (!got) throw new Error("block handler not called");
        \\if (got.number !== 55500) throw new Error("number=" + got.number);
        \\if (got.timestamp !== 1700055500) throw new Error("timestamp=" + got.timestamp);
        \\if (got.hash !== "0xdeadbeef") throw new Error("hash=" + got.hash);
        \\if (got.chain !== "ethereum") throw new Error("chain=" + got.chain);
        \\if (got.price !== "250000000000") throw new Error("price=" + got.price);
    , "block_check.js");
}

test "js engine evalScript 对非 NUL 结尾切片安全补零不越界" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    // 构造紧邻非法 '}' 字节的非 NUL 切片，验证 evalScript 不会越界读取到尾随 '}'
    const raw = "var ok_non_nul = 1 + 2;}";
    const slice = raw[0 .. raw.len - 1];
    try engine.evalScript(slice, "non_nul.js");
    try engine.evalScript("if (ok_non_nul !== 3) throw new Error('bad value');", "non_nul_check.js");
}

test "js engine 拦截 CRLF 响应头、非法状态码与非法 eth_call 地址" {
    const alloc = std.testing.allocator;
    var engine = try JsEngine.init(alloc, undefined);
    defer engine.deinit();

    try engine.evalScript(
        \\ponder.http.get("/sec", (c) => {
        \\  c.status(50);
        \\  c.header("X-Evil", "ok\r\nSet-Cookie: pwn=1");
        \\  c.header("Bad:Name", "val");
        \\  c.header("X-Good", "safe");
        \\  return c.text("done");
        \\});
    , "sec_headers.js");

    var resp = engine.handleHttpRequest(.get, "/sec", "", "").?;
    defer alloc.free(resp.body);
    defer {
        for (resp.headers.items) |h| alloc.free(h);
        resp.headers.deinit(alloc);
    }
    try std.testing.expectEqual(@as(u16, 200), resp.status);
    try std.testing.expectEqual(@as(usize, 2), resp.headers.items.len);
    try std.testing.expectEqualStrings("X-Good", resp.headers.items[0]);
    try std.testing.expectEqualStrings("safe", resp.headers.items[1]);

    // ponder.rpc.call 拒绝含引号的非标准地址
    const rpc_res = engine.evalScript(
        \\ponder.rpc.call("0x0000000000000000000000000000000000000001\",\"from\":\"0x00", "name()", [], { returnType: "string" });
    , "sec_rpc.js");
    try std.testing.expectError(error.JsEvalException, rpc_res);
}
