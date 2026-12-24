const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const config = @import("config.zig");
const log = @import("log.zig");
const eth_rpc = @import("eth_rpc.zig");
const db = @import("db.zig");
const indexer = @import("indexer.zig");
const http_server = @import("http_server.zig");
const graphql = @import("graphql.zig");
const factory = @import("factory.zig");
const cache = @import("cache.zig");
const etherscan = @import("etherscan.zig");
const abi = @import("abi.zig");
const script_engine = @import("script_engine.zig");
const js_engine = @import("js_engine.zig");
const eb = @import("event_bus.zig");
const webhook = @import("webhook.zig");
const chain_clients = @import("chain_clients.zig");
const user_schema = @import("user_schema.zig");
const block_interval = @import("block_interval.zig");
const utils = @import("utils.zig");

var g_running = std.atomic.Value(bool).init(true);

const posix = std.posix;

fn signalHandler(sig: posix.SIG) callconv(.c) void {
    _ = sig;
    g_running.store(false, .monotonic);
}

fn setupSignals() void {
    var sa: posix.Sigaction = .{
        .handler = .{ .handler = signalHandler },
        .mask = posix.sigemptyset(),
        .flags = posix.SA.RESTART,
    };
    posix.sigaction(posix.SIG.INT, &sa, null);
    posix.sigaction(posix.SIG.TERM, &sa, null);
}

/// 模板索引器的分发表：模板个数是个位数，线性查找足够（不上哈希表）。
/// 装配在 `Indexer.start()` 之前一次完成，此后只读；工厂线程读取安全
/// （写入与线程启动之间有 happens-before）。只持 `*indexer.Indexer` 指针，
/// Indexer 的内部不暴露给 factory.zig。
const TemplateRegistry = struct {
    names: std.ArrayList([]const u8) = .empty,
    indexers: std.ArrayList(*indexer.Indexer) = .empty,

    fn deinit(self: *TemplateRegistry, alloc: std.mem.Allocator) void {
        self.names.deinit(alloc);
        self.indexers.deinit(alloc);
    }

    fn register(self: *TemplateRegistry, alloc: std.mem.Allocator, name: []const u8, idx: *indexer.Indexer) !void {
        try self.names.append(alloc, name);
        errdefer _ = self.names.pop();
        try self.indexers.append(alloc, idx);
    }

    fn find(self: *TemplateRegistry, name: []const u8) ?*indexer.Indexer {
        for (self.names.items, self.indexers.items) |n, idx| {
            if (std.mem.eql(u8, n, name)) return idx;
        }
        return null;
    }

    /// 工厂发现的 clone 地址 → 对应模板索引器的动态地址集合。
    fn onDiscovery(ctx: *anyopaque, template_name: []const u8, address: []const u8, from_block: u64) bool {
        const self: *TemplateRegistry = @ptrCast(@alignCast(ctx));
        const idx = self.find(template_name) orelse {
            log.err("模板分发表: 未找到模板 {s}（工厂发现 clone {s}），已忽略", .{ template_name, address });
            return false;
        };
        return idx.discoverAddress(address, from_block);
    }
};

/// 把工厂条目关联到匹配的索引器。发现源有两种：
///  · `address` —— 匹配具体合约地址（老语义）
///  · `from_template` —— 匹配模板索引器（其合成配置的 `name` 即模板名），
///    于是「被发现的 clone 自己发出的事件」也能作为发现源（如 pair）。
/// 一个索引器可以同时是多个工厂条目的发现源，故用 append 累积、且不 break。
/// 抽成独立函数是为了能在单测里直接验证匹配规则与多条目累积。
fn associateFactorySources(
    alloc: std.mem.Allocator,
    factories: []const config.FactoryConfig,
    indexers: []indexer.Indexer,
    factory_manager: *factory.FactoryManager,
) !void {
    for (factories, 0..) |fc, fi| {
        for (indexers) |*idx| {
            const is_source = if (fc.from_template.len > 0)
                std.mem.eql(u8, fc.from_template, idx.contract.name)
            else
                std.mem.eql(u8, fc.address, idx.contract.address);
            if (!is_source) continue;
            idx.factory_ctx = factory_manager;
            idx.factory_callback = factory.FactoryManager.onFactoryEventCallback;
            idx.setReorgHook(factory_manager, factory.FactoryManager.onReorgCallback);
            try idx.factory_idxs.append(alloc, fi);
            log.info("工厂 {s}: 已关联到索引器 {s}", .{ fc.name, idx.contract.name });
        }
    }
}

/// 启动顺序硬约束（携转约束 1）：必须先 `setTemplateMode(true)` 再
/// `loadTemplateAddresses()`——后者在非模板模式下返回 `error.NotTemplateMode`，
/// 顺序写反会让启动期 fail-fast 静默失效。读库错误（含 RocksDB 的
/// `UnsupportedOperation`）必须上抛，不能吞掉。
/// `max_addresses_per_request` 也在这里落到索引器上（模板配置 → 运行期默认值 200）。
fn enableTemplateRuntime(idx: *indexer.Indexer, template_name: []const u8, max_addresses_per_request: ?u32) !void {
    idx.setTemplateMode(true);
    idx.setMaxAddressesPerRequest(max_addresses_per_request);
    idx.loadTemplateAddresses() catch |e| {
        log.err("模板 {s}: 启动期恢复 clone 地址失败: {any}", .{ template_name, e });
        return e;
    };
}

/// RocksDB 后端没有 template_addresses（Task 4：四个 CRUD 一律 UnsupportedOperation），
/// 配了 [[templates]] 时必须在启动期失败，而不是等到发现第一个 clone（携转约束 2）。
/// 该检查进不了 `config.validate()`——那里拿不到后端类型。
///
/// 两处调用，职责不同：`main` 里的一次在打开数据库**之前**给出清晰报错；
/// `validateThenStartIndexers` 里的一次是**顺序保证**（让"校验 → 启动"的顺序由结构固定，
/// 并被测试判别），不是冗余。
fn checkTemplateBackendSupport(cfg: *const config.Config) !void {
    if (cfg.templates.len == 0) return;
    if (std.mem.eql(u8, cfg.database.db_type, "rocksdb")) {
        log.err("配置错误: database.type = \"rocksdb\" 不支持 [[templates]]（template_addresses 仅 SQLite/PostgreSQL 可用）", .{});
        return error.UnsupportedOperation;
    }
}

fn checkLogCacheBackend(cfg: *const config.Config) !void {
    if (!cfg.database.log_cache) return;
    if (std.mem.eql(u8, cfg.database.db_type, "rocksdb")) {
        log.err("配置错误: database.log_cache 不支持 rocksdb（原始日志缓存仅 SQLite/PostgreSQL）", .{});
        return error.UnsupportedOperation;
    }
}

/// 启动序列：**先**做启动期校验，**再**启动索引器（携转约束 2 的唯一落点）。
/// main 里没有任何其它 `Indexer.start()` 路径，所以"RocksDB + [[templates]] 必须在
/// 第一个 start() 之前失败"由结构保证，而不是靠某一行代码的位置。
/// `start_one` 是可注入的启动动作（生产传 `Indexer.start`），测试注入假实现记录调用序列，
/// 从而能判别"校验是否真的早于第一个 start"。
fn validateThenStartIndexers(
    cfg: *const config.Config,
    ctx: *anyopaque,
    start_one: *const fn (ctx: *anyopaque, index: usize) anyerror!void,
    indexer_count: usize,
) !void {
    try checkTemplateBackendSupport(cfg);
    try checkLogCacheBackend(cfg);
    var i: usize = 0;
    while (i < indexer_count) : (i += 1) try start_one(ctx, i);
}

pub const exit_fatal: u8 = 1;
pub const exit_tempfail: u8 = 75;

/// 按错误性质区分进程退出码（Ponder v0.12 惯例）：
/// - 75 (`EX_TEMPFAIL`)：瞬时/可重试错误（RPC、网络、超时、熔断、数据库忙/连接错误），
///   便于进程守护或容器编排器自动退避重启；
/// - 1：致命/配置/逻辑错误（配置非法、文件缺失、不支持的后端、OOM 等）。
pub fn exitCodeForError(err: anyerror) u8 {
    return switch (err) {
        error.CircuitBreakerOpen,
        error.CircuitOpen,
        error.RpcBusy,
        error.RpcError,
        error.RpcLimitExceeded,
        error.HttpError,
        error.ConnectionRefused,
        error.ConnectionTimedOut,
        error.ConnectionResetByPeer,
        error.NetworkUnreachable,
        error.HostUnreachable,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.EndOfStream,
        error.BrokenPipe,
        error.Timeout,
        error.WouldBlock,
        error.ReadFailed,
        error.WriteFailed,
        error.ExecFailed,
        error.OpenFailed,
        error.DatabaseOpenFailed,
        error.ConnectionFailed,
        error.Busy,
        => exit_tempfail,
        else => exit_fatal,
    };
}

/// 子命令把失败细节写进日志后，统一由这里负责把退出码置为非 0，并且**不**让 main
/// 返回 error —— 这类失败（配置写错、目录建不了）属于用户/环境问题，不需要 Zig 的
/// 错误返回栈。走 catch 也意味着子命令自身的 defer 已正常展开（日志在退出前 flush）。
fn exitOnFailure(result: anyerror!void) void {
    result catch |err| {
        std.process.exit(exitCodeForError(err));
    };
}

