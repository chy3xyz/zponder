//! 区块间隔调度器（`[[blocks]]`）
//!
//! 按固定区块间隔触发 `ponder.on("<name>:block", handler)`：
//! - 断点以合成键 `block:<name>` 持久化在 `sync_state` 表；
//! - 仅在本地 `known_tip` 未知或下一个计划区块超过 `known_tip` 时刷新链尖（含单调保护）；
//! - 区块时间戳与哈希优先复用数据库 `blocks` 表缓存，未命中时再走 `eth_getBlockByNumber` 并回填；
//! - SQL 后端下将 JS handler 包装在写事务内，失败回滚并告警。

const std = @import("std");
const config = @import("config.zig");
const db = @import("db.zig");
const eth_rpc = @import("eth_rpc.zig");
const js_engine = @import("js_engine.zig");
const log = @import("log.zig");

/// 计算不小于 `cursor` 且不小于 `from_block` 的最小计划区块 `b`，
/// 满足 `(b - from_block) % @max(1, interval) == 0`，且若指定了 `end_block` 则 `b <= end_block.?`。
/// 超过 `end_block` 或发生 `u64` 溢出时返回 `null`。
pub fn nextScheduledBlock(cursor: u64, from_block: u64, interval: u64, end_block: ?u64) ?u64 {
    const step = @max(@as(u64, 1), interval);
    const candidate: u64 = if (cursor <= from_block)
        from_block
    else blk: {
        const offset = cursor - from_block;
        const rem = offset % step;
        if (rem == 0) break :blk cursor;
        break :blk std.math.add(u64, cursor, step - rem) catch return null;
    };
    if (end_block) |eb| {
        if (candidate > eb) return null;
    }
    return candidate;
}

const BlockMeta = struct {
    timestamp: u64,
    hash: []u8,
};

