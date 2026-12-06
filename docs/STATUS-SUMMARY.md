# 1.1.0 状态摘要

本文件是 `STATUS.md` 的公开摘要，只保留与源码和交付包有关的事实。运行环境的主机名、地址、
订阅来源与账户信息不在此列。

## 版本

- 版本号：`1.1.0`（`VERSION` 单一来源写入六个包）。
- 六个包：`proxy-distributor`、`proxy-agent-linux`、`proxy-agent-android`、
  `proxy-agent-windows`、`proxy-relay`、`proxy-egress`。
- 仓库只包含源码、构建脚本与文档；`vendor/`（第三方二进制与 geo 数据）与 `packages/`
  （构建产物）不随仓库发布，见 `BUILD.md`。

## 测试

| 套件 | 结果 |
|---|---|
| common | 1030 PASS |
| linux | 434 PASS |
| android（指定 mksh 运行） | 1182 PASS |
| windows | 762（包内 768）条结构断言 PASS，无 PowerShell 运行时 |
| distributor | ctl 88 / publish 210 / allow 23 / root 78 / cleanup 119 / relay 46 |
| relay | 102 项通过 |
| egress | 124 项通过 |

以上是源码级与包内测试数字。Windows 套件是静态结构测试，未在真机执行安装、升级、卸载与
崩溃恢复；真机覆盖面与未验证项以 `DELIVERY-v1.1.md` 第 6 节为准。

## 审计

- 六个包分别由只读复核流程出具 **PASS WITH NOTES**，运行态同样为 **PASS WITH NOTES**。
- 本轮修掉的实现问题包括：安装器旧路径检测、Linux 默认写入系统 `/usr/bin`、Windows 服务接管链、
  relay 卸载改受管清单、egress 配置归属与回滚事务、文档口径与实现不一致等。
- 结论不包含“全部通过”“100%”“保证”之类的绝对表述；带条件的项都列在交付说明的未验证清单里。

## 运行态（摘要）

- 控制端、Linux 设备、Android 设备与 Windows 设备均已完成一轮快照发布与应用，回执为
  `published/applied`；各端健康探测正常。
- relay 与 egress 已完成独立安装、状态检查与端到端出口验证。
- 已知遗留：Windows 仅静态测试；部分主机存在历史告警（`sources-file-permissions`）；
  Android guard 每 tick 的进程/套接字扫描有固定开销，已通过降低 tick 频率控制。

## 未验证项

完整清单见 `DELIVERY-v1.1.md` 第 6 节，包括：Windows 真机流程、归档不可复现、
relay 默认无来源过滤、egress 状态脚本的证明边界、relay/egress 备份的敏感数据保管、
设备 `state/installed.manifest` 历史写入问题。