pub fn main(init: std.process.Init) !void {
    const alloc = init.gpa;
    setupSignals();

    const args = try init.minimal.args.toSlice(alloc);
    defer alloc.free(args);
    var config_path: []const u8 = "./config.toml";
    var dev_mode = false;

    var arg_idx: usize = 1;
    while (arg_idx < args.len) : (arg_idx += 1) {
        const arg = args[arg_idx];
        if (std.mem.eql(u8, arg, "dev")) {
            dev_mode = true;
            continue;
        }
        if (std.mem.eql(u8, arg, "version") or std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--version")) {
            // 特性列表按构建实测：可选后端被 -Drocksdb=false / -Dpostgres=false 关掉后
            // 二进制里根本没有它们，banner 不该再宣称支持。
            const storage = comptime if (build_options.rocksdb and build_options.postgres)
                "SQLite, RocksDB, PostgreSQL"
            else if (build_options.rocksdb)
                "SQLite, RocksDB"
            else if (build_options.postgres)
                "SQLite, PostgreSQL"
            else
                "SQLite";
            const ver_msg = try std.fmt.allocPrint(alloc,
                \\zponder v{s} (commit: {s})
                \\Built with Zig {s}
                \\Features: QuickJS, {s}, GraphQL, Webhook Queue, SSE Streaming, WSS Subscribe
                \\
            , .{ build_options.version, build_options.git_commit, builtin.zig_version_string, storage });
            defer alloc.free(ver_msg);
            std.Io.File.stdout().writeStreamingAll(init.io, ver_msg) catch {};
            return;
        }
        if (std.mem.eql(u8, arg, "add-script") or std.mem.eql(u8, arg, "new-script")) {
            var script_name: []const u8 = "my_handler";
            var is_json = false;
            if (arg_idx + 1 < args.len and !std.mem.startsWith(u8, args[arg_idx + 1], "-")) {
                script_name = args[arg_idx + 1];
                arg_idx += 1;
            }
            if (arg_idx + 1 < args.len and std.mem.eql(u8, args[arg_idx + 1], "--json")) {
                is_json = true;
            }
            exitOnFailure(cmdAddScript(alloc, init.io, script_name, is_json));
            return;
        }
        if (std.mem.eql(u8, arg, "init")) {
            try cmdInit(alloc, init.io);
            return;
        }
        if (std.mem.eql(u8, arg, "check")) {
            if (arg_idx + 1 < args.len and (std.mem.eql(u8, args[arg_idx + 1], "-c") or std.mem.eql(u8, args[arg_idx + 1], "--config"))) {
                if (arg_idx + 2 < args.len) config_path = args[arg_idx + 2];
            }
            exitOnFailure(cmdCheck(alloc, init.io, config_path));
            return;
        }
        if (std.mem.eql(u8, arg, "serve")) {
            if (arg_idx + 1 < args.len and (std.mem.eql(u8, args[arg_idx + 1], "-c") or std.mem.eql(u8, args[arg_idx + 1], "--config"))) {
                if (arg_idx + 2 < args.len) config_path = args[arg_idx + 2];
            }
            exitOnFailure(cmdServe(alloc, init.io, config_path));
            return;
        }
        if (std.mem.eql(u8, arg, "install")) {
            exitOnFailure(cmdInstall(alloc, init.io));
            return;
        }
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "help")) {
            const help =
                \\zponder — 高性能 Zig 以太坊事件索引器
                \\
                \\用法:
                \\  zponder <子命令> [选项]
                \\
                \\子命令:
                \\  start                        启动索引器服务 (默认)
                \\  serve                        仅启动只读 HTTP/GraphQL API 服务 (不运行索引器)
                \\  add-script <名称> [--json]    生成业务脚本模版 (存入 ./handlers/)
                \\  check                        校验配置文件、RPC 连接与数据库 Migration
                \\  dev                          开发调试模式运行 (输出 Debug 日志与 Handler 扫描)
                \\  init                         交互式配置生成向导
                \\  install                      将 zponder 二进制安装至系统 PATH
                \\  version, -v, --version       显示版本与 Git 提交信息
                \\  help, -h, --help             显示帮助信息
                \\
                \\选项:
                \\  -c, --config <路径>          配置文件路径 (默认: ./config.toml)
                \\
            ;
            std.Io.File.stdout().writeStreamingAll(init.io, help) catch {};
            return;
        }
        if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            if (arg_idx + 1 < args.len) {
                config_path = args[arg_idx + 1];
                arg_idx += 1;
            }
        }
    }

    // 1. 加载配置
    var cfg = try config.load(alloc, init.io, config_path);
    defer cfg.deinit(alloc);

    // 2. 初始化日志（dev 模式强制 debug 级别）
    try log.init(alloc, init.io, if (dev_mode) "debug" else cfg.global.log_level, if (cfg.global.log_file.len > 0) cfg.global.log_file else null);
    defer log.deinit(alloc, init.io);

    log.info("🚀 启动 zponder v{s} ({s})", .{ build_options.version, build_options.git_commit });
    const safe_rpc_url = utils.redactUrl(alloc, cfg.rpc.url) catch null;
    defer if (safe_rpc_url) |u| alloc.free(u);
    log.info("RPC: {s}, 数据库: {s}", .{ safe_rpc_url orelse "***", cfg.database.db_type });

    // 启动期 fail-fast：RocksDB 没有 template_addresses（携转约束 2）
    try checkTemplateBackendSupport(&cfg);
    try checkLogCacheBackend(&cfg);

    // 3. ABI 存在性检查（缺失即失败，见 ensureAbiFiles）+ 自动获取 ABI + 自动发现事件
    try ensureAbiFiles(init.io, &cfg);
    var resolved = try resolveEvents(alloc, init.io, &cfg);
    defer resolved.deinit();

    // 4. 初始化查询缓存
    var query_cache = cache.Cache.init(alloc, 1000, 64 * 1024 * 1024);
    defer query_cache.deinit();
    log.info("查询缓存已初始化", .{});

    // 5. 初始化数据库
    var database = try db.Client.init(alloc, &cfg.database);
    defer database.deinit();
    database.setCache(&query_cache);
    try database.migrate();
    log.info("数据库初始化完成", .{});

    var user_tables: []user_schema.Table = &.{};
    defer if (user_tables.len > 0) user_schema.deinitTables(alloc, user_tables);
    if (cfg.global.schema_path.len > 0) {
        const schema_src = std.Io.Dir.cwd().readFileAlloc(init.io, cfg.global.schema_path, alloc, .limited(1024 * 1024)) catch |e| {
            log.err("用户表定义读取失败 {s}: {any}", .{ cfg.global.schema_path, e });
            return e;
        };
        defer alloc.free(schema_src);
        user_tables = user_schema.apply(alloc, &database, schema_src) catch |e| {
            log.err("用户表创建失败 {s}: {any}", .{ cfg.global.schema_path, e });
            return e;
        };
        log.info("用户表已创建: {d} 张（{s}）", .{ user_tables.len, cfg.global.schema_path });
    }

    // 6. 每条链一个 RPC 客户端。与 [rpc] 端点相同的链沿用故障转移列表。
    var rpc_pool = try chain_clients.Pool.init(alloc, init.io, &cfg);
    defer rpc_pool.deinit();
    for (cfg.chains, rpc_pool.clients) |ch, *client| {
        log.info("链 {s}: {s}", .{ ch.name, client.config.url });
        const latest_block = blk: {
            var retry_count: u3 = 0;
            while (true) {
                const block_number = client.getBlockNumber() catch |e| {
                    if (retry_count == 4) {
                        log.err("链 {s} RPC 连接测试在 4 次重试后仍失败: {any}，启动中止", .{ ch.name, e });
                        return e;
                    }
                    const delay_seconds = @as(u64, 1) << @intCast(retry_count);
                    retry_count += 1;
                    log.warn("链 {s} RPC 连接测试失败: {any}，{d} 秒后进行第 {d}/4 次重试", .{ ch.name, e, delay_seconds, retry_count });
                    try std.Io.sleep(init.io, .fromSeconds(@as(i64, @intCast(delay_seconds))), .awake);
                    continue;
                };
                break :blk block_number;
            }
        };
        if (latest_block > 0) log.info("链 {s} 连接成功，最新区块: {d}", .{ ch.name, latest_block });
    }

    // 7. 初始化索引器
    // 模板的合成 ContractConfig 必须比索引器活得久（Indexer 只存指针），故在 indexers
    // 之前声明：defer 先注册后执行 → 先停/释索引器，再释放模板配置（顺序颠倒会 UAF）。
    // 自动获取的缓存路径由独立列表持有；其余字段仍借用 cfg，不能逐个 deinit 合成配置。
    var template_abi_paths: std.ArrayList([]const u8) = .empty;
    defer {
        for (template_abi_paths.items) |path| alloc.free(path);
        template_abi_paths.deinit(alloc);
    }
    var template_contracts: std.ArrayList(config.ContractConfig) = .empty;
    defer template_contracts.deinit(alloc);

    var indexers: std.ArrayList(indexer.Indexer) = .empty;
    // 注意：索引器的 deinit（stop + join 线程）**必须**晚于 script_eng/js_eng/event_bus
    // 的 deinit 注册 —— defer 是 LIFO，晚注册的先执行。否则线程会在引擎已被释放后
    // 继续回调（processEvent 读已释放的 rules → 0xaa 段错误）。故这里先只声明，
    // 真正的清理 defer 放在引擎/总线声明之后注册。
    var indexer_ptrs: std.ArrayList(*indexer.Indexer) = .empty;
    defer indexer_ptrs.deinit(alloc);

    for (cfg.contracts, 0..) |_, i| {
        const contract_chain = resolved.contracts[i].chain;
        const idx = try indexer.Indexer.init(
            alloc,
            init.io,
            try rpc_pool.client(cfg.chains, contract_chain),
            &database,
            &resolved.contracts[i],
            cfg.global.snapshot_interval,
            cfg.global.track_blocks,
            try chain_clients.resolvedName(cfg.chains, contract_chain),
            null,
            null,
        );
        try indexers.append(alloc, idx);
        log.info("索引器: {s} ({s}) 起始={d} 事件={d}", .{
            resolved.contracts[i].name,
            resolved.contracts[i].address,
            resolved.contracts[i].from_block,
            resolved.contracts[i].events.len,
        });
    }

    // 模板索引器（Task 8 装配）：每个模板一个 Indexer，承载动态发现的 clone 地址集合。
    var template_registry = TemplateRegistry{};
    defer template_registry.deinit(alloc);
    if (cfg.templates.len > 0) {
        // 先把所有模板配置装进 template_contracts（此后不再 append，元素地址才稳定），
        // 再逐个建索引器——索引器只存 `*const ContractConfig`，指向数组元素。
        for (cfg.templates) |t| {
            const selection = selectTemplateAbi(t.abi_path, t.abi_address, cfg.global.etherscan_api_key) catch |e| {
                log.err("模板 {s} ABI 配置无效: {any}", .{ t.name, e });
                return e;
            };
            const abi_path = switch (selection) {
                .existing_path => |path| path,
                .fetch_address => |address| fetch: {
                    // EIP-1167 clone 通常可由代表地址取得实现 ABI；若浏览器返回代理空 ABI，
                    // abi_address 应改填实现合约地址。
                    const chain = etherscan.Chain.fromString(cfg.global.chain) orelse .ethereum;
                    const abi_json = etherscan.fetchAbi(alloc, init.io, chain, cfg.global.etherscan_api_key, address) catch |e| {
                        log.err("获取模板 {s} 的代表地址 {s} ABI 失败: {any}", .{ t.name, address, e });
                        return e;
                    };
                    defer alloc.free(abi_json);
                    const cached_path = etherscan.cacheAbi(alloc, init.io, t.name, abi_json) catch |e| {
                        log.err("缓存模板 {s} ABI 失败: {any}", .{ t.name, e });
                        return e;
                    };
                    template_abi_paths.append(alloc, cached_path) catch |e| {
                        alloc.free(cached_path);
                        return e;
                    };
                    log.info("模板 {s}: ABI 已获取 → {s}", .{ t.name, cached_path });
                    break :fetch cached_path;
                },
            };
            try template_contracts.append(alloc, .{
                .name = t.name,
                .address = "",
                .abi_path = abi_path,
                .events = t.events,
                .from_block = t.from_block,
                .end_block = t.end_block,
                .start_block = null,
                .poll_interval_ms = t.poll_interval_ms,
                .max_reorg_depth = null,
                .block_batch_size = t.block_batch_size,
                .filters = t.filters,
            });
        }
        const template_base = indexers.items.len;
        for (template_contracts.items, cfg.templates) |*tc, t| {
            var idx = try indexer.Indexer.init(
                alloc,
                init.io,
                try rpc_pool.client(cfg.chains, ""),
                &database,
                tc,
                cfg.global.snapshot_interval,
                cfg.global.track_blocks,
                try chain_clients.resolvedName(cfg.chains, ""),
                null,
                null,
            );
            indexers.append(alloc, idx) catch |e| {
                // append 失败时这个 Indexer 尚未被 indexers 接管，需自行释放
                idx.deinit();
                return e;
            };
            const idx_ptr = &indexers.items[indexers.items.len - 1];
            // 硬约束：先 setTemplateMode(true) 再 loadTemplateAddresses()（携转约束 1）
            try enableTemplateRuntime(idx_ptr, t.name, t.max_addresses_per_request);
            log.info("模板索引器: {s} (abi={s}) 起始={d} 事件={d}", .{ t.name, tc.abi_path, t.from_block, t.events.len });
        }
        // 全部 append 完成后才取指针（ArrayList 增长会搬移元素）
        for (cfg.templates, 0..) |t, ti| {
            try template_registry.register(alloc, t.name, &indexers.items[template_base + ti]);
        }
    }

    for (indexers.items) |*idx| try indexer_ptrs.append(alloc, idx);

    // 工厂合约管理。
    // 这个 defer 比下面的索引器清理注册得早，退出时更晚执行：先 join 父索引器
    // （发现回调还在用工厂），再 join 子索引器。database / rpc 的 defer 更早，
    // 连接在子线程写下 stopped 断点之后才释放。
    var factory_manager: ?factory.FactoryManager = null;
    defer if (factory_manager) |*fm| fm.deinit();
    if (cfg.factories.len > 0) {
        factory_manager = try factory.FactoryManager.init(
            alloc,
            init.io,
            try rpc_pool.client(cfg.chains, ""),
            &database,
            cfg.factories,
            cfg.global.snapshot_interval,
            try chain_clients.resolvedName(cfg.chains, ""),
            cfg.global.track_blocks,
        );

        // 将工厂回调关联到匹配的索引器（发现源 = 具体合约地址 或 模板名）
        try associateFactorySources(alloc, cfg.factories, indexers.items, &factory_manager.?);

        // 模板分发表：工厂发现 → 对应模板索引器的 discoverAddress（老 factory 行为不变）
        if (cfg.templates.len > 0) {
            factory_manager.?.setTemplateHook(&template_registry, TemplateRegistry.onDiscovery);
            log.info("模板分发表: 已注册 {d} 个模板，工厂发现将喂入对应模板", .{cfg.templates.len});
        }
        if (factory_manager) |*fm| try fm.resumeChildren(cfg.contracts);
    }

    // 自动扫描与挂载 Handler 动态脚本
    var script_eng = script_engine.ScriptEngine.init(alloc, init.io);
    defer script_eng.deinit();

    var js_eng = try js_engine.JsEngine.init(alloc, init.io);
    defer js_eng.deinit();

    // 实时事件总线：indexer 解码事件 → SSE 订阅者
    var event_bus = eb.EventBus.init(alloc);
    defer event_bus.deinit();

    var webhook_mgr = try webhook.Manager.init(alloc, init.io, webhook.default_db_path);
    defer webhook_mgr.deinit();

    // 索引器清理：晚于引擎/总线注册 → LIFO 下**先** stop+join 全部索引器线程，
    // 之后才释放 script_eng/js_eng/event_bus。顺序颠倒会让仍在跑的回调读到已释放的
    // ScriptEngine.rules（0xaa 段错误），典型触发是 start() 之后的任何启动失败
    //（HTTP 端口被占用、host 非法导致 bind 报 InvalidAddress 等）走 unwind。
    defer {
        for (indexers.items) |*idx| idx.deinit();
        indexers.deinit(alloc);
    }
    // 启动失败 unwind 也要先停子索引器；这个 defer 后注册，故先于主索引器 join 执行。
    // 正常退出路径的 stopChildren 可重复调用，之后的 fm.deinit 仍负责 join 与释放。
    defer if (factory_manager) |*fm| fm.stopChildren();

    // ponder.db / ponder.rpc 必须在加载 handler 前注入：脚本顶层常以 ponder.db 建投影表
    js_eng.setDb(&database);
    js_eng.setRpcPool(&rpc_pool, cfg.chains);
    if (rpc_pool.clients.len > 0) js_eng.setRpc(&rpc_pool.clients[0]);
    script_eng.setWebhook(webhook_mgr);
    script_eng.loadDirectory("./handlers") catch {};
    script_eng.loadDirectory("./examples/handlers") catch {};
    js_eng.loadDirectory("./handlers") catch {};
    js_eng.loadDirectory("./examples/handlers") catch {};

    // [[blocks]] 区块间隔调度器：defer 晚于 js_eng/database/rpc_pool 注册，退出时先 stop+join。
    var block_runners: std.ArrayList(block_interval.Runner) = .empty;
    defer {
        for (block_runners.items) |*br| br.deinit();
        block_runners.deinit(alloc);
    }
    for (cfg.blocks) |*b| {
        const runner = try block_interval.Runner.init(
            alloc,
            try rpc_pool.client(cfg.chains, b.chain),
            &database,
            js_eng,
            b,
            try chain_clients.resolvedName(cfg.chains, b.chain),
        );
        try block_runners.append(alloc, runner);
    }

    const CombinedHook = struct {
        script_eng: *script_engine.ScriptEngine,
        js_eng: *js_engine.JsEngine,
        bus: *eb.EventBus,

        fn callback(
            ctx_ptr: ?*anyopaque,
            contract_name: []const u8,
            event_name: []const u8,
            fields: []const db.DecodedField,
            block_number: u64,
            block_timestamp: u64,
            contract_address: []const u8,
            tx_hash: []const u8,
            log_index: u64,
        ) bool {
            if (ctx_ptr) |ptr| {
                const self_ptr: *@This() = @ptrCast(@alignCast(ptr));
                self_ptr.script_eng.processEvent(contract_name, event_name, fields, block_number);
                const ok = self_ptr.js_eng.handleEvent(contract_name, event_name, fields, block_number, block_timestamp, contract_address, tx_hash, log_index);
                if (ok) self_ptr.bus.publish(contract_name, event_name, contract_address, fields, block_number, block_timestamp, tx_hash, log_index);
                return ok;
            }
            return true;
        }
    };
    var combined_hook: CombinedHook = .{
        .script_eng = &script_eng,
        .js_eng = js_eng,
        .bus = &event_bus,
    };
    for (indexers.items) |*idx| {
        idx.setEventCallback(&combined_hook, CombinedHook.callback);
        // 有 JS handler 时才为事件解析链上时间戳（避免无谓 RPC）
        if (js_eng.handlerCount() > 0) idx.setEventTimestampsEnabled(true);
    }

    // 8. 启动（唯一入口：校验必先于任何 start()，携转约束 2）
    const IndexerStarter = struct {
        indexers: []indexer.Indexer,

        fn startOne(ctx: *anyopaque, index: usize) anyerror!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.indexers[index].start();
        }
    };
    var starter = IndexerStarter{ .indexers = indexers.items };
    try validateThenStartIndexers(&cfg, &starter, IndexerStarter.startOne, indexers.items.len);
    for (block_runners.items) |*br| try br.start();

    var server = http_server.Server.init(alloc, init.io, &cfg.http, &database, &query_cache, indexer_ptrs.items, cfg.queries, cfg.dashboards, &event_bus, js_eng);
    server.setUserTables(user_tables);
    defer server.deinit();
    server.start() catch |e| {
        // 端口占用 / host 非法在这里只留一行 Zig 的错误返回栈（error: AddressInUse），
        // 看不出是哪个地址、更看不出"是不是配置写错了"，补一条能直接照做的说明。
        log.err("✗ HTTP 服务启动失败 {s}:{d}: {any}（检查端口是否已被占用、host 是否为合法 IP 或域名）", .{ cfg.http.host, cfg.http.port, e });
        return e;
    };

    // GraphQL server (optional)。这个 defer 比 database.deinit 晚注册，退出时先
    // join：listen 还在用数据库。zgraphql 的 accept 要靠 shutdown + 一次连接才会返回。
    var graphql_shutdown = std.atomic.Value(bool).init(false);
    var graphql_service: ?graphql.Service = null;
    defer if (graphql_service) |*svc| svc.stop(init.io);
    if (cfg.graphql.enabled) {
        const gql_ctx = graphql.Context{
            .database = &database,
            .indexers = indexer_ptrs.items,
            .chain = cfg.global.chain,
            .shutdown_flag = &graphql_shutdown,
            .rpc = try rpc_pool.client(cfg.chains, ""),
            .cors_origins = cfg.http.cors_origins,
        };
        graphql_service = graphql.start(alloc, &cfg.graphql, gql_ctx, cfg.http.api_token) catch null;
        if (graphql_service) |*svc| {
            var wait: u32 = 0;
            while (wait < 50 and !svc.poke(init.io)) : (wait += 1) {
                std.Io.sleep(init.io, .fromMilliseconds(20), .awake) catch {};
            }
            // listen 会换成自己的 SIGTERM 处理。接上之后装回，主循环才看得到终止信号。
            setupSignals();
        } else {
            log.warn("GraphQL 服务启动失败", .{});
        }
    }

    log.info("所有模块已启动，索引器运行中...", .{});

    while (g_running.load(.monotonic)) {
        std.Io.sleep(init.io, std.Io.Duration.fromSeconds(1), .real) catch {};

        // GraphQL server 收到 SIGINT 后自行退出，设置此标志触发主循环退出
        if (graphql_shutdown.load(.acquire)) {
            log.info("GraphQL 服务已退出，开始优雅关闭...", .{});
            break;
        }
    }

    log.info("收到终止信号，开始优雅退出...", .{});
    server.stop();
    if (factory_manager) |*fm| {
        log.info("停止所有工厂子索引器...", .{});
        fm.stopChildren();
        log.info("工厂子索引器已停止", .{});
    }
    for (indexers.items) |*idx| idx.stop();
    for (block_runners.items) |*br| br.stop();
    log.info("优雅退出完成", .{});
}

