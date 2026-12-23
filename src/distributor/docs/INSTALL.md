# 安装

本文件描述在干净的 Linux 主机上从零安装控制端。每一步都以 `root` 执行。文中路径是包的缺省值；每一项都是配置值，安装前可以修改，修改后下面的命令必须使用同一组值。

## 0. 六包 + 一个订阅 URL

整套交付是六个包：三个设备包（Linux、Android、Windows）、一个控制端包、一个中转（relay）包和一个订阅出口（egress）包。控制端是唯一需要业务输入的地方——一个订阅 URL 加上设备清单；中转包安装在甲方自有的境外 VPS 上，由控制端/第一跳显式引用，不参与订阅与控制面；egress 包安装在控制端本机，提供 `127.0.0.1` 上的回环 SOCKS5 出口，供控制端拉取订阅，不参与设备发布。其余全部在包内：

```sh
sh install.sh --subscription-file /root/example/sub.url \
  --device 'id=web1,platform=linux,host=10.0.0.5,user=root,key=/root/example/.ssh/id_ed25519,sudo=yes'
```

控制端每轮从这个 URL 拉取候选节点、在本机采样、生成快照，再通过 `ssh`/`scp` 把快照发布到每个已启用的设备；设备包只负责领取快照、生成运行代并切换 Xray。订阅 URL 不进入设备包，设备也不需要出网拉订阅。

## 1. 包清单与安装顺序

六个归档由同一份源码树构建，归档名就是解开后的目录名。

| 归档名 | 解压目录 | 角色 | 安装在哪台机器 |
| --- | --- | --- | --- |
| `proxy-agent-linux-1.2.1.tar.gz` | `proxy-agent-linux-1.2.1/` | 设备包（agent） | Linux 设备 |
| `proxy-agent-android-1.2.1.tar.gz` | `proxy-agent-android-1.2.1/` | 设备包（agent） | Android 设备 |
| `proxy-agent-windows-1.2.1.zip` | `proxy-agent-windows-1.2.1/` | 设备包（agent） | Windows 设备 |
| `proxy-distributor-1.2.1.tar.gz` | `proxy-distributor-1.2.1/` | 控制端 | 控制端主机 |
| `proxy-relay-1.2.1.tar.gz` | `proxy-relay-1.2.1/` | 中转（relay） | 甲方自有的境外 VPS |
| `proxy-egress-1.2.1.tar.gz` | `proxy-egress-1.2.1/` | 订阅出口（egress） | 控制端主机 |

安装顺序固定：先装三个 agent 包，再装 `proxy-distributor`；`proxy-relay` 独立安装在中转 VPS 上，不参与控制端的发布顺序，只在需要第二跳时由控制端/第一跳引用。`proxy-egress` 同样独立安装，位置是控制端主机，不参与控制端的发布顺序；它读取已安装的控制端配置里的 `relay.profiles.<profile>`，因此通常放在控制端安装（或至少写好 `relay` 配置）之后，装完再把 `sources.egress` 指向它的回环端口；不用 egress 时控制端可以继续直连订阅。agent 包负责建立 `<package>/inbox`、`<package>/state` 与发布方使用的锁；控制端第一轮要向这些目录发布并取锁，agent 未装好时第一轮直接失败。三个 agent 包之间没有先后要求。同一台机器既作控制端又作设备时，两个包解到各自独立的目录，互不覆盖。

## 2. 前置条件

操作系统与服务：

- 带 systemd 与 `systemctl` 的 Linux。
- `python3` 3.8 或更新，位于配置项 `python` 指定的路径。
- `jq` 1.6 或更新。
- 系统 OpenSSH 客户端：`ssh` 与 `scp`（控制端只用它连设备，不再需要额外的配置管理工具）。
- `curl`，每次订阅拉取都使用它。
- `sha256sum` 与 `flock`（coreutils / util-linux）。
- `systemd-analyze`，用于 unit 校验（可选；命令缺失时安装器给出警告）。
- Python 解释器的 PyYAML，仅当订阅源是 Clash YAML 文档时需要。分享链接源（明文或 base64）无需它；缺少该模块时 Clash 源以 `download-failed` 失败。安装器警告但不中止。

