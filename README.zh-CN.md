# pg_query_progress

[English](README.md) | **简体中文**

*本文档是 [README.md](README.md) 的简体中文翻译；如两者有出入，以英文版为准。*

为**任意 PostgreSQL 查询**（`SELECT`、`INSERT`、`UPDATE`、`DELETE`、`MERGE`）在运行过程中实时提供按代价加权的**进度条与完成百分比估算**：进度条直接**渲染在你自己的 psql 会话里**（以 NOTICE 帧输出，不需要第二个窗口），并且可以在任何其他会话中通过 SQL 视图读取。支持 PostgreSQL 15-18。

[![CI](https://github.com/ken19990709/pg_query_progress/actions/workflows/ci.yml/badge.svg)](https://github.com/ken19990709/pg_query_progress/actions/workflows/ci.yml)
[![PostgreSQL](https://img.shields.io/badge/PostgreSQL-15--18-336791?logo=postgresql&logoColor=white)](#兼容性)
[![License](https://img.shields.io/badge/License-PostgreSQL-336791)](LICENSE)

![pg_query_progress 在 psql 中的实时进度条](assets/demo.gif)

* [功能与动机](#功能与动机)
* [与其他工具的对比](#与其他工具的对比)
* [用 Docker 快速体验](#用-docker-快速体验)
* [效果展示](#效果展示)
* [兼容性](#兼容性)
* [安装](#安装)
* [快速上手](#快速上手)
* [GUC 参数参考](#guc-参数参考)
* [工作原理](#工作原理)
* [已知限制](#已知限制)
* [测试](#测试)
* [性能测试方法](#性能测试方法)
* [参与贡献](#参与贡献)
* [许可证](#许可证)

## 功能与动机

对于一条普通的 `SELECT` 或 `UPDATE`，PostgreSQL 没法告诉你工作已经完成了多少：十亿行上的计数、为排序供数的大范围扫描、要跑上几分钟的批量 `INSERT ... SELECT`，从外面看全都一个样——你只能盯着转圈的加载指示器干等，直到行数据返回。

pg_query_progress 填补了这一空白。它用一个轻量的计数钩子包装执行器的逐节点元组循环，借助优化器自身的代价模型把各节点的行数换算成按代价加权的进度比例，再把结果发布到共享内存，任何会话都可以读取：

```sql
SELECT pid, state, round(progress::numeric, 3) AS progress,
       nodes_done, nodes_total, tuples_processed, parallel
FROM pg_query_progress;
```

```
  pid   |  state   | progress | nodes_done | nodes_total | tuples_processed | parallel
--------+----------+----------+------------+-------------+------------------+----------
 424242 | running  |    0.612 |          3 |           5 |        612400012 | t
```

同样的数字还可以直接渲染成进度条，写进正在运行的会话的 NOTICE 流（psql 会把它们打印到 stderr），因此一个普通的 `psql` 无需任何第二条连接就能显示实时进度条。

## 与其他工具的对比

内置工具回答的是另外一些问题：

| 工具 | 何时能看到 | 你能得到什么 | 覆盖的语句 |
|---|---|---|---|
| `pg_stat_activity` | 运行期间 | 状态、等待事件、查询文本——没有进度百分比 | 所有语句 |
| `pg_stat_progress_vacuum` / `_analyze` / `_cluster` / `_create_index` / `_copy` / `_basebackup` | 运行期间 | 阶段 + 计数器，仅限那几个特定命令 | 仅这些命令 |
| `EXPLAIN (ANALYZE)` | 查询结束之后 | 精确的计划 + 实际计时 | 任意语句 |
| `auto_explain` | 执行完毕后，位于服务器日志中 | 慢查询的计划 + 耗时 | 任意语句（仅用于日志记录） |
| **pg_query_progress** | 运行期间 | 按代价加权的完成百分比、会话内的动画进度条、跨会话视图 | 顶层 `SELECT` + `INSERT`/`UPDATE`/`DELETE`/`MERGE` |

为了让这份对比保持公允：

- 进度是基于优化器代价模型的估算（按节点代价加权的行数），并非精确测量；计划排空时会强制到达终值 100%。
- 该库必须在服务器启动时通过 `shared_preload_libraries` 加载（共享内存就是在那时分配的）；只用一次普通的 `LOAD` 是不够的。
- 实测的典型开销为每分钟查询时间不到一秒，最坏情况下的热点计划形态也只有低个位数的百分比（参见[性能测试方法](#性能测试方法)）。

## 用 Docker 快速体验

看到进度条最快的方式：使用已发布的镜像，其中自带 PostgreSQL 18，已预加载本扩展，并会在首次启动时构建演示 schema。

```sh
docker run -d --name pgqp -e POSTGRES_PASSWORD=postgres -p 5433:5432 \
    ghcr.io/ken19990709/pg_query_progress:latest
```

首次启动会运行 `initdb` 并构建演示表（几百万行；请预留约 20 秒）。然后运行演示查询——它用 `pg_sleep` 控制节奏，在任何硬件上都大约耗时 8 秒，好让进度条有时间原地播放动画：

```sh
psql -h localhost -p 5433 -U postgres \
    -c "SET pg_query_progress.bar = on;" \
    -c "SELECT count(*) FROM pace s, LATERAL (SELECT pg_sleep(0.04), s.k + 1 AS v) sub;"
```

在它运行期间，从第二个会话观察同一个查询：

```sh
psql -h localhost -p 5433 -U postgres \
    -c "SELECT pid, state, round(progress::numeric, 1) AS pct, tuples_processed FROM pg_query_progress WHERE state = 'running';"
```

你自己的任何查询也都可以——对于纯扫描形态的查询，可以试试 `SELECT count(*) FILTER (WHERE x % 7 = 0) FROM big_table;`。

该镜像由本仓库的 `Dockerfile` 构建，并在每次发布时由 `Docker` 工作流发布（也可以在 Actions 标签页按需触发）。想自己构建的话：

```sh
docker build -t pg_query_progress .
```

## 效果展示

开启进度条（`SET pg_query_progress.bar = on`）后的一次耗时计数查询：

```
[                        ]  0.4% 0.5s eta --    nodes 0/5 tuples 1.2K
[#                       ]  4.9% 1.0s eta 19.4s nodes 0/5 tuples 9.8M
[####                    ] 17.8% 1.5s eta 6.9s nodes 1/5 tuples 35.1M
...
[######################  ] 95.1% 7.5s eta 0.4s nodes 3/5 tuples 190.7M
[########################] 100.0% done 7.9s
```

帧的输出有节流（默认 500 ms），并且运行时间短于门槛的查询（默认：同样是 500 ms）完全不输出任何帧，因此快速查看系统目录和短语句都能保持安静。默认情况下，帧在终端上原地重绘（单行 ANSI 重绘，即 `bar_ansi = on`）；输出重定向时的注意事项见 GUC 参数参考。在任何其他会话中，视图会显示同一个查询的完整细节（已完成代价与总代价、各节点计数器、query id、各项时间）。

## 兼容性

单一源码树，每个 PostgreSQL 大版本对应一个分支：

| PostgreSQL | 本仓库分支 | 标签 |
|---|---|---|
| 20 (devel) | `main` | `v5.0.0` |
| 18.x       | `PG18` | `v5.0.0-pg18` |
| 17.x       | `PG17` | `v5.0.0-pg17` |
| 16.x       | `PG16` | `v5.0.0-pg16` |
| 15.x       | `PG15` | `v5.0.0-pg15` |

仓库标签（`v5.0.0`、`v5.0.0-pgNN`）标记的是扩展的源码发布版本；`CREATE EXTENSION` 报告的 SQL/目录版本始终是 `1.0`，因为视图、视图的各个列以及函数签名自首次发布以来都没有变过——升级只需要更新库（并重启），完全不需要 `ALTER EXTENSION ... UPDATE`。

`main` 分支跟随 PostgreSQL 20 开发线；每个受支持的稳定大版本都有自己的 `PGxx` 分支。扩展源码在所有分支上逐字节相同——所有版本差异都局限在 `pgqp_compat.h` 里（外加一处很小的版本守卫，包围着只有 PostgreSQL 20 才需要的 worker 端 instrumentation 配对），这正是跨分支修复不会产生冲突的原因。不支持 PostgreSQL 14 及更早版本。Linux 是开发和测试所用的平台。

PG15 将于 2027 年 11 月到达生命周期终点；PG15 分支会维护到那时，但新的部署应优先选择 16 或更新的版本。

## 安装

从源码构建（上面的 Docker 镜像只是包装了这些步骤）：针对你选定的 `pg_config` 做一次标准的 PGXS 构建。

```sh
make PG_CONFIG=/path/to/pg_config
make PG_CONFIG=/path/to/pg_config install
```

然后启用预加载并重启：

```postgresql
# postgresql.conf
shared_preload_libraries = 'pg_query_progress'
```

重启之后，可以选择性地创建扩展（这一步会安装 `pg_query_progress` 视图；如果你按照 SQL 脚本头部给出的 sed 方式安装视图，则不需要这一步）：

```sql
CREATE EXTENSION pg_query_progress;
```

开发提示：针对尚未安装的构建树，可以跳过 `make install`，直接按绝对路径预加载刚构建出来的库：

```
shared_preload_libraries = '/path/to/repo/pg_query_progress.so'
```

该库必须通过 `shared_preload_libraries` 加载（它在服务器启动时分配共享内存）；如果只做了普通的 `LOAD`，扩展会检测到这种情况，视图将返回空结果集并给出一次性的警告。

## 快速上手

在运行长查询的会话中：

```sql
SET pg_query_progress.bar = on;
SELECT count(*), sum(x + 1) FROM big_table;
```

在任何其他会话（或监控工具）中轮询视图：

```sql
SELECT pid, left(query, 40) AS query, state,
       round(progress::numeric, 1) AS pct,
       tuples_processed, age_ms
FROM pg_query_progress
WHERE state = 'running';
```

查询文本可能包含敏感信息，因此函数和视图都没有授权给 PUBLIC；请显式地授权给监控角色：

```sql
GRANT SELECT ON pg_query_progress TO pg_monitor;
```

（`track` 本身只有超级用户可以设置；见下文。）

## GUC 参数参考

所有 GUC 都位于保留前缀 `pg_query_progress.` 之下。

| GUC | 级别 | 默认值 | 含义 |
|---|---|---|---|
| `track` | 超级用户 | `on` | 跟踪的总开关（数据面；进度条的各个参数与之相互独立） |
| `max_query_len` | 用户 | 1024 | 每个槽位存储的查询文本的截断上限（128..1024） |
| `bar` | 用户 | `off` | 通过 NOTICE 渲染会话内的进度条帧 |
| `bar_ansi` | 用户 | `on` | 以单行 ANSI 原地重绘，而不是不断追加帧；把 stderr 重定向到文件或管道时请关闭 |
| `bar_interval_ms` | 用户 | 500 | 相邻两帧之间的最小间隔（100..5000） |
| `bar_min_query_ms` | 用户 | 0 | 输出任何帧之前查询必须达到的最小运行时间；为 0 时沿用 `bar_interval_ms` |

## 工作原理

在 `ExecutorStart` 时，扩展会遍历 planstate 树，用一个 tick 函数包装每个节点的 `ExecProcNode`；该函数保持的行计数与核心代码自身 instrumentation 所保持的完全一致（即 `InstrStartNode` / `InstrStopNode` 的语义），并自行控制节奏：每 16 次节点调用才查看一次时钟，重新发布的频率至多为每 250 ms 一次。

进度是按代价加权的：每个节点贡献

```
self_cost(node)   = total_cost(node) - sum(total_cost(children))
node progress     = min(1, rows emitted / max(plan_rows, 1))
global progress   = sum(self_cost * node progress) / sum(self_cost)
```

这里使用的都是优化器自己的数字，因此这个比例恰好在计划有意义时才有意义。阻塞型节点（聚合、排序、集合操作）由其输入的进度驱动，而不是由自身被阻塞的输出驱动；位图索引子树并入其父节点；非根节点的 Materialize 并入其子节点。

并行计划：各 worker 运行同样的包装函数，并把各节点的行计数发布到一张共享的 worker 表（由 seqlock 保护，以 leader id + 查询序号 + 并行上下文根节点为键）；leader 把匹配的计数合并进自己的遍历，并还原优化器除以并行除数 D-hat 的那一步。在 PostgreSQL 18 及更早版本中，该除数遵循查询开始那一刻的 `parallel_leader_participation` GUC：leader 不参与时，`D-hat = W`；参与时（默认），`D-hat = W + max(0, 1 - 0.3*W)`。Gather 和 Gather Merge 以相同的方式遵循该 GUC，上述公式对两者都适用。（PostgreSQL 19 及以上版本已移除该 GUC；在这些版本中 leader 始终参与，快照恒为 true。）

DML 语句（`INSERT`、`UPDATE`、`DELETE`、`MERGE`）走的是同一套机制。`ModifyTable` 节点是一个零权重的直通节点：优化器给它的定价恰好等于其源子树的代价，因此它既不进入分子也不进入分母，进度由源计划驱动——即已消费的行数除以优化器估计的行数。具体到各种语句形式：

- `INSERT ... VALUES`：分母是精确的（优化器是直接数出字面量行的数量，而不是估算）。
- `INSERT ... SELECT`、`UPDATE ... FROM`、`DELETE ... USING`、`MERGE`：分母是源计划的估计输出行数（`UPDATE`/`DELETE` 为匹配行数，`MERGE` 为连接输出行数，`ON CONFLICT` 为尝试写入的行数）。
- 分区路由、会改写或跳过行的 `BEFORE` 行级触发器，以及 `ON CONFLICT` 的仲裁，都发生在源行被消费之后，因此不会破坏单调性；被跳过或因冲突而被丢弃的行仍然会推进进度（因为检查它的工作已经做了）。
- DML 的源是串行的：优化器只为顶层 `SELECT` 语句启用并行模式，所以 `ModifyTable` 节点之下永远不会出现 `Gather`（并行插入式的工作只发生在 `CREATE TABLE AS`/物化视图里，它们本质上就是 `SELECT`，也正是按 `SELECT` 来跟踪的）。尽管如此，零权重直通仍把带 `Gather` 的源当作普通子树处理，以防将来某个大版本解除这一优化器限制。

## 已知限制

- 语句覆盖范围：跟踪顶层 `SELECT` 和 DML（`INSERT`/`UPDATE`/`DELETE`/`MERGE`）。不跟踪的有：DDL 和 utility 语句（它们不经过执行器钩子）、`COPY FROM`（它直接写表，绕过了执行器），以及运行中的查询所调用的 SQL 或 PL/pgSQL 函数体内嵌套的 DML（函数、触发器）——嵌套守卫只看最外层的语句。顶层之外也有被跟踪的，这与一直以来对内层 `SELECT` 的处理相同：从 utility 语句直接进入执行器上下文执行的语句，各占一个槽位行——`CREATE TABLE AS SELECT` 的内层查询，物化视图和 `COPY (SELECT ...) TO` 的内层查询（它们本来就是 `SELECT`，也按 `SELECT` 跟踪），`DO` 块内的 DML，以及 `REFRESH MATERIALIZED VIEW CONCURRENTLY` 内部应用差量的语句。
- 视图中 DML 的读数：不带 `RETURNING` 时，`plan_rows` 和 `rows_returned` 都是 0——除非有 `RETURNING`，否则优化器给 `ModifyTable` 输出的估价是零行，而根节点也不产生任何输出；进度本身不受影响（它由源子树驱动）。带 `RETURNING` 时，`plan_rows` 近似于源计划的行数估计，`rows_returned` 统计返回的行数；`ON CONFLICT DO NOTHING` 可能使 `rows_returned` 小于 `plan_rows`。
- 一条匹配不到任何行、却仍需扫描大表的 `UPDATE`/`DELETE` 属于合法的完成（终态为 `completed`/1.0），但在扫描过程中它不会产生任何中间帧或视图刷新：过滤条件拒绝所有行的扫描会在单次节点调用内被排空，于是每 16 个 tick 才触发一次的发布时钟永远不会触发，视图会一直停留在它的零值快照上（`last_update` 列可以识别出这行是陈旧的），直到终态发布为止。
- 进度是基于代价模型的估算。行数估计的偏差会直接转化为非线性的进度；计划排空时会强制到达终值 1.0，并且进度会被钳制为单调。Materialize 的缓冲读取可能超前于真正的工作；排序的进度跟踪的是输入的消费量，因此在排序阶段进度可能领先于预计完成时间。对 DML 而言，估算只覆盖行的消费：优化器没有为写入工作本身计费（堆写入、索引维护、WAL、触发器执行），因此语句级触发器、批量刷盘和 `ON CONFLICT` 仲裁探测——这些都不会出现在计划里——都可能使进度的节奏发生偏斜（通常是进度跑在墙钟时间前面）；单调性和终值不受影响。
- 每个会话只跟踪一个 portal：在已打开游标的会话中再发起第二条查询，会把游标所在的行标记为 `terminated`（保留其真实进度），而不是 `failed`。
- 共享内存占用约为 3.2 MiB（固定大小的 worker 表），外加每个由 `max_connections` 推导出的后端槽位各 1144 字节。
- 如果服务器崩溃，进行中的行会随共享内存的重置而消失；被杀掉的 worker 留下的计数器会在重启时被回收；而在写入临界区内被杀掉的 worker 只会导致计数偏小，绝不会导致挂起。
- 在 PostgreSQL 18 及更早版本中，如果 SIGHUP 时对 `parallel_leader_participation` 做了全局重载，并且恰好在某条运行中查询的 rescan 窗口内翻转了该 GUC，那么最多可能使这一条查询的除数偏斜一个 leader 份额项；读数仍然是钳制且单调的。这与核心代码自身的 EXPLAIN 计算方式一致，它同样没有针对这个窗口做防护。
- 在 PostgreSQL 18 及更早版本上设置 `parallel_leader_participation=off` 时：查询中途的更新由 leader 进程中流出 Gather 的元组驱动。当计划在并行区域内发生阻塞时（例如 Gather 之下的部分聚合，它只在最后才输出），这股数据流会停滞，视图/进度条对此类查询只会显示很少、甚至不显示中间更新——数据依然正确，终值也仍然精确。持续流式输出的计划（连接、扫描、Gather Merge 之下的排序）则正常更新。
- 进度条通过 NOTICE 渲染：屏蔽了 notice 的客户端（或把 `client_min_messages` 设得高于 notice 的客户端）看不到帧；这条路径在服务器端是空操作。开启 `bar_ansi` 时（默认），帧使用 ANSI 转义序列（`ESC[2K`、`ESC[1A`、`CR`）原地重绘，并且查询的第一帧不带光标上移前缀；当 stderr 被重定向到文件或管道时，这些原始转义字节会保留下来，日志查看器里会出现杂乱的字节——此时可设置 `pg_query_progress.bar_ansi = off`，改回每行追加一帧。非 psql 的驱动只是把这些转义字节当作 NOTICE 文本的一部分接收，线协议传输它们并无妨碍。

## 测试

参见 [tests/README.md](tests/README.md)。测试套件会自行启动用完即弃的临时实例，覆盖进度条门槛、取消/报错路径、游标、SRF、并行可见性、共享内存布局、与其他预加载扩展（pg_stat_statements）的共存、所有语句形式下的 DML 进度（VALUES 插入、基于表扫描的 insert-select——包括由测试钉死的“DML 源保持串行”这一事实、`ON CONFLICT`、各种 update/delete 形式、`MERGE`、分区路由与触发器、压力路径），以及（视分支而定）GUC 关闭场景和 worker 端 instrumentation 的配对。CI（GitHub Actions）会在每次 push 和 pull request 时从 PGDG apt 仓库搭建 PostgreSQL 15-18，并运行进度条门槛场景组（`tests/smoke.sh S`）以及 `tools/audit_leak_check.sh`；完整的测试矩阵仍然是发版前的人工关卡。

## 性能测试方法

开销是通过配对差分运行来测量的：预热之后，同一条查询交替在关闭和开启跟踪的情况下执行，取墙钟时间差值的中位数，并剔除超出该轮自身离散度的离群值。每元组热路径的开销是多出一次间接调用和两次内存写入，外加每 16 次节点调用一次的时钟读取；无论外层构建使用了什么编译选项，本模块始终以 `-O2` 构建，以便在调试构建中也让这一开销保持稳定。发布时只在寥寥几次标量存储期间持有锁，并且各次发布之间至少间隔 250 ms。你可以用 `tests/setup.sql` 中的负载表，在自己的硬件上复现这些测量。

## 参与贡献

构建步骤、测试流程和 pull request 规范参见 [CONTRIBUTING.md](CONTRIBUTING.md)。使用方面的问题和一般性讨论请前往 [GitHub Discussions](https://github.com/ken19990709/pg_query_progress/discussions)。开发在 `main` 上进行（对应 PostgreSQL 20 开发线），再 cherry-pick 到 `PG18`/`PG17`/`PG16`/`PG15` 分支，核心源码在所有分支上逐字节相同，因此 bug 修复通常只需一个提交就能干净地应用到每个分支——请向所属分支提交 PR，拿不准时就提到 `main`。

## 许可证

PostgreSQL License——参见 [LICENSE](LICENSE)。
