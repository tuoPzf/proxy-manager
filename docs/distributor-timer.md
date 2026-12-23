# 分发器必须启用 timer 才有效

`proxy-distributor` 是 **oneshot**：只有被显式调用时才跑一轮，跑完退出。设备端**不会主动拉取**快照
（架构约束：分发由控制端推送）。因此控制端只有两个触发入口：

1. 手工 `systemctl start proxy-distributor.service`；
2. `proxy-distributor.timer` 按周期触发。

**只装包、只发一轮、不启用 timer，等于把整条流水线停在那里。** 设备会一直使用最后一次应用的快照，
直到那批节点失效为止；期间不会报错，也不会自愈。这是最容易踩的运维坑，本文件把启用流程、验收口径、
失败语义与回滚边界一次写清。

---

## 1. 启用前预检（全部只读）

```sh
# 1) 两个 unit 的现状：timer 应为 disabled/inactive，service 应为 inactive
systemctl is-enabled proxy-distributor.timer
systemctl is-active  proxy-distributor.timer proxy-distributor.service

# 2) 不能有未结算的 attempt（只应有 *.lock，不应有 *.json）
ls -1 /var/lib/proxy-manager/distributor/publish/_inflight/*.json 2>/dev/null || echo "no barrier"

# 3) 磁盘余量（一轮 bundle + runs 增量很小，但要留余量）
df -h /var/lib

# 4) 逐设备 SSH 可达性（用配置里的 key 与 known_hosts；离线设备会让整轮 failed）
ssh -o BatchMode=yes <device> true   # 用配置里的 key 与 known_hosts 逐台探测
```

预检结论只有两种：**可以启用**，或**先修干净**（有 `*.json` 屏障、有正在跑的轮次、磁盘将满）。
带着未结算屏障去启用，只会让每一轮都按 `redelivery-blocked` 失败。

---

## 2. 启用

```sh
systemctl enable --now proxy-distributor.timer
systemctl list-timers proxy-distributor.timer --all
systemctl is-active proxy-distributor.service
```

预期表现：

- `is-enabled` 变 `enabled`，`is-active` 变 `active`；
- **首次启用会立刻补跑一轮**（`OnBootSec=15min` 的开机补跑触发点在主机已运行超过 15 分钟后，
  启用即视为已到期，再加 `RandomizedDelaySec` 的 0–5 分钟随机延迟）；
- `list-timers` 的 `LAST` 变成刚才、`NEXT` 暂时为空，`service` 进入 `activating`。

不想立刻跑一轮，就先只 `systemctl enable proxy-distributor.timer`（不 `--now`）：这样不会触发补跑，
但**在你手工 `start` 或下次开机之前也不会发生任何轮次**——等于没生效，不要误解成"已经自动了"。

---

## 3. 一轮跑多久

- `controller.wait_apply`（默认 4200 秒）是**单批**等待设备回执的预算。设备侧整轮采样窗口是 3600 秒
  （4 分片、每路径至多 60 秒并由整轮预算动态裁剪），所以 4200 秒里留了 600 秒给 SSH 提交、设备应用与回执轮询；
  把 `wait_apply` 调低到 3600 秒以下会让正常采样轮次在回执前被截断；
- `controller.parallel`（默认 3）决定并发批数；
- 服务本身 `TimeoutStartSec=4h` 是硬上限（快照采样批次 + 全部设备分发批次合计）。

四台设备、并发 3 的典型量级是十几分钟到一小时，不必然跑满 4 小时。
不要用"服务还在 activating"判断卡死，先看 `pd-status` 的 `stage`。

---

## 4. 验收口径（"这轮干净"的唯一标准）

`pd-status` 只反映控制端视角，**不能**单独作为通过依据。逐项核对：

```sh
# a) 本轮 journal
pd-status --config /etc/proxy-manager/config.json

# b) 逐设备回执：必须是 published + applied/applied-degraded/skipped，
#    且 snapshot_id == attempt_snapshot_id == applied_snapshot_id
ls /var/lib/proxy-manager/distributor/receipts/<run_id>/

# c) 没有残留屏障
ls -1 /var/lib/proxy-manager/distributor/publish/_inflight/*.json 2>/dev/null || echo "clean"

# d) 设备侧确实应用了同一代：Linux/Android 读 state/applied.json 或 bin/status.sh --json，
#    Windows 读 C:\ProgramData\proxy-manager\state\applied.json

# e) 设备侧没有 freeze（健康失败会写 freeze，之后该设备会一直拒收）
```

