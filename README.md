<h1 align="center">proxy-manager</h1>

<p align="center">
  <em>多设备代理池管理：控制端统一调度，设备端本机测量与自应用</em>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/license-GPL--3.0-blue.svg" alt="License">
  <img src="https://img.shields.io/badge/release-1.2.1-brightgreen.svg" alt="Release">
  <img src="https://img.shields.io/badge/packages-6-informational.svg" alt="Packages">
  <img src="https://img.shields.io/badge/platform-Linux%20%7C%20Android%20%7C%20Windows-lightgrey.svg" alt="Platforms">
</p>

<p align="center">
  <a href="README.en.md">English</a> · 中文
</p>

---

## 这是什么

proxy-manager 把「订阅聚合 → 测速排名 → 快照构建 → 多端发布 → 本端应用」串成一条可重复执行的流水线。
控制端只负责拉取、测量、排名与调度；每台设备在自己的网络里同轮重测候选与在用池成员、比分、生成配置并原子切换 Xray，
设备之间不共享排名，也不互相转发流量。单份快照最多 256 个节点（新装缺省与上限 256；已有配置显式写下的 128 等值原样保留）。

控制端通过系统 `ssh`/`scp` 直连设备，不需要 Ansible 或其他配置管理工具。所有部署参数
（安装前缀、端口、服务名、调度周期、设备身份）都来自配置，缺必填项时 fail-closed。

## 六个包

| 包 | 角色 | 前置条件 |
|---|---|---|
| `proxy-distributor` | 控制端：经出口拉取订阅、评分、构建快照、SSH 发布、收集回执 | Linux + python3 + jq + 到设备的 SSH 免密（或指定 key）；一份订阅 URL |
| `proxy-agent-linux` | Linux 设备端：接管或创建 Xray unit，领取并应用快照 | root + systemd；xray/jq/curl 随包 |
| `proxy-agent-android` | Android 设备端：guard 守护、领取/应用、防火墙校验 | root + Magisk + busybox；透明代理需设备支持 iptables |
| `proxy-agent-windows` | Windows 设备端：WinSW 服务托管、领取/应用 | 管理员权限 + PowerShell 5.1；装完必须手动启动 supervisor |
| `proxy-relay`（可选） | 中转落地：xray SS2022，只放行 TCP/443 出站 | Linux + nft + ss + 一个可用端口（默认请自选 ≥1024） |
| `proxy-egress`（可选） | 控制端专用订阅出口（回环 SOCKS5）：443 走 relay，其它端口走本机 agent | Linux + systemd + jq；依赖控制端配置中的 `relay.profiles` |

`src/common/` 是六个包共享的核心（校验、采样、评分、快照构建），构建时注入到各包，不单独发布。

## 前置条件

- **控制端**：Linux、`python3` 3.8+、`jq` 1.6+、`curl`、`ssh`/`scp`、`sha256sum`、`flock`；
  订阅源为 Clash YAML 时需要 PyYAML，分享链接源不需要。
- **Linux 设备端**：root、systemd、sshd；随包自带 xray/jq/curl 与 geo 数据。
- **Android 设备端**：root、Magisk（提供 busybox）、sshd；随包自带 xray/jq 与 geo 数据。
- **Windows 设备端**：Windows 10/11、PowerShell 5.1、管理员权限、OpenSSH Server；
  随包自带 xray/jq/WinSW 与 geo 数据。
- **relay / egress**：见各自 `docs/INSTALL.md`；两者都不参与设备发布循环。

## 安装顺序

1. **控制端**安装 `proxy-distributor`，完成配置并写入设备清单。
2. **设备端**按各自 `docs/INSTALL.md` 安装 Linux / Android / Windows agent。
   Linux 与 Android 装完即进入领取循环；Windows 装完必须手动启动 supervisor。
   *控制端首次发布前，目标设备的 inbox 必须已由 agent 建好。*
