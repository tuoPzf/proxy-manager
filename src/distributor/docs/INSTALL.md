# 安装

本文件描述在干净的 Linux 主机上从零安装控制端。每一步都以 `root` 执行。文中路径是包的缺省值；每一项都是配置值，安装前可以修改，修改后下面的命令必须使用同一组值。

## 1. 包清单与安装顺序

四个归档由同一份源码树构建，归档名就是解开后的目录名。

| 归档名 | 解压目录 | 角色 | 安装在哪台机器 |
| --- | --- | --- | --- |
| `proxy-agent-linux-1.0.0.tar.gz` | `proxy-agent-linux-1.0.0/` | 设备包（agent） | Linux 设备 |
| `proxy-agent-android-1.0.0.tar.gz` | `proxy-agent-android-1.0.0/` | 设备包（agent） | Android 设备 |
| `proxy-agent-windows-1.0.0.zip` | `proxy-agent-windows-1.0.0/` | 设备包（agent） | Windows 设备 |
| `proxy-distributor-1.0.0.tar.gz` | `proxy-distributor-1.0.0/` | 控制端 | 控制端主机 |

安装顺序固定：先装三个 agent 包，最后装 `proxy-distributor`。agent 包负责建立 `<package>/inbox`、`<package>/state` 与发布方使用的锁；控制端第一轮要向这些目录发布并取锁，agent 未装好时第一轮直接失败。三个 agent 包之间没有先后要求。同一台机器既作控制端又作设备时，两个包解到各自独立的目录，互不覆盖。

## 2. 前置条件

操作系统与服务：

- 带 systemd 与 `systemctl` 的 Linux。
- `python3` 3.8 或更新，位于配置项 `python` 指定的路径。
- `jq` 1.6 或更新。
- 系统 OpenSSH 客户端：`ssh` 与 `scp`（控制端只用它连设备，不再需要 Ansible）。
- `curl`，每次订阅拉取都使用它。
- `sha256sum` 与 `flock`（coreutils / util-linux）。
- `systemd-analyze`，用于 unit 校验（可选；命令缺失时安装器给出警告）。
- Python 解释器的 PyYAML，仅当订阅源是 Clash YAML 文档时需要。分享链接源（明文或 base64）无需它；缺少该模块时 Clash 源以 `download-failed` 失败。安装器警告但不中止。

### 2.1 SSH 前提

控制端只用系统 `ssh`/`scp` 连接设备，每台设备需要：

- 控制端已有一把可登录该设备的私钥；设备上已登记对应公钥。私钥路径写在 devices 文档的 `transport.key`，必须是绝对路径。
- 主机密钥已核对：`transport.ssh.known_hosts` 指向已知主机文件，`transport.ssh.strict_host_key` 取 `yes`（最严，推荐）、`accept-new` 或 `no`。使用 `yes` 时先手工 `ssh-keyscan` 并把结果核对后写入该文件。
- 设备的 `transport.host`、`port`、`user` 可从控制端直接登录；需要跳板时在 `transport.proxy_command` 写完整的 `ProxyCommand` 值（例如 `ssh -W %h:%p jump-host`），其中不得包含换行或其他控制字符。
- 设备端包头目录（`platform.*.package_root`）对发布账户可写；不可写时给该账户配 `sudo -n` 规则，并在该设备 `transport` 里写 `"sudo": true`。sudo 只用于 Linux 发布脚本；Android 用 `su -c`，Windows 用管理员账户登录。
- 远端暂存目录（`stage_dir` / `paths.stage`）必须存在且发布账户可写：Linux/Android 用 `mktemp -d` 在那里创建私有 stage，Windows 由发布器创建 `C:\ProgramData` 下的 stage 目录。

设备包引擎资产。构建阶段把校验、采样、评分与规范化委派给一套 jq + shell 引擎。本包在 `<root>/core` 下自带一份，下面的相对路径就指向它。要改用某个设备包的安装，写绝对路径：

```json
"engine": {
  "shell": "/bin/sh",
  "jq": "/usr/bin/jq",
  "validate": "/opt/proxy-distributor/core/validate.sh",
  "sample": "/opt/proxy-distributor/core/sample.sh",
  "score": "/opt/proxy-distributor/core/score.jq",
  "jq_lib": "/opt/proxy-distributor/core"
}
```

相对 `engine` 路径按安装根目录解析，因此 `"validate": "core/validate.sh"` 指 `<root>/core/validate.sh`。缺失资产安装器逐项警告；首次构建在它们存在之前以 `invalid-configuration` 失败。

