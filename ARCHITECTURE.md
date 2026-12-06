# 架构说明

本文描述 proxy-manager 的组件、数据流、部署形态与设备端契约。所有部署相关的值（路径、端口、服务名、周期）均由配置提供，本文只描述结构与约束。

## 1. 角色划分

```mermaid
flowchart TB
    subgraph 控制端
        SCH[调度器 systemd timer]
        CTL[控制器 proxy-distributor]
        SRC[订阅拉取]
        SNAP[快照构建]
        DIST[分发器]
        JRN[journal / 回执]
        SCH --> CTL
        CTL --> SRC --> SNAP --> DIST --> JRN
    end
    subgraph 设备端
        AG[agent 守护]
        INB[收件箱]
        AP[采样/构建/应用]
        XR[xray]
        AG --> INB --> AP --> XR
    end
    DIST -->|bundle| INB
    AP -->|回执| JRN
```

控制端独占订阅、排名与调度；设备端只在本机网络测速并应用配置，不订阅、不排名其他设备。

## 2. 一轮分发

```mermaid
sequenceDiagram
    participant Timer as 定时器
    participant Ctl as 控制端
    participant Agent as 设备端
    Timer->>Ctl: 启动一轮
    Ctl->>Ctl: 拉取订阅 → 解析 → 候选集
    Ctl->>Ctl: 本机测速 → 排名 → 构建 snapshot
    Ctl->>Agent: 发布 snapshot/devices/rules + .ready
    Agent->>Agent: 认领 → 本机测速 → 构建 → xray -test → 健康 → 应用
    Agent-->>Ctl: 回执 applied / applied-degraded / failed / skipped
    Ctl->>Ctl: 汇总 journal，结束本轮
```

单轮失败不会回滚已成功的设备；未知结果保留屏障，下一轮按归属结算。

## 3. 包结构

六个包共享同一套核心逻辑（`src/common/`），但各自只携带运行所需的部分：

| 包 | 入口 | 核心 | 平台适配 |
|---|---|---|---|
| distributor | `bin/proxy-distributor`、`bin/pd-*` | `lib/` + `core/` + `schema/` | `platform/{posix,windows}` |
| linux | `bin/{install,upgrade,uninstall,status,apply}.sh` | `core/` + `schema/` | `platform/linux/` |
| android | 同上 | `core/` + `schema/` | `platform/android/` |
| windows | `install.ps1` 等 | `lib/` + `lib/jq/` | `platform/windows/` |
| relay | `install.sh`、`uninstall.sh`、`status.sh` | 包内渲染脚本 + xray | systemd + nft |
| egress | `install.sh`、`uninstall.sh`、`status.sh` | `lib/render.sh` + xray | systemd |

每包自带 `MANIFEST`（哈希与权限），安装、升级、卸载都以清单为准。relay 与 egress 是可选组件：
relay 提供第二跳落地，egress 提供控制端拉取订阅用的回环出口，二者都不参与设备发布循环。

## 4. 设备端契约

```mermaid
stateDiagram-v2
    [*] --> idle
    idle --> claimed: 发布方写入 .ready
    claimed --> applying: 设备端改名 .attempted
    applying --> applied: 健康通过
    applying --> degraded: 部分验证通过
    applying --> failed: 构建/健康失败
    applied --> idle
    degraded --> idle
    failed --> idle
```

- **bundle**：`snapshot.json`、`devices.json`、`rules.json` 三份文件；`.ready` 必须最后原子落地。
- **认领**：设备端把 `.ready` 改为 `.attempted`，表示该批次已被接手；结果未知时保留 `.attempted`，不静默丢弃。
- **回执**：`applied.json` 记录版本、快照 ID、内容哈希、输入 ID、结果与错误码；`last_result` 为单行终态。
- **终态词表**：`applied`、`applied-degraded`、`skipped`、`failed`、`disabled`；中间态包括 `rolled-back`、`rollback-unconfirmed` 等，未知状态一律按未结算处理。
- **退出码**：`0` 成功、`1` 部分失败、`2` 未知/内部错误、`3` 源全部失败、`75` 忙、`143` 终止。

## 5. 配置边界

| 类别 | 位置 | 说明 |
|---|---|---|
| 控制端配置 | `config/config.json` | 路径、工具、调度、分发参数、各平台根路径 |
| 设备端配置 | `config/*.conf` / `package.config.json` | 安装前缀、端口、服务名、守护周期、阈值 |
| 设备清单 | 独立 JSON | 每台设备的 id、平台、传输方式、端口与路径 |
| 订阅与凭据 | 仓库之外 | 由运行账户私有持有，权限 `0700`/`0600` |

代码内不出现宿主相关的绝对路径、设备名或端口字面量；缺失必填配置时按 fail-closed 退出。

## 6. 可靠性与回滚

- 控制端：一轮一个 journal，记录阶段、错误码、每设备回执；源失败与快照失败写入稳定的错误码。
- 设备端：应用前校验候选（`xray -test`）、应用后健康检查；失败恢复 `last-good` 配置并保留证据。
- 升级：`manifest.before/after` + 事务记录；失败按清单回放，回滚不确认时保留现场并返回专用退出码。
- 卸载：只删除清单中且内容仍匹配的文件；状态、收件箱与用户文件保留。

## 7. 部署形态

```mermaid
flowchart LR
    U[运维终端] -->|SSH| CTL[控制端]
    CTL -->|SOCKS5 127.0.0.1:20808| E[proxy-egress]
    E -->|TCP/443| R[proxy-relay]
    E -->|其它端口| UP[订阅上游]
    R --> UP
    CTL -->|发布 bundle| L[Linux 设备]
    CTL -->|发布 bundle| A[Android 设备]
    CTL -->|发布 bundle| W[Windows 设备]
```

- 控制端可与其中一台 Linux 设备同机部署，此时该设备作为本机目标。
- 设备离线时本轮跳过该设备，不影响其他设备。
- 传输层使用系统 `ssh`/`scp`：设备清单声明 host、port、user、key、可选 sudo 与 ProxyCommand；仓库不包含通道凭据。
- 运行时二进制随包提供（Xray、jq、curl、WinSW 与 geo 数据）；geo 通过 `XRAY_LOCATION_ASSET` 注入到 Xray 进程。
- relay 与 egress 均为可选：不用它们时控制端直连订阅、设备仍按单跳运行。详见
  `docs/relay-architecture.md` 与 `docs/egress-architecture.md`。