五项全过才算这一轮通过。只有 a 通过而 b/c/d/e 没查，属于"看起来成功"。

---

## 5. 失败语义：一台设备掉线会怎样

契约规定（见 `docs/CONTRACT.md`）：**只要有一台已启用设备的回执不达标，整轮记 `failed`、退出 1**，
systemd 把 unit 标成 failed。这不是闸门，也不影响已经发出去的其他设备：

- 分发是并行的、逐设备独立的，单台失败不阻断其他设备；
- 掉线设备**不补发、不重试**，等下一轮（架构 §3.5、§9 约束 7）；
- 因此"设备一旦掉线，要等下一个周期才补上"，不是"回来立刻发"。

**timer 不会被 failed 卡住。** 在 systemd 255 上实测（临时 transient oneshot，`Result=exit-code`，
`ExecMainStatus=1`，配 `OnUnitInactiveSec=8s`）：失败后 timer 仍按周期再次触发，`LAST`/`NEXT` 正常推进。
也就是说，一台长期离线的设备会让**每一轮都记 failed**，但永远不会让调度停摆——这是预期行为，
不要因为看到 failed 就去关 timer。

---

## 6. 中断的正确姿势

- **不要在 distribution 阶段 `systemctl stop`**。发布器在远端 commit 之前就写了 inflight 屏障，
  中途被杀（尤其 `TimeoutStopSec=90s` 到点被 KILL）会留下 `redelivery-blocked`，此后该设备每轮都失败，
  只能人工核对 `_inflight/<device>.json` + 回执后处置，而文档明确要求不要动它。
- 确实要中断，只在 `sources` / `snapshot` 阶段停（此时尚未写屏障），控制器会记 `terminated`、
  删临时源目录、退出 143。
- 中断后必须逐设备核对：`_inflight/*.json` 是否为空、回执是否终态、设备 `applied.json` 是否一致。

---

## 7. 回滚边界

`systemctl disable --now proxy-distributor.timer` 的语义是 **停止未来调度**，不是回滚：

- 已经 `PUBLISH-OK` 落进设备 inbox 的 bundle，设备端自己的定时应用器会在下一分钟内应用，
  与控制器是否还在跑无关；
- disable 不会把任何设备退回旧版本；
- 设备回退要用各自设备上保留的 `state/generations/`（Linux/Android/Windows 都保留多代）；
- 需要冻结整个流水线时，`disable --now` 之后还要逐设备确认当前 `applied.json`。

---

## 8. 周期参数

```ini
[Timer]
OnBootSec=15min              # 开机后补跑一次，只一次
OnUnitInactiveSec=8h         # 上一轮结束后 8 小时再跑
RandomizedDelaySec=5min      # 0–5 分钟随机，避免多控制端同刻
```

改周期：编辑 unit → `systemctl daemon-reload` → `systemctl restart proxy-distributor.timer`。
注意 `OnBootSec` 与 `OnUnitInactiveSec` 不要设成同一触发点（模板注释已说明）。

---

## 9. 排障速查

| 现象 | 先看 |
| --- | --- |
| 启用后没有任何轮次 | `systemctl is-active proxy-distributor.timer`；是否只 `enable` 没 `start` |
| 每轮都 failed，但设备都正常 | 回执里 `apply_status` 与 `snapshot_id` 是否三值一致；设备是否有 `state/freeze` |
| 某台设备永远停在旧版本 | `publish/_inflight/<device>.json` 是否存在；设备 `state/attention` |
| 轮次卡在 `activating` 很久 | `pd-status` 的 `stage`；`journalctl -u proxy-distributor.service` |
| 某轮把设备配置换坏 | 设备侧回退到上一代 `state/generations`；控制端不要用 stop 去"修" |

---

## 10. 一句话总结

> 装完控制端，**要么显式启用 `proxy-distributor.timer`，要么每个发版窗口手工起一轮**；
> 两者都不做，节点就永远不会更新，而且不会有任何告警。
