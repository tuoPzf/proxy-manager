# 契约

本文件是控制端与设备端 agent 包（Linux、Android、Windows）之间的接口。机器可读定义在 `lib/contract.py`；v1.1 发布器（`lib/v11/publish.py` 与两个平台提交脚本）的参数、顺序与退出码即本契约，`lib/generated` 是随包安装的生成副本。

## 1. bundle 与快照文档

一份 bundle 是一个名为 `v<version>` 的目录，恰好包含四个文件：

| 文件 | 内容 |
| --- | --- |
| `snapshot.json` | 快照文档（见下方 schema） |
| `devices.json` | 构建这份 bundle 所用的 devices 文档 |
| `rules.json` | 构建这份 bundle 所用的 rules 文档 |
| `run.json` | 构建摘要：`version`、`total_nodes`、`batches`、`selected_nodes` |

四个文件权限均为 `0600`。bundle 目录原子发布，半写状态永不可见。

### 快照文档

```json
{
  "schema_version": 1,
  "nodes": [ ... ],
  "version": 42,
  "content_hash": "<12 hex characters>",
  "snapshot_id": "v42-<12 hex characters>",
  "generated_at": "YYYY-MM-DDTHH:MM:SSZ"
}
```

- `snapshot_id` 匹配 `v[0-9]+-[0-9a-f]{12}`。
- `content_hash` 是 `{schema_version, nodes}` 规范 JSON 的 SHA-256 前 12 个十六进制字符。
- `nodes` 最多 256 个；每个节点的 `tag`、`source_id` 为非空字符串，控制端合并去重后保证 tag 唯一。
- 版本计数器每份已发布 bundle 只分配一次，从不复用。

## 2. 收件箱协议

设备包拥有 `<package>/inbox` 与 `<package>/state`。控制器写，agent 消费；两边都不再使用 `.ready` / `.attempted`。

| 路径 | 写入方 | 含义 |
| --- | --- | --- |
| `inbox/.stage-<attempt>` | 控制器 | 私有暂存目录（0700），上传四个文件、`bundle.json.tmp` 与提交脚本 |
| `inbox/bundle-<snapshot>-<attempt>/` | 控制器 | 已提交的 bundle；`bundle.json` 是唯一的提交标记 |
| `state/receipts/<attempt>.json` | agent | 该 attempt 的终态回执 |
| `state/pending.json`、`state/applied.json`、`state/claim.json` | agent | 设备事务记录（见设备包自身契约） |

### 提交顺序（三个平台完全一致）

1. 控制器创建私有 stage；同名已存在即失败，不覆盖。
2. 上传 `snapshot.json`、`devices.json`、`rules.json`、`run.json`、`bundle.json.tmp` 与提交脚本。
3. 设备端逐文件校验 `sha256` 与大小，并用 stage 中的字节独立重算 `bundle_digest`（`name NUL size NUL content NUL ...`、`device=ID NUL`、`engine=VER NUL`）。
4. 设备端把 `bundle.json.tmp` 提升为 stage 内的 `bundle.json`，`mkdir` `bundle-<snapshot>-<attempt>`。
5. 逐文件移动并复核哈希；`bundle.json` 最后移动，这就是提交点。
6. 提交点之前任何失败都是 `PUBLISH-ERROR:<token>`；提交点之后的 flush 失败是 `PUBLISH-COMMITTED-UNKNOWN:<attempt>`，bundle 仍可被领取，绝不记为未投递。

attempt 在四个位置统一为小写 UUIDv4（`[0-9a-f]{8}-[0-9a-f]{4}-4...`）；attempt 只能使用一次，已有回执的 attempt 被拒绝（`attempt-collision`）。

### 控制端屏障

未解决的一次投递记录在 `<state>/publish/_inflight/<device>.json`，并由同一目录下的 `flock` 串行化。存在未解决屏障时该设备的新 attempt 直接得到 `redelivery-blocked`；另一进程正在发布同一设备时得到 `device-busy`。屏障只在读到匹配的终态回执并通过全部校验后清除；未知、不完整、错配或无比分的回执不结算，屏障保留。