// ============================================================================
// serve — 只读 HTTP/GraphQL API 服务（不启动索引器/工厂/区块调度）
// ============================================================================

fn cmdServe(alloc: std.mem.Allocator, io: std.Io, config_path: []const u8) !void {
    var cfg = config.load(alloc, io, config_path) catch |e| {
        const msg = std.fmt.allocPrint(alloc, "✗ 加载配置文件 [{s}] 失败: {any}\n", .{ config_path, e }) catch null;
        if (msg) |m| {
            defer alloc.free(m);
            std.Io.File.stderr().writeStreamingAll(io, m) catch {};
        }
        return e;
    };
    defer cfg.deinit(alloc);

    try log.init(alloc, io, cfg.global.log_level, if (cfg.global.log_file.len > 0) cfg.global.log_file else null);
    defer log.deinit(alloc, io);

    log.info("🚀 启动 zponder serve v{s} ({s})（只读 API 模式）", .{ build_options.version, build_options.git_commit });
    log.info("数据库: {s}, HTTP: {s}:{d}", .{ cfg.database.db_type, cfg.http.host, cfg.http.port });

    var query_cache = cache.Cache.init(alloc, 1000, 64 * 1024 * 1024);
    defer query_cache.deinit();

    var database = db.Client.init(alloc, &cfg.database) catch |e| {
        log.err("✗ 数据库初始化失败: {any}", .{e});
        return e;
    };
    defer database.deinit();
    database.setCache(&query_cache);
    database.migrate() catch |e| {
        log.err("✗ 数据库结构检查失败: {any}", .{e});
        return e;
    };

    var user_tables: []user_schema.Table = &.{};
    defer if (user_tables.len > 0) user_schema.deinitTables(alloc, user_tables);
    if (cfg.global.schema_path.len > 0) {
        const schema_src = std.Io.Dir.cwd().readFileAlloc(io, cfg.global.schema_path, alloc, .limited(1024 * 1024)) catch |e| {
            log.err("用户表定义读取失败 {s}: {any}", .{ cfg.global.schema_path, e });
            return e;
        };
        defer alloc.free(schema_src);
        user_tables = user_schema.apply(alloc, &database, schema_src) catch |e| {
            log.err("用户表创建失败 {s}: {any}", .{ cfg.global.schema_path, e });
            return e;
        };
        log.info("用户表已加载: {d} 张（{s}）", .{ user_tables.len, cfg.global.schema_path });
    }

    var rpc_pool = try chain_clients.Pool.init(alloc, io, &cfg);
    defer rpc_pool.deinit();

    var js_eng = try js_engine.JsEngine.init(alloc, io);
    defer js_eng.deinit();
    js_eng.setDb(&database);
    js_eng.setRpcPool(&rpc_pool, cfg.chains);
    if (rpc_pool.clients.len > 0) js_eng.setRpc(&rpc_pool.clients[0]);
    js_eng.loadDirectory("./handlers") catch {};
    js_eng.loadDirectory("./examples/handlers") catch {};

    var event_bus = eb.EventBus.init(alloc);
    defer event_bus.deinit();

    const empty_indexers: []*indexer.Indexer = &.{};
    var server = http_server.Server.init(alloc, io, &cfg.http, &database, &query_cache, empty_indexers, cfg.queries, cfg.dashboards, &event_bus, js_eng);
    server.setUserTables(user_tables);
    server.setConfiguredSchemas(cfg.contracts, cfg.templates);
    defer server.deinit();
    server.start() catch |e| {
        log.err("✗ HTTP 服务启动失败 {s}:{d}: {any}（检查端口是否已被占用、host 是否为合法 IP 或域名）", .{ cfg.http.host, cfg.http.port, e });
        return e;
    };

    var graphql_shutdown = std.atomic.Value(bool).init(false);
    var graphql_service: ?graphql.Service = null;
    defer if (graphql_service) |*svc| svc.stop(io);
    if (cfg.graphql.enabled) {
        const gql_ctx = graphql.Context{
            .database = &database,
            .indexers = empty_indexers,
            .chain = cfg.global.chain,
            .shutdown_flag = &graphql_shutdown,
            .rpc = try rpc_pool.client(cfg.chains, ""),
            .cors_origins = cfg.http.cors_origins,
        };
        graphql_service = graphql.start(alloc, &cfg.graphql, gql_ctx, cfg.http.api_token) catch null;
        if (graphql_service) |*svc| {
            var wait: u32 = 0;
            while (wait < 50 and !svc.poke(io)) : (wait += 1) {
                std.Io.sleep(io, .fromMilliseconds(20), .awake) catch {};
            }
            setupSignals();
        } else {
            log.warn("GraphQL 服务启动失败", .{});
        }
    }

    log.info("zponder serve 已就绪（只读 API 模式）...", .{});

    while (g_running.load(.monotonic)) {
        std.Io.sleep(io, std.Io.Duration.fromSeconds(1), .real) catch {};
        if (graphql_shutdown.load(.acquire)) {
            log.info("GraphQL 服务已退出，开始优雅关闭...", .{});
            break;
        }
    }

    log.info("收到终止信号，正在停止只读 API 服务...", .{});
    server.stop();
    log.info("zponder serve 已停止", .{});
}