### 2.1 SSH 前提

控制端只用系统 `ssh`/`scp` 连接设备，每台设备需要：

- 控制端已有一把可登录该设备的私钥；设备上已登记对应公钥。私钥路径写在 devices 文档的 `transport.key`，必须是绝对路径。
- 主机密钥已核对：`transport.ssh.known_hosts` 指向已知主机文件，`transport.ssh.strict_host_key` 取 `yes`（最严，推荐）、`accept-new` 或 `no`。使用 `yes` 时先手工 `ssh-keyscan` 并把结果核对后写入该文件。
- 设备的 `transport.host`、`port`、`user` 可从控制端直接登录；需要跳板时在 `transport.proxy_command` 写完整的 `ProxyCommand` 值（例如 `ssh -W %h:%p jump-host`），其中不得包含换行或其他控制字符。
- 设备端包头目录（`platform.*.package_root`）对发布账户可写；不可写时给该账户配 `sudo -n` 规则，并在该设备 `transport` 里写 `"privilege": "sudo"`。Android 用 `su -c`（`"privilege": "su"`），Windows 用管理员账户登录（`"privilege": "admin"`）。
- 远端暂存目录（`stage_dir` / `paths.stage`）必须存在且发布账户可写：Linux/Android 用 `mktemp -d` 在那里创建私有 stage，Windows 由发布器创建 `C:\ProgramData` 下的 stage 目录。

设备包引擎资产。构建阶段把校验、采样、评分与规范化委派给一套 jq + shell 引擎。本包在 `<root>/core` 下自带一份，下面的相对路径就指向它。要改用某个设备包的安装，写绝对路径：

```json
"engine": {
  "shell": "/bin/sh",
  "jq": "/usr/bin/jq",
  "validate": "/opt/proxy-manager/distributor/core/validate.sh",
  "sample": "/opt/proxy-manager/distributor/core/sample.sh",
  "score": "/opt/proxy-manager/distributor/core/score.jq",
  "jq_lib": "/opt/proxy-manager/distributor/core"
}
```

相对 `engine` 路径按安装根目录解析，因此 `"validate": "core/validate.sh"` 指 `<root>/core/validate.sh`。缺失资产安装器逐项警告；首次构建在它们存在之前以 `invalid-configuration` 失败。

## 3. 放置与校验

```sh
tar -xf proxy-distributor-1.2.1.tar.gz
cd proxy-distributor-1.2.1
sha256sum -c MANIFEST.sha256
```

`install.sh` 在任何内容被移入安装根目录之前会重复这次校验，并对暂存副本再校验一次。

## 4. 配置

缺省布局：

| 项 | 缺省值 |
| --- | --- |
| 安装根目录 | `/opt/proxy-manager/distributor` |
| 运行期状态 | `/var/lib/proxy-manager/distributor` |
| 配置文件 | `/etc/proxy-manager/config.json` |
| unit 目录 | `/etc/systemd/system` |
| 解释器 | `/usr/bin/python3` |

### 4.1 安装即初始化

`install.sh` 一次完成安装与初始化。四个输入：一个订阅 URL（`--subscription-file FILE` 或 stdin，不接受 URL 作为普通参数）、可重复的 `--device`、可选 `--rules-file`，以及主机布局。安装器据此生成：

- `config.json`（`0600`）；
- `<state>/devices.json`、`<state>/rules.json`（`0600`，schema 校验通过）；
- `<state>/sources/sources.json`（`0600`）与其中每个已启用 source 的 `.url` 文件（`0600`；单源安装为 `<state>/sources/default.url`）；
- `<state>/known_hosts`（`0600`）。

```sh
sh install.sh \
  --subscription-file /root/example/sub.url \
  --device 'id=web1,platform=linux,host=10.0.0.5,port=22,user=root,key=/root/example/.ssh/id_ed25519,sudo=yes'
```

`--device` 的字段：`id`、`platform`（`linux|android|windows`）、`host`、`port`（缺省 22）、`user`、`key`（绝对路径），以及 `sudo=yes`、`su=yes`、`admin=yes` 三选一；可选 `enabled=no`、`health_port=N`、`proxy_command=..`。不带 `--device` 时生成空的设备清单，之后用 `bin/add-device` 追加。

