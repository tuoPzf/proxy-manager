# 架构说明

> **2026-12-22 用户批准架构同步**：用户明确同意按现行六包、`bundle.json` 提交点与独立回执协议修订本文旧表述；仅同步过时协议与交付形态，不改变设计目标与约束。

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
    Ctl->>Agent: 发布 bundle（snapshot/devices/rules/run + bundle.json 最后提交）
    Agent->>Agent: 认领 → 同轮重测候选及在用成员 → 比分 → 胜出才校验并切换
    Agent-->>Ctl: 回执 applied / failed / skipped（附比分与原因）
    Ctl->>Ctl: 汇总 journal，结束本轮
```

单轮失败不会回滚已成功的设备；未知结果保留屏障，下一轮按归属结算。

快照上限与新装缺省均为 256 个节点，Linux/Android/Windows 三端共用同一上限；已有配置显式写下的 128（及 schema 范围内其它旧值）原样保留，不自动放大。设备不直接按控制端排名建池：它把候选路径与本代在用池成员（含已退订成员）放进同轮测量计划，同路径（含 relay 两跳）只测一次。每路径网络预算上限 60 秒（单次延迟/下载/国家/站点请求各自 5/10/5/5 秒，且不超过路径剩余预算），三端统一；整轮采样预算缺省 3600 秒、默认 4 分片（上限 8、不超过节点数），按实际路径数与最重分片负载在整轮预算内缩短每路径预算（先扣分片宽限与每路径进程开销；POSIX 端不足延迟单次上限 5 秒、Windows 端不足 2 秒即在探针启动前拒绝），绝不放大上限；分片共享截止不超过整轮 3600 秒。评分以请求成功率/可靠性 60、时延 25、吞吐 15 合成 0–100 分，同一组池等权汇总；仅候选严格更高才切换，平分或更低保留在用代。缺测行（`measured=false`）不可当零分，比较要求计划内全部路径都有有效测量行，缺测或采样不完整按不完整比较拒绝并以 `measure-failed` 终止，不切换。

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
    idle --> claimed: 控制器写入 bundle-<snapshot>-<attempt>/（bundle.json 提交）
    claimed --> applying: 设备端原子领取整个已提交 bundle
    applying --> applied: 得分更高且切换验证通过
    applying --> degraded: 部分验证通过
    applying --> failed: 采样不完整或构建、切换失败
    applying --> skipped: 未胜出
    applied --> idle
    degraded --> idle
    failed --> idle
```

- **bundle**：`snapshot.json`、`devices.json`、`rules.json`、`run.json` 四个文件；`bundle.json` 是唯一提交标记且必须最后原子落地（控制器与设备端均不再使用 `.ready`/`.attempted`），每次投递使用独立 `attempt_id` 并写不可变回执 `receipts/<attempt>.json`。快照最多 256 个节点（三端 schema 同为 256；已有显式 128 配置仍合法）。
- **同轮评分**：候选路径与在用池成员同轮同条件测速，同路径去重；按池等权汇总候选与在用比分（60/25/15，0–100）。仅候选严格高分才切换；平分或更低写 `skipped`（`stage=score-not-higher`、`error=null`、带 `comparison{candidate,current,decision}`）并保留在用代。
- **预算与分片**：每路径网络预算上限 60 秒，单次请求上限为延迟 5、下载 10、国家 5、站点 5 秒（三端统一）；整轮预算缺省 3600 秒、默认 4 分片（上限 8、不超过节点数），按实际路径数与分片负载在整轮预算内缩短每路径预算（POSIX 端下限 5 秒、Windows 端下限 2 秒，放不下则测前拒绝），分片共享截止不超过整轮 3600 秒。
- **缺测处理**：预算耗尽、未探测或 `measured=false` 不算零分；比较不完整即 `measure-failed`，写回执与未知屏障，不切换、不动在用代。已测但未达门槛的节点是 `measured=true`/`eligible=false` 的零分行，只影响自身入选。
- **认领**：设备端只领取带 `bundle.json` 提交标记的目录（原子 rename 领取），结果未知时保留冻结/屏障与现场，不静默丢弃。
- **回执**：`applied.json` 记录版本、快照 ID、内容哈希、输入 ID、结果与错误码；`last_result` 为单行终态；同轮比分结果附 `comparison`。
- **终态词表**：`applied`、`applied-degraded`、`skipped`、`failed`、`disabled`；中间态包括 `rolled-back`、`rollback-unconfirmed` 等，未知状态一律按未结算处理。
- **退出码**：`0` 成功、`1` 部分失败、`2` 未知/内部错误、`3` 源全部失败、`75` 忙、`143` 终止。

