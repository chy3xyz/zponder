# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.10.0] - 2026-12-24

### Added
- **定时块触发器 `[[blocks]]`**：`ponder.on("<name>:block", ...)` 按 `interval` 周期触发
  handler（`src/block_interval.zig`），支持 `end_block` 范围停机；单次 dispatch 失败最多
  退避重试 3 次，避免 RPC 抖动直接跳块。
- **`ponder.rpc.call`**：handler 内直接 `eth_call` 读取链上状态，历史区块结果写入
  `call_cache`（按链名 + 小写地址 + calldata + 返回类型 + 区块号隔离），命中零 RPC。
- **`end_block`**：索引器扫完闭区间后落库 `sync_state.status = "stopped"` 并正常退出。
- **`GET /ready` 就绪探针**：索引器处于 `running`、已追平链尖且滞后 ≤ 2 块时返回 200，
  否则 503；`/ready`、`/api/v1/ready`、`/health` 免 Bearer 鉴权，便于 K8s 探针。
- **`zponder serve`**：只读 API 模式（不跑索引器，只提供 REST / GraphQL / SSE），
  与 `/events/*` 的已配置 schema 兼容。
- **退出码 `75`**（EX_TEMPFAIL）：熔断打开、`WouldBlock`、RPC 限流等临时性错误，便于
  进程管理器区分"应重试"与"配置错误"。
- **JSON-RPC 2.0 批量请求**：`getBlocksDataBatch` 一次取多个块的时间戳，不支持 batch 的
  节点自动降级为逐个请求；2,000 块的时间戳预取从 2,005 次 HTTP 降到 25 次。
- **PostgreSQL 批量事务写库**：索引器与 `log_cache` 重放按 256 条/批提交，50k 本地重放
  从 ~11k 提升到约 52k events/s。
- **ABI 地址统一小写归一化**，解码与 `event_*` 表 `contract_address` 保持一致。

### Changed
- **安全相关的行为变更（升级前请检查）**：
  - `GET /pages/:name` 仅接受 `[A-Za-z0-9_-]` 的页面名，含 `.`、`/` 的请求返回 400。
  - `/pages/*` 与 GraphQL 代理的 `Access-Control-Allow-Origin` 现遵循 `[http].cors_origins`
    （此前硬编码 `*`）。
  - `/stream` 与 `/api/v1/stream` 的 SSE 并发上限为 64，超出返回 503（不再占满 REST 的 256 连接）。
  - QuickJS 堆上限 128 MB、调用栈上限 1 MB；超限的 handler 抛错而不是拖垮进程。
  - `ponder.http` 的 `c.status` 仅接受 100–599；含 CR/LF 的响应头被丢弃。
- 启动日志中的 RPC URL 脱敏为 `scheme://host[:port]/***`，不再打印 API Key。

### Fixed
- **GraphQL `contractCall` 缓存命中路径的 Use-After-Free / Double-Free**：缓存字符串被
  zgraphql 接管却又被提前释放；现改为复制给 zgraphql，并用来源分配器释放。
- **`{#include}` 路径穿越与内存泄漏**：模板 include 只允许 `pages/` 下的相对路径（禁止 `..`、
  绝对路径、反斜杠），读取内容后正确释放。
- **GraphQL 鉴权代理**：此前单线程同步处理，一个不发数据的连接即可永久阻塞 GraphQL；现改为
  有界并发（128）+ 30 秒读写超时。转发目标必须是单个 `/` 开头的路径，阻断 `@host` 形式的
  authority 注入（SSRF）。
- **链上字符串未转义**：Webhook 载荷与 SSE `data:` 的字段统一 JSON 转义，`\n\n` 等字符无法
  分裂 SSE 帧或注入伪造字段。SSE `event:` 名剥离控制字符。
- **Webhook 载荷结尾多一个 `}`** 导致接收方 JSON 解析失败。
- **`eth_call` 参数注入**：`to` 必须是 42 位十六进制地址，`data` 必须是偶数长度的 `0x` hex，
  `ponder.rpc.call` 同步校验。
