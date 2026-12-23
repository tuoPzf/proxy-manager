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

命令行省略时，控制器使用 `controller.parallel`（1–3）与 `controller.wait_apply`（新装缺省 4200 秒；等于设备 3600 秒采样预算加 600 秒余量，覆盖 4 分片、每路径至多 60 秒并由整轮预算动态裁剪及旧代/中转路径后的提交与回执等待）。`snapshot.max_selected` 上限与新装缺省均为 256，`snapshot.batch_size`/`parallel` 缺省保持 30/4。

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
| `devices` | 逐设备的 `publish_status`、`apply_status`、`attempt_snapshot_id`、`cleanup`；回执带有界 `comparison` 时附 `comparison`（keep 记 `apply_status=skipped`，候选不算已应用） |
| `source_failures` / `source_errors` | 拉取结果与逐 source 原因分桶 |

`status=busy` 且 `error=lock-busy` 的 journal 表示另一轮控制器持有锁。`terminated` 表示服务收到 SIGTERM/SIGINT，子阶段在阶段边界被停止。

## 5. 回执

回执写入 `<state>/receipts/<run-id>/<device-id>.json`。设备只有在下列条件全部满足时才算成功：

- `publish_status=published`；
- `apply_status` 为 `applied`、`applied-degraded` 或 `skipped`；
- `error` 为 `null`；
- `snapshot_id` 与 `attempt_snapshot_id` 等于已发布的快照 id；
- `applied_snapshot_id`：应用成功时等于已发布快照 id；同轮比分的 keep（`skipped` 且 `comparison.decision=keep`）时必须是 `null`——候选没有被应用；无 `comparison` 的历史去重 `skipped` 时等于已发布快照 id。

`comparison` 只保留三键有界对象 `{candidate, current, decision}`，`decision=apply` 仅当 `candidate > current`。设备侧 keep 回执还要求 `result=skipped`、`error=null`、有效的当前 `gen` 与 `stage=score-not-higher`；不满足的回执不结算屏障。
failed/invalid-bundle 回执可带 `declared_bundle_digest`（claimed bundle 的 `bundle.json` 声明摘要，且 attempt/device/snapshot 与清单一致）；只有该值等于本 attempt 待发布的 bundle_digest、没有 `gen`/`local_inputs_digest`/`comparison`、`stage` 为 `work` 或 `verify`，且 `bundle_digest` 为空或为设备重算的不同值时，控制端才结算该 attempt；缺少声明或摘要错配的旧回执不结算，屏障保留。

## 6. attempt 与屏障

- 每个设备一次只允许一个未解决的 attempt。控制器在 `<state>/publish/_inflight/<device>.json` 记录它，并用同目录的 `flock` 串行化。
- 上一次 attempt 未结算时，新 attempt 直接记 `publish_status=failed`、`error=redelivery-blocked`，不会上传任何内容。
- 另一进程正在发布同一设备时记 `error=device-busy`。
- 设备端提交完成但 flush 未证实时记 `publish_status=unknown`、`error=committed-unknown`；bundle 已可领取，下一轮读到匹配的终态回执后清除屏障。
- 回执不完整、digest/身份错配、无比分的新式 `skipped`（`stage=score-not-higher` 但没有 `comparison`）、keep 缺当前 `gen`/非 `score-not-higher` 或非空 `error` 都按未结算处理，未知状态的屏障不被绕过。
- attempt 为小写 UUIDv4，只能使用一次；设备已有同一 attempt 的回执时以 `PUBLISH-ERROR:attempt-collision` 拒绝。

## 7. 恢复

**运行被停止。** `systemctl stop proxy-distributor.service` 发送 SIGTERM；控制器停止当前阶段、记录 `terminated`、删除自己的临时源目录并以 `143` 退出。无需手工清理。

**锁被占用。** 确认没有运行在进行（`pd-status`、`systemctl status`）。锁是 `<state>/controller.lock` 上的 `flock`，随进程消失。

**source 失败。** 失败的 source 记录在 `source_errors` 下，该轮用其余 source 继续。全部 source 失败时运行以 `all-sources-failed` 结束、退出 `1`。

**构建失败。** 错误代码指出失败的检查（例如 `no-eligible-nodes`、`invalid-generated-snapshot`、`publish`）。版本计数器只在 bundle 发布之后前进，因此构建失败不消耗版本号。

**分发失败。** 检查逐设备回执：`error=publish-failed` 表示设备在提交点之前拒绝；`error=committed-unknown`（`publish_status=unknown`）表示 bundle 可能已就位，等待设备回执，不要手工重发；`error=redelivery-blocked` 表示上一次 attempt 仍未结算；`error=device-busy` 表示另一进程持有该设备的发布锁；`error=attempt-collision` 表示 attempt 被重复使用；`error=measure-failed` 表示设备侧采样/比较不完整或无效；`error=receipt-unverified` 表示重读设备回执未能确认结果/comparison，按未知处理，不把候选记成已应用。

`apply_status=skipped` 且 `comparison.decision=keep` 是正常的保留结果：候选分数没有严格更高，设备继续运行当前代，不需要重发或回滚，也不是失败。

**设备侧回执缺失。** 保持 `<state>/publish/_inflight/<device>.json` 不动，先确认设备是否已领取并应用；只有读到匹配的终态回执才会结算该 attempt。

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