生成的设备条目带 `paths.jq`（三种平台都有）：这是设备端发布提交时使用的 jq **绝对路径**，取自 `platform.<platform>.jq`（即该设备包安装时的 `JQ_BIN` / `binaries.jq`）。发布前控制端会先在设备上执行一次 `test -x`，不存在或不可执行即以 `jq-missing` 失败；设备端提交脚本也只接受绝对路径，不再通过远端 `PATH` 查找 jq。设备条目缺少 `paths.jq` 会被直接拒绝（`invalid-device`），不再从包根推导。

`--rules-file` 缺省使用包内 `config/rules.default.json`，它在安装前通过 schema/语义校验。状态目录已存在时安装器拒绝初始化；配置已存在时同样拒绝。

安装后先运行 `bin/doctor --config <config>`；它检查工具（优先包内 `vendor/`）、`vendor/xray-<arch>`、四个文档的存在与权限、`sources.json` 登记的每个已启用 source 的 `url_file`（路径、存在、权限；禁用 source 不要求、文件内容不读取）、state 与 sources 同卷、订阅可拉取并解析（不打印内容），以及每台设备的 SSH 主机密钥与提权预检（`--skip-remote` 可跳过远端检查）。安装器不启用也不启动 timer。

### 4.2 配置文件

| 键 | 含义 |
| --- | --- |
| `install.root` | 安装目录 |
| `install.state` | 运行期状态目录（同时是控制器锁根目录） |
| `install.config` | 本文件自己的绝对路径 |
| `install.units` | systemd unit 目录 |
| `python` | 渲染出的 unit 使用的解释器 |
| `units.service` / `units.timer` | unit 名称 |
| `schedule.*` | 开机延迟、周期、随机延迟、启动/停止超时 |
| `controller.devices_file` | devices 文档（绝对路径） |
| `controller.rules_file` | rules 文档（绝对路径） |
| `controller.wait_apply` | 单轮等待设备应用回执的总预算（秒，缺省 4200）；到点仍未终态则保留 inflight 屏障 |
| `controller.receipt_poll_min` | 回执轮询的首次间隔（秒，缺省 1），之后按 2 倍递增 |
| `controller.receipt_poll_max` | 回执轮询间隔上限（秒，缺省 8）；达到后固定按上限再叠加抖动 |
| `controller.receipt_poll_jitter` | 抖动比例（0–1，缺省 0.25）；实际间隔落在 `[base, base×(1+jitter)]` |
| `engine.*` | jq + shell 引擎资产 |
| `sources.private_dir` | 私有订阅目录 |
| `sources.egress` | 订阅出口（`none`、`socks5`、`http`） |
| `transport.ssh.known_hosts` | 已知主机文件（`-o UserKnownHostsFile`） |
| `transport.ssh.connect_timeout` | 每次 `ssh`/`scp` 的连接超时（秒） |
| `transport.ssh.command_timeout` | 已建立连接后单条 `ssh`/`scp` 命令的硬超时（秒，缺省 120，可选） |
| `transport.ssh.strict_host_key` | `yes`、`accept-new` 或 `no`（`-o StrictHostKeyChecking`） |
| `transport.methods` | 本次安装允许使用的传输方式（当前为 `ssh`） |
| `platform.*` | 设备端包根目录、暂存目录与前缀 |
| `snapshot.*` | `batch_size`（缺省 30，上限 128）、`parallel`（缺省 4，上限 128）、`max_selected`（1–256，新装缺省 256）；批次与并发不随节点上限放大 |

回执等待与超时。发布提交之后，控制端按 `controller.receipt_poll_min → max` 的指数退避（1s → 2s → 4s → 8s，达到上限后固定）轮询设备回执，并叠加不超过 `receipt_poll_jitter` 的抖动；总预算仍由 `controller.wait_apply`（以及结算时的 `--settle-wait`）决定，读到匹配的终态回执立刻停止，不再等待。这取代了旧的 0.1 秒固定忙等。`transport.ssh.command_timeout` 是已建立连接后单条命令的硬超时：超时只算“本次探测失败”，既不算提交成功也不算失败——提交后超时仍按 `committed-unknown` 报告并保留 inflight 屏障，回执探测超时则继续按退避重试直到预算耗尽。