## 5. 配置边界

| 类别 | 位置 | 说明 |
|---|---|---|
| 控制端配置 | `config/config.json` | 路径、工具、调度、分发参数、各平台根路径；`snapshot.max_selected` 1–256（新装缺省 256，已有显式 128 等值保留） |
| 设备端配置 | `config/*.conf` / `package.config.json` | 安装前缀、端口、服务名、守护周期、阈值 |
| 设备清单 | 独立 JSON | 每台设备的 id、平台、传输方式、端口与路径 |
| 订阅与凭据 | 仓库之外 | 由运行账户私有持有，权限 `0700`/`0600` |

代码内不出现宿主相关的绝对路径、设备名或端口字面量；缺失必填配置时按 fail-closed 退出。

## 6. 可靠性与回滚

- 控制端：一轮一个 journal，记录阶段、错误码、每设备回执；源失败与快照失败写入稳定的错误码。快照最多 256 个节点（新装缺省与 schema 上限 256，三端统一；已有显式 128 等配置保留）。
- 设备端：以实际在用池成员为基线，含订阅已移除成员。每轮与候选交错同条件测量，同路径去重。按同一组池等权汇总，请求成功率占 60、延迟 25、吞吐 15，合成 0–100 质量分；单次超时只计该次失败并保留已成功数据，不否决整轮。每条路径网络预算上限 60 秒，单次请求上限为延迟 5、下载 10、国家 5、站点 5 秒（三端统一）；整轮预算缺省 3600 秒、默认 4 分片（上限 8），按实际路径数与分片负载在整轮预算内缩短每路径预算（POSIX 端下限 5 秒、Windows 端下限 2 秒，放不下则测前拒绝），分片共享截止不超过整轮 3600 秒。采样不完整或缺测（`measured=false`）则无法比较，按 `measure-failed` 终止、不切换；无在用版本按零分。仅候选严格高分才应用，平分保留并写 `skipped`/`score-not-higher`（带 `comparison`）。重测不重发旧版本。保留站点限制、`xray -test`、进程归属和切换事务恢复；不再按网络健康检查否决或回滚。
- 升级：**先升级三个设备端包，再升级控制端**（新控制端契约依赖已升级 agent）；`manifest.before/after` + 事务记录；失败按清单回放，回滚不确认时保留现场并返回专用退出码。
- 卸载：只删除清单中且内容仍匹配的文件；状态、收件箱与用户文件保留。
- 验证边界：1.2.1 已在隔离副本完成六包构建（`SHA256SUMS` 校验通过）与离线回归（common/compare/linux/android/windows/relay/egress 全部通过，见 `docs/STATUS-SUMMARY.md`），并已完成真机部署验收（六组件 1.2.1 部署确认、Android 应用成功）；独立的 [phone_openssh](https://github.com/tuoPzf/phone-openssh) 3.1.0 模块（私有仓库，需授权访问）安装验收通过，修复 Android 发布 SSH 无响应。未做长期稳定性或故障注入验证；Windows 包没有 PowerShell 运行时，只有静态结构测试与 jq 用例；离线通过不能替代真实设备、整机重启、GUI 或鉴权 API 验证。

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
