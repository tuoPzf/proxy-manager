# 运行

## 1. 一轮运行做什么

1. **Gate。** 加载并校验配置，在状态目录取控制器锁（`--state` 同时指定 journal 根目录与锁根目录），确认退役写入方 unit 已非活动或已彻底删除，并用引擎校验器校验 devices 与 rules 文档。
2. **Fetch。** 把私有订阅源复制进一个新建的 0700 运行目录，拉取每个已启用的 source。单个 source 失败被归约为固定原因码，不阻断其他 source。
3. **Build**（仅 `--apply`）。把各 source 合并成一个节点集合，分批测量、评分与排名，用一次 `renameat2(NOREPLACE)` 发布一份 bundle `v<version>-<hash>`。
4. **Distribute**（仅 `--apply`）。并行把 bundle 发布给每个已启用设备，逐个等待设备报告已应用的快照，并为每个设备写一份回执（receipt）。
5. **Journal。** 每个阶段边界都原子替换 `<state>/runs/<run-id>/journal.json`。被停止的运行记为 `terminated`，绝不记为该阶段从未产出的判定。

## 2. 手工运行

```sh
# 只做 fetch 与校验
proxy-distributor --config <config>

# 完整一轮
proxy-distributor --config <config> --apply

# 限定等待设备应用的时间（秒）
proxy-distributor --config <config> --apply --wait-apply 600

# 发布一份已存在的 bundle
pd-distribute --config <config> --bundle <bundle-dir> --devices <devices.json> \
  --out <receipt-dir> --parallel 3 --wait-apply 600

# 从已有 sources 目录构建
pd-snapshot --config <config> --devices <devices.json> --rules <rules.json> \
  --sources <sources-dir> --work <work-dir> --out <bundle-parent> \
  --version-file <state>/version
```

命令行省略时，控制器使用 `controller.parallel`（1–3）与 `controller.wait_apply`。

## 3. 状态

```sh
pd-status --config <config>
pd-status --config <config> --json --limit 20
```

报告输出安装根目录、状态目录、当前版本计数器，以及最近若干次运行的 journal 状态、阶段、快照 id、错误代码与逐设备回执字段。它从不打印远端输出或私有配置。

## 4. 读 journal

`journal.json` 字段：

| 字段 | 含义 |
| --- | --- |
| `run_id` | 唯一的运行标识 |
| `mode` | `fetch` 或 `apply` |
| `status` | `in_progress`、`success`、`degraded`、`failed`、`busy`、`terminated` |
| `stage` | 最后到达的阶段：`gates`、`sources`、`prepare`、`snapshot`、`distribution`、`complete` |
| `error` | 运行失败时的固定代码 |
| `snapshot_id` | 已构建时的 bundle 标识 |
| `devices` | 逐设备的 `publish_status`、`apply_status`、`attempt_snapshot_id`、`cleanup` |
| `source_failures` / `source_errors` | 拉取结果与逐 source 原因分桶 |

`status=busy` 且 `error=lock-busy` 的 journal 表示另一轮控制器持有锁。`terminated` 表示服务收到 SIGTERM/SIGINT，子阶段在阶段边界被停止。

## 5. 回执

回执写入 `<state>/receipts/<run-id>/<device-id>.json`。设备只有在下列条件全部满足时才算成功：

- `publish_status=published`；
- `apply_status` 为 `applied`、`applied-degraded` 或 `skipped`；
- `snapshot_id`、`attempt_snapshot_id` 与 `applied_snapshot_id` 都等于已发布的快照 id。

`cleanup=unconfirmed` 表示 bundle 已在设备上生效，但发布方本地的清理无法确认（仅 Windows）。这样的轮次报告为 `degraded`，不是 `failed`。

## 6. attempt 标记

三个发布器共用一条规则：

- 切换成功时发布器写 `inbox/.attempted`，再写 `inbox/.ready`。设备端 agent 开始 apply 时删除 `.ready`。
- 之后的发布若发现 `.attempted`，会读取设备的上次结果。若为终态值（`applied`、`applied-degraded`、`failed`、`skipped`、`disabled`），标记被清除，发布继续；否则发布方以退出 `75`（Windows 上为 `inbox-busy`）拒绝，收件箱保持不动。

这防止在上一份应用结果未知的收件箱上发布新 bundle。

## 7. 恢复

**运行被停止。** `systemctl stop proxy-distributor.service` 发送 SIGTERM；控制器停止当前阶段、记录 `terminated`、删除自己的临时源目录并以 `143` 退出。无需手工清理。

**锁被占用。** 确认没有运行在进行（`pd-status`、`systemctl status`）。锁是 `<state>/controller.lock` 上的 `flock`，随进程消失。

**source 失败。** 失败的 source 记录在 `source_errors` 下，该轮用其余 source 继续。全部 source 失败时运行以 `all-sources-failed` 结束、退出 `1`。

**构建失败。** 错误代码指出失败的检查（例如 `no-eligible-nodes`、`invalid-generated-snapshot`、`publish`）。版本计数器只在 bundle 发布之后前进，因此构建失败不消耗版本号。

**分发失败。** 检查逐设备回执。`publish_status=failed` 且 `error=publish-failed` 表示发布器拒绝；`publish_status=unknown` 表示结果无法判定。`apply_status=failed` 表示设备报告了最终失败；有错误代码时，它是设备自己的固定代码。

**Windows `publish-interrupted`。** 上一次运行在 pending 与 done 记录之间被停止。设备保留 `state\publish-pending.json` 与一份 `inbox-old-*` 备份。检查收件箱、备份与设备 apply 结果，只有在确认收件箱内容完好后才手工删除 pending 记录。

**退役写入方仍在活动。** 当 `controller.old_writer_units` 中任一 unit 正在运行或状态未知时，gate `old-writer-active-or-unknown` 拒绝执行。先有意停掉它；`--force-old-writer-stopped` 只为刚刚完成该操作的运行者存在。

## 8. 版本计数器

`<state>/version` 保存一个十进制计数器，由 `<state>/version.lock` 保护。增量在发布之前写入；发布前失败的构建会消耗该号码，这是有意设计：两份 bundle 永不共用版本号。包本身从不编辑计数器；只在与整个状态目录一起删除时才删它。

## 9. 排障

| 现象 | 检查 |
| --- | --- |
| gate 阶段 `internal-error` | 配置 schema（`config.py --validate`）、状态目录属主与 0700 权限 |
| `invalid-configuration` | 引擎校验器路径、devices/rules 文档 |
| `pd-snapshot` 报 `missing-engine-asset` | `engine.*` 路径 |
| `lock-busy` | 另一轮运行，或仍有陈旧进程持有锁 |
| `all-sources-failed` | 私有订阅目录、`sources.json`、逐 source 的 `.error.json` |
| `no-eligible-nodes` | 测量阶段；所有候选都不合格 |
| `publish` | 已存在的 `out/v<version>` 目录；构建从不替换它 |
| 设备回执缺失 | 发布器无法启动（`publisher-unavailable`）或运行被终止 |

`systemctl status proxy-distributor.service` 与 `journalctl -u proxy-distributor.service` 展示的阶段边界与 journal 记录一致。