## 3. 放置与校验

```sh
tar -xf proxy-distributor-1.0.0.tar.gz
cd proxy-distributor-1.0.0
sha256sum -c MANIFEST.sha256
```

`install.sh` 在任何内容被移入安装根目录之前会重复这次校验，并对暂存副本再校验一次。

## 4. 配置

缺省布局：

| 项 | 缺省值 |
| --- | --- |
| 安装根目录 | `/opt/proxy-distributor` |
| 运行期状态 | `/var/lib/proxy-distributor` |
| 配置文件 | `/etc/proxy-distributor/config.json` |
| unit 目录 | `/etc/systemd/system` |
| 解释器 | `/usr/bin/python3` |

### 4.1 配置文件

文件不存在时，安装器从 `config/config.example.json` 生成配置，并填入命令行给出的安装路径。需要先检查时手动复制：

```sh
install -d -m 0755 /etc/proxy-distributor
install -m 0600 config/config.example.json /etc/proxy-distributor/config.json
```

示例是完整的：每个键都必需，代码侧没有回退值，因此删键或拼错会直接校验失败，而不是静默取缺省值。至少检查：

| 键 | 含义 |
| --- | --- |
| `install.root` | 安装目录 |
| `install.state` | 运行期状态目录（同时是控制器锁根目录） |
| `install.config` | 本文件自己的绝对路径 |
| `install.units` | systemd unit 目录 |
| `python` | 渲染出的 unit 使用的解释器 |
| `units.service` / `units.timer` | unit 名称 |
| `schedule.*` | 开机延迟、周期、随机延迟、启动/停止超时 |
| `controller.devices_file` | devices 文档，相对配置目录 |
| `controller.rules_file` | rules 文档，相对配置目录 |
| `controller.old_writer_units` | 必须处于非活动状态的退役 unit |
| `engine.*` | jq + shell 引擎资产 |
| `sources.private_dir` | 私有订阅目录 |
| `sources.egress` | 订阅出口（`none`、`socks5`、`http`） |
| `transport.ssh.known_hosts` | 已知主机文件（`-o UserKnownHostsFile`） |
| `transport.ssh.connect_timeout` | 每次 `ssh`/`scp` 的连接超时（秒） |
| `transport.ssh.strict_host_key` | `yes`、`accept-new` 或 `no`（`-o StrictHostKeyChecking`） |
| `transport.methods` | 本次安装允许使用的传输方式（当前为 `ssh`） |
| `platform.*` | 设备端包根目录、暂存目录与前缀 |
| `snapshot.*` | 批大小、采样并发、入选节点上限 |

校验：

```sh
python3 lib/config.py --config /etc/proxy-distributor/config.json \
  --schema config/config.schema.json --validate
```

### 4.2 私有订阅材料

配置为 `sources.private_dir` 的目录（缺省 `/var/lib/proxy-manager/secrets`）只由拉取阶段读取。它必须在首次运行之前存在，属主是运行控制器的账户，权限 `0700`；其中每个文件权限 `0600`。

布局：

```
/var/lib/proxy-manager/secrets/
  sources.json                 source 注册表（schema 1）
  owner_primary.url            一行：HTTPS 订阅 URL
  owner_bounded.url            每个 source 一行
```

`sources.json`：

```json
{
  "schema": 1,
  "sources": {
    "owner_primary": {
      "enabled": true,
      "url_file": "/var/lib/proxy-manager/secrets/owner_primary.url"
    },
    "owner_bounded": {
      "enabled": true,
      "url_file": "/var/lib/proxy-manager/secrets/owner_bounded.url",
      "filter": "ss_bounded",
      "max_nodes": 4,
      "enforce_verified_tls": true,
      "quarantined_node_hashes": []
    }
  }
}
```

- source id 匹配 `[a-z][a-z0-9_]{0,30}`。
- `url_file` 是 `.url` 文件的绝对路径，其目录必须恰好是 `sources.private_dir`；文件内容只有一条 `https://` URL，不含其他内容。
- 这些文件从不复制进包树，也从不打印。任何密钥或 URL 都不会出现在 journal、回执或命令行中。

订阅出口。拉取经 `sources.egress` 连接：

| 模式 | 键 | 行为 |
| --- | --- | --- |
| `none`（缺省） | `{"mode": "none"}` | 直连；忽略一切代理变量 |
| `socks5` | `{"mode": "socks5", "host": "…", "port": 1080}` | SOCKS5，远端 DNS（`socks5h://`） |
| `http` | `{"mode": "http", "host": "…", "port": 8080}` | HTTP CONNECT 代理 |