- **自定义查询缓存键碰撞**：参数值含 `:` 时不同参数可能命中同一缓存；现改为长度前缀编码。
- **REST JSON 拼接转义补全**：`/balance`、`/health`、`/dashboard` 对名称与地址做 JSON 转义。
- **`add-script` 路径穿越**：脚本名仅允许字母、数字、`_`、`-`。
- `ponder.rpc.call` 的 `call_cache` 键加入链名前缀，多链同地址同区块不再串缓存。

## [0.9.1] - 2026-11-06

### Added
- **`[[templates]]` 支持 `filters`**（与 `[[contracts]]` 同语法），作用于该模板地址集合
  里的全部事件；不能按单个 clone 分别过滤。
- **模板 ABI 可经 Etherscan 自动获取**：可选 `abi_address` + `global.etherscan_api_key`，
  在 `abi_path` 为空时拉取该"代表地址"的 ABI 并缓存（EIP-1167 代理若只返回空 ABI，
  请改填实现地址）。
- **Ponder 兼容别名**：`event.transaction.hash`、`event.log.logIndex`，与扁平的
  `transactionHash` / `logIndex` 并存，从 Ponder 迁移的 handler 可直接使用。
- **SSE 载荷新增 `block_timestamp`**；`/health` 增加 `ready` 与每个索引器的 `lag_blocks`；
  `/metrics` 增加 `zponder_indexer_running` 与 `zponder_dead_letters`。
- `zponder check` 对 `[[queries]]` 的 SQL 做 prepare-only 干跑（不取数），列名写错、
  参数个数与占位符不符、别名误用提前到校验期暴露。
- npm `postinstall` 安装后实跑 `zponder version`，装到坏包直接失败并给出提示。
- CI：`test.yml` 增加 macOS job 与 ReleaseFast 构建（push/PR 触发；ReleaseFast 构建能
  抓住测试构建不分析 `main()` 而漏掉的类型错误）。
- 新增端到端 `examples/local-demo/reorg-wss-demo`（真实分叉回滚 + WSS 断线重连），
  launchpad demo 断言扩到 A13（SSE 字段、health、metrics）。

### Fixed
- **链尖块漏扫**：主循环把 `current >= latest_block` 当追平，而 `current_block` 是
  "下一个待同步块"，导致 tip 块在链静止时永远不被索引（e2e 实测 4 个事件只落 3 个），
  切 WSS 也提前一块。现与 `bridgeToTip` 共用 `cursor <= latest` 判定。
- 启动 RPC 不可达从「warn 后继续」改为「4 次退避重试后中止」（此前会 running 但零索引）。
- 启动失败回卷时也会停止工厂子索引器（此前只在优雅退出分支停止）。
- `add-script` 生成的模板删掉并不存在的 `context.webhook` / `context.sse` 示例
  （handler 只接收 `event` 一个参数），改为真实 `ponder.db` 示例。

## [0.9.0] - 2026-10-21

### Added
- **Raw log cache (`database.log_cache = true`)**: persists `eth_getLogs` results and covered `[from_block, to_block]` intervals in `sync.chain_logs` and `sync.chain_log_ranges` (attached `.sync.db` file on SQLite; `sync` schema on PostgreSQL). Replays and restarts read covered ranges locally without calling `eth_getLogs`.
- **Single-block overflow recovery**: when a single block hits the 10,000-log page limit or `-32005`, the indexer bisects the address filter, bisects the `topic0` filter, and falls back to `eth_getBlockReceipts` when a single address and single topic still overflow.
- **Full ABI decoding for arrays, tuples, and signed ints**:
  - Event inputs and function outputs with `"type": "tuple"` and `components` canonicalize to `(T1,T2,...)`, `(T1,T2)[]`, or `(T1,T2)[k]`, and event `topic0` hashes the canonical signature.
  - `decodeLog` decodes fixed arrays, dynamic arrays, and static or dynamic structs into JSON array strings.
  - `decodeCallResult` and `decodeSingleOutput` decode multi-output tuples, single dynamic struct outputs, arrays, and two's-complement signed `int*` returns.