终态值（`contract.TERMINAL_APPLY`）：`applied`、`applied-degraded`、`failed`、`skipped`、`disabled`。

成功轮次接受的值（`contract.ACCEPTED_APPLY`）：`applied`、`applied-degraded`、`skipped`。

同轮比分（`comparison`）的 `skipped` 表示设备保留了在用的当前代（keep），候选没有被应用；它仍是成功轮次，但绝不算作候选已应用。

## 3. 回执

每次运行每个设备一份 JSON 文档：`<state>/receipts/<run-id>/<device-id>.json`。

```json
{
  "device_id": "example-device",
  "status": "published",
  "publish_status": "published",
  "apply_status": "applied",
  "published_at": "YYYY-MM-DDTHH:MM:SSZ",
  "snapshot_id": "v42-0123456789ab",
  "attempt_snapshot_id": "v42-0123456789ab",
  "applied_snapshot_id": "v42-0123456789ab",
  "config_sha256": "<64 hex characters or null>",
  "error": null
}
```

可选字段：

- `"cleanup": "unconfirmed"`：bundle 已发布但发布方本地清理无法确认（仅 Windows）。
- `"comparison": {"candidate": 62.5, "current": 60.0, "decision": "keep"}`：本轮设备同条件重测的比分与判定。只接受恰好三个键、分数为 `[0, 100]` 内的有限数、`decision` 与严格大小关系一致（`candidate > current` 才是 `apply`，否则 `keep`）且与 `apply_status` 匹配的对象：`apply` 对应 `applied`/`applied-degraded`，`keep` 对应 `skipped`，`failed` 可附任一一致判定。格式不符或不一致的 `comparison` 不进入回执与 journal。

| 字段 | 取值 |
| --- | --- |
| `publish_status` | `published`、`failed`、`unknown` |
| `apply_status` | `applied`、`applied-degraded`、`skipped`、`failed`、`unknown` |
| `status` | 通常等于 `publish_status`；发布方完成前被停止的运行记 `terminated` |

回执只有在 `publish_status=published`、`apply_status` 为可接受值、`error` 为 `null`、且 `snapshot_id` 与 `attempt_snapshot_id` 都等于已发布 bundle id 时才可能成功；`applied_snapshot_id` 与 `comparison` 还必须满足：

- 应用成功（`applied`/`applied-degraded`）：`applied_snapshot_id` 等于已发布快照 id；若带 `comparison`，其 `decision` 必须是 `apply`。
- 保留（`skipped` 且 `comparison.decision=keep`）：`applied_snapshot_id` 必须为 `null`。候选快照从未成为生效快照，journal 也不得把候选记成已应用。
- 历史/旧版相同快照去重跳过（无 `comparison` 的 `skipped`）：`applied_snapshot_id` 等于已发布快照 id（该快照本来就已生效）。

设备回执侧的 keep 结算条件（`receipt_settles`）：`result=skipped`、`error=null`、`gen` 为 16 位十六进制当前生效代、`stage=score-not-higher`、`comparison` 为 `keep`；缺少当前代（首装）或任一字段不满足时不结算、屏障保留。带 `stage=score-not-higher` 却没有 `comparison` 的新式跳过按"无比分伪成功"拒绝；无 `comparison` 且 `stage` 不是 `score-not-higher` 的历史去重跳过仍然兼容。

设备回执侧的 invalid-bundle 结算条件（`receipt_settles`）：仅当回执为 `result=failed`、`error=invalid-bundle` 时可携带可选字段 `declared_bundle_digest`（`sha256:` + 64 位小写十六进制）。它是设备从 claimed bundle 的普通文件 `bundle.json` 中读到的声明摘要，且该清单的 `attempt_id`、`device_id`、`snapshot_id` 必须分别等于本 attempt、设备与快照；其他结果或错误原因携带该字段即无效。控制端只在该声明摘要等于 pending 的 `bundle_digest`、回执没有 `gen`、`local_inputs_digest` 与 `comparison`、`stage` 为 `work` 或 `verify`，且 `bundle_digest` 为空或与 pending 不同（设备按自身引擎重算出的不同值）时结算该 attempt；只有空/不同 `bundle_digest` 而没有匹配声明摘要的旧回执不结算，屏障保留。