pub const Runner = struct {
    alloc: std.mem.Allocator,
    rpc: *eth_rpc.Client,
    database: *db.Client,
    js: ?*js_engine.JsEngine,
    cfg: *const config.BlockIntervalConfig,
    chain: []const u8,
    state_key_buf: [160]u8,
    state_key_len: usize,
    running: std.atomic.Value(bool),
    current_block: std.atomic.Value(u64),
    thread: ?std.Thread,

    pub fn init(
        alloc: std.mem.Allocator,
        rpc: *eth_rpc.Client,
        database: *db.Client,
        js: ?*js_engine.JsEngine,
        cfg: *const config.BlockIntervalConfig,
        chain: []const u8,
    ) !Runner {
        var key_buf: [160]u8 = undefined;
        const key_slice = try std.fmt.bufPrint(&key_buf, "block:{s}", .{cfg.name});

        var start_block = cfg.from_block;
        if (try database.getSyncState(key_slice)) |sync_state| {
            start_block = sync_state.last_synced_block;
            database.alloc.free(sync_state.contract_address);
            database.alloc.free(sync_state.status);
            log.info("区块间隔 {s}: 从断点续传 区块 #{d}", .{ cfg.name, start_block });
        } else {
            log.info("区块间隔 {s}: 从起始区块 #{d} 开始（间隔={d}）", .{ cfg.name, start_block, cfg.interval });
        }

        return .{
            .alloc = alloc,
            .rpc = rpc,
            .database = database,
            .js = js,
            .cfg = cfg,
            .chain = chain,
            .state_key_buf = key_buf,
            .state_key_len = key_slice.len,
            .running = std.atomic.Value(bool).init(false),
            .current_block = std.atomic.Value(u64).init(start_block),
            .thread = null,
        };
    }

    pub fn stateKey(self: *const Runner) []const u8 {
        return self.state_key_buf[0..self.state_key_len];
    }

    pub fn getCurrentBlock(self: *const Runner) u64 {
        return self.current_block.load(.monotonic);
    }

    pub fn start(self: *Runner) !void {
        if (self.running.load(.monotonic)) return;
        if (self.thread != null) return;
        self.running.store(true, .monotonic);
        self.thread = try std.Thread.spawn(.{}, Runner.runLoop, .{self});
        log.info("区块间隔调度器已启动: {s} (chain={s}, interval={d})", .{ self.cfg.name, self.chain, self.cfg.interval });
    }

    pub fn stop(self: *Runner) void {
        self.running.store(false, .monotonic);
    }

    pub fn deinit(self: *Runner) void {
        self.stop();
        if (self.thread) |t| {
            t.join();
            self.thread = null;
        }
    }

    fn sleepPoll(self: *Runner, total_ms: u32) void {
        var remaining: u32 = total_ms;
        while (remaining > 0 and self.running.load(.monotonic)) {
            const chunk: u32 = @min(remaining, 200);
            std.Io.sleep(self.rpc.io, std.Io.Duration.fromMilliseconds(chunk), .real) catch {};
            remaining -= chunk;
        }
    }

    fn resolveBlockMeta(self: *Runner, block_number: u64) !?BlockMeta {
        const ts_opt = self.database.getBlockTimestamp(self.chain, block_number) catch null;
        const hash_opt = self.database.getChainBlockHash(self.chain, block_number) catch null;
        if (ts_opt != null and hash_opt != null) {
            return .{ .timestamp = ts_opt.?, .hash = hash_opt.? };
        }
        if (hash_opt) |h| self.database.alloc.free(h);

        const data_opt = try self.rpc.getBlockData(block_number);
        const data = data_opt orelse return null;
        defer eth_rpc.Client.freeBlockData(self.rpc.alloc, data);

        self.database.upsertBlock(.{
            .chain = self.chain,
            .block_number = data.number,
            .block_hash = data.hash,
            .timestamp = data.timestamp,
            .miner = data.miner,
            .gas_used = data.gas_used,
            .gas_limit = data.gas_limit,
            .base_fee_per_gas = data.base_fee_per_gas,
            .transaction_count = data.transaction_count,
        }) catch |e| {
            log.warn("区块间隔 {s}: 写入区块缓存 #{d} 失败: {any}", .{ self.cfg.name, block_number, e });
        };

        return .{
            .timestamp = data.timestamp,
            .hash = try self.database.alloc.dupe(u8, data.hash),
        };
    }

    /// 单区块 JS handler 瞬态失败（如 ponder.rpc.call 上游抖动）最多重试次数；
    /// 超过上限后记入 projection_errors 并推进游标，防止确定性脚本 bug 永久卡死调度器。
    const max_handler_retries: u32 = 3;

    fn runLoop(self: *Runner) void {
        const poll_ms: u32 = self.cfg.poll_interval_ms orelse 2000;
        var known_tip: u64 = 0;
        var tip_known = false;
        var retry_block: ?u64 = null;
        var retry_count: u32 = 0;

        while (self.running.load(.monotonic)) {
            const cursor = self.current_block.load(.monotonic);
            const next_b = nextScheduledBlock(cursor, self.cfg.from_block, self.cfg.interval, self.cfg.end_block) orelse {
                log.info("区块间隔 {s}: 已完成至结束区块 {?d}，退出循环", .{ self.cfg.name, self.cfg.end_block });
                self.running.store(false, .monotonic);
                break;
            };

            if (!tip_known or next_b > known_tip) {
                const fetched = self.rpc.getBlockNumber() catch |e| {
                    log.warn("区块间隔 {s}: 获取最新区块失败: {any}", .{ self.cfg.name, e });
                    self.sleepPoll(poll_ms);
                    continue;
                };
                known_tip = if (tip_known and fetched < known_tip) known_tip else fetched;
                tip_known = true;
            }

            if (next_b > known_tip) {
                self.sleepPoll(poll_ms);
                continue;
            }

            const meta_opt = self.resolveBlockMeta(next_b) catch |e| {
                log.warn("区块间隔 {s}: 获取区块 #{d} 元数据失败: {any}", .{ self.cfg.name, next_b, e });
                self.sleepPoll(poll_ms);
                continue;
            };
            const meta = meta_opt orelse {
                log.warn("区块间隔 {s}: 区块 #{d} 元数据为空，稍后重试", .{ self.cfg.name, next_b });
                self.sleepPoll(poll_ms);
                continue;
            };
            defer self.database.alloc.free(meta.hash);

            if (self.js) |js| {
                const guard_txn = self.database.backend_type != .rocksdb;
                var txn_open = false;
                if (guard_txn) {
                    self.database.beginWrite() catch |e| {
                        log.warn("区块间隔 {s}: 开启写事务失败 @ #{d}: {any}", .{ self.cfg.name, next_b, e });
                        self.sleepPoll(poll_ms);
                        continue;
                    };
                    txn_open = true;
                }

                if (js.dispatchBlock(self.cfg.name, next_b, meta.timestamp, meta.hash, self.chain)) |_| {
                    if (txn_open) {
                        self.database.commitWrite() catch |e| {
                            log.warn("区块间隔 {s}: 提交写事务失败 @ #{d}: {any}", .{ self.cfg.name, next_b, e });
                            self.database.rollbackWrite();
                            self.sleepPoll(poll_ms);
                            continue;
                        };
                        txn_open = false;
                    }
                    retry_block = null;
                    retry_count = 0;
                } else |e| {
                    if (txn_open) self.database.rollbackWrite();
                    if (retry_block == next_b) {
                        retry_count += 1;
                    } else {
                        retry_block = next_b;
                        retry_count = 1;
                    }
                    if (retry_count <= max_handler_retries) {
                        log.warn("区块间隔 {s}: JS handler 执行失败 @ #{d} ({d}/{d}): {any}，稍后重试", .{
                            self.cfg.name, next_b, retry_count, max_handler_retries, e,
                        });
                        self.sleepPoll(poll_ms);
                        continue;
                    }
                    log.err("区块间隔 {s}: JS handler 连续失败 @ #{d} 超过 {d} 次 ({any})，跳过该块并继续推进", .{
                        self.cfg.name, next_b, max_handler_retries, e,
                    });
                    retry_block = null;
                    retry_count = 0;
                }
            }

            const next_cursor = next_b +| 1;
            self.current_block.store(next_cursor, .monotonic);
            self.database.upsertSyncState(.{
                .contract_address = self.stateKey(),
                .last_synced_block = next_cursor,
                .status = "running",
            }) catch |e| {
                log.warn("区块间隔 {s}: 更新断点失败: {any}", .{ self.cfg.name, e });
            };

            if (next_b == std.math.maxInt(u64)) {
                self.running.store(false, .monotonic);
                break;
            }
        }

        self.database.upsertSyncState(.{
            .contract_address = self.stateKey(),
            .last_synced_block = self.current_block.load(.monotonic),
            .status = "stopped",
        }) catch |e| {
            log.warn("区块间隔 {s}: 停止时更新断点失败: {any}", .{ self.cfg.name, e });
        };
        log.info("区块间隔调度器已停止: {s}", .{self.cfg.name});
    }
};