- **Template multi-subscription WebSocket live mode**: template indexers split active clone addresses into slices of `max_addresses_per_request` (default `200`) across multiple `eth_subscribe("logs")` subscriptions, recover logs pushed during subscription handshakes over HTTP, and resubscribe when new clones are discovered.
- **Network read and write timeouts**:
  - HTTP JSON-RPC applies `request_timeout_ms` via per-request `Io.operateTimeout`.
  - WebSocket live sessions enforce a 120-second idle read timeout (`ws_rpc.idle_timeout_ms`) when `request_timeout_ms > 0`.
  - HTTP server connections enforce `read_timeout_ms` and non-blocking `write_timeout_ms` deadlines.
- **Bearer token authentication (`[http].api_token`)**: protects REST and GraphQL routes with `Authorization: Bearer <token>` while keeping `GET /health` and CORS preflight open.
- **User schema tables (`[global].schema_path`)**: migrates `user_*` tables from `.zp` definitions and serves primary-key lookups at `GET /user/:table/:pk`.
- **Dead-letter backoff and observability**: `raw_logs` tracks `attempts` and exponential-backoff `retry_after` (`1s` to `256s`), surfaced in `/health` (`dead_letters`) and `/metrics` (`zponder_dead_letters`).
- **Documentation site (`zdoc`)**: added `docs/index.md` and `docs/.zdoc-theme/site.yaml` and rewrote the documentation suite in English for `zdoc docs`.

### Fixed
- **Transactional handler execution and reentrant DB write lock**: `processLog` wraps event insertion, ERC-20 balance updates, and `ponder.db.exec` writes in one transaction guarded by a reentrant pthread mutex (`write_mu`), rolling back on handler failure.
- **Reorg reconciliation across cache, projections, and factory children**: `rollbackTo` trims `sync.chain_logs` and `sync.chain_log_ranges`, deletes `blocks` and `proj_*` rows from the fork block in one transaction, drops factory children discovered at or after the fork, and rewinds earlier children.
- **WebSocket live cursor and gap handling**: `bridgeToTip` scans the tip block when `cursor == latest`, `fillLiveGap` backfills skipped blocks over HTTP before processing live logs, and out-of-order live logs never rewind `last_synced_block`.
- **Graceful shutdown**: `main` stops and joins the GraphQL server, HTTP server, parent indexers, and factory child threads before closing the database.

## [0.8.6] - 2026-10-13

### Added
- **JS 事件对象新增 `event.transactionHash` / `event.logIndex`**，SSE 载荷同步新增
  `tx_hash` / `log_index`：投影表可以用 `(tx_hash, log_index)` 作真实主键，成交记录
  终于能跳区块浏览器（此前只能拿合成键）。
- **`[[factories]]` 新增 `from_template` 发现源**：以某个模板地址集合里的事件作为
  发现源（与 `address` 互斥），用于「地址只有被发现的合约自己知道」的场景 —— 例如
  曲线 clone 发出 `LiquidityMigrated(pair)`，pair 地址因此能进第二个模板。一个发现源
  可以挂多条规则（`Indexer.factory_idxs` 改为列表），事件不再只喂第一条。
- demo（`examples/local-demo/launchpad-demo`）：新增 `Pair.sol` 与 `Paired` 事件，
  端到端验证「clone 事件 → 第二个模板」；断言扩到 A1–A10。

### Changed
- **RocksDB / PostgreSQL 变为可选构建特性**（`-Drocksdb=false -Dpostgres=false`，默认
  开启）。关闭时对应后端在启动时明确报错，且**不再链接** librocksdb / libpq。
  npm 预编译二进制改用该模式构建 —— 此前它们动态依赖构建机上的 `librocksdb.11.dylib`
  与 `libpq.5.dylib`，在干净机器上直接 dyld 失败，等于不可用（实测 `zponder@0.8.5`
  的 darwin-arm64 二进制）。
- CI 新增发布门禁：构建后先跑 `zponder version`，再用 `otool -L` / `ldd` 断言二进制
  不依赖 rocksdb/libpq（只"能跑"不算证据 —— runner 上恰好装了这些库时发现不了）。
- `version` 横幅的特性列表按构建实测输出；`scripts/build-all-targets.sh` 交叉编译同样
  关闭两个可选后端。

## [0.8.5] - 2026-10-12

