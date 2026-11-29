# 契约

本文件是控制端与设备端 agent 包（Linux、Android、Windows）之间的接口。机器可读定义在 `lib/contract.py`；shell 与 PowerShell 发布器只消费 `lib/generated` 下的生成副本，从不使用自己的字面量。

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

设备包拥有 `<package>/inbox` 与 `<package>/state`。发布方写，agent 消费。

| 路径 | 写入方 | 含义 |
| --- | --- | --- |
| `inbox/snapshot.json`、`inbox/devices.json`、`inbox/rules.json` | 发布方 | 当前 bundle |
| `inbox/.attempted` | 发布方 | 该 bundle 由一次可能未完成应用的尝试发布 |
| `inbox/.ready` | 发布方，最后 | 完整 bundle 已就位 |
| `state/pending.json` | agent | 有 apply 正在进行 |
| `state/last_result` | agent | 上一次 apply 的终态结果 |
| `state/applied.json` | agent | `applied_snapshot_id`、`last_result`、`last_error` |
| `state/operation.lock`（POSIX） | 发布方 | 包住切换的 `flock` 保护 |
| `state/operation.lock.d`（Android） | 发布方 | 所有权记录锁目录 |
| Windows：`state\inbox.lock`、`state\publish-pending.json`、`state\publish-done.json` | 发布方 | Windows 保护锁与意图记录 |

### 领取规则（三个平台完全一致）

1. 发布方取得平台锁；`.ready` 或 `state/pending.json` 存在时以退出 `75` 拒绝。
2. 若 `.attempted` 存在，读取设备的上次结果。只有终态值才清除标记，其他情况以退出 `75` 拒绝。Windows 上该拒绝报告为 `PUBLISH-ERROR:inbox-busy` 而不是数字码，含义相同。
3. 切换之后发布方先写 `.attempted`，再写 `.ready`。`.ready` 之前的失败只移除本次尝试的临时文件。

终态值（`contract.TERMINAL_APPLY`）：`applied`、`applied-degraded`、`failed`、`skipped`、`disabled`。

成功轮次接受的值（`contract.ACCEPTED_APPLY`）：`applied`、`applied-degraded`、`skipped`。

### 设备端锁辅助（Android）

发布方用与 agent 相同的所有权记录实现取得 `state/operation.lock.d`，因此发布与 apply 不会重叠。支持两种设备布局，对外接口相同：

| 布局 | 路径 | 函数 |
| --- | --- | --- |
| 当前 agent 包 | `<package>/lib/lock.sh` | `lock_acquire PATH TMP-PARENT`、`lock_release PATH` |
| 较早的包 | `<package>/platform/android/lockutil.sh` | 同名同参数 |

- 先探测 `lib/lock.sh`；`lockutil.sh` 是发布方为 agent 锁合并之前安装的包携带的回退实现。
- 两者都从 `BUSYBOX_BIN` 读取 BusyBox 二进制，该变量由发布方从 `platform.android.busybox` 导出。
- 发布方固定调用形态（`lock_acquire <lock> <state-dir>`、`lock_release <lock>`）；两个文件都不存在时，它在上传或领取任何内容之前以 `PUBLISH-ERROR:stage-invalid` 拒绝。
- 未来若签名不同，需要在 `publish-android.sh` 内适配；此处的线上契约仍是"任何收件箱写入之前取锁，退出时释放"。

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

发布之后控制器用 Ansible 模块读取设备：

- Linux 用 `shell`，Android 用 `raw`，Windows 用 `win_shell`。
- 设备只打印一行 `PROXY_RECEIPT:<json>`，包含 `applied_snapshot_id`、`last_result`、`last_error` 以及（Windows）`config_sha256`。
- POSIX 平台为配置文件打印 `PROXY_HASH:<64 hex>`。
- 控制器只解析这些标记，只保存白名单字段，忽略流上的其他内容。

探针有单次调用上限（`OBSERVE_TIMEOUT_S`，60 秒），轮次被取消时立即停止。

## 5. 发布器输出

发布器从不向控制器打印自由格式诊断。

- 失败：stderr 上的 `PUBLISH-ERROR:<token>`，外加非零退出码。
- 已提交但清理未完成（Windows）：`PUBLISH-WARN:cleanup-unconfirmed`，退出 `10`。

白名单代码：

`publish-interrupted`、`restore-unconfirmed`、`stage-owner-set-failed`、`stage-acl-invalid`、`backup-exists`、`inbox-busy`、`stage-invalid`、`publish-failed`。

其他任何代码都被控制器归约为 `publish-failed`。

## 6. 退出码

| 码 | 含义 |
| --- | --- |
| `0` | 成功 |
| `1` | 失败：source 失败、构建失败，或至少一个设备未应用 |
| `2` | 配置、gate 或内部失败；没有发布任何内容 |
| `10` | 仅 Windows 发布器：bundle 已发布，本地清理未确认 |
| `75` | 忙：锁被占用、收件箱忙，或上一次尝试未完成 |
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

Windows 包保持同样的收件箱/领取契约，只是文件名不同，并多一条恢复记录：

- 提交点是"阶段目录 rename 到收件箱"。
- rename 之前写 `state\publish-pending.json`，之后写 `state\publish-done.json`。pending 记录没有相等的 done 记录时，下一次运行以 `publish-interrupted` 停止。
- 提交前回滚从 `inbox-old-<stage-id>` 恢复上一份收件箱；无法证明恢复成功时保留 pending 记录，运行报告 `restore-unconfirmed`。
- 越过提交点之后只有清理可能失败；它报告为 `PUBLISH-WARN:cleanup-unconfirmed`、退出 `10`，绝不记为发布失败。

## 9. 另一条 POSIX 传输通道

`platform/ansible/plugins/action/publish.py` 把同一套协议实现为 Ansible action，供从 playbook 发布 Linux 布局的运行者使用。它接受 `bundle`、`platform`、`package_root`、`stage_dir` 与 `stage_prefix` 作为任务参数，并要求控制器环境中有 `PD_ROOT`。

该 action 用 `flock` 锁 `state/operation.lock`，即 Linux 包的锁。Android 包用自身所有权记录锁 `state/operation.lock.d`，同一路径上的 `flock` 并不排斥它；因此该 action 对 `platform=android` 直接拒绝，并提示改用 `platform/posix/publish-android.sh`，而不是去获取一个 agent 根本不认的锁。