等待窗口与采样预算。设备比较会同时重测最多 256 个候选路径和当前代的旧池成员（默认池/普通池各 `take` ≤4；中转路径按一条两跳路径计数），按 `V11_SAMPLE_BUDGET`（缺省 3600 秒）和 4 分片并行、每路径至多 60 秒网络预算执行（单次延迟/下载/国家/站点上限 5/10/5/5 秒，并由整轮预算按实际路径数与最重分片负载动态裁剪，分片共享截止不超过 3600 秒）。`controller.wait_apply` 缺省 4200 秒，等于设备 3600 秒采样窗口加 600 秒余量，用于 SSH 提交（`command_timeout` 120 秒）、设备应用与回执轮询；旧配置中显式写下的取值只要仍在 schema 范围内继续有效。

校验：

```sh
python3 lib/config.py --config /etc/proxy-manager/config.json \
  --schema config/config.schema.json --validate
```

### 4.3 私有订阅材料

`install.sh` 已把缺省订阅写入 `<state>/sources` 并生成注册表；平时用 `bin/set-subscription --config <config> --file URL`（或 stdin）替换，用 `bin/add-device` 追加设备。配置为 `sources.private_dir` 的目录（缺省 `/var/lib/proxy-manager/distributor/sources`）只由拉取阶段读取，属主是运行控制器的账户，权限 `0700`；其中每个文件权限 `0600`。

布局：

```
/var/lib/proxy-manager/distributor/sources/
  sources.json                 source 注册表（schema 1）
  <id>.url                     一行：HTTPS 订阅 URL（按 url_file 显式命名）
  default.url                  单源安装的缺省文件（等价于 source id=default）
```

`sources.json`（多源；单源安装只有 `default` 一项，`url_file` 指向 `default.url`）：

```json
{
  "schema": 1,
  "sources": {
    "default": {
      "enabled": true,
      "url_file": "/var/lib/proxy-manager/distributor/sources/default.url"
    },
    "another": {
      "enabled": false,
      "url_file": "/var/lib/proxy-manager/distributor/sources/another.url"
    }
  }
}
```

- source id 匹配 `[a-z][a-z0-9_]{0,30}`；`enabled` 必须是布尔值（缺省 `true`）；禁用的 source 不拉取，也不要求其文件存在。
- `url_file` 是 `.url` 文件的绝对路径，其目录必须恰好是 `sources.private_dir`；文件内容只有一条 `https://` URL，不含其他内容，权限 `0600`。文件从不复制进包树，也从不打印。任何密钥或 URL 都不会出现在 journal、回执或命令行中。

订阅出口。拉取经 `sources.egress` 连接：

| 模式 | 键 | 行为 |
| --- | --- | --- |
| `none`（缺省） | `{"mode": "none"}` | 直连；忽略一切代理变量 |
| `socks5` | `{"mode": "socks5", "host": "…", "port": 1080}` | SOCKS5，远端 DNS（`socks5h://`） |
| `http` | `{"mode": "http", "host": "…", "port": 8080}` | HTTP CONNECT 代理 |

因此前置条件二者之一，必须在安装前确定：主机能直连订阅主机的 HTTPS，或本地代理已在配置的 host 与 port 上监听。没有内建代理；`sources.egress` 未设置或非法时拉取以 `schema-invalid` 失败，不会退到其他路线。

供应商差异（实测，2026-12）：

- 有供应商对 User-Agent 或来源 IP 敏感：不带 Clash 类 UA、或从机房 IP 直连时返回 `200` 但**空正文**（或 `403`）。拉取器固定按 `clash.meta` → `v2rayN` 依次尝试；两者都拿不到内容时该源计空，不会报节点可用。
- 同一家订阅在不同出口下返回不同节点集：控制端 `sources.egress` 指向本机代理时能拿到完整列表（含 VLESS REALITY），直连时可能被拒绝。构建前用 `bin/pd-status` 或一次 `bin/pd-snapshot` 确认每个源的实际导入数。
- VLESS + REALITY 节点要进快照，来源需设 `"enforce_verified_tls": true`（去掉 Clash 的 `skip-cert-verify` 选项，不是关闭校验）；AnyTLS 当前 Xray 不支持，会以 `unsupported-protocol` 跳过。

