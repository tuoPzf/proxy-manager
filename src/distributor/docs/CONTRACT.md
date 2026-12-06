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

未解决的一次投递记录在 `<state>/publish/_inflight/<device>.json`，并由同一目录下的 `flock` 串行化。存在未解决屏障时该设备的新 attempt 直接得到 `redelivery-blocked`；另一进程正在发布同一设备时得到 `device-busy`。屏障只在读到匹配的终态回执后清除。

终态值（`contract.TERMINAL_APPLY`）：`applied`、`applied-degraded`、`failed`、`skipped`、`disabled`。

成功轮次接受的值（`contract.ACCEPTED_APPLY`）：`applied`、`applied-degraded`、`skipped`。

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

可选字段：`"cleanup": "unconfirmed"`，表示 bundle 已发布但发布方本地清理无法确认（仅 Windows）。

| 字段 | 取值 |
| --- | --- |
| `publish_status` | `published`、`failed`、`unknown` |
| `apply_status` | `applied`、`applied-degraded`、`skipped`、`failed`、`unknown` |
| `status` | 通常等于 `publish_status`；发布方完成前被停止的运行记 `terminated` |

回执只有在 `publish_status=published`、`apply_status` 为可接受值、且三个快照 id 都等于已发布 bundle id 时才算成功。

## 4. 观测探针

发布之后控制器用系统 OpenSSH 客户端读取设备：

- Linux 用 `ssh` 执行远端 shell 命令（`transport.sudo=true` 时套 `sudo -n sh -c`），Android 用 `ssh ... su -c '<command>'`，Windows 用 `ssh ... powershell -NoProfile -ExecutionPolicy Bypass -EncodedCommand <base64>`。
- 设备只打印一行 `PROXY_RECEIPT:<json>`，包含 `applied_snapshot_id`、`last_result`、`last_error` 以及（Windows）`config_sha256`。
- POSIX 平台为配置文件打印 `PROXY_HASH:<64 hex>`。
- 控制器只解析这些标记，只保存白名单字段，忽略流上的其他内容。

探针有单次调用上限（`OBSERVE_TIMEOUT_S`，60 秒），轮次被取消时立即停止。

## 5. 发布器输出

设备端提交脚本从不向控制器打印自由格式诊断。

- 成功：stdout 上的 `PUBLISH-OK:<attempt>`，退出 `0`。
- 提交点之前失败：stderr 上的 `PUBLISH-ERROR:<token>`，退出 `1`。
- 提交点之后 flush 失败：stderr 上的 `PUBLISH-COMMITTED-UNKNOWN:<attempt>`，退出 `1`。

白名单代码（`lib/v11/publish.py` 的 `PUBLISH_ERROR_TOKENS`）：

`invalid-input`、`publish-failed`、`attempt-collision`、`bundle-exists`、`hash-mismatch`、`hash-failed`、`missing-file`、`missing-manifest`、`invalid-manifest`、`device-mismatch`、`snapshot-mismatch`、`move-failed`、`commit-failed`、`invalid-inbox`、`invalid-stage`、`receipt-unreadable`、`jq-missing`、`invalid-snapshot`、`invalid-attempt`、`invalid-device`、`sync-failed`、`size-failed`、`size-mismatch`、`digest-failed`、`digest-mismatch`、`sync-mode-invalid`。

其他任何代码都被控制器归约为 `publish-failed`；空输出或连接断开不是"未投递"，而是 `committed-unknown`。

设备端提交脚本只接受 `--jq <绝对路径>`：这是设备条目 `paths.jq` 里配置的 jq（三种平台都由 `platform.<platform>.jq` 生成；`paths.jq` 必填，缺失即 `invalid-device`，不再从包根推导）。控制器发布前先在设备上执行一次 `test -x`，不存在或不可执行即 `jq-missing`，且不创建 stage；脚本内部也只接受绝对路径，不再通过远端 `PATH` 查找 jq。

首轮回执与持久结算使用同一套校验（`receipt_settles`：schema、终态、attempt/device/snapshot/bundle_digest、失败原因枚举）。只有校验通过并完成持久结算（先写投递记录，再清屏障）才报告应用结果；格式合法但 digest 或字段不符的回执按"未回执"处理，屏障保留。

控制端把 v1.1 结果映射到回执：`published` 保持 `published`（应用结果未观测时为 `unknown`）；`committed-unknown` 记 `publish_status=unknown`、`error=committed-unknown`；`redelivery-blocked` 与 `device-busy` 记 `publish_status=failed` 和同名 `error`。报告为已应用前会再读一次设备回执并用同一校验确认，确认不了则降级为 `apply_status=unknown`、`error=receipt-unverified`。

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

## 8. Windows 发布器细节

Windows 使用 `platform/windows/publish-device-v11.ps1`，与 POSIX 的 `publish-device-v11.sh` 参数、字段、顺序与退出码完全一致：

- 控制器用 `scp` 上传同一组文件，用 `ssh ... powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -EncodedCommand <base64>` 执行提交脚本。
- 同样校验 stage 名（`<inbox>\.stage-<attempt>`）、四个唯一文件名、`bundle.json.tmp` 中的 sha256 与大小，并独立重算 `bundle_digest`。
- 同样先建 `bundle-<snapshot>-<attempt>` 占位目录、逐文件移动与复核，`bundle.json` 最后移动；`PUBLISH-OK` / `PUBLISH-ERROR` / `PUBLISH-COMMITTED-UNKNOWN` 与退出 `0/1/2` 不变。
- Windows 没有可移植的目录 flush：每个被移动的文件用 `FileStream.Flush($true)` 强制落盘，目录项由 NTFS 日志保证；文件 flush 失败在提交点之后即报告 `committed-unknown`。
