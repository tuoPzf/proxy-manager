# 1.1.1 状态摘要

本文件是 `STATUS.md` 的公开摘要，只保留与源码和交付包有关的事实。运行环境的主机名、地址、
订阅来源与账户信息不在此列。

## 版本

- 版本号：`1.1.1`（`VERSION` 单一来源写入六个包）。
- 六个包：`proxy-distributor`、`proxy-agent-linux`、`proxy-agent-android`、
  `proxy-agent-windows`、`proxy-relay`、`proxy-egress`。
- 仓库只包含源码、构建脚本与文档；`vendor/`（第三方二进制与 geo 数据）与 `packages/`
  （构建产物）不随仓库发布，见 `BUILD.md`。

## 本次变更（1.1.1）

- 三个设备端统一逐成员健康探测：单个临时 Xray 实例 + 每成员独立回环 SOCKS inbound，
  relay 成员按 `dialerProxy` 带 hop；单成员失败不影响同池。
- 阈值 `1→1、2→1、3→2、4→2`，低于阈值返回 1 并回滚；可证明 fail-closed 空池返回 2 /
  `applied-degraded`。
- worker 受 `HEALTH_PROBE_WORKERS` 控制（默认 2，范围 1..8），超时预算覆盖预处理、端口选择、
  Xray 启动与探测。
- 输出增加逐成员 `MEMBER` 与逐池 `SITE` 行；失败/降级证据写入
  `state/diagnostics/health-last.log`，guard 只读 tick 不写。
- Android 事务证据本轮补齐；distributor/relay/egress 源码未改。

## 测试

| 套件 | 结果 |
|---|---|
| common | 1030 PASS |
| linux | 含 vendor 的交付树 444/444 PASS；仓库树 435/436，唯一环境项 `install-replace-binaries/bin/vendor-present` |
| android | 1176/1177 PASS（本机无 mksh，唯一环境项 `lock-shell-mksh/mksh/available`；有 mksh 时可全过） |
| windows | 775 条结构断言 PASS，无 PowerShell 运行时 |
| distributor | ctl 88 / publish 210 / allow 23 / root 78 / cleanup 119 / relay 46（本轮未改源码，沿用既有数字） |
| relay | 本机 fault-injection ok=99 fail=3（root/crontab/挂载环境相关，源码未改）；包内 102 项沿用 |
| egress | 本机 fault-injection ok=120 fail=2（root/crontab/挂载环境相关，源码未改）；包内 124 项沿用 |

以上是源码级与包内测试数字。Windows 套件是静态结构测试，完整安装/卸载/崩溃恢复仍非自动化
验证，1.1.1 升级已在真机执行；真机覆盖面与未验证项以 `DELIVERY-v1.1.md` 第 7 节为准。

## 审计与运行态

- **审计**：reviewer 对最终源码与四设备部署方案出具 `PASS WITH NOTES`（2026-12-17）；范围仅限
  四设备 1.1.0→1.1.1 代码升级与只读验证，不改 timer、服务启停、配置或池规则，不发起新一轮发布。
- **源码与包**：1.1.1 六包按本轮 `SHA256SUMS` 校验，三设备端改动覆盖上述测试项；
  distributor/relay/egress 未改源码。
- **真机升级**：四台设备（两台 Linux、一台 Android、一台 Windows）已完成 1.1.0→1.1.1 代码升级
  并做只读验证：`VERSION` 与清单版本更新、变更文件 SHA 与包一致、`active`/`applied` 未变、无
  pending/claim/freeze、服务与 xray 进程及配置未变、临时目录与锁已清理；升级事务回执为 `complete`。
  Linux 端 unit 模板差异未执行 `install --update-units`；Android 与一台 Linux 首次因 `apply.lock`
  被周期任务占用未写入即退出，重试（等待同一锁并 `--locked`）成功。
- **未重新部署**：distributor/relay/egress 本轮未重新部署，未发新一轮，未改 timer、配置或池规则。
- 结论不包含“全部通过”“100%”“保证”之类的绝对表述；带条件的项都列在交付说明的未验证清单里。

## 运行态（摘要）

- 真机验证覆盖四台设备升级后的现状：版本、`upgrade.json`/事务回执、`installed.manifest`、
  active/applied、服务状态与 xray 进程及加载配置核对；三设备端健康检查按 `MEMBER`/`SITE` 逐成员
  输出（含 Android 补齐），失败证据仅写本机 `state/diagnostics/health-last.log`。
- 已知遗留：Windows 仅静态结构测试，完整安装/卸载/崩溃恢复未自动化验证（1.1.1 升级已在真机
  执行）；Android guard 每 tick 的进程/套接字扫描有固定开销，已通过降低 tick 频率控制。
- relay/egress 数据面本轮未测（各端 active 配置无 relay 出站）；本机 fault-injection 的环境相关
  失败见 `DELIVERY-v1.1.md` 第 5 节。

## 未验证项

完整清单见 `DELIVERY-v1.1.md` 第 7 节，包括：Windows 完整真机安装/卸载/崩溃恢复（1.1.1 升级
已在真机执行）、归档不可复现、relay 默认无来源过滤、relay 数据面未测、egress 状态脚本的证明
边界、relay/egress 备份的敏感数据保管、设备 `state/installed.manifest` 历史写入问题、
Linux 完整测试依赖含 `vendor/` 的交付树。
