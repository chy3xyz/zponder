//! zponder - 基于 Zig 的以太坊事件索引器
//!
//! 核心模块根文件，重新导出所有公共 API。

const std = @import("std");

pub const config = @import("config.zig");
pub const log = @import("log.zig");
pub const utils = @import("utils.zig");
pub const abi = @import("abi.zig");
pub const eth_rpc = @import("eth_rpc.zig");
pub const ws_rpc = @import("ws_rpc.zig");
pub const db = @import("db.zig");
pub const indexer = @import("indexer.zig");
pub const http_server = @import("http_server.zig");
pub const cache = @import("cache.zig");
pub const rocksdb = @import("rocksdb.zig");
pub const pg = @import("pg.zig");
pub const etherscan = @import("etherscan.zig");
pub const template = @import("template.zig");
pub const dashboard = @import("dashboard.zig");
pub const graphql = @import("graphql.zig");
pub const factory = @import("factory.zig");
pub const webhook = @import("webhook.zig");
pub const auth = @import("auth.zig");
pub const script_engine = @import("script_engine.zig");
pub const js_engine = @import("js_engine.zig");
pub const user_schema = @import("user_schema.zig");
pub const chain_clients = @import("chain_clients.zig");
pub const log_cache = @import("log_cache.zig");
pub const block_interval = @import("block_interval.zig");

test {
    _ = config;
    _ = utils;
    _ = abi;
    _ = eth_rpc;
    _ = ws_rpc;
    _ = db;
    _ = indexer;
    _ = http_server;
    _ = cache;
    _ = rocksdb;
    _ = pg;
    _ = etherscan;
    _ = template;
    _ = dashboard;
    _ = graphql;
    _ = factory;
    _ = webhook;
    _ = auth;
    _ = script_engine;
    _ = js_engine;
    _ = user_schema;
    _ = chain_clients;
    _ = log_cache;
    _ = block_interval;
}