3. **（可选）** 境外 VPS 安装 `proxy-relay`，把生成的 profile 写入控制端 `relay.profiles.<name>`。
4. **（可选）** 控制端本机安装 `proxy-egress`，再把 `sources.egress` 指向 `127.0.0.1:20808`。
5. 发起一轮发布：`systemctl start proxy-distributor`（oneshot，跑完自动结束）。

升级顺序与安装一致：**先升级三个设备端包，再升级控制端**（新控制端的回执/比分契约依赖已升级 agent）。

## 最小可用路径

一个控制端 + 一台设备端 + 一份订阅 URL 即可完成闭环。

控制端：

```sh
tar -xzf proxy-distributor-1.2.1.tar.gz
cd proxy-distributor-1.2.1
sha256sum -c MANIFEST.sha256
sh install.sh --subscription-file /root/example/sub.url \
  --device 'id=web1,platform=linux,host=10.0.0.5,user=root,key=/root/example/.ssh/id_ed25519,sudo=yes'
```

设备端（Linux 示例，先按 `docs/INSTALL.md` 填好配置）：

```sh
tar -xzf proxy-agent-linux-1.2.1.tar.gz
cd proxy-agent-linux-1.2.1
sha256sum -c MANIFEST.sha256
sh bin/install.sh --config config/package.conf.example --device web1 --prefix /opt/proxy-manager/agent
```

发布与查看：

```sh
systemctl start proxy-distributor
bin/pd-status --config /etc/proxy-manager/config.json
```

`--device` 可重复多次；正式执行前先加 `--dry-run` 看计划。订阅 URL 与连接凭据只在控制端
私有目录中维护，不写入仓库、不进设备包。

### 调度：不启用 timer 就不会更新

控制端只有一个 oneshot 服务，**只有两种触发入口**：手工 `systemctl start proxy-distributor`，
或者 `proxy-distributor.timer`。设备端不会主动拉取，所以只装包、只跑一轮、不启用 timer，
整条流水线就等于停在那里：设备会一直用最后一次应用的快照，直到那批节点失效，期间没有任何告警。

```sh
systemctl enable --now proxy-distributor.timer
systemctl list-timers proxy-distributor.timer --all
```

首次启用会立刻补跑一轮（开机补跑触发点已过 + 0–5 分钟随机延迟），之后每 8 小时一次。
验收口径、失败语义（一台设备掉线会让整轮记 failed，但不会让 timer 停摆）、中断与回滚边界，
见 [docs/distributor-timer.md](docs/distributor-timer.md)。

## 测速、评分与切换

- **同轮评分**：每台设备在切换前把新快照的候选路径与本代实际在用池成员（含已退订成员）放进同一轮计划，
  同路径（含 relay 两跳）只测一次、共享样本；再按同一组池对候选与在用各自等权汇总。
  评分固定为有界 0–100 质量分：请求成功率/可靠性 60、时延 25、吞吐 15，越高越好。
  只有候选严格高于在用才应用；平分或更低保留在用代并写 `skipped`（`stage=score-not-higher`、`error=null`、带
  `comparison{candidate,current,decision}`）回执。首装无在用基线按零分。
- **预算与分片**：每条被测路径共享一个不超过 **60 秒**的网络预算（三端统一），单次延迟/下载/国家/站点请求上限
  5/10/5/5 秒且不超过剩余预算。整轮采样预算缺省 3600 秒，默认 4 分片（上限 8、不超过节点数）；
  按实际路径数与最重分片负载在整轮预算内缩短每路径预算（扣除分片宽限与每路径进程开销后均分；POSIX 端下限
  为延迟单次上限 5 秒、Windows 端下限 2 秒，放不下则在探针启动前拒绝本轮测量），绝不放大超过 60 秒上限。动态裁剪保证分片共享截止不超过整轮 3600 秒，
  因此控制端 `controller.wait_apply` 缺省 4200 秒仍有 600 秒用于 SSH 提交、设备应用与回执轮询。