因此前置条件二者之一，必须在安装前确定：主机能直连订阅主机的 HTTPS，或本地代理已在配置的 host 与 port 上监听。没有内建代理；`sources.egress` 未设置或非法时拉取以 `schema-invalid` 失败，不会退到其他路线。

### 4.3 设备清单与规则

一轮运行由两份文档驱动。两者都是普通 JSON，由引擎分别按 `schema/devices.schema.json` 与 `schema/rules.schema.json` 校验；没有生成器，也没有隐藏状态，两份文档都不携带凭据。

| 文档 | 缺省路径 | 内容 |
| --- | --- | --- |
| devices | `controller.devices_file`，相对配置目录 | 设备 id、平台、传输方式与主机名、命令、已安装的 package/config/state 路径、健康端口，可选的 owner 规则/入站/DNS |
| rules | `controller.rules_file`，相对配置目录 | 探针 URL 与大小、池定义（站点检查、take、域名、空池策略）、缺省池 |

- `transport` 声明如何用 SSH 到达设备，并携带每台设备的连接参数：
  `{"method": "ssh", "host": "…", "port": 22, "user": "…", "key": "/path/id_ed25519", "proxy_command": "…", "sudo": false}`。
  `port` 可省略（默认 22），`proxy_command` 与 `sudo` 可选。认证材料只存在于控制端的私钥文件与 SSH agent 中，从不进入这两份文件。
  Windows 设备可再加 `paths.stage` 指定本次使用的完整 stage 路径（必须是 `<platform.windows.package_root>\<stage_prefix><32 hex>` 且不得预先存在）；省略时在该包根目录下创建。

```json
{
  "schema_version": 1,
  "devices": [
    {
      "id": "example-device",
      "platform": "linux",
      "enabled": true,
      "transport": {
        "method": "ssh",
        "host": "192.0.2.10",
        "port": 22,
        "user": "root",
        "key": "/root/.ssh/id_ed25519",
        "proxy_command": "ssh -W %h:%p jump-host",
        "sudo": true
      },
      "commands": {"apply": "/opt/proxy-package/bin/apply.sh"},
      "paths": {
        "config": "/opt/proxy-package/config.json",
        "state": "/opt/proxy-package/state",
        "package": "/opt/proxy-package"
      },
      "health_port": 1080
    }
  ]
}
```

`proxy_command` 与 `sudo` 可省略；`port` 省略时为 22。
- `controller.old_writer_units` 中的退役 unit 仍处于活动状态时 `--apply` 拒绝运行，先停掉旧的写入方。
- 一轮运行之前校验两份文档；控制器把同样的检查作为 gate 执行：

```sh
<root>/core/validate.sh devices /etc/proxy-distributor/devices.json
<root>/core/validate.sh rules   /etc/proxy-distributor/rules.json
```

gate 失败报告为 `invalid-configuration`、退出 `2`，不发布任何内容。

## 5. 安装

```sh
./install.sh --dry-run
./install.sh
```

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

手工轮次干净之后才启用 timer：

```sh
systemctl enable --now proxy-distributor.timer
systemctl list-timers proxy-distributor.timer
```

timer 在开机后运行一次补跑轮次，之后在上一轮结束后按配置的周期运行。首次启用时若主机已运行超过开机延迟，补跑会立即开始（再加上随机延迟）；不希望如此就先手工跑一轮。

## 7. 验证

```sh
/usr/bin/python3 /opt/proxy-distributor/lib/config.py \
  --config /etc/proxy-distributor/config.json --validate
/opt/proxy-distributor/bin/pd-status \
  --config /etc/proxy-distributor/config.json
systemctl cat proxy-distributor.service proxy-distributor.timer
```

渲染出的 unit 必须引用安装根目录、解释器、状态目录与配置的超时；其中不得出现仓库路径。

前台跑一轮 fetch：

```sh
/opt/proxy-distributor/bin/proxy-distributor \
  --config /etc/proxy-distributor/config.json
```

预期：退出 `0` 且 `status=success`；或至少一个 source 失败而其余成功时退出 `1`、`status=degraded`。每次运行都会在 `<state>/runs/<run-id>/journal.json` 写一份 journal。

跑一轮 apply：

```sh
/opt/proxy-distributor/bin/proxy-distributor \
  --config /etc/proxy-distributor/config.json --apply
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