// ============================================================================
// check — 校验配置与环境
// ============================================================================

/// 与 HTTP 自定义查询一致，把 `$参数名` 转成后端的位置占位符。
fn translateConfiguredQuerySql(alloc: std.mem.Allocator, query: *const config.QueryConfig, backend_type: db.BackendType) ![]u8 {
    var translated: std.ArrayList(u8) = .empty;
    errdefer translated.deinit(alloc);

    var i: usize = 0;
    while (i < query.sql.len) {
        if (query.sql[i] == '$' and i + 1 < query.sql.len) {
            const rest_sql = query.sql[i + 1 ..];
            for (query.params, 0..) |param, param_idx| {
                if (param.name.len == 0 or !std.mem.startsWith(u8, rest_sql, param.name)) continue;
                const after = i + 1 + param.name.len;
                if (after < query.sql.len and (std.ascii.isAlphanumeric(query.sql[after]) or query.sql[after] == '_')) continue;
                if (backend_type == .postgresql) {
                    try translated.print(alloc, "${d}", .{param_idx + 1});
                } else {
                    try translated.append(alloc, '?');
                }
                i += 1 + param.name.len;
                break;
            } else {
                try translated.append(alloc, query.sql[i]);
                i += 1;
            }
        } else {
            try translated.append(alloc, query.sql[i]);
            i += 1;
        }
    }
    return translated.toOwnedSlice(alloc);
}

