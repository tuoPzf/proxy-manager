<h1 align="center">proxy-manager</h1>

<p align="center">
  <em>多设备代理池管理：控制端统一调度，设备端本机测量与自应用</em>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/license-MIT-blue.svg" alt="License">
  <img src="https://img.shields.io/badge/release-1.0.0-brightgreen.svg" alt="Release">
  <img src="https://img.shields.io/badge/platform-Linux%20%7C%20Android%20%7C%20Windows-lightgrey.svg" alt="Platforms">
  <img src="https://img.shields.io/badge/packages-4-informational.svg" alt="Packages">
</p>

---

proxy-manager 把「订阅聚合 → 测速排名 → 快照构建 → 多端分发 → 本端应用」串成一条可重复执行的流水线。控制端只负责收集与调度，每台设备在自己的网络里完成测量与配置落地，互不共享排名，也不互相转发流量。

项目由四个可独立安装的包组成：一个控制端和三个设备端（Linux、Android、Windows）。所有部署参数由配置文件提供，同一份代码可以运行在不同前缀、不同端口、不同服务名的环境中。

## Features

- **多源订阅聚合**：按源解析、去重、隔离失败源，源异常不影响其它源。
- **本机测量**：设备在自己的网络完成延迟、下载与可靠性采样，按统一公式形成排名。
- **快照分发**：控制端构建 `snapshot` 并连同设备清单与规则一起下发，`.ready` 最后原子落地。
- **三平台设备端**：Linux、Android（Magisk/root）、Windows（PowerShell 5.1）各自完成构建、校验与健康检查。
- **开箱即用**：Xray、jq、curl、WinSW 等运行时二进制随包提供，安装器默认落位并校验版本。
- **配置驱动**：安装前缀、端口、服务名、调度周期、设备身份均来自配置，缺必填项时 fail-closed。
- **事务化生命周期**：安装、升级、卸载以 `MANIFEST` 为准；升级带前后清单与回滚，卸载只删除仍匹配的文件。
- **可观测**：每轮生成 journal 与每设备回执；阶段、错误码与结果可追溯。
- **守护与自愈**：设备端守护负责收件箱消费、健康巡检与失败恢复；Android 端包含透明数据面与 sshd 拉起。

## Packages

| 包 | 说明 |
|---|---|
| [proxy-distributor-1.0.0.tar.gz](packages/proxy-distributor-1.0.0.tar.gz) | 控制端：订阅、测速、快照、分发、回执、调度 |
| [proxy-agent-linux-1.0.0.tar.gz](packages/proxy-agent-linux-1.0.0.tar.gz) | Linux 设备端 |
| [proxy-agent-android-1.0.0.tar.gz](packages/proxy-agent-android-1.0.0.tar.gz) | Android 设备端（Magisk/root） |
| [proxy-agent-windows-1.0.0.zip](packages/proxy-agent-windows-1.0.0.zip) | Windows 设备端（PowerShell 5.1） |

校验文件：[SHA256SUMS](packages/SHA256SUMS)。

安装顺序：先安装三台设备端，再安装控制端。

## Architecture

```mermaid
flowchart LR
    subgraph Controller
        S[Subscriptions] --> F[Fetch / Parse]
        F --> M[Local measurement]
        M --> R[Ranking]
        R --> K[Snapshot bundle]
        K --> D[Distributor]
        D --> J[Journal / Receipts]
        T[Timer] --> D
    end
    subgraph Agents
        I[Inbox] --> A[Sample / Build / Apply]
        A --> X[xray]
        G[Guard] --> A
    end
    D -->|snapshot + devices + rules| I
    A -->|receipt| J
```

- 控制端按周期拉取订阅，在本机测速并排名，生成快照。
- 设备端收到 bundle 后在本地再测速、构建候选、执行 `xray -test` 与健康检查，再原子替换配置。
- 回执写回控制端，未结算的状态会被保留，不做猜测式回滚。

更完整的组件、状态机与接口说明见 [ARCHITECTURE.md](ARCHITECTURE.md)。

## Quick start

1. 在设备端主机解压对应包，按 `docs/<platform>/INSTALL.md` 填写配置并安装。

```shell
tar -xzf proxy-agent-linux-1.0.0.tar.gz
cd proxy-agent-linux-1.0.0
sudo ./bin/install.sh --prefix /opt/proxy-package --config /etc/proxy-manager/package.conf
```