test "nextScheduledBlock: 精确命中、区间中恢复、cursor 小于 from_block" {
    try std.testing.expectEqual(@as(?u64, 100), nextScheduledBlock(100, 100, 10, null));
    try std.testing.expectEqual(@as(?u64, 120), nextScheduledBlock(120, 100, 10, null));
    try std.testing.expectEqual(@as(?u64, 110), nextScheduledBlock(101, 100, 10, null));
    try std.testing.expectEqual(@as(?u64, 110), nextScheduledBlock(109, 100, 10, null));
    try std.testing.expectEqual(@as(?u64, 100), nextScheduledBlock(0, 100, 10, null));
    try std.testing.expectEqual(@as(?u64, 100), nextScheduledBlock(99, 100, 10, null));
}

test "nextScheduledBlock: end_block 闭区间边界与越界" {
    try std.testing.expectEqual(@as(?u64, 120), nextScheduledBlock(120, 100, 10, 120));
    try std.testing.expectEqual(@as(?u64, 120), nextScheduledBlock(111, 100, 10, 120));
    try std.testing.expectEqual(@as(?u64, null), nextScheduledBlock(121, 100, 10, 120));
    try std.testing.expectEqual(@as(?u64, null), nextScheduledBlock(111, 100, 10, 119));
    try std.testing.expectEqual(@as(?u64, null), nextScheduledBlock(50, 100, 10, 99));
}

