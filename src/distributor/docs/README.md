# proxy-distributor 控制端

快照分发服务：拉取私有订阅集合，在本机测量候选节点，构建一份不可变快照 bundle，发布给每个已启用的设备，并记录逐设备回执（receipt）。

包是自包含的。所有与主机相关的值（路径、端口、unit 名、调度、SSH 连接默认值、平台根目录、订阅出口）都在一个 JSON 配置文件里；固定的协议词表在 `lib/contract.py`；v1.1 发布器从参数读取全部取值，`lib/generated` 仍作为生成副本随包安装。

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
  receipt.py           逐设备回执
  state.py             运行目录、版本计数器、安装记录
  generate.py          由 contract.py 生成 lib/generated
  v2/                  随包内置的订阅引擎（fetch、parse、reconcile、import）
  v11/publish.py       v1.1 发布协议：stage、上传、提交、屏障
  v11/distribute.py    正式分发入口（controller 与 pd-distribute 共用）
lib/generated/         安装时生成的 shell.env 与 contract.ps1（生成副本）
platform/
  posix/publish-device-v11.sh    POSIX 设备端提交脚本（Linux/Android）
  windows/publish-device-v11.ps1 Windows 设备端提交脚本
lib/initctl.py         安装即初始化、add-device、set-subscription 的实现
lib/doctor.py          bin/doctor 的检查实现
config/
  config.example.json        完整示例，缺省值的唯一来源
  config.schema.json         lib/config.py 强制的 draft-07 子集
  rules.default.json         包内完整默认 rules（安装时缺省使用）
systemd/                     unit 模板（占位符，由 install.sh 渲染）
core/                        引擎资产：validate/sample/compare/score/build 与 schema
vendor/                      xray-amd64、xray-arm64、jq、curl、geoip.dat、geosite.dat
licenses/                    四个组件的许可证全文与 BOM.md（版本、来源 URL、sha256）
docs/                        本文件、INSTALL、OPERATIONS、CONTRACT
install.sh upgrade.sh uninstall.sh
MANIFEST.sha256
```

## 快速开始

```sh
# 1. 检查并安装（不启用、不启动任何东西）。订阅与设备参数两条命令都要给。
sudo ./install.sh --dry-run --subscription-file /root/example/sub.url \
  --device 'id=web1,platform=linux,host=10.0.0.5,port=22,user=root,key=/root/example/.ssh/id_ed25519,sudo=yes'
sudo ./install.sh --subscription-file /root/example/sub.url \
  --device 'id=web1,platform=linux,host=10.0.0.5,port=22,user=root,key=/root/example/.ssh/id_ed25519,sudo=yes'

# 2. 前台跑一轮 fetch 与校验。
/opt/proxy-manager/distributor/bin/proxy-distributor --config /etc/proxy-manager/config.json

# 3. 构建并分发一份快照。
/opt/proxy-manager/distributor/bin/proxy-distributor --config /etc/proxy-manager/config.json --apply

# 4. 查看结果。
/opt/proxy-manager/distributor/bin/pd-status --config /etc/proxy-manager/config.json

# 5. 手工轮次干净之后再启用 timer。
systemctl enable --now proxy-distributor.timer
```

`/opt/proxy-manager/distributor` 与 `/etc/proxy-manager/config.json` 是缺省值；两者都是配置项，安装前可以改。完整流程见 `docs/INSTALL.md`。

## 模式

| 模式 | 命令 | 效果 |
| --- | --- | --- |
| fetch（缺省） | `proxy-distributor` | 拉取订阅、记录结果，不构建 |
| apply | `proxy-distributor --apply` | 拉取、构建 bundle、发布、记录回执 |
| 只构建 | `pd-snapshot` | 从已有 sources 目录构建 |
| 只发布 | `pd-distribute` | 发布已有 bundle |
| 状态 | `pd-status` | 版本、最近运行、逐设备回执 |

退出码见 `docs/CONTRACT.md`；控制器在两种模式下使用同一套码。

## 回执等待

发布提交后，控制端等待设备写回执：探测间隔从 `controller.receipt_poll_min`（缺省 1 秒）开始按 2 倍递增，到 `controller.receipt_poll_max`（缺省 8 秒）封顶，并叠加不超过 `controller.receipt_poll_jitter`（缺省 0.25）的抖动；总预算由 `controller.wait_apply`（缺省 4200 秒，等于设备 3600 秒采样预算加 600 秒提交/校验/回执余量；设备每路径至多 60 秒并由整轮预算动态裁剪，分片共享截止不超过 3600 秒）决定，终态回执出现即停止。旧的 0.1 秒固定忙等已移除。

单份快照至多 256 个节点（`snapshot.max_selected` 上限与新装缺省均为 256；`batch_size`/`parallel` 保持 30/4，不随节点上限放大）。评分统一为设备端与控制端共用的有界 0–100 质量分（60 可靠性 + 25 时延 + 15 吞吐，越高越好，按分数降序、tag 升序排列）；控制端构建与回执校验只消费这个方向，不保留旧公式。

设备每轮把候选与在用成员同条件重测后比较比分：只有候选严格更高才切换，否则写 `result=skipped`（`stage=score-not-higher`、`error=null`、当前 `gen` 与有界 `comparison`）并保留当前代。控制端把这种 keep 记作 `apply_status=skipped`、`applied_snapshot_id=null`，绝不把候选记成已应用；缺当前代（首装）、无比分的 `score-not-higher` 或错配回执都不结算屏障。

每条 `ssh`/`scp` 命令都受 `transport.ssh.command_timeout`（缺省 120 秒）硬超时约束。超时只是“本次探测失败”：若提交命令本身超时，结果按 `committed-unknown` 处理并保留 inflight 屏障（不重发新 attempt）；若回执探测超时，则继续退避重试。以上新增键都可省略，缺省取包内默认值，旧配置无需改动。

## 相关文档

- `docs/INSTALL.md` — 从零安装、验证与移除。
- `docs/OPERATIONS.md` — 日常运行、恢复与排障。
- `docs/CONTRACT.md` — 与设备端 agent 包共享的快照、回执与退出码契约。
