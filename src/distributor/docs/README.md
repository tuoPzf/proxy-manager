# proxy-distributor 控制端

快照分发服务：拉取私有订阅集合，在本机测量候选节点，构建一份不可变快照 bundle，发布给每个已启用的设备，并记录逐设备回执（receipt）。

包是自包含的。所有与主机相关的值（路径、端口、unit 名、调度、inventory、平台根目录、订阅出口）都在一个 JSON 配置文件里；固定的协议词表在 `lib/contract.py`，安装时生成进 shell 与 PowerShell 发布器。

## 目录

```
VERSION
bin/
  proxy-distributor    控制器：fetch（缺省）或 --apply
  pd-snapshot          从 sources 目录构建一份 bundle
  pd-distribute        发布一份 bundle 并写回执
  pd-status            报告版本、状态与最近若干次运行
lib/
  contract.py          词表、退出码、协议文件名（唯一来源）
  config.py            配置加载、schema 校验、查值
  controller.py        gate -> fetch -> snapshot -> distribute 流水线
  gates.py             控制器锁、退役写入方检查、路径检查
  journal.py           原子 journal 文档
  sources.py           订阅拉取阶段
  snapshot.py          bundle 构建阶段
  publish.py           分发阶段与 Windows 启动器
  receipt.py           逐设备回执
  state.py             运行目录、版本计数器、安装记录
  generate.py          由 contract.py 生成 lib/generated
  v2/                  随包内置的订阅引擎（5 个模块：fetch、parse、
                       reconcile、import、设备端 refresh）
lib/generated/         安装时生成的 shell.env 与 contract.ps1
platform/
  posix/publish-linux.sh     Linux 发布器
  posix/publish-android.sh   Android 发布器（探测包锁）
  posix/lockutil.sh          给早于 lib/lock.sh 的 Android 包使用的锁辅助
  windows/publish_windows.ps1 Windows 发布器
  ansible/plugins/action/publish.py  另一条 POSIX 传输通道（Linux 布局）
config/
  config.example.json        完整示例，缺省值的唯一来源
  config.schema.json         lib/config.py 强制的 draft-07 子集
systemd/                     unit 模板（占位符，由 install.sh 渲染）
docs/                        本文件、INSTALL、OPERATIONS、CONTRACT
install.sh upgrade.sh uninstall.sh
MANIFEST.sha256
```

## 快速开始

```sh
# 1. 检查并安装（不启用、不启动任何东西）。
sudo ./install.sh --dry-run
sudo ./install.sh

# 2. 前台跑一轮 fetch 与校验。
/opt/proxy-distributor/bin/proxy-distributor --config /etc/proxy-distributor/config.json

# 3. 构建并分发一份快照。
/opt/proxy-distributor/bin/proxy-distributor --config /etc/proxy-distributor/config.json --apply

# 4. 查看结果。
/opt/proxy-distributor/bin/pd-status --config /etc/proxy-distributor/config.json

# 5. 手工轮次干净之后再启用 timer。
systemctl enable --now proxy-distributor.timer
```

`/opt/proxy-distributor` 与 `/etc/proxy-distributor/config.json` 是缺省值；两者都是配置项，安装前可以改。完整流程见 `docs/INSTALL.md`。

## 模式

| 模式 | 命令 | 效果 |
| --- | --- | --- |
| fetch（缺省） | `proxy-distributor` | 拉取订阅、记录结果，不构建 |
| apply | `proxy-distributor --apply` | 拉取、构建 bundle、发布、记录回执 |
| 只构建 | `pd-snapshot` | 从已有 sources 目录构建 |
| 只发布 | `pd-distribute` | 发布已有 bundle |
| 状态 | `pd-status` | 版本、最近运行、逐设备回执 |

退出码见 `docs/CONTRACT.md`；控制器在两种模式下使用同一套码。

## 相关文档

- `docs/INSTALL.md` — 从零安装、验证与移除。
- `docs/OPERATIONS.md` — 日常运行、恢复与排障。
- `docs/CONTRACT.md` — 与设备端 agent 包共享的快照、回执与退出码契约。