/// 只准备语句，不 step / execute，避免 check 读出真实数据或产生写入副作用。
fn validateConfiguredQueries(alloc: std.mem.Allocator, database: *db.Client, queries: []const config.QueryConfig) !void {
    const c = @import("c");
    for (queries) |*query| {
        if (database.backend_type == .rocksdb) return error.UnsupportedOperation;
        const sql = try translateConfiguredQuerySql(alloc, query, database.backend_type);
        defer alloc.free(sql);

        switch (database.backend_type) {
            .sqlite => {
                const connection = database.getReadDb();
                var stmt: ?*c.sqlite3_stmt = null;
                if (c.sqlite3_prepare_v2(connection, sql.ptr, @intCast(sql.len), &stmt, null) != c.SQLITE_OK) {
                    log.err("查询 {s} SQL 准备失败: {s}", .{ query.name, std.mem.sliceTo(c.sqlite3_errmsg(connection), 0) });
                    return error.PrepareFailed;
                }
                if (stmt == null) {
                    log.err("查询 {s} SQL 为空", .{query.name});
                    return error.PrepareFailed;
                }
                defer _ = c.sqlite3_finalize(stmt);
                const placeholder_count = c.sqlite3_bind_parameter_count(stmt);
                if (placeholder_count < 0 or @as(usize, @intCast(placeholder_count)) != query.params.len) {
                    log.err("查询 {s} 参数个数不符: SQL 占位符 {d} 个，配置声明 {d} 个", .{ query.name, placeholder_count, query.params.len });
                    return error.QueryParamMismatch;
                }
            },
            .postgresql => {
                if (comptime build_options.postgres) {
                    const sql_z = try alloc.allocSentinel(u8, sql.len, 0);
                    defer alloc.free(sql_z);
                    @memcpy(sql_z, sql);
                    const result = c.PQprepare(database.pgconn.?.conn, "", sql_z.ptr, @intCast(query.params.len), null);
                    if (result == null) return error.PrepareFailed;
                    defer c.PQclear(result);
                    if (c.PQresultStatus(result) != c.PGRES_COMMAND_OK) {
                        log.err("查询 {s} PostgreSQL SQL 准备失败: {s}", .{ query.name, std.mem.sliceTo(c.PQresultErrorMessage(result), 0) });
                        return error.PrepareFailed;
                    }
                    const placeholder_count = c.PQnparams(result);
                    if (placeholder_count < 0 or @as(usize, @intCast(placeholder_count)) != query.params.len) {
                        log.err("查询 {s} 参数个数不符: SQL 占位符 {d} 个，配置声明 {d} 个", .{ query.name, placeholder_count, query.params.len });
                        return error.QueryParamMismatch;
                    }
                } else {
                    return error.PostgresSupportNotCompiled;
                }
            },
            .rocksdb => unreachable,
        }
    }
}

fn cmdCheck(alloc: std.mem.Allocator, io: std.Io, config_path: []const u8) !void {
    try log.init(alloc, io, "info", null);
    defer log.deinit(alloc, io);

    log.info("🔍 开始校验 zponder 配置与依赖...", .{});

    var cfg = config.load(alloc, io, config_path) catch |err| {
        log.err("✗ [1/4] 配置文件 [{s}] 解析错误: {any}", .{ config_path, err });
        return error.CheckFailed;
    };
    defer cfg.deinit(alloc);
    log.info("✓ [1/4] 配置文件格式校验通过: {s}", .{config_path});
    checkLogCacheBackend(&cfg) catch |err| {
        log.err("✗ [1/4] 原始日志缓存配置无效: {any}", .{err});
        return error.CheckFailed;
    };

    var rpc_pool = chain_clients.Pool.init(alloc, io, &cfg) catch |err| {
        log.err("✗ [2/4] RPC 客户端初始化失败: {any}", .{err});
        return error.CheckFailed;
    };
    defer rpc_pool.deinit();
    for (cfg.chains, rpc_pool.clients) |ch, *client| {
        const block_num = client.getBlockNumber() catch |err| {
            log.err("✗ [2/4] 链 {s} RPC 节点连接失败 ({s}): {any}", .{ ch.name, ch.rpc_url, err });
            return error.CheckFailed;
        };
        log.info("✓ [2/4] 链 {s} 连接正常, 当前最新区块: {d}", .{ ch.name, block_num });
    }

    var database = db.Client.init(alloc, &cfg.database) catch |err| {
        log.err("✗ [3/4] 数据库初始化失败: {any}", .{err});
        return error.CheckFailed;
    };
    defer database.deinit();
    database.migrate() catch |err| {
        log.err("✗ [3/4] 数据库结构迁移失败 ({s}): {any}", .{ cfg.database.db_type, err });
        return error.CheckFailed;
    };
    log.info("✓ [3/4] 数据库 ({s}) 结构迁移校验通过", .{cfg.database.db_type});

    ensureAbiFiles(io, &cfg) catch |err| {
        log.err("✗ [4/4] 合约/模板/工厂的 ABI 文件检查未通过: {any}", .{err});
        return error.CheckFailed;
    };
    var resolved = resolveEvents(alloc, io, &cfg) catch |err| {
        log.err("✗ [4/4] ABI 与合约事件解析错误: {any}", .{err});
        return error.CheckFailed;
    };
    defer resolved.deinit();
    log.info("✓ [4/4] 所有 {d} 个合约 ABI 解析正常", .{resolved.contracts.len});

    validateConfiguredQueries(alloc, &database, cfg.queries) catch |err| {
        log.err("✗ [4/4] [[queries]] SQL 干跑校验失败: {any}", .{err});
        return error.CheckFailed;
    };
    if (cfg.queries.len > 0) log.info("✓ [4/4] {d} 条自定义查询 SQL 准备校验通过（未取数）", .{cfg.queries.len});

    log.info("🎉 校验全部完成，系统具备启动条件！", .{});
}

// ============================================================================
// install — 一键安装二进制至系统 PATH
// ============================================================================
fn cmdInstall(alloc: std.mem.Allocator, io: std.Io) !void {
    try log.init(alloc, io, "info", null);
    defer log.deinit(alloc, io);

    log.info("📦 开始将 zponder 安装至系统 PATH...", .{});

    const exe_path = try alloc.dupe(u8, "./zig-out/bin/zponder");
    defer alloc.free(exe_path);

    const home: []const u8 = if (std.c.getenv("HOME")) |h| std.mem.span(h) else "/tmp";
    const local_bin = try std.fmt.allocPrint(alloc, "{s}/.local/bin", .{home});
    defer alloc.free(local_bin);

    const local_target = try std.fmt.allocPrint(alloc, "{s}/zponder", .{local_bin});
    defer alloc.free(local_target);

    std.Io.Dir.cwd().copyFile(exe_path, std.Io.Dir.cwd(), local_target, io, .{}) catch |err| {
        log.err("复制二进制文件 [{s}] → [{s}] 失败: {any}", .{ exe_path, local_target, err });
        log.err("提示: 请在仓库根目录先执行 zig build -Doptimize=ReleaseFast 生成 {s}", .{exe_path});
        return error.InstallFailed;
    };

    log.info("🎉 成功安装 zponder 二进制文件至: {s}", .{local_target});
    log.info("提示: 请确保 {s} 已经在系统的 PATH 环境变量中。", .{local_bin});
}

/// 校验 `zponder add-script <name>` 的脚本名，仅允许 `[A-Za-z0-9_-]`，防止路径穿越写到 `handlers/` 之外。
fn isSafeScriptName(name: []const u8) bool {
    if (name.len == 0 or name.len > 128) return false;
    for (name) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-') return false;
    }
    return true;
}