### 4.4 设备清单与规则

`install.sh` 已生成 `devices.json` 与 `rules.json`（均为 `0600`），路径来自配置的 `controller.devices_file` 与 `controller.rules_file`。两者都是普通 JSON，由引擎按 `schema/devices.schema.json` 与 `schema/rules.schema.json` 校验；不携带凭据。

- 设备条目由 `--device` 或 `bin/add-device` 生成，transport 固定为 SSH，并携带每台设备的连接参数：`{"method": "ssh", "host": "…", "port": 22, "user": "…", "key": "/path/id_ed25519", "privilege": "sudo|su|admin"}`。认证材料只存在于控制端的私钥与 SSH agent 中。
- 规则缺省使用包内 `config/rules.default.json`；`--rules-file` 可替换。两份文档在安装时、追加设备时和每轮运行前都经过校验。
- 一轮运行之前校验两份文档；控制器把同样的检查作为 gate 执行：

```sh
<root>/core/validate.sh devices <state>/devices.json
<root>/core/validate.sh rules   <state>/rules.json
```

gate 失败报告为 `invalid-configuration`、退出 `2`，不发布任何内容。

## 5. 安装

`--dry-run` 与正式安装使用同一组必需输入；两者都不能省略订阅文件与设备参数（与 §4.1 的命令一致）：

```sh
sh install.sh --dry-run \
  --subscription-file /root/example/sub.url \
  --device 'id=web1,platform=linux,host=10.0.0.5,port=22,user=root,key=/root/example/.ssh/id_ed25519,sudo=yes'

sh install.sh \
  --subscription-file /root/example/sub.url \
  --device 'id=web1,platform=linux,host=10.0.0.5,port=22,user=root,key=/root/example/.ssh/id_ed25519,sudo=yes'
```

安装器在解析参数后立即读取订阅（`--subscription-file FILE`，或 `-`/stdin），缺失且 stdin 是终端时以用法错误（退出 `2`）停止，不会带着空 URL 继续。`--dry-run` 仍然读取并校验订阅、设备清单、manifest 与目标，只是不提交任何内容；正式安装再执行暂存与提交。

`install.sh` 是事务化的：

1. 校验配置、解释器版本、必需命令、包 manifest 与目标（目标已存在时在写入任何内容之前中止，即使内容完全相同；缺失引擎资产只算警告）。安装根目录不必为空。
2. 复制包，从 `lib/contract.py` 与配置生成 `lib/generated/shell.env` 与 `lib/generated/contract.ps1`，渲染 `systemd/*.in`，并在安装根目录下私有 `0700` 目录中对整个暂存树按 `MANIFEST.sha256` 校验。
3. 每个文件一次 `mv` 提交，最终路径上不会出现半写文件。
4. 把本次实际提交的文件（包文件、生成文件与渲染出的 unit）连同 SHA-256 记录进 `<root>/state/installed.json`。安装根目录从不被整目录扫描，因此原本就在那里的文件不会被记为受管，也不会被 `uninstall.sh` 删除。

提交前失败不改动根目录。提交中失败会移除已移动的文件、它创建的目录，以及安装器自己创建的配置文件。

| 退出码 | 含义 |
| --- | --- |
| 0 | 已安装 |
| 1 | 前置条件或校验失败；没有提交任何内容 |
| 2 | 用法错误 |
| 3 | 提交失败；已提交的文件全部移除 |
| 4 | 提交失败且回滚不完整；打印出的路径必须手工处理 |

它不启用也不启动任何东西。

## 6. 启动

> **这一步不能省。** 服务是 oneshot，设备端也不会主动拉取；不启用 timer 又不手工起轮，
> 节点永远不会更新，而且不会有任何告警。完整流程（预检、验收口径、失败语义、中断与回滚边界）
> 见仓库 `docs/distributor-timer.md`。

手工轮次干净之后才启用 timer：

```sh
systemctl enable --now proxy-distributor.timer
systemctl list-timers proxy-distributor.timer
```