### Fixed
- **`zponder install` / `zponder add-script` 失败时退出码恒为 0**：install 复制二进制
  失败是 `log.err` + 裸 `return`；add-script 建不了 `handlers/` 目录时是完全静默的
  `catch return`（连日志都没有）。现在都会报错并返回非 0 退出码，createFile /
  写入模版文件失败同样处理（写入失败原来也没带文件名）。
- CLI 子命令的失败退出统一走 `exitOnFailure()`：失败细节由子命令写进日志，这里只负责
  置退出码，不让 `main` 返回 error —— 这类失败属于用户/环境问题，不需要 Zig 的错误
  返回栈。`cmdCheck` 的内联 catch 也收敛到这里，语义只定义一处。

### Changed
- `install` 复制失败时错误信息补上**源**路径与 `zig build` 提示（原来只报目标路径，
  二进制尚未编译时看不出是源缺失）。

## [0.8.4] - 2026-10-12

### Fixed
- **启动失败回卷时的段错误（`0xaaaaaaaaaaaaaaaa`）**：`main` 里索引器的清理 defer
  （`stop` + join 线程）注册在 `script_eng` / `js_eng` / `event_bus` / `TemplateRegistry`
  之前，而 defer 是 LIFO —— 回卷时先释放引擎与注册表，之后才 join 仍在回调的索引器
  线程，线程读到填过 `0xaa` 的已释放内存。触发条件是 `start()` 之后的任何启动失败
  （HTTP 端口被占用、`host` 非法导致 bind 报 `InvalidAddress`、
  `validateThenStartIndexers` 中途失败）；与 `[[factories]]`/`[[templates]]` 无因果
  关系，纯 `[[contracts]]` 配置在端口被占用时同样 3/3 崩溃。
- **TOML 行内注释未被剥离**：`host = "127.0.0.1" # 备注` 会把注释并进值里（引号配对
  失败当字面量）→ 解析出非法地址；`[[contracts]] # 注释` 会让节头失效、后续键值静默
  归到上一个节；`events = [...] # 注释` 会让数组退化成单值。现在按引号感知剥离
  （含 `"""` 多行字符串与转义），`trim` 同时兼顾 CRLF 的 `\r`。
- **未闭合的数组字面量**（`events = ["Transfer"`、多行数组写法）此前静默降级成一个叫
  `["Transfer` 的事件名 —— 永远匹配不到日志，而校验还报"正常"；现在报
  `InvalidArraySyntax`。仓库自带的 `config-busd.toml` 多行 `filters` 即属此类（此前被
  静默忽略，过滤器从未生效），已改为单行。
- **解析中途出错的泄漏**：`loadFromString` 在解析中途返回错误时，"正在拼装"的
  `current_contract` / `current_query` / `current_dashboard(+widgets)` /
  `current_factory` / `current_template` 不在任何 `errdefer` 管辖内，整份泄漏；此外
  `contracts` 的 `errdefer` 漏了 `filters`。现在按类型抽出 `deinit` 并复用，
  五处 `errdefer` 与 `Config.deinit` 共用同一份释放逻辑。
- `zponder check` 失败时退出码恒为 0 → 现在非 0（CI 才能把"校验没过"当成失败）。

### Changed
- ABI 文件缺失从"WARN 后继续"改为启动/校验期快速失败，错误信息带出问题的那条
  `abi_path`。此前该合约既不建事件表、`processLog` 又会整条跳过它的所有日志（连
  `raw_logs` 死信表都不写），而 `check` 仍报"ABI 解析正常"。
- HTTP 服务启动失败打印 `host:port` 与处置建议，不再只留一行 `error: AddressInUse`
  加 Zig 错误返回栈。
- 非 UTF-8 的 JS handler 在加载前预检并给出转码提示（QuickJS 只会说
  `invalid UTF-8 sequence`）；合法 UTF-8 中文注释不受影响。

## [0.8.3] - 2026-10-12

### Added
- **`ponder.db` 业务投影 API**：JS handler 内 `ponder.db.exec/query` 参数化写读派生表
  （SQLite/PostgreSQL；RocksDB 无 SQL 明确报错）。支持 number/string/boolean/null/
  ArrayBuffer 全类型绑定与结果映射。