- **缺测处理**：预算耗尽、未探测或任何 `measured=false` 的路径都不当作零分；比较要求计划内每条路径都有有效测量行，
  缺测或采样不完整即判比较不完整，写 `failed`/`measure-failed` 回执与屏障并终止——不切换、不动在用代。
  单次超时只计该次失败并保留已成功数据；已测但未达延迟/下载/站点门槛的节点是 `measured=true`/`eligible=false`
  的有效零分行，只影响自身入选，不构成缺测。
- **运行代**：切换后只做运行代归属证明（pid/starttime、argv、配置摘要与监听归属），不再按网络健康检查否决或回滚；
  保留站点限制、`xray -test`、原子替换、事务恢复与未知屏障。

## 测试与验证

各包自带测试，按包运行：

| 套件 | 结果（1.1.1 已交付批次，历史） |
|---|---|
| common | 1030 PASS |
| linux（含 vendor 的完整交付树） | 444/444 PASS；无 vendor 树 435/436，唯一环境项 `install-replace-binaries/bin/vendor-present` |
| android | 1176/1177 PASS（本机无 mksh，唯一环境项 `lock-shell-mksh/mksh/available`；有 mksh 时可全过） |
| windows | 775 条结构断言 PASS，无 PowerShell 运行时 |
| distributor | ctl 88 / publish 210 / allow 23 / root 78 / cleanup 119 / relay 46（本轮未改源码，沿用既有数字） |
| relay | fault-injection 本机 ok=99 fail=3（root/crontab/挂载环境相关，源码未改）；包内 102 项沿用 |
| egress | fault-injection 本机 ok=120 fail=2（root/crontab/挂载环境相关，源码未改）；包内 124 项沿用 |