timer 在开机后运行一次补跑轮次，之后在上一轮结束后按配置的周期运行。首次启用时若主机已运行超过开机延迟，补跑会立即开始（再加上随机延迟）；不希望如此就先手工跑一轮。

注意三点：

- 一台设备离线会让整轮记 `failed`、unit 变 failed，但**不会**让 timer 停摆，下一周期照常触发；
- 掉线设备**不补发、不重试**，等下一轮；
- **不要在 distribution 阶段 `stop`**：会在远端留下 `redelivery-blocked` 屏障，之后该设备每轮都失败。


## 7. 验证

```sh
/usr/bin/python3 /opt/proxy-manager/distributor/lib/config.py \
  --config /etc/proxy-manager/config.json --validate
/opt/proxy-manager/distributor/bin/pd-status \
  --config /etc/proxy-manager/config.json
systemctl cat proxy-distributor.service proxy-distributor.timer
```

渲染出的 unit 必须引用安装根目录、解释器、状态目录与配置的超时；其中不得出现仓库路径。

前台跑一轮 fetch：

```sh
/opt/proxy-manager/distributor/bin/proxy-distributor \
  --config /etc/proxy-manager/config.json
```

预期：退出 `0` 且 `status=success`；或至少一个 source 失败而其余成功时退出 `1`、`status=degraded`。每次运行都会在 `<state>/runs/<run-id>/journal.json` 写一份 journal。

跑一轮 apply：

```sh
/opt/proxy-manager/distributor/bin/proxy-distributor \
  --config /etc/proxy-manager/config.json --apply
```

它需要私有订阅源、引擎资产与可达的 SSH 目标。退出码见 `docs/CONTRACT.md`。

## 8. 升级

```sh
./upgrade.sh --dry-run
./upgrade.sh
```

`upgrade.sh` 在替换任何内容之前，把当前文件、渲染出的 unit 与 `installed.json` 备份到 `<root>/state/backups/<version>-<UTC timestamp>/`。

| 退出码 | 含义 |
| --- | --- |
| 0 | 升级完成 |
| 1 | 前置条件或校验失败；没有改动 |
| 2 | 升级失败；上一版本已完整恢复 |
| 3 | 升级失败且恢复不完整；按打印的备份路径手工恢复 |

启用状态与活动状态从不因升级而改变。

## 9. 卸载

```sh
./uninstall.sh --dry-run
./uninstall.sh
```

只删除 `installed.json` 中记录、且哈希仍匹配的文件。安装后被改过的文件保留并报告。不在记录中的文件从不删除，无论它是什么、位于根目录下何处。unit 只在非活动状态时删除；`--force` 可以无视该条件。运行期状态目录与 `<root>/state`（含备份与 `installed.json`）始终保留。

记录缺失、不可读或不一致（JSON 非法、无受管文件、路径为绝对路径或逃出根目录、哈希不是 SHA-256、记录属于另一个根目录）时，`uninstall.sh` 在触碰任何内容之前以退出 `1` 拒绝：没有记录就无法区分受管文件与操作者数据。

退出 `0` 表示受管内容全部移除，`2` 表示部分文件因被改动而保留。

## 10. 失败与回滚

每个阶段先留下足以判定当前状态的记录，再改文件；不确定时不假装成功。

- 安装：校验、暂存树与 manifest 复查都在提交之前完成，失败时根目录不变。提交阶段按文件 `mv`，中途失败移除已移动文件、新建目录与本次创建的配置；退出 `3` 表示清理完整，`4` 表示回滚不完整，必须按打印路径手工处理。
- 升级：先备份当前文件、渲染 unit 与 `installed.json`，再替换；失败时完整恢复上一版本，退出 `2`。恢复不完整时退出 `3`，按打印的备份路径手工恢复，不当作已回滚。
- apply 轮次：gate 失败退出 `2` 且不发布；构建失败时版本计数器不前进；分发失败以逐设备回执定位，见 `docs/OPERATIONS.md` 的恢复一节。
- 拒绝类失败：退出 `1` 都在未改动状态下产生；先修正前置条件，不要重复强制运行。

运行期状态由 `uninstall.sh` 有意保留。要丢弃它，先确认没有运行在进行，再手工删除配置的状态目录：

```sh
rm -rf <state-directory>
```