- **投影表重组级联回滚**：`proj_` 前缀 + `block_number` 列的约定表，在
  `rollbackFromBlock` 事务内按 `block_number >= fork_point` 级联删除。
- **`event.block.timestamp`**：事件对象携带链上区块时间，有 JS handler 时按需拉取
  并缓存（无 handler 零额外 RPC），K 线/时序投影不再依赖 `track_blocks`。
- `zponder_projection_errors_total` 指标；handler 抛错与 SQL 失败均记录日志并可观测。
- 示例 `examples/handlers/erc20_projection.js`（逐笔明细 + 每块 K 线聚合）。
- **事件表新增 `contract_address` 列与新唯一键**：`UNIQUE(contract_address, tx_hash, log_index)`
  取代 `UNIQUE(tx_hash, log_index)`，并加 `(contract_address, block_number)` 索引；同一
  tx/log 在不同合约下不再互相顶掉。老库幂等迁移：SQLite 重建事件表并回填地址，
  PostgreSQL 走 `ALTER TABLE ADD COLUMN` + 唯一约束 DROP/ADD。
- **`[[templates]]` 配置段 + 模板索引器**：一个 Indexer 持动态 clone 地址集合，一套
  `event_{模板名}_{事件}` 表承载全部 clone；`LogFilter` 支持地址数组，一次 `eth_getLogs`
  覆盖多地址；新地址从发现区块补扫后并入主循环。
- **模板地址集合持久化**：`template_addresses(template, address, from_block, backfilled)`
  （`PRIMARY KEY (template, address)`），重启恢复地址集合与补扫进度。
- **`[[factories]]` 新增 `template_name`**：指向 `[[templates]]`，与 `child_abi_path` 互斥；
  命中时把发现的子地址喂给模板，不再为每个 clone 建子索引器。
- **按地址查询/返回**：REST `GET /events/:contract/:event?address=0x…`；
  GraphQL `latestEvents(..., address: String)` 且 `Event.contractAddress: String!`。
- **JS handler `event.contractAddress` 与 SSE `contract_address`**：事件对象新增地址字段，
  SSE `/stream` 载荷同步携带。
- **launchpad 模板验收示例**：`examples/local-demo/launchpad-demo/`（工厂 + 3 clone，
  证明只产生一套 `event_curve_*` 表且按地址可区分）。
- **`[[templates]].max_addresses_per_request`**（默认 200）：主 sweep 按地址数分块
  发 `eth_getLogs`，避免几千 clone 时单请求超 RPC 上限。
- **工厂↔模板启动期一致性校验**：反向校验模板的 `factory_name`、拒绝重复工厂地址，
  避免错配时"进程显示 running 却零索引"。

### Changed
- **`autoMigrateContract` 变为 4 参**（末参 `contract_address`）：单合约传合约地址，
  模板模式传 `""`；调用方需同步签名。
- **老事件表迁移会重建表**（SQLite）：首次启动对老库就地重建并回填 `contract_address`，
  幂等，仅执行一次。
- 老 factory（`child_abi_path` 逐个 clone 建子索引器）行为保留不变；但对几千 clone 的
  场景推荐改用模板模式（单表多地址，避免每 clone 一张表/一个线程）。

### Fixed
- **PG 悬垂切片**：`queryEventLogsPG` 的参数格式化结果此前放在块作用域的栈数组
  `[21]u8` 里，函数返回后切片失效，调用方读到已回收栈帧，导致块号/分页条件静默错乱；
  现改用与 `params` 同生命周期的 arena。
- **`ponderQuerySqlite` / `ponderQueryPG` 行内部分填充泄漏**：多列映射中途分配失败时，
  当前行已 dupe 的列名/值未释放；现按已填充计数清理。
- **工厂子索引器悬垂 `*ContractConfig`**：`ChildIndexer` 先在栈上建再拷贝进堆，
  同步线程与 `idx.contract` 指向函数返回后失效的栈帧；现将子索引器直接建在堆上。
- **RocksDB 静默忽略地址过滤**：带 `address` 的查询在 RocksDB 后端（其 key 不含地址列）
  此前静默返回全量，现与模板模式一致明确返回 `error.UnsupportedOperation`。