构建产物还可做逐文件校验：在与 `SHA256SUMS` 同目录执行 `sha256sum -c SHA256SUMS`。
**验证边界**：上表是 1.1.1 已交付批次的历史数字。1.2.1 已完成隔离构建（六包 + `SHA256SUMS` 校验通过）
与离线回归（common 1078、compare 41、linux 515、android 1246、windows 1024、relay/egress 全部通过，详见 `docs/STATUS-SUMMARY.md`），
并已完成真机部署验收（六组件 1.2.1 部署确认、Android 应用成功）；独立的 [phone_openssh](https://github.com/tuoPzf/phone-openssh) 3.1.0 模块（私有仓库，需授权访问）安装验收通过，
修复 Android 发布 SSH 无响应。未做长期稳定性或故障注入验证；Windows 测试套件为静态结构测试与 jq 运行时用例
（无 PowerShell 运行时），离线通过不能替代真实设备、整机重启、GUI 或鉴权 API 验证。
当前版本状态见 [docs/STATUS-SUMMARY.md](docs/STATUS-SUMMARY.md)；1.1.1 交付记录保留在 [docs/DELIVERY-v1.1.md](docs/DELIVERY-v1.1.md)。

## 安全与隐私

- 不收集用户数据，不含遥测；运行日志留在本机。
- 不内置任何订阅、节点、密钥或真实地址；示例配置一律使用占位符与文档保留网段。
- 订阅地址、连接凭据、中继密钥只存在于控制端私有配置，权限 `0600`/`0700`，不进入仓库与交付包。
- 发布通道是操作者自己的 SSH 密钥；仓库不包含通道凭据。
- relay 默认只放行公网 TCP/443 出站，拒绝回环、私网、元数据地址与 UDP。

## 从源码构建

要求：`sh`、`python3`、`jq`、`zip`、`sha256sum`。仓库不发布 `vendor/`（第三方二进制与 geo 数据），
需要按 [docs/BUILD.md](docs/BUILD.md) 的布局放到仓库根目录后再构建。

```sh
./build.sh
```

产物输出到 `out/`，并生成 `out/SHA256SUMS`。归档不可复现：同一份源码重新构建会得到不同 sha，
校验一律以当次 `SHA256SUMS` 为准。

## 仓库结构

```text
.
├── build.sh              # 构建六个交付包
├── src/
│   ├── common/           # 共享核心（校验/采样/评分/快照）
│   ├── distributor/      # 控制端
│   ├── linux/            # Linux 设备端
│   ├── android/          # Android 设备端
│   ├── windows/          # Windows 设备端
│   ├── relay/            # 可选中转落地
│   └── egress/           # 可选订阅出口
├── docs/                 # 交付说明、状态摘要、架构与构建文档
├── NOTICE                # 第三方组件与许可
├── LICENSE               # GPL-3.0
└── README.md / README.en.md
```

`vendor/` 与 `packages/` 已在 `.gitignore` 中，不随仓库发布。

## 文档

| 文档 | 内容 |
|---|---|
| [docs/DELIVERY-v1.1.md](docs/DELIVERY-v1.1.md) | 1.1.1 交付说明（历史）：包清单与校验、分工、安装顺序、测试数字、未验证项、回滚 |
| [docs/STATUS-SUMMARY.md](docs/STATUS-SUMMARY.md) | 1.2.1 状态摘要：版本、变更、验证边界与遗留项 |
| [docs/relay-architecture.md](docs/relay-architecture.md) | 中转层：链路、配置、探测与失败语义 |
| [docs/egress-architecture.md](docs/egress-architecture.md) | 订阅出口：拓扑、组件、验证与回滚 |
| [docs/BUILD.md](docs/BUILD.md) | 构建与 `vendor/` 布局 |
| [src/distributor/docs/INSTALL.md](src/distributor/docs/INSTALL.md) | 控制端安装与首轮发布 |
| [src/linux/docs/INSTALL.md](src/linux/docs/INSTALL.md) | Linux 设备端安装 |
| [src/android/docs/INSTALL.md](src/android/docs/INSTALL.md) | Android 设备端安装 |
| [src/windows/docs/INSTALL.md](src/windows/docs/INSTALL.md) | Windows 设备端安装 |
| [src/relay/docs/INSTALL.md](src/relay/docs/INSTALL.md) | 中转服务器安装与验收 |
| [src/egress/docs/INSTALL.md](src/egress/docs/INSTALL.md) | 订阅出口安装与验收 |
| [ARCHITECTURE.md](ARCHITECTURE.md) | 组件、数据流与设备端契约 |

## 第三方组件

交付包随包携带以下组件，完整许可文本在包内 `licenses/`，来源与 sha256 记录在
`licenses/BOM.md`（由 `vendor/SOURCES.json` 生成）：

| 组件 | 版本 | 许可 |
|---|---|---|
| Xray-core | 26.3.27 | MPL-2.0 |
| curl | 8.21.0（Linux）/ 8.23.0（Windows） | curl license（MIT 类） |
| jq | 1.7.1 | MIT |
| WinSW | 2.12.0 | MIT |
| GeoIP / GeoSite 数据 | 随 Xray-core release | 由其上游条款约束 |

详见 [NOTICE](NOTICE)。

## 许可证

本仓库自身代码以 **GNU General Public License v3.0** 发布，全文见 [LICENSE](LICENSE)。
第三方组件仍适用各自许可，不因本仓库的 GPL-3.0 而改变。

## FAQ

**设备离线会导致整轮失败吗？**
不会。每台设备独立发布与回执，离线设备本轮跳过，其余设备照常更新。

**订阅源不可用会怎样？**
该源记为失败并继续使用其它源；全部源失败时整轮失败，不生成快照。

**升级失败会留下半套文件吗？**
升级按清单暂存、校验后提交，失败按 `manifest.before` 回放；无法确认回滚边界时保留现场并返回专用退出码。

**支持哪些代理协议？**
由 Xray 负责协议与传输，本项目只负责配置生成、分发与应用。

**快照上限是多少？我已有的 128 配置会被改掉吗？**
新装缺省与 schema 上限均为 256 个节点（三端共用同一上限）；已有配置里显式写下的 128（以及 schema 范围内的其它旧值）
原样保留并继续生效，不会自动放大或改写。