## 4. 观测探针

发布之后控制器用系统 OpenSSH 客户端读取设备：

- Linux 用 `ssh` 执行远端 shell 命令（`transport.sudo=true` 时套 `sudo -n sh -c`），Android 用 `ssh ... su -c '<command>'`，Windows 用 `ssh ... powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand <base64>`。
- 设备只打印一行 `PROXY_RECEIPT:<json>`，包含 `applied_snapshot_id`、`last_result`、`last_error` 以及（Windows）`config_sha256`。
- POSIX 平台为配置文件打印 `PROXY_HASH:<64 hex>`。
- 控制器只解析这些标记，只保存白名单字段，忽略流上的其他内容。

探针有单次调用上限（60 秒），轮次被取消时立即停止。

## 5. 发布器输出

设备端提交脚本从不向控制器打印自由格式诊断。

- 成功：stdout 上的 `PUBLISH-OK:<attempt>`，退出 `0`。
- 提交点之前失败：stderr 上的 `PUBLISH-ERROR:<token>`，退出 `1`。
- 提交点之后 flush 失败：stderr 上的 `PUBLISH-COMMITTED-UNKNOWN:<attempt>`，退出 `1`。

白名单代码（`lib/v11/publish.py` 的 `PUBLISH_ERROR_TOKENS`）：

`invalid-input`、`publish-failed`、`attempt-collision`、`bundle-exists`、`hash-mismatch`、`hash-failed`、`missing-file`、`missing-manifest`、`invalid-manifest`、`device-mismatch`、`snapshot-mismatch`、`move-failed`、`commit-failed`、`invalid-inbox`、`invalid-stage`、`receipt-unreadable`、`jq-missing`、`invalid-snapshot`、`invalid-attempt`、`invalid-device`、`sync-failed`、`size-failed`、`size-mismatch`、`digest-failed`、`digest-mismatch`、`sync-mode-invalid`。

其他任何代码都被控制器归约为 `publish-failed`；空输出或连接断开不是"未投递"，而是 `committed-unknown`。

设备端提交脚本只接受 `--jq <绝对路径>`：这是设备条目 `paths.jq` 里配置的 jq（三种平台都由 `platform.<platform>.jq` 生成；`paths.jq` 必填，缺失即 `invalid-device`，不再从包根推导）。控制器发布前先在设备上执行一次 `test -x`，不存在或不可执行即 `jq-missing`，且不创建 stage；脚本内部也只接受绝对路径，不再通过远端 `PATH` 查找 jq。

首轮回执与持久结算使用同一套校验（`receipt_settles`：schema、终态、attempt/device/snapshot/bundle_digest、失败原因枚举、`stage` 形状、有界 `comparison`，keep 的当前代/`error=null`/`stage=score-not-higher`，以及 failed/invalid-bundle 的 `declared_bundle_digest` 与 work/verify 范围）。只有校验通过并完成持久结算（先写投递记录，再清屏障）才报告应用结果；格式合法但 digest 或字段不符的回执按"未回执"处理，屏障保留。

控制端把 v1.1 结果映射到回执：`published` 保持 `published`（应用结果未观测时为 `unknown`）；`skipped`+`comparison.decision=keep` 记 `apply_status=skipped`、`applied_snapshot_id=null` 并保留 `comparison`；无 `comparison` 的历史去重 `skipped` 记 `applied_snapshot_id` 为已发布快照 id；`committed-unknown` 记 `publish_status=unknown`、`error=committed-unknown`；`redelivery-blocked` 与 `device-busy` 记 `publish_status=failed` 和同名 `error`。报告为已应用前会再读一次设备回执并用同一校验确认（同时核对 `result` 与 `comparison` 一致），确认不了则降级为 `apply_status=unknown`、`error=receipt-unverified`，不把候选当成已应用。

## 6. 退出码

| 码 | 含义 |
| --- | --- |
| `0` | 成功 |
| `1` | 失败：source 失败、构建失败，或至少一个设备未应用 |
| `2` | 配置、gate 或内部失败；没有发布任何内容 |
| `10` | 仅 Windows 发布器：bundle 已发布，本地清理未确认 |
| `75` | 忙：锁被占用、收件箱忙，或上一次尝试未完成 |