// ============================================================================
// add-script — 生成业务 Handler 脚本模版
// ============================================================================
fn cmdAddScript(alloc: std.mem.Allocator, io: std.Io, name: []const u8, is_json: bool) !void {
    try log.init(alloc, io, "info", null);
    defer log.deinit(alloc, io);

    if (!isSafeScriptName(name)) {
        log.err("非法脚本名: '{s}'（仅允许字母、数字、下划线与连字符）", .{name});
        return error.InvalidScriptName;
    }

    var d = std.Io.Dir.cwd().openDir(io, "handlers", .{}) catch blk: {
        std.Io.Dir.cwd().createDir(io, "handlers", @enumFromInt(0o755)) catch |mk_err| {
            log.err("创建 handlers/ 目录失败: {any}", .{mk_err});
            return error.AddScriptFailed;
        };
        break :blk std.Io.Dir.cwd().openDir(io, "handlers", .{}) catch |err| {
            log.err("handlers/ 目录已创建但打开失败: {any}", .{err});
            return error.AddScriptFailed;
        };
    };
    d.close(io);

    const ext = if (is_json) ".json" else ".js";
    const filename = try std.fmt.allocPrint(alloc, "handlers/{s}{s}", .{ name, ext });
    defer alloc.free(filename);

    const content = if (is_json) try std.fmt.allocPrint(alloc,
        \\[
        \\  {{
        \\    "contract": "PancakePair",
        \\    "event": "Swap",
        \\    "field": "amount0In",
        \\    "op": "gte",
        \\    "val": "1000000000000000000000",
        \\    "action": {{
        \\      "type": "log",
        \\      "msg": "🚨 [{s}] 触发大额 Swap 业务规则"
        \\    }}
        \\  }},
        \\  {{
        \\    "contract": "PancakePair",
        \\    "event": "Swap",
        \\    "field": "amount0In",
        \\    "op": "gte",
        \\    "val": "1000000000000000000000",
        \\    "action": {{
        \\      "type": "webhook",
        \\      "url": "http://127.0.0.1:3000/api/webhook"
        \\    }}
        \\  }}
        \\]
        \\
    , .{name}) else try std.fmt.allocPrint(alloc,
        \\/**
        \\ * zponder Handler 动态脚本: {s}
        \\ * 由 `zponder add-script` 自动生成
        \\ */
        \\
        \\ponder.on("PancakePair:Swap", async (event) => {{
        \\  const {{ sender, amount0In, amount1Out }} = event.args;
        \\  const blockNumber = event.block.number;
        \\
        \\  console.log(`[{s}] Event triggered at block #${{blockNumber}} | Sender: ${{sender}}`);
        \\
        \\  // 业务投影写法见 examples/handlers/erc20_projection.js（ponder.db.exec / query）。
        \\}});
        \\
    , .{ name, name });
    defer alloc.free(content);

    const file = std.Io.Dir.cwd().createFile(io, filename, .{}) catch |err| {
        log.err("创建脚本模版文件 [{s}] 失败: {any}", .{ filename, err });
        return error.AddScriptFailed;
    };
    defer file.close(io);

    file.writeStreamingAll(io, content) catch |err| {
        log.err("写入脚本模版内容 [{s}] 失败: {any}", .{ filename, err });
        return error.AddScriptFailed;
    };

    log.info("🎉 成功生成业务脚本模版文件: {s}", .{filename});
    log.info("提示: zponder 启动时将自动扫描并加载 handlers/ 目录下的所有脚本。", .{});
}

// ============================================================================
// init — 交互式配置向导
// ============================================================================
fn cmdInit(alloc: std.mem.Allocator, io: std.Io) !void {
    const stdout = std.Io.File.stdout();
    const stdin = std.Io.File.stdin();

    const prompt =
        \\╔══════════════════════════════════════════╗
        \\║      zponder 交互式配置向导              ║
        \\╚══════════════════════════════════════════╝
        \\
        \\按提示输入，直接回车使用默认值。
        \\
    ;
    stdout.writeStreamingAll(io, prompt) catch {};

    // Chain
    try stdout.writeStreamingAll(io,
        \\1. 区块链:
        \\   ethereum | bsc | polygon
        \\
    );
    const chain_str = try readLine(alloc, io, stdin, "ethereum");
    defer alloc.free(chain_str);
    const chain = etherscan.Chain.fromString(chain_str) orelse etherscan.Chain.ethereum;

    // Show known contracts for this chain
    const known = chain.knownContracts();
    if (known.len > 0) {
        try stdout.writeStreamingAll(io, "   知名合约 (可直接输入地址):\n");
        for (known) |kc| {
            var line_buf: [256]u8 = undefined;
            const line = try std.fmt.bufPrint(&line_buf, "     {s}: {s}\n", .{ kc.name, kc.address });
            try stdout.writeStreamingAll(io, line);
        }
    }

    // RPC URL
    try stdout.writeStreamingAll(io, "\n2. RPC URL:\n   ");
    const rpc_url = try readLine(alloc, io, stdin, chain.defaultRpc());
    defer alloc.free(rpc_url);

    // Explorer API key
    const explorer_name = switch (chain) {
        .ethereum => "Etherscan",
        .bsc => "BscScan",
        .polygon => "PolygonScan",
    };
    {
        var prompt_buf: [128]u8 = undefined;
        const p = try std.fmt.bufPrint(&prompt_buf, "3. {s} API Key (用于自动获取 ABI):\n   ", .{explorer_name});
        try stdout.writeStreamingAll(io, p);
    }
    const explorer_key = try readLine(alloc, io, stdin, "");
    defer alloc.free(explorer_key);

    // Contract address
    try stdout.writeStreamingAll(io, "4. 合约地址:\n   ");
    const default_addr = if (known.len > 0) known[0].address else "0x...";
    const contract_addr = try readLine(alloc, io, stdin, default_addr);
    defer alloc.free(contract_addr);

    // Contract name
    try stdout.writeStreamingAll(io, "5. 合约名称 (用于表名前缀):\n   ");
    const default_name = if (known.len > 0) known[0].name else "contract";
    const contract_name = try readLine(alloc, io, stdin, default_name);
    defer alloc.free(contract_name);

    // Events
    try stdout.writeStreamingAll(io, "6. 监听事件 (逗号分隔, * 表示全部):\n   ");
    const events_str = try readLine(alloc, io, stdin, "*");
    defer alloc.free(events_str);

    // Database
    try stdout.writeStreamingAll(io, "7. 数据库类型 (sqlite / rocksdb / postgresql):\n   ");
    const db_type = try readLine(alloc, io, stdin, "sqlite");
    defer alloc.free(db_type);

    // From block
    try stdout.writeStreamingAll(io, "8. 起始区块 (0 = 从头开始):\n   ");
    const from_block_str = try readLine(alloc, io, stdin, "0");
    defer alloc.free(from_block_str);

    // Write config.toml
    var buf: std.Io.Writer.Allocating = .init(alloc);
    defer buf.deinit();

    try buf.writer.print(
        \\# zponder 配置 — 由 `zponder init` 生成 ({s})
        \\
        \\[global]
        \\log_level = "info"
        \\log_file = "./logs/indexer.log"
        \\snapshot_interval = 3600
        \\etherscan_api_key = "{s}"
        \\chain = "{s}"
        \\
        \\[rpc]
        \\url = "{s}"
        \\timeout = 10000
        \\retry_count = 3
        \\
        \\[database]
        \\type = "{s}"
        \\db_name = "{s}_indexer.db"
        \\
        \\[http]
        \\port = 8080
        \\host = "0.0.0.0"
        \\
        \\# [graphql]
        \\# enabled = true
        \\# port = 8081
        \\# host = "0.0.0.0"
        \\# enable_playground = true
        \\# rate_limit_rps = 10
        \\# rate_limit_burst = 100
        \\
        \\# [[factories]]
        \\# name = "factory_name"
        \\# address = "0x..."
        \\# abi_path = "./abis/factory.abi"
        \\# creation_event = "ContractCreated"
        \\# child_address_field = "newContract"
        \\# child_abi_path = "./abis/child.abi"
        \\# child_events = ["Event1", "Event2"]
        \\# max_children = 1000
        \\
        \\[[contracts]]
        \\name = "{s}"
        \\address = "{s}"
        \\from_block = {s}
        \\events = [{s}]
        \\
    , .{
        chain.name(),
        explorer_key,
        chain_str,
        rpc_url,
        db_type,
        chain_str,
        contract_name,
        contract_addr,
        from_block_str,
        if (std.mem.eql(u8, events_str, "*")) "" else events_str,
    });

    var list = buf.toArrayList();
    defer list.deinit(alloc);

    const file = try std.Io.Dir.cwd().createFile(io, "config.toml", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, list.items);

    try stdout.writeStreamingAll(io, "\n✅ config.toml 已生成\n");
    try stdout.writeStreamingAll(io, "🚀 运行 zponder 启动索引器\n\n");
}

fn readLine(alloc: std.mem.Allocator, io: std.Io, stdin_file: std.Io.File, default: []const u8) ![]u8 {
    var read_buf: [4096]u8 = undefined;
    var reader = stdin_file.reader(io, &read_buf);
    var write_buf: std.Io.Writer.Allocating = .init(alloc);
    defer write_buf.deinit();

    _ = reader.streamMode(&write_buf.writer, .limited(4096), .streaming) catch |e| {
        if (e == error.EndOfStream) return try alloc.dupe(u8, default);
        return e;
    };

    var list = write_buf.toArrayList();
    defer list.deinit(alloc);
    const input = std.mem.trim(u8, list.items, " \t\r\n");
    if (input.len == 0) return try alloc.dupe(u8, default);
    return try alloc.dupe(u8, input);
}

/// 解析 ABI 并自动发现事件（当 events 为空时），同时自动获取 ABI
const ResolvedConfig = struct {
    contracts: []config.ContractConfig,
    owned: []bool, // 标记哪些 contracts 的 events 是 resolveEvents 分配的
    alloc: std.mem.Allocator,

    pub fn deinit(self: *ResolvedConfig) void {
        for (self.contracts, self.owned) |*c, owned| {
            if (owned) {
                for (c.events) |e| self.alloc.free(e);
                self.alloc.free(c.events);
            }
        }
        self.alloc.free(self.contracts);
        self.alloc.free(self.owned);
    }
};

const TemplateAbiSelection = union(enum) {
    existing_path: []const u8,
    fetch_address: []const u8,
};

fn selectTemplateAbi(abi_path: []const u8, abi_address: []const u8, etherscan_api_key: []const u8) error{TemplateAbiUnavailable}!TemplateAbiSelection {
    if (abi_path.len > 0) return .{ .existing_path = abi_path };
    if (abi_address.len == 0 or etherscan_api_key.len == 0) return error.TemplateAbiUnavailable;
    return .{ .fetch_address = abi_address };
}