- **C 字符串终止符越界读取（多处）**：`config.db_name` 等 Zig 切片直接以 `.ptr`
  传给 `sqlite3_open_v2` / `sqlite3_exec` / `rocksdb_open` / `PQconnectdb` / `PQexec`，
  这些 C API 按 NUL 结尾解析，切片无终止符时会读到越界内存——表现为随机
  `DatabaseOpenFailed (CANTOPEN)`、构造失败等布局相关故障。现统一复制并补终止符，
  并加回归测试覆盖。
- JS 事件 handler 抛出的异常此前被静默吞掉，现记录 `log.err` 并计入指标。
- **重复事件日志静默去重**：分块请求或补扫重叠导致的重取，此前会因唯一键冲突走入
  错误路径并往 `raw_logs` 写死信行（该表语义是"未被静默丢弃的日志"）；现
  `insertEventLog` 返回"是否真的新插入"，重复时整体跳过状态更新与回调——
  既不污染死信表，也不会二次执行 handler（投影不会重复累加）。

## [0.8.2] - 2026-10-05

### Changed
- zgraphql 依赖引用改为 **`git+https` URL 直连**（build.zig.zon 内
  `#fa62443…` commit 锁定 + 内容哈希校验），取代拷贝式 vendor 目录与
  git submodule；`zig fetch` 原生支持，clone 无需 `--recursive`。

## [0.8.1] - 2026-10-04

### Changed
- **zgraphql 0.7.0 → 0.8.0**：并发 sibling-field 执行（无 API 变更）；改为 vendor 到
  `vendor/zgraphql-0.8.0/` 本地路径，规避 GitHub tarball 哈希不稳定导致的重复下载失败。
- **QuickJS-ng 0.15.1 → 0.17.0**：vendored C 源码整体替换（register-based regexp 引擎、
  多个 UAF/越界修复）；移除残留的 `-DCONFIG_VERSION="0.8.0"` 编译定义（0.17.0 已不使用）。
- **发布 CI 修复**：改用 Zig 0.17.0 稳定版（旧 dev 构建已从 ziglang.org/builds
  下架导致 404）；本地依赖在 build.zig.zon 中使用 `.path` 字段（0.17.0 稳定版
  不接受相对路径 `.url`）。

## [0.8.0] - 2026-08-13

### Added
- **`ponder.http` 完整框架**（Hono 风格自定义 HTTP 端点，在 JS handler 内定义）：
  - `get/post/put/delete` 路由，`use` 中间件洋葱模型（`next()` 前进）
  - `c.req.param/query/body`、`c.json/c.text`、`c.status/c.header`
  - handler 异常返回 500（含错误信息），Content-Type 区分 JSON/文本
- **业务示例**：DEX Swap 价格、ERC20 鲸鱼、NFT 追踪、自定义 API + middleware 鉴权
  （`examples/handlers/`），文档与实现 API 完全对齐。

### Fixed
- `jsUndefined` 返回 int 0 而非 undefined，破坏 `=== undefined` 判断。
- `event_bus.Event.clone` OOM 时泄漏已 dupe 的前序字段/名称。

## [0.7.0] - 2026-08-13

### Added
- **GraphQL Subscription**：新增 `Subscription.newBlocks`（WebSocket `graphql-transport-ws`），
  实时推送索引器同步到的最新区块号。
- **SSE 实时事件流**：新增线程安全事件总线（`event_bus.zig`），`/stream` 现在持续推送
  索引器解码的事件（此前只发 `connected` 就断开）。
- **QuickJS `ponder.on` handler 引擎**：注入全局 `ponder` 对象，`ponder.on("Contract:Event", fn)`
  注册的 JS handler 现在会在事件到达时真实执行（此前 `ponder is not defined`）。
- **`contractCall` 真实返回类型**：从合约 ABI 解析函数返回类型（单返回/多返回 tuple），
  替代硬编码 `uint256`。
- **Metrics 增强**：`/metrics` 新增 `zponder_rpc_requests_total`、`zponder_rpc_errors_total`、
  `zponder_indexer_lag{contract}`。