设备以 `75` 退出时，控制器把该设备记为 `publish_status=failed`、`error=inbox-busy`；发布器自身的 `PUBLISH-ERROR:<token>` 按白名单透传，其他非零结果记为 `publish-failed`。
| `143` | 被 SIGTERM/SIGINT 终止；journal 记 `terminated` |

子阶段退出后控制器的行为：

| 阶段退出码 | Journal / 控制器动作 |
| --- | --- |
| sources `0` / `1` | 继续；构建成功时 `1` 使该轮记为 `degraded` |
| sources `3` | `all-sources-failed`，退出 `1` |
| sources 其他 | `source-stage-failed`，退出 `2` |
| snapshot `0` | 继续 |
| snapshot 非零 | journal 的 `error` 取固定集合中最后一个 `distributor: <code>` 标记，退出 `1` |
| distribution `0` | 成功 |
| distribution 非零 | 由回执逐设备判定；除全部回执有效外，该轮记为 `failed` |

## 7. 固定词表

以下集合只在 `lib/contract.py` 定义一次，并镜像进生成的 shell 与 PowerShell 文件。增加取值需要修改 `contract.py` 并重跑 `lib/generate.py`；出现漂移时安装器失败。

- 快照错误码：`distributor: <code>` 集合。
- source 原因分桶：`download-failed`、`parse-failed`、`schema-invalid`、`shrunk`、`internal-stage-error`、`unknown`。
- journal 状态：`in_progress`、`success`、`degraded`、`failed`、`busy`、`terminated`。
- 发布错误代码与上文所述的警告字面量。
- 上文所述的 apply 终态值与可接受值。
- `comparison` 的固定键 `candidate`、`current`、`decision`，以及 `decision` 的取值 `apply`、`keep`；keep 的设备回执 `stage` 为 `score-not-higher`。

## 8. Windows 发布器细节

Windows 使用 `platform/windows/publish-device-v11.ps1`，与 POSIX 的 `publish-device-v11.sh` 参数、字段、顺序与退出码完全一致：

- 控制器用 `scp` 上传同一组文件，用 `ssh ... powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand <base64>` 执行提交脚本。
- 同样校验 stage 名（`<inbox>\.stage-<attempt>`）、四个唯一文件名、`bundle.json.tmp` 中的 sha256 与大小，并独立重算 `bundle_digest`。
- 同样先建 `bundle-<snapshot>-<attempt>` 占位目录、逐文件移动与复核，`bundle.json` 最后移动；`PUBLISH-OK` / `PUBLISH-ERROR` / `PUBLISH-COMMITTED-UNKNOWN` 与退出 `0/1/2` 不变。
- Windows 没有可移植的目录 flush：每个被移动的文件用 `FileStream.Flush($true)` 强制落盘，目录项由 NTFS 日志保证；文件 flush 失败在提交点之后即报告 `committed-unknown`。

## 9. 采样窗口与等待预算

设备侧比较在单轮内完成采样与切换：整轮采样预算缺省 3600 秒（`V11_SAMPLE_BUDGET`，默认 4 分片），每条被测路径共享一个网络预算，上限 60 秒；单次延迟/下载/国家/站点请求上限分别为 5/10/5/5 秒，且不得超过路径剩余预算。每路径预算按去重后的实际路径数与最重分片负载在 3600 秒窗口内动态裁剪：POSIX 端扣除每路径进程开销与批次余量，下限是延迟单次上限 5 秒；Windows 端扣除每路径 10 秒开销与 180 秒分片宽限，下限 2 秒，分片共享截止为 180+L×(B+10)；任一端放不下时都在探针启动前拒绝本轮测量（`measure-failed`），不把未测行当零分。

分片共享截止不超过设备整轮窗口 3600 秒。控制端 `controller.wait_apply` 缺省 4200 秒，等于该窗口加 600 秒余量，覆盖 SSH 提交（`transport.ssh.command_timeout` 缺省 120 秒）、设备应用与回执轮询；把 `wait_apply` 调到 3600 秒以下会让真实采样轮次在回执前被截断，不属受支持配置。