/// ABI 是硬依赖而非可选装饰：Indexer 拿不到 ABI 时既不建事件表，`processLog`
/// 也会整条跳过该合约的所有日志（连 raw_logs 死信表都不写）——"只 WARN 然后继续"
/// 等于静默丢数据，而且 `check` 仍会报"ABI 解析正常"。故 start / check 两个入口
/// 都先做存在性检查并快速失败，错误信息里带上出问题的那条 abi_path。
fn ensureAbiFiles(io: std.Io, cfg: *const config.Config) !void {
    for (cfg.contracts) |c| {
        if (c.abi_path.len == 0) continue;
        std.Io.Dir.cwd().access(io, c.abi_path, .{}) catch {
            log.err("✗ ABI 文件不存在: {s}（合约 {s}；路径相对启动目录）", .{ c.abi_path, c.name });
            return error.AbiNotFound;
        };
    }
    for (cfg.templates) |t| {
        if (t.abi_path.len == 0) continue;
        std.Io.Dir.cwd().access(io, t.abi_path, .{}) catch {
            log.err("✗ ABI 文件不存在: {s}（模板 {s}；路径相对启动目录）", .{ t.abi_path, t.name });
            return error.AbiNotFound;
        };
    }
    for (cfg.factories) |f| {
        if (f.abi_path.len == 0) continue;
        std.Io.Dir.cwd().access(io, f.abi_path, .{}) catch {
            log.err("✗ ABI 文件不存在: {s}（工厂 {s}；路径相对启动目录）", .{ f.abi_path, f.name });
            return error.AbiNotFound;
        };
    }
}

fn resolveEvents(alloc: std.mem.Allocator, io: std.Io, cfg: *const config.Config) !ResolvedConfig {
    var resolved = try alloc.alloc(config.ContractConfig, cfg.contracts.len);
    errdefer alloc.free(resolved);
    var owned = try alloc.alloc(bool, cfg.contracts.len);
    errdefer alloc.free(owned);
    @memset(owned, false);

    for (cfg.contracts, 0..) |c, i| {
        resolved[i] = c;

        // 自动获取 ABI（如果 abi_path 为空且有 etherscan key）
        if (c.abi_path.len == 0) {
            if (cfg.global.etherscan_api_key.len > 0) {
                const chain = etherscan.Chain.fromString(cfg.global.chain) orelse .ethereum;
                const abi_json = etherscan.fetchAbi(alloc, io, chain, cfg.global.etherscan_api_key, c.address) catch |e| {
                    log.err("获取合约 {s} ABI 失败: {any}", .{ c.name, e });
                    return e;
                };
                defer alloc.free(abi_json);

                const cached_path = etherscan.cacheAbi(alloc, io, c.name, abi_json) catch |e| {
                    log.err("缓存合约 {s} ABI 失败: {any}", .{ c.name, e });
                    return e;
                };

                if (resolved[i].abi_path.len > 0) alloc.free(resolved[i].abi_path);
                resolved[i].abi_path = cached_path;
                log.info("合约 {s}: ABI 已获取 → {s}", .{ c.name, cached_path });
            } else {
                log.warn("合约 {s}: 跳过（无 abi_path 且无 etherscan_api_key）", .{c.name});
                continue;
            }
        }

        // 已有事件列表，继续
        if (c.events.len > 0) continue;

        // 解析 ABI 并提取所有事件名
        var ac = abi.parseAbiFile(alloc, io, resolved[i].abi_path) catch |e| {
            log.warn("解析 ABI {s} 失败: {any}", .{ resolved[i].abi_path, e });
            continue;
        };
        defer ac.deinit(alloc);

        if (ac.events.len == 0) {
            log.warn("合约 {s}: ABI 中未发现事件", .{c.name});
            continue;
        }

        var events = try std.ArrayList([]const u8).initCapacity(alloc, ac.events.len);
        for (ac.events) |*evt| {
            try events.append(alloc, try alloc.dupe(u8, evt.name));
        }

        if (resolved[i].events.len > 0) {
            for (resolved[i].events) |e| alloc.free(e);
            alloc.free(resolved[i].events);
        }
        resolved[i].events = try events.toOwnedSlice(alloc);
        owned[i] = true; // 标记为 resolveEvents 分配
        log.info("合约 {s}: 自动发现 {d} 个事件", .{ c.name, resolved[i].events.len });
    }

    return .{ .contracts = resolved, .owned = owned, .alloc = alloc };
}

test "模板 ABI 选择: 显式路径优先，缺参报错，齐备时选择自动获取" {
    const direct = try selectTemplateAbi("./abis/curve.abi", "0xclone", "");
    switch (direct) {
        .existing_path => |path| try std.testing.expectEqualStrings("./abis/curve.abi", path),
        .fetch_address => return error.TestUnexpectedResult,
    }

    try std.testing.expectError(error.TemplateAbiUnavailable, selectTemplateAbi("", "", ""));
    try std.testing.expectError(error.TemplateAbiUnavailable, selectTemplateAbi("", "0xclone", ""));
    try std.testing.expectError(error.TemplateAbiUnavailable, selectTemplateAbi("", "", "test-key"));

    const automatic = try selectTemplateAbi("", "0xclone", "test-key");
    switch (automatic) {
        .existing_path => return error.TestUnexpectedResult,
        .fetch_address => |address| try std.testing.expectEqualStrings("0xclone", address),
    }
}

// ============================================================================
// Task 8：[[]] 模板装配的测试（分发表 hook + RocksDB 启动期快速失败）
// ============================================================================

test "模板分发表: 工厂发现经 hook 喂入对应模板的地址集合" {
    const alloc = std.testing.allocator;
    var backend = std.Io.Threaded.init(alloc, .{});
    defer backend.deinit();
    const io = backend.io();

    const db_cfg = db.DatabaseConfig{
        .db_type = "sqlite",
        .db_name = ":memory:",
        .wal_mode = true,
        .busy_timeout_ms = 5000,
        .max_connections = 10,
    };
    var database = try db.Client.init(alloc, &db_cfg);
    defer database.deinit();
    try database.migrate();

    const rpc_cfg = config.RpcConfig{ .url = "", .retry_count = 0, .retry_delay_ms = 0, .request_timeout_ms = 0, .max_concurrent = 0 };
    var rpc = eth_rpc.Client.init(alloc, io, &rpc_cfg);
    defer rpc.deinit();

    // 合成 ContractConfig：真实装配里由 template_contracts 数组持有，生命周期覆盖索引器
    const curve_cfg = config.ContractConfig{
        .name = "curve",
        .address = "",
        .abi_path = "",
        .events = &.{},
        .from_block = 0,
        .start_block = null,
        .poll_interval_ms = null,
        .max_reorg_depth = null,
        .block_batch_size = null,
        .filters = &.{},
    };
    var idx = try indexer.Indexer.init(alloc, io, &rpc, &database, &curve_cfg, 0, false, "bsc", null, null);
    defer idx.deinit();

    // 启动顺序硬约束（携转约束 1）：调用即成功，等价于"先 setTemplateMode(true)
    // 再 loadTemplateAddresses()"。顺序写反会返回 error.NotTemplateMode → 测试变红。
    try enableTemplateRuntime(&idx, "curve", null);
    // 模板配置未给 max_addresses_per_request → 运行期默认值（不能是 0：0 会让分块零推进）
    try std.testing.expectEqual(indexer.default_max_addresses_per_request, idx.getMaxAddressesPerRequest());
    try std.testing.expect(idx.getMaxAddressesPerRequest() > 0);

    var registry = TemplateRegistry{};
    defer registry.deinit(alloc);
    try registry.register(alloc, "curve", &idx);

    try std.testing.expect(TemplateRegistry.onDiscovery(&registry, "curve", "0xAbCdEf0123456789AbCdEf0123456789AbCdEf01", 4242));
    try std.testing.expectEqual(@as(usize, 1), idx.templateAddressCount());
    {
        const list = try database.listTemplateAddresses("curve");
        defer {
            for (list) |item| alloc.free(item.address);
            alloc.free(list);
        }
        try std.testing.expectEqual(@as(usize, 1), list.len);
        try std.testing.expectEqualStrings("0xabcdef0123456789abcdef0123456789abcdef01", list[0].address);
        try std.testing.expectEqual(@as(u64, 4242), list[0].from_block);
    }

    // 未注册的模板名：告警后忽略，不得崩溃或串到别的模板
    try std.testing.expect(!TemplateRegistry.onDiscovery(&registry, "ghost", "0xAbCdEf0123456789AbCdEf0123456789AbCdEf01", 1));
    try std.testing.expectEqual(@as(usize, 1), idx.templateAddressCount());
}