test "nextScheduledBlock: interval 为 0 时夹紧为 1" {
    try std.testing.expectEqual(@as(?u64, 100), nextScheduledBlock(50, 100, 0, null));
    try std.testing.expectEqual(@as(?u64, 105), nextScheduledBlock(105, 100, 0, null));
    try std.testing.expectEqual(@as(?u64, null), nextScheduledBlock(106, 100, 0, 105));
}

test "nextScheduledBlock: 接近 maxInt(u64) 不溢出" {
    const max_u64 = std.math.maxInt(u64);
    // 下一计划区块超过 maxInt(u64) → 返回 null 而非回绕
    try std.testing.expectEqual(@as(?u64, null), nextScheduledBlock(max_u64 - 2, 0, 10, null));
    try std.testing.expectEqual(@as(?u64, null), nextScheduledBlock(max_u64, max_u64 - 5, 10, null));
    // 精确落在 maxInt(u64) → 返回 maxInt(u64)
    try std.testing.expectEqual(@as(?u64, max_u64), nextScheduledBlock(max_u64, max_u64 - 10, 10, null));
    try std.testing.expectEqual(@as(?u64, max_u64), nextScheduledBlock(max_u64 - 1, max_u64 - 10, 10, max_u64));
}

test "Runner.init: 合成状态键与 SQLite 断点恢复" {
    const alloc = std.testing.allocator;
    var backend = std.Io.Threaded.init(alloc, .{});
    defer backend.deinit();
    const io = backend.io();

    const db_cfg = db.DatabaseConfig{
        .db_type = "sqlite",
        .db_name = ":memory:",
        .wal_mode = true,
        .busy_timeout_ms = 5000,
        .max_connections = 4,
    };
    var database = try db.Client.init(alloc, &db_cfg);
    defer database.deinit();
    try database.migrate();

    const rpc_cfg = config.RpcConfig{
        .url = "",
        .retry_count = 0,
        .retry_delay_ms = 0,
        .request_timeout_ms = 0,
        .max_concurrent = 0,
    };
    var rpc = eth_rpc.Client.init(alloc, io, &rpc_cfg);
    defer rpc.deinit();

    const blk_cfg = config.BlockIntervalConfig{
        .name = "hourly_price",
        .interval = 300,
        .from_block = 1000,
        .end_block = 5000,
        .poll_interval_ms = 500,
        .chain = "ethereum",
    };

    // 首次初始化：无断点，回退到 from_block
    var r1 = try Runner.init(alloc, &rpc, &database, null, &blk_cfg, "ethereum");
    defer r1.deinit();
    try std.testing.expectEqualStrings("block:hourly_price", r1.stateKey());
    try std.testing.expectEqual(@as(u64, 1000), r1.getCurrentBlock());

    // 写入断点后重新初始化：应恢复到持久化的游标
    try database.upsertSyncState(.{
        .contract_address = "block:hourly_price",
        .last_synced_block = 1601,
        .status = "running",
    });
    var r2 = try Runner.init(alloc, &rpc, &database, null, &blk_cfg, "ethereum");
    defer r2.deinit();
    try std.testing.expectEqualStrings("block:hourly_price", r2.stateKey());
    try std.testing.expectEqual(@as(u64, 1601), r2.getCurrentBlock());
}