2. 在控制端解压分发器包，配置订阅目录、设备清单与规则。

```shell
tar -xzf proxy-distributor-1.0.0.tar.gz
cd proxy-distributor-1.0.0
sudo ./install.sh --config /etc/proxy-manager/config.json
```

3. 运行一轮分发并确认回执。

```shell
sudo ./bin/proxy-distributor --config /etc/proxy-manager/config.json --apply
./bin/pd-status --config /etc/proxy-manager/config.json
```

4. 启用定时器。

```shell
sudo systemctl enable --now proxy-distributor.timer
```

## Prerequisites

- 控制端：Linux、`python3`、`ssh`/`scp`、`jq`；不需要 Ansible。
- Linux 设备端：`systemd`、`root`、`sshd`；xray/jq/curl 与 geo 数据随包。
- Android 设备端：`root` + `Magisk`（提供 busybox）、`sshd`（用于控制端连接）；xray/jq/geo 随包。
- Windows 设备端：Windows 10/11、PowerShell 5.1、管理员权限、OpenSSH Server；xray/jq/WinSW 与 geo 随包。

## Configuration

控制端使用 JSON 配置，设备端使用 `KEY=VALUE` 配置文件（Windows 使用 JSON）。所有键都有示例与 schema：

- `config/config.example.json` + `config.schema.json`（分发包内）
- `config/*.conf.example` + `*.schema.json`（设备端包内）

最小示例（分发器）：

```json
{
  "paths": { "state": "/var/lib/proxy-manager", "devices": "/etc/proxy-manager/devices.json" },
  "ansible": { "inventory": "/etc/ansible/hosts" },
  "sources": { "private_dir": "/var/lib/proxy-manager/secrets", "egress": { "mode": "none" } },
  "distribute": { "parallel": 3, "wait_apply": 3600 }
}
```

订阅地址与连接凭据不写入配置，由运行账户在私有目录中维护。

## Documentation

| 文档 | 内容 |
|---|---|
| [docs/distributor/INSTALL.md](docs/distributor/INSTALL.md) | 控制端安装与首轮分发 |
| [docs/distributor/OPERATIONS.md](docs/distributor/OPERATIONS.md) | 运行、排障与状态查询 |
| [docs/distributor/CONTRACT.md](docs/distributor/CONTRACT.md) | bundle、回执与退出码契约 |
| [docs/linux/INSTALL.md](docs/linux/INSTALL.md) | Linux 设备端安装 |
| [docs/android/INSTALL.md](docs/android/INSTALL.md) | Android 设备端安装 |
| [docs/windows/INSTALL.md](docs/windows/INSTALL.md) | Windows 设备端安装 |
| [ARCHITECTURE.md](ARCHITECTURE.md) | 组件、数据流与部署形态 |

## Build from source

要求：`sh`、`python3`、`jq`、`zip`、`sha256sum`。仓库内 `vendor/` 已包含各平台运行时二进制；替换二进制后需重新构建。

```shell
git clone https://github.com/tuoPzf/proxy-manager.git
cd proxy-manager
./build.sh
```

构建脚本会把共享核心注入分发器、重算各包 `MANIFEST`，并对归档做逐文件校验（内容、权限、无清单外文件），产物输出到 `out/`。

## Repository layout

```text
.
├── build.sh              # 构建四个交付包
├── src/
│   ├── common/           # 共享核心（jq/schema/采样/校验）
│   ├── distributor/      # 控制端源码
│   ├── linux/            # Linux 设备端源码
│   ├── android/          # Android 设备端源码
│   └── windows/          # Windows 设备端源码
├── docs/                 # 安装、运维与契约文档
├── packages/             # 构建好的四个包与校验文件
├── ARCHITECTURE.md
└── README.md
```

## FAQ

**设备离线会导致整轮失败吗？**
不会。每台设备独立发布与回执，离线设备本轮跳过，其余设备照常更新。

**订阅源不可用会怎样？**
本轮记录该源失败并继续使用其它源；全部源失败时整轮记为失败，不生成快照。

**升级失败会留下半套文件吗？**
升级按清单暂存、校验后提交，失败按 `manifest.before` 回放；回滚无法确认时保留现场并返回专用退出码。

**支持哪些代理协议？**
由 xray 负责协议与传输，本项目只负责配置生成、分发与应用。

## License

[MIT](LICENSE)