test "工厂发现源为模板（from_template）：clone 事件喂入第二个模板" {
    const alloc = std.testing.allocator;
    var backend = std.Io.Threaded.init(alloc, .{});
    defer backend.deinit();
    const io = backend.io();

    const db_cfg = db.DatabaseConfig{
        .db_type = "sqlite",
        .db_name = ":memory:",
        .wal_mode = true,
        .busy_timeout_ms = 5000,
        .max_connections = 10,
    };
    var database = try db.Client.init(alloc, &db_cfg);
    defer database.deinit();
    try database.migrate();

    const rpc_cfg = config.RpcConfig{ .url = "", .retry_count = 0, .retry_delay_ms = 0, .request_timeout_ms = 0, .max_concurrent = 0 };
    var rpc = eth_rpc.Client.init(alloc, io, &rpc_cfg);
    defer rpc.deinit();

    // 发现源模板 curve（clone 地址集合）与目标模板 pair。两个索引器放在数组里：
    // 关联函数会把指针存进 Indexer（factory_idxs 的宿主必须地址稳定）。
    const curve_cfg = config.ContractConfig{
        .name = "curve",
        .address = "",
        .abi_path = "",
        .events = &.{},
        .from_block = 0,
        .start_block = null,
        .poll_interval_ms = null,
        .max_reorg_depth = null,
        .block_batch_size = null,
        .filters = &.{},
    };
    const pair_cfg = config.ContractConfig{
        .name = "pair",
        .address = "",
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
    indexers[0] = try indexer.Indexer.init(alloc, io, &rpc, &database, &curve_cfg, 0, false, "bsc", null, null);
    defer indexers[0].deinit();
    indexers[1] = try indexer.Indexer.init(alloc, io, &rpc, &database, &pair_cfg, 0, false, "bsc", null, null);
    defer indexers[1].deinit();
    try enableTemplateRuntime(&indexers[0], "curve", null);
    try enableTemplateRuntime(&indexers[1], "pair", null);

    // 一条工厂规则：发现源是模板 curve，发现到的事件字段 pair → 喂给模板 pair
    const factories = [_]config.FactoryConfig{.{
        .name = "pair_discovery",
        .address = "",
        .abi_path = "",
        .creation_event = "Paired",
        .child_address_field = "pair",
        .child_abi_path = "",
        .child_events = &.{},
        .max_children = 1000,
        .child_poll_interval_ms = null,
        .child_batch_size = null,
        .template_name = "pair",
        .from_template = "curve",
    }};
    var fm = try factory.FactoryManager.init(alloc, io, &rpc, &database, &factories, 0, "bsc", false);
    defer fm.deinit();

    var registry = TemplateRegistry{};
    defer registry.deinit(alloc);
    try registry.register(alloc, "curve", &indexers[0]);
    try registry.register(alloc, "pair", &indexers[1]);
    fm.setTemplateHook(&registry, TemplateRegistry.onDiscovery);

    try associateFactorySources(alloc, &factories, &indexers, &fm);

    // 规则挂在发现源 curve 上；pair 自己不是任何规则的发现源
    try std.testing.expectEqual(@as(usize, 1), indexers[0].factory_idxs.items.len);
    try std.testing.expectEqual(@as(usize, 0), indexers[1].factory_idxs.items.len);

    // 等价于 indexer.zig 里对 factory_idxs 的分发：curve 的日志里出现 Paired
    const fields = [_]db.DecodedField{.{ .name = "pair", .value = "0xAbCdEf0123456789AbCdEf0123456789AbCdEf01" }};
    for (indexers[0].factory_idxs.items) |fi| {
        try std.testing.expect(factory.FactoryManager.onFactoryEventCallback(indexers[0].factory_ctx.?, fi, "Paired", &fields, 7000));
    }

    try std.testing.expectEqual(@as(usize, 1), indexers[1].templateAddressCount());
    try std.testing.expectEqual(@as(usize, 0), indexers[0].templateAddressCount());
    {
        const list = try database.listTemplateAddresses("pair");
        defer {
            for (list) |item| alloc.free(item.address);
            alloc.free(list);
        }
        try std.testing.expectEqual(@as(usize, 1), list.len);
        try std.testing.expectEqualStrings("0xabcdef0123456789abcdef0123456789abcdef01", list[0].address);
        try std.testing.expectEqual(@as(u64, 7000), list[0].from_block);
    }

    // 事件名不匹配 creation_event（Paired）→ 不得误喂
    for (indexers[0].factory_idxs.items) |fi| {
        try std.testing.expect(factory.FactoryManager.onFactoryEventCallback(indexers[0].factory_ctx.?, fi, "Buy", &fields, 7100));
    }
    try std.testing.expectEqual(@as(usize, 1), indexers[1].templateAddressCount());
}

test "启动校验: rocksdb + [[templates]] 快速失败（携转约束 2）" {
    const alloc = std.testing.allocator;
    const skeleton =
        \\[rpc]
        \\url = "http://localhost:8545"
        \\
    ;

    var rocks = try config.loadFromString(alloc, skeleton ++
        \\[database]
        \\type = "rocksdb"
        \\db_name = "rdb"
        \\[[templates]]
        \\name = "curve"
        \\
    );
    defer rocks.deinit(alloc);
    try std.testing.expectError(error.UnsupportedOperation, checkTemplateBackendSupport(&rocks));

    var sqlite = try config.loadFromString(alloc, skeleton ++
        \\[database]
        \\type = "sqlite"
        \\db_name = "t.db"
        \\[[templates]]
        \\name = "curve"
        \\
    );
    defer sqlite.deinit(alloc);
    try checkTemplateBackendSupport(&sqlite);

    var rocks_plain = try config.loadFromString(alloc, skeleton ++
        \\[database]
        \\type = "rocksdb"
        \\db_name = "rdb"
        \\
    );
    defer rocks_plain.deinit(alloc);
    try checkTemplateBackendSupport(&rocks_plain);
}

/// 假的"启动动作"：只记录被调用了多少次，用来判别启动序列里的校验顺序。
const StartupProbe = struct {
    starts: usize = 0,

    fn startOne(ctx: *anyopaque, index: usize) anyerror!void {
        _ = index;
        const self: *StartupProbe = @ptrCast(@alignCast(ctx));
        self.starts += 1;
    }
};

test "启动顺序: RocksDB 校验早于任何索引器启动（携转约束 2 顺序判别）" {
    const alloc = std.testing.allocator;
    const skeleton =
        \\[rpc]
        \\url = "http://localhost:8545"
        \\
    ;
    var rocks = try config.loadFromString(alloc, skeleton ++
        \\[database]
        \\type = "rocksdb"
        \\db_name = "rdb"
        \\[[templates]]
        \\name = "curve"
        \\
    );
    defer rocks.deinit(alloc);

    // rocksdb + [[templates]] + 3 个待启动索引器：必须先报错，且一个都没启动。
    // 把校验挪到启动循环之后 → starts 变成 3 → 本断言变红。
    var probe = StartupProbe{};
    try std.testing.expectError(
        error.UnsupportedOperation,
        validateThenStartIndexers(&rocks, &probe, StartupProbe.startOne, 3),
    );
    try std.testing.expectEqual(@as(usize, 0), probe.starts);

    // 对照：sqlite + [[templates]] 通过校验后才逐个启动
    var sqlite = try config.loadFromString(alloc, skeleton ++
        \\[database]
        \\type = "sqlite"
        \\db_name = "t.db"
        \\[[templates]]
        \\name = "curve"
        \\
    );
    defer sqlite.deinit(alloc);
    var probe_ok = StartupProbe{};
    try validateThenStartIndexers(&sqlite, &probe_ok, StartupProbe.startOne, 3);
    try std.testing.expectEqual(@as(usize, 3), probe_ok.starts);
}

test "check 查询干跑: SQLite 准备阶段拒绝错误列名" {
    const alloc = std.testing.allocator;
    var cfg = try config.loadFromString(alloc,
        \\[database]
        \\type = "sqlite"
        \\db_name = ":memory:"
        \\[[queries]]
        \\name = "broken"
        \\path = "/queries/broken"
        \\sql = "SELECT missing_column FROM sync_state"
        \\params = []
        \\
    );
    defer cfg.deinit(alloc);

    var database = try db.Client.init(alloc, &cfg.database);
    defer database.deinit();
    try database.migrate();

    try std.testing.expectError(error.PrepareFailed, validateConfiguredQueries(alloc, &database, cfg.queries));
}

test "exitCodeForError: 瞬时/网络/DB 错误返回 75，配置/致命错误返回 1" {
    // 瞬时可重试错误 → 75 (EX_TEMPFAIL)
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.CircuitBreakerOpen));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.CircuitOpen));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.RpcLimitExceeded));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.WouldBlock));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.RpcBusy));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.RpcError));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.HttpError));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.ConnectionRefused));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.ConnectionTimedOut));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.ConnectionResetByPeer));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.NetworkUnreachable));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.TemporaryNameServerFailure));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.EndOfStream));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.BrokenPipe));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.ExecFailed));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.OpenFailed));
    try std.testing.expectEqual(exit_tempfail, exitCodeForError(error.DatabaseOpenFailed));

    // 配置/致命错误 → 1 (exit_fatal)
    try std.testing.expectEqual(exit_fatal, exitCodeForError(error.InvalidConfig));
    try std.testing.expectEqual(exit_fatal, exitCodeForError(error.FileNotFound));
    try std.testing.expectEqual(exit_fatal, exitCodeForError(error.UnsupportedOperation));
    try std.testing.expectEqual(exit_fatal, exitCodeForError(error.OutOfMemory));
    try std.testing.expectEqual(exit_fatal, exitCodeForError(error.AbiNotFound));
    try std.testing.expectEqual(exit_fatal, exitCodeForError(error.CheckFailed));
}

test "isSafeScriptName 拦截路径穿越" {
    try std.testing.expect(isSafeScriptName("swap_alert"));
    try std.testing.expect(isSafeScriptName("my-handler-1"));
    try std.testing.expect(!isSafeScriptName(""));
    try std.testing.expect(!isSafeScriptName("../evil"));
    try std.testing.expect(!isSafeScriptName("sub/dir"));
    try std.testing.expect(!isSafeScriptName("a\\b"));
}