- **`dev` 子命令**：强制 debug 日志级别运行。
- **CI**：`publish.yml` 增加 `zig build test`。

### Changed
- **zgraphql 0.4.0 → 0.7.0**：适配 `Value` API（`deinit`/`toJson` 显式 allocator）；
  移除 WS `user_data` workaround（0.4.1 已修复）。

### Fixed
- **SQLite 写连接线程安全**：写连接此前无 `FULLMUTEX`，多索引器线程并发写会数据竞争；
  现以 `SQLITE_OPEN_FULLMUTEX` 打开。
- **ABI 解码溢出**：恶意/畸形链上数据（超大 `u256` 偏移/长度）此前会导致 `@intCast` panic；
  转换前加边界检查。
- **GraphQL `latestEvents.offset` 溢出**：无上限的 `@intCast(i64→u32)` 在超大输入时 panic。
- **webhook `enqueueEvent` OOM 泄漏**：dupe/append 失败路径未释放已分配的 payload。
- **WSS 多合约并发崩溃**（0.6.2 续）：RPC 请求互斥锁改为有界等待（futex 唤醒丢失导致
  单索引器永久卡死）。
- **`check` 退出 Bus error**：`cors = true` 释放静态字面量（0.6.2 续）；`cmdCheck` RPC 客户端泄漏。

## [0.6.2] - 2026-08-08

### Fixed
- **WSS 多合约并发崩溃（segfault / abort）**：`std.http.Client` 非线程安全，
  多个索引器线程并发调用 `eth_rpc.Client.rpcCall` 造成数据竞争（TLS 初始化
  失败、崩溃）。RPC 请求现通过 `std.Io.Mutex` 串行化。
- **`zponder check` 退出 Bus error**：`config.toml` 的 `cors = true` 把字符串
  字面量 `"*"` 存入 `cors_origins`，`deinit` 时释放静态内存。现改为 dup 内容；
  并修复 `cmdCheck` 未释放 RPC 客户端（TLS 连接泄漏）。
- **SQLite 并发写偶发 ExecFailed**：初始化未设置 `PRAGMA busy_timeout`
  （默认 0，锁竞争时立即失败）。现从配置设置（默认 5000ms）。

### Changed
- `zponder check` 成功路径现在可干净退出（此前 Bus error，退出码非 0）。

## [0.6.1] - 2026-08-07

### Changed
- **升级 zgraphql 至 v0.4.0**：
  - 依赖从本地路径引用（`../zgraphql`）改为锁定 GitHub 发布包（`.url` + `.hash`），
    实现可复现构建（克隆即构建、版本可审计）。
  - v0.4.0 为纯修复版本：APQ use-after-free / 双重释放、QueryCache 线程安全
    （原为无锁实现）、Response Cache 泄漏、跨请求执行器变量泄漏、mutation
    错误缓存等。
  - **错误可观测性**：GraphQL 错误响应现在包含具体错误名与 `locations`
    （line/column），替代 v0.3.1 的泛化 "Execution error"。
- 修复测试收集缺口：`src/root.zig` 测试块补全 8 个模块强制引用
  （cache / rocksdb / pg / etherscan / template / dashboard / graphql / factory），
  这些模块的测试此前从未被执行。测试总数 77 → 82，全部通过。
- `build.zig`：`mod` 模块补 `build_options` 导入，与 exe 模块保持一致。

### Added
- `src/graphql.zig` 单元测试：
  - 纯函数校验逻辑（`isValidTableName` / `isValidMethodSignature` / `extractReturnType`）
  - Schema 构建与 resolver 挂载完整性
  - 端到端执行（zgraphql v0.4.0 解析 → 验证 → 执行 → JSON 序列化）

### Verified
- `zig build` 清缓存全新构建通过（依赖来自 v0.4.0 发布包）
- `zig build test`：82/82 通过
- 真实进程端到端：`zponder start` 后
  - `{ health version }` → `{"data":{"health":"ok","version":"0.6.1 (…)"}}`
  - `{ unknownField }` → `{"errors":[{"locations":[{"column":16,"line":1}],…}]}`
    （v0.4.0 `locations` 行为确认生效）
