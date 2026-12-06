# 订阅出口（egress）安装与验收

本包在**控制端本机**提供一个独立的回环 SOCKS5 出口，供控制端拉取订阅使用：

```
proxy-distributor --socks5--> 127.0.0.1:<port> (proxy-egress)
                                    |
                                    +-- 目标端口 443    --> relay.profiles.<profile>（SS2022，自建落地）
                                    |
                                    +-- 其它端口        --> --agent 指定的本机 SOCKS 出口
```

监听地址固定为 `127.0.0.1`，不暴露到局域网或公网。上游参数**不在包内**：包内没有任何真实地址、主机名或密钥，全部在服务启动时从控制端配置 `relay.profiles.<profile>` 读取并渲染。中继密码轮换后重启 unit 即重新读取，不会留下过期副本。

## 1. 前置条件

- Linux + systemd，root 权限；`x86_64` 或 `aarch64`。
- 控制端配置可读（默认 `/etc/proxy-manager/config.json`），且其中 `relay.profiles.<profile>` 存在且合法：
  - `host` 非空字符串；
  - `port` 为 1–65535 的整数；
  - `method` 只允许 `2022-blake3-aes-256-gcm`；
  - `password` 为 44 个 base64 字符（解码后恰好 32 字节）；
  - `network` 如出现只能是 `tcp`，`protocol` 如出现只能是 `shadowsocks`。
- 目标端口未被监听（默认 `20808`）。安装器先取 `ss -lnt` 并检查其退出码，再解析端口；查询失败不会被当成“端口空闲”。
- 需要这些命令：`jq`、`systemctl`、`ss`、`sha256sum`、`install`、`awk`、`sed`、coreutils。**`jq` 是硬要求**：没有它就读不了控制端配置，也无法解析 profile。
- 不需要联网下载：Xray 二进制随包（`vendor/egress/<arch>/xray`）。

## 2. 安装

```sh
tar -xzf proxy-egress-1.1.0.tar.gz
cd proxy-egress-1.1.0

sh install.sh --profile <profile> \
  --controller-config /etc/proxy-manager/config.json \
  --port 20808 --agent 127.0.0.1:10808
```

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `--profile NAME` | `relay` | 控制端配置里 `relay.profiles.<NAME>` 的键名；包内不含任何 profile 取值。 |
| `--port PORT` | `20808` | 回环 SOCKS5 端口，1–65535；已被监听时拒绝。监听地址始终是 `127.0.0.1`，模板被改动也会在阶段 A 拒绝。 |
| `--controller-config PATH` | `/etc/proxy-manager/config.json` | 控制端配置路径；必须可读且包含指定 profile。 |
| `--agent ADDR:PORT` | `127.0.0.1:10808` | 非 443 目标使用的本机 SOCKS 出口。`ADDR` 只接受字母、数字、`.`、`_`、`-`。 |
| `--dry-run` | — | 只跑阶段 A，打印将写入的 unit 与配置（密钥打码），退出码 `0` 表示预检通过；不创建或修改 `/opt`、`/etc`、`/var`。 |
| `--no-start` | — | 安装后不执行 `systemctl enable --now`。 |
| `--manage-existing-log` | — | 显式接管**安装前已存在**的 `/var/log/proxy-egress/error.log`：写进 `managed.list`，此后 `--purge-logs` 才会删除它。默认不接管，既有文件不进清单、不改属性。 |

### 两次运行阶段

**阶段 A（预检）**：安装器自身的写入只发生在 `mktemp -d` 建出的私有临时目录（`0700`，名字不可预测；读取文件仍可能更新 atime）。它完成：参数解析、工具检查、控制端配置与 profile 字段校验（密码只从文件读，绝不进命令行参数；校验规则与运行时渲染器共用 `lib/render.sh` 的同一实现：44 个 base64 字符且解码恰为 32 字节）、`ss` 端口检查、`systemctl is-active` 三态判定（`0` 在运行→拒绝；`3` 未运行→继续；其它退出码按未知拒绝）、`systemctl is-enabled` 三态判定（只有输出恰好 `disabled` 且退出 `1`，输出恰好 `enabled` 且退出 `0`，或输出恰好 `not-found` 且退出 `4` 且 unit 文件确实不存在（unit 文件不存在时，老版本 systemd 的 rc `1` + 空输出同样按 `not-found` 处理：不存在的 unit 不可能是 `disabled`），才算可恢复基线；**`enabled-runtime`（仅本次启动周期临时启用）和 `masked-runtime` 不算可恢复基线**：补偿只会 `systemctl enable`，那会把临时 wants 链接变成永久链接，等于悄悄改掉操作者的意图，所以阶段 A 直接拒绝，并提示先 `systemctl disable` 再 `systemctl enable` 明确表达永久意图；`masked`/`static`/`indirect`/`generated`/`transient`、空输出或其它退出码同样无法用 `enable`/`disable` 无损还原，一律直接拒绝）、**完整路径链**预检（`/opt/proxy-egress`、`/opt/proxy-egress/lib`、`/opt/proxy-egress/config`、`/etc/proxy-egress`、`/var/log/proxy-egress`、unit 父目录、`/var/lib/proxy-egress`、`/var/lib/proxy-egress/backups`，以及每个发布目标本身——`/opt/proxy-egress` 下四个文件、`/etc/proxy-egress/config.json`、unit 和 `/var/lib/proxy-egress/managed.list`：链上任一层是符号链接、非目录/非普通文件或不可写，都直接拒绝）、渲染配置并派生测试副本、用包内二进制 `xray run -test` 验证副本。**不会创建 `/opt/proxy-egress`、`/etc/proxy-egress`、`/var/log/proxy-egress`、`/var/lib/proxy-egress`。**

`xray -test` 用的是**派生副本**：它与正式候选来自同一次渲染，只有 `log.error` 指向私有临时目录。安装器用文本归一化证明两份文件除该字段外逐字节一致。因此这一步只证明「配置能通过这个二进制」，不证明服务能连上中继。

**阶段 B（提交）**：第一个正式写操作（创建备份根）之前写入 `mutation=yes`。顺序：备份根 → 事务备份目录里写下**计划发布的受管清单** `$BK/new-manifest`（在任何受管文件被写之前；失败也保留）→ 受管清单备份记录 → `/opt/proxy-egress`（`xray`、`lib/render.sh`、`config/egress.template.json`、`VERSION`）→ `/etc/proxy-egress/config.json`（`0600 root:root`）→ 日志目录 → unit → `systemctl daemon-reload` →（除 `--no-start` 外）`systemctl enable --now` → 写 `/var/lib/proxy-egress/managed.list`。每个目录在创建前、每个发布目标在 rename 前都会再次检查整条路径链，防止阶段 A 与提交之间被换成符号链接。

文件发布统一用**同目录独占临时文件 + rename**，每个目标在可能被部分改写前先写入清单。**阶段 B 内任何可捕获的失败都会执行补偿，不会返回 `1`**：只要**尝试过** `enable --now`，就先 `stop`；即使 `stop` 返回非零也再用 `is-active` 核验（仍 active 或读不到都算失败），然后按阶段 A 记录的 enable 基线恢复——原本 `enabled` 就 `enable`，原本 `disabled` 就 `disable`，原本 `not-found`（干净主机）也先 `disable` 去掉本次 `enable --now` 建立的 wants 链接，并以“unit 文件已不存在 + `LoadState=not-found`”核验；`enabled`/`disabled` 再用 `is-enabled` 做**精确匹配**核验（`enabled` 要求输出恰为 `enabled` 且退出 `0`，`disabled` 要求输出恰为 `disabled` 且退出 `1`；不得用“任一 `enabled*`”或“任一退出码 `1`”放宽，`enabled-runtime` 在这里同样是**不符**；恢复不了或输出变成 `masked`/`static` 等返回 `4`，不会把原本 enabled 的 unit 关掉）。随后按清单逆序恢复被标记为「已尝试」的对象（`cmp` 比内容、`lstat` 比类型与数字 `uid/gid/mode`），最后 `daemon-reload` 并按「unit 原本是否存在」核对 `LoadState`（原本不存在应为 `not-found`，原本存在应为 `loaded`，读不到就是未知）。

阶段 A 中以下情况直接拒绝（消息以 `not committed` 结尾，表示**本次没有提交任何变更**）：

- 缺 `jq` 等必需命令、控制端配置不可读或不是合法 JSON；
- `relay.profiles.<profile>` 不存在，或 `host`/`port`/`method`/`password`/`network`/`protocol` 不合法；
- 端口不是十进制、超出 1–65535，或已被监听；
- `ss -lnt` 执行失败；`systemctl is-active` 退出码既不是 `0` 也不是 `3`；
- `systemctl is-enabled` 既不是“输出 `disabled` 且退出 `1`”，也不是“输出 `enabled` 且退出 `0`”，也不是“输出 `not-found` 且退出 `4`（或 unit 文件不存在时的 rc `1` + 空输出）且 unit 文件确实不存在”（`enabled-runtime`、`masked`、`masked-runtime`、`static`、`indirect`、`generated`、`transient`、其它退出码）；
- `/opt/proxy-egress`、`/etc/proxy-egress`、`/var/log/proxy-egress`、`/var/lib/proxy-egress`、`/var/lib/proxy-egress/backups` 是符号链接或存在但不是目录；unit 或任一发布目标（含 `/var/lib/proxy-egress/managed.list`，它是目录或符号链接时同样拒绝）已存在但不是普通文件；
- 渲染结果没有监听 `127.0.0.1`/`socks`，两份配置除 `log.error` 外有差异，或 `xray run -test` 拒绝配置。

退出码：

| 退出码 | 含义 |
| --- | --- |
| `0` | 安装并逐项核验成功；或 `--dry-run` 预检通过。 |
| `1` | 阶段 A 拒绝，**本次未提交**（消息含 `not committed`）。 |
| `2` | 参数用法错误。 |
| `3` | 阶段 B 失败后已补偿并逐项核验；允许保留的残留（备份目录、本次新建的备份根）会尝试逐条列出。 |
| `4` | 状态未知：某项恢复失败或无法核验（例如停服务后仍 active、恢复原 enable 状态失败、`LoadState` 读不到或与预期不符）。 |

脚本启动时忽略 `SIGPIPE`；提交并核验后显式 `exit 0`，收尾写入已关闭的管道只会得到一次失败的 `write`。`result` 只是 **best-effort** 记录（写在事务备份目录，另在临时目录留一份），不是提交凭证；没有退出码、也没有可信 `result` 时一律按“状态未知”处理。

## 3. 文件与权限

| 路径 | 权限 | 说明 |
| --- | --- | --- |
| `/opt/proxy-egress/xray` | `0755 root:root` | 包内二进制。 |
| `/opt/proxy-egress/lib/render.sh` | `0755 root:root` | 渲染脚本；unit 的 `ExecStartPre` 每次启动重写配置。 |
| `/opt/proxy-egress/config/egress.template.json` | `0644 root:root` | 渲染骨架（回环 inbound、路由、日志字段）。 |
| `/opt/proxy-egress/VERSION` | `0644 root:root` | 包版本，`status.sh` 读取；受管文件，失败回滚时按清单恢复。 |
| `/etc/proxy-egress/config.json` | `0600 root:root` | 渲染产物，含中继密钥；**不要手改**，下次启动会被重写。清单里以 `dynamic` 行登记，不记固定 sha256：密钥轮换并重启后内容本来就该变，卸载时用渲染器判定归属。 |
| `/etc/systemd/system/proxy-egress.service` | `0644 root:root` | unit；`Environment=` 只写 profile 名、端口、路径，不含密钥。 |
| `/var/log/proxy-egress/` | `0700 root:root` | 日志目录；安装器只管理这一个目录。 |
| `/var/log/proxy-egress/error.log` | 运行期创建 | 只有本次安装创建（阶段 A 不存在、启动时首次出现）或 `--manage-existing-log` 显式接管的日志才写进 `managed.list`；安装前已存在的文件不进清单、不改属性，`--purge-logs` 也不会删除。 |
| `/var/lib/proxy-egress/backups/` | `0700 root:root` | 安装事务备份；含旧渲染配置（即旧密钥），按敏感数据处理。 |
| `/var/lib/proxy-egress/managed.list` | `0600 root:root` | 受管对象清单，`uninstall.sh` 的唯一所有权凭据。每行以 TAB 分隔，前四列固定为 `kind<TAB>mode<TAB>第三列<TAB>绝对路径`：`file`（二进制、渲染器、模板、VERSION、unit）第三列是 sha256；`dir`、`log` 第三列是 `-`；`dynamic`（`/etc/proxy-egress/config.json`）共 12 列，第三列是 owner（`uid:gid`），其后依次是渲染器路径、判定规则 `render-config-v1`、profile、端口、agent、控制端配置、模板路径、日志路径。`dynamic` 行不记固定哈希，卸载时由渲染器只读判定。`log` 行只在日志由本次安装创建或显式接管时出现。`uninstall.sh` 只处理清单内且能证明归属的对象。 |

重装或回滚时，安装器会记录并在失败时恢复**已存在**的目录与文件（含 `config.json`、`VERSION`、unit）的 `mode/uid/gid`；任一项恢复或核验失败按退出码 `4` 报告。

## 4. 渲染与自愈

`render.sh` 可单独运行，也可被 unit 以 `ExecStartPre` 调用：

```sh
PROXY_MANAGER_CONFIG=/etc/proxy-manager/config.json \
PROXY_EGRESS_PROFILE=<profile> PROXY_EGRESS_PORT=20808 \
PROXY_EGRESS_AGENT=127.0.0.1:10808 \
/opt/proxy-egress/lib/render.sh
```

- 运行时使用与安装器**同一套**完整校验：`host` 非空、`port` 为 1–65535 整数、`method` 只允许 `2022-blake3-aes-256-gcm`、`password` 必须 44 个 base64 字符且解码恰为 32 字节、`network`/`protocol` 只允许 `tcp`/`shadowsocks`；
- 写出前在目标目录建独占临时文件；目标目录链上任一层是符号链接就直接失败；渲染候选后再派生一个只把 `log.error` 改到私有临时路径的测试副本，用 `xray run -test` 验证。测试通过才 `chmod 0600` + `rename`；
- 任何一步失败（配置不可读、profile 缺失、字段非法、密码不合规、目标目录链是符号链接、`xray -test` 拒绝）都**不替换**现有配置，旧文件的字节与权限保持不变并以非零退出，unit 直接起不来——宁可明显失败，也不带着旧凭据继续跑；
- 密钥只由 `jq` 从控制端配置文件读取，命令行参数里只有 profile 名、端口、agent 地址、日志路径和文件路径。

只读校验模式（`uninstall.sh` 判定 `dynamic` 对象时使用，不写任何文件）：

```sh
PROXY_EGRESS_TEMPLATE=/opt/proxy-egress/config/egress.template.json \
PROXY_MANAGER_CONFIG=/etc/proxy-manager/config.json \
PROXY_EGRESS_PROFILE=<profile> PROXY_EGRESS_PORT=20808 \
PROXY_EGRESS_AGENT=127.0.0.1:10808 PROXY_EGRESS_LOG=/var/log/proxy-egress/error.log \
sh /opt/proxy-egress/lib/render.sh --check /etc/proxy-egress/config.json
```

退出 `0` 表示该文件与“用同一组输入现渲染一遍”的结果**逐字节**一致；`1` 表示不一致、不可读或输入无法渲染；`2` 是用法错误。比较用两个 `0600` 私有临时文件加 `cmp -s`，不是命令替换字符串比较——`$(cat FILE)` 会吞掉末尾换行，只改末尾换行的编辑会被误判为一致，卸载时可能误删。判定用**重新渲染**而不是固定哈希，所以中继密钥轮换并重启后依然是 `0`（文件正是上次启动按新密钥渲染的产物），而操作者手改过的文件是 `1`。它只在临时目录里写这两个比对文件、结束即删，不写目标、不调用 `xray`。

## 5. 验收

```sh
sh status.sh                     # 版本、unit、监听、profile、控制端配置可读性、最近错误
ss -lntp 'sport = :20808'        # 应只有 127.0.0.1:20808
journalctl -u proxy-egress -n 30 --no-pager
```

`status.sh` 退出码：`0` **同时**满足“服务 active + 本机回环 `127.0.0.1:<port>` 上确有监听 + profile 可读”，`2` 未安装，`3` 已安装但确认未运行，`4` 服务 active 但回环监听缺失或 profile 读不到，`5` **至少一项查询失败**（`is-active`/`is-enabled`/`ss`/`journalctl`/`stat` 的失败会输出 `unknown (query failed: ...)`，不会被当成 `disabled`、`nothing listening` 或 `none`）。输出里每个健康项都标 `ok`/`fail`/`unknown`，并汇总成一行 `checks: unit=… listen=… profile=…`。**`0` 只证明这三件事**，不证明出口 IP、上游认证或订阅链路；恢复验收必须另跑下面的独立出口检查，任一不符都不得宣称恢复成功。enable 状态原样打印 systemd 的答案：只有 `enabled`/`enabled-runtime`（退出 `0`）与 `disabled`（退出 `1`）是确定词，`masked`/`static`/`not-found` 等按观察值打印，不会被改写成 `disabled`，也不当作查询失败。它只读，不启停任何东西。注意 `enabled-runtime` 只是 `status.sh` 的观察值：安装器不把它当可恢复基线（见 §2），`enabled-runtime` 的 unit 必须先显式 `disable` 再 `enable` 才能安装。

出口验证（在控制端执行）：

```sh
curl -s --proxy socks5h://127.0.0.1:20808 https://api.ipify.org; echo   # 应为 relay 的出口 IP
```

非 443 目标走 `--agent`；若 agent 未运行，只有这类目标失败，443 路径不受影响。

## 6. 升级与卸载

### 升级

**先建完整回滚点，再停服务。** 升级会覆盖的不只是 unit 和 config：

| 被覆盖的对象 | 后果 |
| --- | --- |
| `/opt/proxy-egress/xray` | 可执行文件换版本，行为随之改变。 |
| `/opt/proxy-egress/lib/render.sh` | 运行时渲染逻辑换版本。 |
| `/opt/proxy-egress/config/egress.template.json` | 渲染骨架换版本。 |
| `/opt/proxy-egress/VERSION` | `status.sh` 报告的版本号换版本。 |
| `/etc/proxy-egress/config.json` | 旧密钥/端口的渲染产物被新渲染替换。 |
| `/etc/systemd/system/proxy-egress.service` | unit 的 ExecStart/Environment 被重写。 |
| `/var/lib/proxy-egress/managed.list` | 受管清单被新清单替换。 |

因此**只备份 unit 与 config.json 不能回滚版本**：xray 二进制、渲染器、模板与 VERSION 仍是新的，`status.sh` 也仍报告新版本。回滚点必须是整个旧运行集，**外加受管清单**。

#### 回滚点分两组对象

- **静态运行集**（回滚对象，进 `$bk/sums`）：`/opt/proxy-egress` 下的全部文件、`/etc/systemd/system/proxy-egress.service`、`/var/lib/proxy-egress/managed.list`（存在时）。逐文件记 sha256 与 `mode`/`uid`/`gid`，恢复后逐个核验。
- **动态对象**（单独备份，**不进 `$bk/sums`**）：`/etc/proxy-egress/config.json`。unit 的 `ExecStartPre` 在每次启动时用**当时**的控制端配置重新渲染它，字节本来就会变，固定哈希不能作为归属或恢复判据。它单独复制为 `$bk/config.json`：恢复时先用它证明换回的副本一致，启动后再用 `render.sh --check` 证明现场等于“用当前输入现渲染一遍”。
- **动态/证据目录**（不是回滚对象）：`/var/log/proxy-egress`、`/var/lib/proxy-egress`、`/var/lib/proxy-egress/backups`。**只记目录本身属性**，不递归、不哈希，也不进校验清单。日志由服务持续写入、事务备份每装一次就多一批；把它们算进去，校验必然失败，只会诱发"再恢复一次"的破坏性循环。

**“备份后密钥被轮换”的语义**：`config.json` 的旧字节只说明“备份那一刻现场是什么”。只要备份之后控制端轮换了中继密钥（或改了 profile 参数），回滚后的启动必然把它**重新渲染成新内容**，与 `$bk/sums` 里任何旧哈希都不同——这**不是回滚失败**。所以恢复流程不比对 `config.json` 的旧哈希：启动前比对恢复副本与 `$bk/config.json`（证明换回的是备份字节），启动后用 `render.sh --check` 比对“现渲染结果与现场”（证明现场确实由当前控制端输入生成）。只有 `--check` 失败、或启动前副本不一致，才是真问题。

`/opt/proxy-egress` 原本不存在（首次安装，或上次已被卸载）时，视作**没有旧运行集**：不复制静态文件、不生成哈希、`managed-list.state` 记 `absent`。这条判断是整段备份的前提：静态复制、`$bk/attrs`、以及**动态对象 `config.json` 的备份与 `cmp`** 全都只在旧运行集存在时执行——干净机器上 `/etc/proxy-egress/config.json` 根本不存在，无条件 `cp` 必然失败，也会把“首次安装”错误地带进旧集恢复流程。

**首次安装不进入旧运行集恢复**：`managed-list.state` 为 `absent` 且旧运行集不存在时，这台机器没有“旧版本”可回退。回滚不是覆盖 `$bk`，也**不是“把 `new-manifest` 列出的对象删一遍”**：`new-manifest` 是**计划**清单，只说明这次打算发布什么，不记录每个对象在安装前是否已经存在（详见 §6 首装分支：判据是事务里的 `items/<label>.state` 与 `attempted`）。

#### 备份：逐步可核验，不做 turnkey

下面每步都判返回码；**最后的强制核验不过，就不要停服、不要安装**。这不是一段贴上去就一定成功的脚本——任何一行失败都会 `exit 1` 并停在原地，`$bk` 里留下的是当时的现场。

```sh
set -eu
stamp=$(date -u +%Y%m%dT%H%M%SZ)
bk=/root/egress-upgrade-$stamp
die() { printf 'backup: %s\n' "$*" >&2; exit 1; }

install -d -m 0700 "$bk" || die "cannot create $bk"
install -d -m 0700 "$bk/root" || die "cannot create $bk/root"

# 1) 旧运行集是否存在（首次安装视作没有旧运行集）
run_set=absent
if [ -d /opt/proxy-egress ]; then run_set=present; fi
if [ "$run_set" = absent ] &&
    { [ -d /etc/proxy-egress ] || [ -e /etc/systemd/system/proxy-egress.service ]; }; then
    die 'partial install: /etc/proxy-egress or the unit exists without /opt/proxy-egress; fix the host first'
fi

# 2) 复制静态运行集。cp -a 保留 mode/uid/gid/时间戳；每步判 rc
if [ "$run_set" = present ]; then
    [ -d /etc/proxy-egress ] || die '/opt/proxy-egress exists but /etc/proxy-egress does not; fix the host first'
    [ -e /etc/systemd/system/proxy-egress.service ] || die 'the unit is missing while /opt/proxy-egress exists; fix the host first'
    install -d -m 0755 "$bk/root/opt" || die 'cannot create the /opt backup directory'
    cp -a /opt/proxy-egress "$bk/root/opt/proxy-egress" || die 'copy of /opt/proxy-egress failed (disk full?)'
    install -d -m 0700 "$bk/root/etc" || die 'cannot create the /etc backup directory'
    cp -a /etc/proxy-egress "$bk/root/etc/proxy-egress" || die 'copy of /etc/proxy-egress failed'
    install -d -m 0755 "$bk/root/etc/systemd/system" || die 'cannot create the unit backup directory'
    cp -a /etc/systemd/system/proxy-egress.service \
        "$bk/root/etc/systemd/system/proxy-egress.service" || die 'copy of the unit failed'
    printf 'previous run set: present\n'
else
    printf 'previous run set: absent (first install)\n'
fi

# 3) managed.list：存在性本身也是回滚点的一部分
if [ -f /var/lib/proxy-egress/managed.list ]; then
    install -d -m 0700 "$bk/root/var/lib/proxy-egress" || die 'cannot create the managed.list backup directory'
    cp -a /var/lib/proxy-egress/managed.list \
        "$bk/root/var/lib/proxy-egress/managed.list" || die 'copy of managed.list failed'
    printf 'present\n' > "$bk/managed-list.state" || die 'cannot record the managed.list state'
else
    printf 'absent\n' > "$bk/managed-list.state" || die 'cannot record the managed.list state'
fi

# 4) 动态对象（仅旧运行集存在时）：config.json 每次启动都会被 ExecStartPre
#    重渲染，旧字节不能写进静态哈希表。单独复制一份，作为"恢复副本 == 备份
#    字节"的比对基准。首次安装没有旧 config，这一步整段跳过：无条件 cp 在
#    干净机器上必然失败，也没有任何旧字节可作基准。
if [ "$run_set" = present ]; then
    cp -p /etc/proxy-egress/config.json "$bk/config.json" ||
        die 'copy of the dynamic config backup failed'
fi

# 5) 静态运行集哈希：从"备份副本"算，路径写成绝对目标路径，恢复时可直接 -c
#    只收 /opt/proxy-egress 下的文件、unit 和 managed.list；动态对象不进。
sum_one() { # SRC ABS_PATH
    sum_hash=$(sha256sum -- "$1") || return 1
    printf '%s  %s\n' "${sum_hash%% *}" "$2" >> "$bk/sums" || return 1
}
: > "$bk/sums" || die 'cannot create the hash list'
if [ "$run_set" = present ]; then
    find "$bk/root/opt/proxy-egress" -type f > "$bk/files.list" || die 'cannot list the /opt backup'
    while IFS= read -r f; do
        sum_one "$f" "${f#"$bk/root"}" || die "cannot hash $f"
    done < "$bk/files.list"
    sum_one "$bk/root/etc/systemd/system/proxy-egress.service" /etc/systemd/system/proxy-egress.service ||
        die 'cannot hash the unit backup'
fi
if [ "$(cat "$bk/managed-list.state")" = present ]; then
    sum_one "$bk/root/var/lib/proxy-egress/managed.list" /var/lib/proxy-egress/managed.list ||
        die 'cannot hash the managed.list backup'
fi

# 6) 静态运行集属性：逐个记 mode/uid/gid（含 /opt 下每个目录）；config.json
#    只记属性，不记哈希（它的字节是动态的）
{
    if [ "$run_set" = present ]; then
        find /opt/proxy-egress -exec stat -c '%a %u %g %n' {} +
        stat -c '%a %u %g %n' /etc/proxy-egress /etc/proxy-egress/config.json
        stat -c '%a %u %g %n' /etc/systemd/system/proxy-egress.service
    fi
    if [ "$(cat "$bk/managed-list.state")" = present ]; then
        stat -c '%a %u %g %n' /var/lib/proxy-egress/managed.list
    fi
} > "$bk/attrs" || die 'stat of the static run set failed'

# 7) 动态/证据目录：只记目录本身属性
for d in /var/log/proxy-egress /var/lib/proxy-egress /var/lib/proxy-egress/backups; do
    if [ -d "$d" ]; then stat -c '%a %u %g %n' "$d" || die "stat $d failed"; fi
done > "$bk/dirs" || die 'stat of the dynamic directories failed'

# 8) enable/active 原文（退出码不能代替原文：masked/static 也可能退出 1）
systemctl is-enabled proxy-egress.service > "$bk/enable-state" 2>&1 || :
systemctl is-active proxy-egress.service > "$bk/active-state" 2>&1 || :

# 9) 强制核验：备份 == 现网；不通过就不要停服、不要安装
if [ -s "$bk/sums" ]; then
    sha256sum -c --strict --quiet "$bk/sums" || die 'backup copy differs from the live tree; 不要停服、不要安装'
fi
# 动态对象也只在备份过的时候核：首次安装没有 $bk/config.json，也没有旧 config 可比
if [ "$run_set" = present ]; then
    cmp -s "$bk/config.json" /etc/proxy-egress/config.json ||
        die 'the dynamic config backup differs from the live file; 不要停服、不要安装'
fi
while read -r m u g p; do stat -c '%a %u %g %n' "$p"; done < "$bk/attrs" > "$bk/attrs.now" ||
    die 'cannot re-stat the static run set'
diff -u "$bk/attrs" "$bk/attrs.now" || die 'attributes changed while backing up; 不要停服、不要安装'
for f in opt/proxy-egress/xray opt/proxy-egress/lib/render.sh \
         opt/proxy-egress/config/egress.template.json opt/proxy-egress/VERSION \
         etc/proxy-egress/config.json etc/systemd/system/proxy-egress.service; do
    if [ "$run_set" = present ] && [ ! -f "$bk/root/$f" ]; then
        die "backup is incomplete: $f missing; 不要停服、不要安装"
    fi
done
printf 'backup verified: %s\n' "$bk"
```

`$bk/sums` 只覆盖**静态运行集**（`/opt/proxy-egress` 全部文件、unit、`managed.list`），路径是绝对目标路径，可以直接 `sha256sum -c`；它**不含** `config.json`——那个文件是动态对象，单独在 `$bk/config.json` 里，用 `cmp` 核验（这两样都只对升级/重装存在：首次安装 `$bk/sums` 为空、`$bk/config.json` 不存在，备份段会打印 `previous run set: absent (first install)`）。`enable-state` 要保存**输出原文**，不能只存退出码：`masked`、`static` 等状态的退出码也是 `1`，与 `disabled` 不同。

**清单也是回滚点的一部分**：`managed.list` 记录的是“现在装着的这些对象”的归属。只回滚程序、配置和 unit 而留下新清单，会出现“程序/配置/unit 是旧的、清单却记着新安装结果”的错位——`uninstall.sh` 会因为内容不匹配拒绝卸载，`--force` 则可能删掉刚恢复出来的旧文件。所以整集恢复必须同时恢复清单（或它在旧版本里本来就不存在）。

但**清单自己不做“新旧哈希”比较**：状态表里“新哈希”的来源是安装器的计划清单 `new-manifest`，不是 `managed.list`；把清单自己也塞进状态表，只会永远判成 `neither`。清单的恢复只依据备份里记录的**存在性** `managed-list.state`：`present` 就放回备份的清单，`absent` 就保持它不存在。状态表只覆盖清单内的对象和已知的包目录，不覆盖清单文件本身。

**安装器自己的事务备份**：一旦进入提交阶段，安装器会在 `/var/lib/proxy-egress/backups/<UTC 时间>.XXXXXX/` 下保存它覆盖或删除前的对象——`items/<label>.state`（类型/mode/uid/gid）与 `items/<label>.blob`（旧文件字节，标签包括 `opt_dir`、`opt_lib`、`opt_config`、`opt_xray`、`opt_render`、`opt_template`、`version`、`etc_dir`、`etc_config`、`log_dir`、`unit`、`managed_list`、`backup_root`），以及 `manifest`、`attempted`、`residue`、`pre`、**`new-manifest`** 和 best-effort 的 `result`。`new-manifest` 在**写任何受管文件之前**就写成，内容与最终 `managed.list` 同格式、来自本次计划值（`file` 行的 sha256 取自已暂存、即将发布的源文件；`log` 行在启动前尚未决定，因此初次写入不含它，启动后再刷新一次），失败也保留。**两个路径不是一回事**：`$bk`（`/root/egress-upgrade-*`）是备份段手工建的回滚点，里面只有 `root/`、`sums`、`config.json` 等；计划清单不在 `$bk` 里，而在事务目录。恢复段要求 `$bk/new-manifest`，所以恢复的第一步必须**定位本次事务**并把清单复制进 `$bk`（`cp -p` + `cmp` + 实际生成 `new-sums`，见下面“恢复前先定位本次事务”）；状态未知时 `$bk/new-sums` 只能从这份复制来的清单生成。定位不到、时间对不上、或无法确认是哪次事务时**不要猜**，停止转人工。它可用于交叉核对与补取单个文件，但**不能替代上面的手动回滚点**：阶段 A 拒绝时它根本不存在，且 `result` 没有提交凭证效力。

```sh
# 占位符先按实际值改掉，再逐条执行；任一步非零都停下
profile=relay            # 控制端配置里的 profile 名
port=20808               # 升级前的监听端口
agent=127.0.0.1:10808    # 升级前的 agent 出口
ver=1.1.0                # 新包版本

# 停服务（备份核验通过后；此刻起本机出口不可用）
systemctl stop proxy-egress.service

# 先 dry-run。任何非零退出都停下，按下面的结果分类处理
tar -xzf "proxy-egress-$ver.tar.gz" && cd "proxy-egress-$ver"
sh install.sh --profile "$profile" --port "$port" --agent "$agent" --dry-run

# dry-run 为 0 才正式安装
sh install.sh --profile "$profile" --port "$port" --agent "$agent"
sh status.sh
```

安装器不保存端口/profile 的独立状态文件，升级时请重新提供同样的参数。

#### 四种结果与各自的恢复步骤

**1）提交前失败（`exit 1`，消息以 `not committed` 结尾；或 `exit 2` 用法错误；或 dry-run 非零）**

- 判定：本次没有创建/修改 `/opt/proxy-egress`、`/etc/proxy-egress`、unit 或 `/var/lib/proxy-egress`（只可能读了文件、更新 atime）；旧版本仍是当前版本。
- 恢复：不需要覆盖回滚点。按备份段第 8 步再核一遍静态运行集（哈希清单与属性都应无差异）后，`systemctl start proxy-egress.service`，再 `sh status.sh`。若核对有差异（例如中途被信号终止），按第 3 类处理。

**2）已补偿（`exit 3`）**

- 判定：安装器声称每个“已尝试”对象都恢复到安装前的字节、类型、`uid/gid/mode`；enable 状态用精确匹配核验；unit 的 `LoadState` 与“安装前是否存在”一致；被允许保留的残留（备份目录、本次新建的备份根）会逐条列出。
- 恢复：通常无需动作。必须逐项复核，不能只看退出码：静态运行集哈希与 `$bk/attrs` 逐行 `stat` 对比、`systemctl is-enabled` 输出与 `$bk/enable-state` 完全一致、`systemctl start` 后 `sh status.sh`。
- 任何一项不符：按第 3 类处理，用 `$bk` 覆盖，不要假定已回到旧版本。

**3）状态未知（`exit 4`）**

- 判定：某项恢复失败或无法核验（停服务后仍 active、恢复 enable 状态失败、`LoadState` 读不到或不符）。可能已经装上新版本的一部分，也可能新旧混合。
- 恢复：假定“可能已变更”，以 `$bk` 为唯一可信来源，按下面的整集恢复执行；保留 `/var/lib/proxy-egress/backups/<本次>` 作为证据，不要先删。

**4）安装成功（`exit 0`）但验收失败（监听/出口 IP/日志不对）**

- 判定：版本文件已是新版本，四个程序/配置对象都已被替换；问题在运行参数或上游，而不是“没装上”。
- 恢复：同样用 `$bk` 覆盖整个旧运行集（程序/配置/unit/VERSION/**`managed.list`**，不是只换 config），再按 §5 验收。事务备份目录里的 `items/etc_config.blob`、`items/unit.blob`、`items/opt_xray.blob`、`items/managed_list.blob` 可用来交叉确认覆盖是否完整。

#### 恢复前先定位本次事务（首装回滚与整集恢复共用）

下面两段都以“本次安装的事务目录”为起点。安装器把计划清单写在
`/var/lib/proxy-egress/backups/<UTC 时间>.XXXXXX/new-manifest`，而你手工建的回滚点是 `$bk`
（`/root/egress-upgrade-*`）——**两个路径不是一回事**，计划清单不在 `$bk` 里。所以恢复的第一步固定是：
确认是**哪一次**事务，把它的计划清单复制进 `$bk` 并逐字节核验，再由这份清单**实际生成** `$bk/new-sums`。

- 首选安装输出里的那一行：`backup:  /var/lib/proxy-egress/backups/<UTC>.XXXXXX`
  （安装器还会另打一行 `plan: <事务目录>/new-manifest`）。
- 没有输出时才取最新一个，且**必须人工核对**目录名里的 UTC 时间与本次安装时刻一致；对不上、或备份目录不止一个又分不清，就停。用错事务的清单会把状态表判成 `neither`，或反过来删掉/替换错对象。**不可确认是哪次事务时不要猜。**

```sh
set -eu
bk=/root/egress-upgrade-REPLACE_ME     # 备份段打印的那个目录；不要用重建的目录顶替
die() { printf 'restore: %s; 已停止，现场保留\n' "$*" >&2; exit 1; }
[ -d "$bk/root" ] || die "backup directory $bk/root is missing"

# 0a) 定位本次安装的事务目录
txn=REPLACE_WITH_TRANSACTION_DIR     # 留空则回退到下面的“最新一个”并人工核对
[ -n "$txn" ] || txn=$(ls -1dt /var/lib/proxy-egress/backups/*/ 2>/dev/null | head -n 1) || :
[ -n "$txn" ] ||
    die 'no transaction directory under /var/lib/proxy-egress/backups: 定位不到本次事务，转人工'
txn=${txn%/}
install_txn_utc=REPLACE_WITH_UTC_OF_THIS_INSTALL   # 例：20261206T041500Z
[ "$(basename "$txn" | cut -d. -f1)" = "$install_txn_utc" ] ||
    die "transaction $txn does not match this install ($install_txn_utc); 不要用猜的事务目录恢复"
[ -s "$txn/new-manifest" ] ||
    die "no new-manifest in $txn: 本次安装没留下计划清单，停止转人工，不替换任何对象"
cp -p "$txn/new-manifest" "$bk/new-manifest" ||
    die 'cannot copy the transaction plan into the rollback point'
cmp -s "$txn/new-manifest" "$bk/new-manifest" ||
    die 'the copied plan differs from the transaction plan; 停止转人工'
printf 'transaction: %s\n' "$txn"

# 0b) 由计划清单实际生成 new-sums。这一步必须真的执行，不能只留在注释里：
#     下面两段都会在 new-sums 为空时 die，跳过它恢复就停在第一道门禁上。
#     只取 file 行——dynamic 行（渲染产物）没有固定哈希，dir/log 行也没有。
#     输出是 "sha256 + 两个空格 + 绝对路径"，正好是 sha256sum -c 的格式。
file_rows=$(awk -F'\t' '$1 == "file"' "$bk/new-manifest" | wc -l | tr -d ' ') ||
    die 'cannot count the file rows in the plan'
[ "$file_rows" -gt 0 ] ||
    die 'the plan has no file rows: 计划清单不可用，停止转人工，不替换任何对象'
awk -F'\t' '$1 == "file" { print $3 "  " $4 }' "$bk/new-manifest" > "$bk/new-sums" ||
    die 'cannot derive $bk/new-sums from $bk/new-manifest'
[ -s "$bk/new-sums" ] || die 'new-sums is empty'
[ "$(wc -l < "$bk/new-sums" | tr -d ' ')" -eq "$file_rows" ] ||
    die "new-sums does not have one line per file row ($file_rows file rows in the plan)"
# 行格式核验：64 位小写 hex + 两个空格 + 绝对路径。混进别的形状就停，
# 否则下面的 old/new 比对会静默失配。
bad_lines=$(grep -Evc '^[0-9a-f]{64}  /[^[:space:]]+$' "$bk/new-sums" || :)
[ "${bad_lines:-1}" = 0 ] ||
    die 'new-sums has a malformed line (want: 64 hex + two spaces + absolute path)'
printf 'plan: %s (%s file rows)\n' "$bk/new-sums" "$file_rows"
```

`$bk/new-sums` 非空只说明“转换跑过”，不说明“转换正确”：行格式核验负责后者。状态表的新哈希正是来自这份计划清单——new-sums 由它转换而来，只取 `file` 行。两份表都过了，才进入下面的分盘。

#### 首次安装分支

`$bk/managed-list.state` 是 `absent`、备份段打印的是 `previous run set: absent (first install)`、且 `$bk/root/opt/proxy-egress` 不存在——三条同时成立，说明这台机器之前**没装过**旧版本。此时**不存在“旧运行集”可回退，不要执行下面的整集恢复**（它要求旧运行集与 `$bk/config.json`，首装两者都没有，跑下去只会在第一组 `die` 上停住）。

首装回滚的判据不是“清单里列了谁”，而是**事务 pre-state**：

| 记录 | 位置 | 含义 |
| --- | --- | --- |
| `items/<label>.state` | `$txn/items/` | 每个对象在**安装前**的类型与属性：`kind<TAB>mode<TAB>uid<TAB>gid<TAB>path`，`kind` 只有 `none`/`dir`/`file`。`none` 就是“安装前不存在”。 |
| `attempted` | `$txn/attempted` | 提交阶段**真正走到过**的 label，一行一个；不在里面的对象没被写过。 |

“本次创建”= `kind=none` **且** 出现在 `attempted`。只有这种对象才允许删，删前还要核验：文件必须是常规文件、内容等于 `$bk/new-sums` 里记的哈希；`dynamic` 行的渲染产物改用“现渲染 == 现场”；目录只用 `rmdir`，非空就保留。任何一项证不出来 → 保留、打印、转人工。

`new-manifest` 单独用不够，因为它是**计划**：它的 `dir` 行里就有 `/var/log/proxy-egress`——那个目录很可能在你安装之前就存在（旧包卸载后保留的日志和事务备份），照清单删会把别人的日志目录一起抹掉；反过来，`dynamic` 行（`/etc/proxy-egress/config.json`）和 `managed.list` 又根本不在“`file` 行与 `dir` 行”的范围里，照清单删会漏掉它们，留下“服务没了、配置和受管清单还在”的半装状态。

各对象的处理与验证：

| 对象 | 判据 | 处理 | 验证 |
| --- | --- | --- | --- |
| `/opt/proxy-egress` 下的文件（`xray`、`render.sh`、模板、`VERSION`） | `opt_xray`/`opt_render`/`opt_template`/`version` 的 `kind=none` 且在 `attempted` | 哈希必须等于 `$bk/new-sums` 才删 | 文件均不存在 |
| `/opt/proxy-egress`、`/opt/proxy-egress/lib`、`/opt/proxy-egress/config`（目录） | `opt_dir`/`opt_lib`/`opt_config` 的 `kind=none` | 子目录先、父目录后，只 `rmdir` | 目录均不存在 |
| `/etc/proxy-egress/config.json`（`dynamic`） | `etc_config` 的 `kind=none` | 核 mode 后按计划里的渲染输入跑 `render.sh --check`，通过才删 | 文件不存在 |
| `/etc/proxy-egress`（目录） | `etc_dir` 的 `kind=none` | 上一步之后 `rmdir` | 目录不存在 |
| `/var/log/proxy-egress` | `log_dir` 的 `kind` | `none` 且空才 `rmdir`；`dir`（安装前就有）**一律保留** | 目录仍在、内容未动 |
| `error.log` | 计划里的 `log` 行 | 只有 `log` 行存在（本轮启动时创建）才删；否则保留 | 保留时文件仍在 |
| `/var/lib/proxy-egress/managed.list` | `managed_list` 的 `kind=none` | 与 `$bk/new-manifest` 逐字节 `cmp` 相同才删 | 文件不存在 |
| unit 文件 + enable 状态 | `unit` 的 `kind=none` | 先 `systemctl disable`，再删 unit 文件、清 `.wants` 链接 | `LoadState=not-found`、`is-enabled` 不是 `enabled*`、`/etc/systemd/system` 下无同名对象 |
| `/var/lib/proxy-egress`、`/var/lib/proxy-egress/backups`、`$txn` | 事务备份本身是证据 | **保留**，只打印 | 目录仍在 |

`unit` 的 `kind` 不是 `none`（unit 安装前就存在）时，这台机器不是首装：停下，走整集恢复。

**这段只用于“首装失败”。** 如果安装器其实返回了 `0`（装好了、只是验收或参数不满意），不要用它——那是一次成功的安装，按 §6 的卸载流程走 `uninstall.sh`；用首装回滚去删一个已发布 `managed.list` 的安装，会绕过卸载的所有权核验。

```sh
# 首装回滚：只删“安装前不存在、且本次确实创建”的对象，其余保留并转人工。
# 前置：上面“恢复前先定位本次事务”那段已经跑完，$bk/new-manifest 与 $bk/new-sums 都在。
set -eu
bk=/root/egress-upgrade-REPLACE_ME     # 与上面第 0 步同一个目录
txn=REPLACE_WITH_TRANSACTION_DIR       # 与上面第 0 步同一个事务目录
root=                                  # 真机留空；拿假树演练时指向那棵树的根
die() { printf 'first-install rollback: %s; 已停止，现场保留\n' "$*" >&2; exit 1; }

# ---- 前提复核：确认这台机器确实是首装 -----------------------------------
[ "$(cat "$bk/managed-list.state")" = absent ] ||
    die 'managed.list existed before this run: 不是首装，走整集恢复'
[ ! -d "$bk/root/opt/proxy-egress" ] ||
    die '$bk holds an old /opt tree: 不是首装，走整集恢复'
[ -s "$bk/new-manifest" ] || die 'no $bk/new-manifest: 先做“恢复前先定位本次事务”那段'
[ -s "$bk/new-sums" ] || die 'no $bk/new-sums: 先做“恢复前先定位本次事务”那段'
[ -d "$txn/items" ] || die "no $txn/items: 没有 pre-state，无法证明归属，转人工"
[ -s "$txn/attempted" ] || die "no $txn/attempted: 无法证明哪些对象被写过，转人工"

read_state() { # LABEL -> s_kind s_path（s_target 带上演练根）
    rs_file=$txn/items/$1.state
    [ -f "$rs_file" ] || die "missing $rs_file: 无法证明 $1 的安装前状态，转人工"
    IFS=$(printf '\t') read -r s_kind s_mode s_uid s_gid s_path < "$rs_file" ||
        die "cannot read $rs_file"
    [ -n "$s_kind" ] && [ -n "$s_path" ] || die "incomplete $rs_file"
    case $s_kind in none|dir|file) : ;; *) die "unknown kind '$s_kind' in $rs_file" ;; esac
    s_target=$root$s_path
}
attempted() { grep -Fqx -- "$1" "$txn/attempted"; }
planned_hash() { awk -v p="$1" '$2 == p { print $1; exit }' "$bk/new-sums"; }

drop_file() { # LABEL — 常规文件：哈希必须等于计划里这一条
    read_state "$1"
    if [ "$s_kind" != none ]; then printf 'keep (existed before): %s\n' "$s_path"; return 0; fi
    if ! attempted "$1"; then printf 'keep (never attempted): %s\n' "$s_path"; return 0; fi
    if [ -L "$s_target" ]; then die "refusing to delete a symlink: $s_path"; fi
    if [ ! -e "$s_target" ]; then printf 'already absent: %s\n' "$s_path"; return 0; fi
    [ -f "$s_target" ] || die "not a regular file: $s_path; 保留并转人工"
    df_want=$(planned_hash "$s_path")
    [ -n "$df_want" ] || die "the plan has no hash for $s_path; 保留并转人工"
    df_have=$(sha256sum -- "$s_target" | cut -d' ' -f1) || die "cannot hash $s_path"
    [ "$df_have" = "$df_want" ] ||
        die "$s_path does not hold what this run wrote (hash mismatch); 保留并转人工"
    rm -f -- "$s_target" || die "cannot remove $s_path"
    printf 'removed: %s\n' "$s_path"
}

drop_dir() { # LABEL — 只用 rmdir：非空说明里面有不是本次创建的东西
    read_state "$1"
    if [ "$s_kind" != none ]; then printf 'keep (existed before): %s\n' "$s_path"; return 0; fi
    if ! attempted "$1"; then printf 'keep (never attempted): %s\n' "$s_path"; return 0; fi
    if [ -L "$s_target" ]; then die "refusing to touch a symlink: $s_path"; fi
    if [ ! -e "$s_target" ]; then printf 'already absent: %s\n' "$s_path"; return 0; fi
    [ -d "$s_target" ] || die "not a directory: $s_path; 保留并转人工"
    if ! rmdir -- "$s_target" 2>/dev/null; then
        printf 'keep (not empty, contents are not proven ours): %s\n' "$s_path"
        find "$s_target" -mindepth 1 -maxdepth 1 -print 2>/dev/null | sed 's/^/  left: /'
        return 0
    fi
    printf 'removed: %s\n' "$s_path"
}

drop_dynamic() { # LABEL — 渲染产物没有固定哈希：用“现渲染 == 现场”证明归属
    read_state "$1"
    if [ "$s_kind" != none ]; then printf 'keep (existed before): %s\n' "$s_path"; return 0; fi
    if ! attempted "$1"; then printf 'keep (never attempted): %s\n' "$s_path"; return 0; fi
    if [ -L "$s_target" ]; then die "refusing to delete a symlink: $s_path"; fi
    if [ ! -e "$s_target" ]; then printf 'already absent: %s\n' "$s_path"; return 0; fi
    [ -f "$s_target" ] || die "not a regular file: $s_path; 保留并转人工"
    dd_row=$(awk -F'\t' -v p="$s_path" '$1 == "dynamic" && $4 == p { print; exit }' \
        "$bk/new-manifest") || die 'cannot read the dynamic row from the plan'
    [ -n "$dd_row" ] || die "the plan has no dynamic row for $s_path; 保留并转人工"
    dd_old_ifs=$IFS
    IFS=$(printf '\t')
    set -- $dd_row     # 12 个字段，值里没有空格
    IFS=$dd_old_ifs
    [ $# -eq 12 ] || die "the dynamic row for $s_path is not 12 fields"
    dd_mode=$2
    dd_render=$5
    dd_profile=$7
    dd_port=$8
    dd_agent=$9
    dd_ctl=${10}
    dd_tpl=${11}
    dd_log=${12}
    [ "$(stat -c '%a' -- "$s_target")" = "$dd_mode" ] ||
        die "mode of $s_path is not $dd_mode; 保留并转人工"
    PROXY_EGRESS_TEMPLATE=$root$dd_tpl PROXY_MANAGER_CONFIG=$root$dd_ctl \
    PROXY_EGRESS_PROFILE=$dd_profile PROXY_EGRESS_PORT=$dd_port \
    PROXY_EGRESS_AGENT=$dd_agent PROXY_EGRESS_LOG=$root$dd_log \
    sh "$root$dd_render" --check "$s_target" ||
        die "$s_path is not a fresh render from this run's plan; 保留并转人工"
    rm -f -- "$s_target" || die "cannot remove $s_path"
    printf 'removed (dynamic, render-checked): %s\n' "$s_path"
}

drop_managed_list() {
    read_state managed_list
    [ "$s_kind" = none ] ||
        die 'managed.list existed before this run: 不是首装，走整集恢复'
    if ! attempted managed_list; then
        printf 'keep (never attempted): %s\n' "$s_path"
        return 0
    fi
    if [ -L "$s_target" ]; then die "refusing to delete a symlink: $s_path"; fi
    if [ ! -e "$s_target" ]; then printf 'already absent: %s\n' "$s_path"; return 0; fi
    [ -f "$s_target" ] || die "not a regular file: $s_path; 保留并转人工"
    cmp -s "$bk/new-manifest" "$s_target" ||
        die "$s_path is not the list this run planned; 保留并转人工"
    rm -f -- "$s_target" || die "cannot remove $s_path"
    printf 'removed: %s\n' "$s_path"
}

# ---- 逐对象清理（顺序固定：文件先于目录，子目录先于父目录）-------------
drop_dynamic etc_config
drop_dir etc_dir
drop_file opt_xray
drop_file opt_render
drop_file opt_template
drop_file version
drop_dir opt_config
drop_dir opt_lib
drop_dir opt_dir
drop_managed_list

# ---- 日志目录与 error.log ------------------------------------------------
# 先处理 error.log，再决定目录：目录只用 rmdir，里面还有东西就说明不是空的。
read_state log_dir
log_file=$s_path/error.log
if awk -F'\t' -v p="$log_file" '$1 == "log" && $4 == p { found = 1 } END { exit found ? 0 : 1 }' \
    "$bk/new-manifest"; then
    if [ -L "$root$log_file" ]; then
        die "refusing to delete a symlink: $log_file"
    elif [ -f "$root$log_file" ]; then
        rm -f -- "$root$log_file" || die "cannot remove $log_file"
        printf 'removed (log this run created): %s\n' "$log_file"
    else
        printf 'already absent: %s\n' "$log_file"
    fi
elif [ -e "$root$log_file" ] || [ -L "$root$log_file" ]; then
    printf 'keep (the plan does not claim this log): %s\n' "$log_file"
else
    printf 'already absent: %s\n' "$log_file"
fi
drop_dir log_dir

# ---- unit 文件与 enable 状态 --------------------------------------------
read_state unit
[ "$s_kind" = none ] || die "the unit existed before this run: 不是首装，走整集恢复"
if attempted unit && { [ -e "$s_target" ] || [ -L "$s_target" ]; }; then
    # 先 disable：enable --now 可能已经建了 wants 链接，删文件前必须把它摘掉
    systemctl disable proxy-egress.service ||
        die 'systemctl disable failed; unit 还在，enable 链接可能残留'
    rm -f -- "$s_target" || die "cannot remove $s_path"
    printf 'removed: %s\n' "$s_path"
else
    printf 'nothing to remove for the unit: %s\n' "$s_path"
fi
# 单元文件已不在时 disable 会报错，残留的 .wants 链接单独清（只按名字删，不递归）
for w in "$root"/etc/systemd/system/*.wants/proxy-egress.service; do
    if [ -L "$w" ] || [ -e "$w" ]; then
        rm -f -- "$w" || die "cannot remove $w"
        printf 'removed enable link: %s\n' "$w"
    fi
done
systemctl daemon-reload || die 'daemon-reload failed'
[ "$(systemctl show -p LoadState --value proxy-egress.service 2>/dev/null)" = not-found ] ||
    die 'systemd still loads proxy-egress.service'
if find "$root/etc/systemd/system" -name 'proxy-egress.service' -print 2>/dev/null | grep -q .; then
    die 'an enable link for proxy-egress.service is still under /etc/systemd/system'
fi
unit_enabled=$(systemctl is-enabled proxy-egress.service 2>/dev/null) || :
case $unit_enabled in
    enabled|enabled-runtime) die "the unit is still enabled ($unit_enabled)" ;;
esac

# ---- 最终核验：安装前不存在的对象，回滚后都必须不存在 ------------------
for lbl in opt_dir opt_lib opt_config opt_xray opt_render opt_template version \
           etc_dir etc_config unit managed_list; do
    read_state "$lbl"
    if [ "$s_kind" = none ] && attempted "$lbl" &&
        { [ -e "$s_target" ] || [ -L "$s_target" ]; }; then
        die "still present after the rollback: $s_path"
    fi
done
# 事务备份是证据：不清、不动
read_state backup_root
printf 'keep (evidence): %s\n' "$s_path"
printf 'keep (evidence): %s\n' "$txn"

# status.sh 报未安装（退出 2）才算回滚完成；它在解包目录里执行
status_rc=0
sh status.sh || status_rc=$?
[ "$status_rc" -eq 2 ] || die "status.sh exited $status_rc, expected 2 (not installed)"
printf 'first-install rollback done: %s\n' "$bk"
```

**整集恢复（第 3、4 类）**：

顺序是固定的：**先只读盘点每个对象的真实状态 → 再在目标同一文件系统上准备副本并核验 → 最后按状态表逐对象受控替换**。现网对象只 `mv` 成 `P.rollback2.<ts>`（目标已存在就加序号，绝不覆盖旧回退副本），全程不做递归删除；任一步失败都停下并保留现场。

> **先盘点的原因**：替换可能中断在任意对象上，现场不是“全是新的”或“全是旧的”，而是每个对象各自处于 `present`/`absent` 之一，文件内容可能是旧版本、新版本，或既非新也非旧的中间态。只看退出码或只凭“应该装上了”去 `mv`，会把方向做反（把当前对象往回退副本里搬，而不是把旧件搬回原位），或在目标已存在时覆盖掉唯一的旧件。下面的状态表先判定，再动手。

```sh
set -eu
bk=/root/egress-upgrade-REPLACE_ME     # 改成备份段打印的那个目录；不要用重建的目录顶替
ts=$(date -u +%Y%m%dT%H%M%SZ)
die() { printf 'restore: %s; 已停止，现场保留\n' "$*" >&2; exit 1; }

[ -d "$bk/root" ] || die "backup directory $bk/root is missing"
[ -s "$bk/sums" ] || die "backup hash list is missing or empty"
for f in opt/proxy-egress/xray opt/proxy-egress/lib/render.sh \
         opt/proxy-egress/config/egress.template.json opt/proxy-egress/VERSION \
         etc/proxy-egress/config.json etc/systemd/system/proxy-egress.service; do
    [ -f "$bk/root/$f" ] || die "backup is incomplete: $f"
done

# 0) 本次事务已在上面“恢复前先定位本次事务”那段定位、复制并核验：$bk/new-manifest
#    与 $bk/new-sums 都已生成。这里不再重复定位，也不重新生成；缺任何一个，
#    下面的盘点会在第一道门禁上停下。

cmp_tree() { # BACKUP_DIR STAGE_DIR — 逐文件比对，不跟随、不递归哈希
    find "$1" -type f > "$bk/.cmp.list" || return 1
    while IFS= read -r f; do
        cmp -s -- "$f" "$2/${f#"$1"/}" || return 1
    done < "$bk/.cmp.list"
}
verify_stage() { # 按 $bk/sums 逐条核验准备副本（不是只跟备份互相比）
    while IFS= read -r vs_line; do
        vs_want=${vs_line%%  *}
        vs_path=${vs_line#*  }
        case $vs_path in
            /opt/proxy-egress/*)  vs_file=$stage_opt/${vs_path#/opt/proxy-egress/} ;;
            /etc/proxy-egress/*)  vs_file=$stage_etc/${vs_path#/etc/proxy-egress/} ;;
            /etc/systemd/system/proxy-egress.service) vs_file=$stage_unit ;;
            /var/lib/proxy-egress/managed.list)       vs_file=$stage_list ;;
            *) die "unexpected path in the hash list: $vs_path" ;;
        esac
        vs_have=$(sha256sum -- "$vs_file") || die "cannot hash $vs_file"
        [ "${vs_have%% *}" = "$vs_want" ] || die "staged copy differs from the recorded hash: $vs_path"
    done < "$bk/sums"
}

# 0b) 只读状态盘点：不 stop、不 mv、不写现场，只为每个对象打印一行状态表。
#    表列：object | present/absent/abnormal/extra | old/new/neither/extra | 备注。
#    旧哈希来自 $bk/sums。新哈希**只能**来自安装器在提交阶段开始写下的计划清单
#    "$bk/new-manifest"（第 0 步刚从本次事务目录复制并核验；file 行：
#    kind<TAB>mode<TAB>sha256<TAB>绝对路径）。
#    为什么不用现网 managed.list：清单是在所有受管文件提交之后才发布的；若提交
#    在发布前失败，现场清单仍是旧表（或根本不存在），它描述的不是这次安装。
#    new-manifest 在写任何受管文件之前就已落盘，失败也保留。只取 file 行：
#    dynamic 行（渲染产物）故意没有固定哈希，dir/log 行也没有。
#    new-sums 已在“恢复前先定位本次事务”那段由它实际生成（只取 file 行，路径是
#    绝对目标路径，可直接用于下面的比对）；这里只核对它非空。
#    new-manifest 缺失/为空、new-sums 为空，或某个对象在两张表里都查不到 →
#    判定不了，停止转人工，不替换任何对象。
#    清单文件本身不进状态表：拿它去比新哈希只会永远判成
#    neither（新表来自 new-manifest，不来自清单自己）。它的恢复只看
#    $bk/managed-list.state（present/absent），见第 4 步。
#    /etc/proxy-egress/config.json 同理：它由运行时按最新输入重新渲染，旧/新哈希
#    不可比（轮换密钥后必然不同）。表里按 `dynamic` 标注，只保留类型检查，不参与
#    新旧判定；它的字节随 /etc 副本整体恢复。
table=$bk/state-table.$(date -u +%Y%m%dT%H%M%SZ)
old_hash() { awk -v p="$1" '$2 == p { print $1; exit }' "$bk/sums"; }
new_sums=$bk/new-sums
[ -s "$bk/new-manifest" ] ||
    die "planned manifest $bk/new-manifest is missing or empty: 无法判定这次安装计划发布什么；停止转人工，不替换任何对象"
[ -s "$new_sums" ] ||
    die "new-sums is missing or empty: 回到“恢复前先定位本次事务”那段重新生成（缺了它，状态表判不出新旧）"
new_hash() { awk -v p="$1" '$2 == p { print $1; exit }' "$new_sums"; }
indeterminate=no

# 盘点覆盖整棵受管树，而不只是旧哈希表：旧清单里的对象 + 现网 /opt/proxy-egress、
# /etc/proxy-egress 下实际存在的每个非目录对象（含升级中新增的文件、多余文件、
# 以及 *.rollback* 副本）。清单外的对象一律标 extra 并停止。
# 清单文件 /var/lib/proxy-egress/managed.list 从两边都排除：它不在新表中
# （新表由 new-manifest 转换而来），恢复依据是 $bk/managed-list.state，不是新旧哈希。
{
    awk '$2 != "/var/lib/proxy-egress/managed.list" { print $2 }' "$bk/sums"
    if [ -d /opt/proxy-egress ]; then find /opt/proxy-egress ! -type d; fi
    if [ -d /etc/proxy-egress ]; then find /etc/proxy-egress ! -type d; fi
    printf '%s\n' /etc/systemd/system/proxy-egress.service
} | sort -u > "$table.list" || die "cannot list the managed objects"
{
    printf 'object\tstate\thash\tnote\n'
    while IFS= read -r p; do
        [ -n "$p" ] || continue
        if [ -L "$p" ]; then
            printf '%s\tabnormal\t-\tsymlink\n' "$p"; indeterminate=yes; continue
        elif [ ! -e "$p" ]; then
            printf '%s\tabsent\t-\t-\n' "$p"; continue
        elif [ ! -f "$p" ]; then
            printf '%s\tabnormal\t-\tnot a regular file\n' "$p"; indeterminate=yes; continue
        fi
        # The rendered config has no stable hash: the runtime rewrites it from
        # the latest inputs on every start. Type is checked above; the bytes are
        # restored with the /etc copy, never classified as old/new.
        if [ "$p" = /etc/proxy-egress/config.json ]; then
            printf '%s\tpresent\tdynamic\trendered at start; no old/new verdict\n' "$p"
            continue
        fi
        have=$(sha256sum -- "$p" 2>/dev/null | awk '{ print $1 }') || have=''
        if [ -z "$have" ]; then
            printf '%s\tabnormal\t-\tcannot hash\n' "$p"; indeterminate=yes; continue
        fi
        oh=$(old_hash "$p"); nh=$(new_hash "$p")
        if [ -n "$oh" ] && [ "$have" = "$oh" ]; then
            printf '%s\tpresent\told\t-\n' "$p"
        elif [ -n "$nh" ] && [ "$have" = "$nh" ]; then
            printf '%s\tpresent\tnew\t-\n' "$p"
        elif [ -z "$oh" ] && [ -z "$nh" ]; then
            printf '%s\textra\t-\tnot in old or new hash list\n' "$p"; indeterminate=yes
        else
            printf '%s\tpresent\tneither\tstop\n' "$p"; indeterminate=yes
        fi
    done < "$table.list"
} > "$table" || die "cannot build the state table"
cat "$table" >&2
[ "$indeterminate" = no ] ||
    die "an object is neither old nor new, or has an abnormal type (see $table); stop and judge by hand"

# 1) 停服务（此刻起本机出口不可用；替换还没开始，失败可以直接 start 回去）
systemctl stop proxy-egress.service || die 'systemctl stop failed; nothing replaced'

# 2) 在目标同一文件系统上准备副本，不碰现网
stage_opt=/opt/.proxy-egress.stage.$ts
stage_etc=/etc/.proxy-egress.stage.$ts
stage_unit=/etc/systemd/system/.proxy-egress.service.stage.$ts
stage_list=/var/lib/proxy-egress/.managed.list.stage.$ts
for p in "$stage_opt" "$stage_etc" "$stage_unit" "$stage_list"; do
    if [ -e "$p" ] || [ -L "$p" ]; then die "staging path already exists: $p"; fi
done
cp -a "$bk/root/opt/proxy-egress" "$stage_opt" || die 'cannot stage the /opt copy (disk full?)'
cp -a "$bk/root/etc/proxy-egress" "$stage_etc" || die 'cannot stage the /etc copy'
cp -a "$bk/root/etc/systemd/system/proxy-egress.service" "$stage_unit" || die 'cannot stage the unit'
if [ "$(cat "$bk/managed-list.state")" = present ]; then
    install -d -m 0700 /var/lib/proxy-egress || die 'cannot create /var/lib/proxy-egress'
    cp -a "$bk/root/var/lib/proxy-egress/managed.list" "$stage_list" || die 'cannot stage managed.list'
fi

# 3) 核验副本：先跟备份逐文件 cmp，再按 $bk/sums 的哈希逐条核（备份本身损坏也能拦住）
cmp_tree "$bk/root/opt/proxy-egress" "$stage_opt" || die 'staged /opt copy differs from the backup'
cmp_tree "$bk/root/etc/proxy-egress" "$stage_etc" || die 'staged /etc copy differs from the backup'
cmp -s "$bk/root/etc/systemd/system/proxy-egress.service" "$stage_unit" ||
    die 'staged unit differs from the backup'
verify_stage

# 4) 受控替换：逐对象进行。现网对象先 mv 成 P.rollback2.<ts>（目标已存在就加序号，
#    先确认目标不存在再 mv，绝不覆盖 .rollback.<ts>/旧回退副本），再把核验过的
#    旧副本放到 P；旧版本原本不存在的对象，恢复后也必须不存在。
aside() { # P — 把当前对象移到不冲突的回退名，绝不覆盖已有回退副本
    a_src=$1
    a_dst=$a_src.rollback2.$ts
    a_n=0
    while [ -e "$a_dst" ] || [ -L "$a_dst" ]; do
        a_n=$((a_n + 1))
        a_dst=$a_src.rollback2.$ts.$a_n
    done
    if [ -e "$a_dst" ] || [ -L "$a_dst" ]; then die "rollback2 target unexpectedly exists: $a_dst"; fi
    mv -- "$a_src" "$a_dst" || die "cannot move $a_src aside"
}
if [ -e /opt/proxy-egress ] || [ -L /opt/proxy-egress ]; then aside /opt/proxy-egress; fi
mv "$stage_opt" /opt/proxy-egress || die 'cannot move the staged /opt copy into place'
if [ -e /etc/proxy-egress ] || [ -L /etc/proxy-egress ]; then aside /etc/proxy-egress; fi
mv "$stage_etc" /etc/proxy-egress || die 'cannot move the staged /etc copy into place'
if [ -e /etc/systemd/system/proxy-egress.service ] ||
    [ -L /etc/systemd/system/proxy-egress.service ]; then
    aside /etc/systemd/system/proxy-egress.service
fi
mv "$stage_unit" /etc/systemd/system/proxy-egress.service || die 'cannot move the staged unit into place'
# 清单决定 uninstall.sh 能删什么：旧清单必须一起回去；旧版本没有清单时恢复后也必须不存在
if [ -e /var/lib/proxy-egress/managed.list ] || [ -L /var/lib/proxy-egress/managed.list ]; then
    aside /var/lib/proxy-egress/managed.list
fi
if [ "$(cat "$bk/managed-list.state")" = present ]; then
    mv "$stage_list" /var/lib/proxy-egress/managed.list || die 'cannot move managed.list into place'
fi

# 5) 动态目录只改回目录本身属性；内容（日志、事务备份）不属于回滚集
while read -r m u g p; do
    [ -d "$p" ] || continue
    chmod "$m" "$p" || die "chmod $p failed"
    chown "$u:$g" "$p" || die "chown $p failed"
done < "$bk/dirs"
systemctl daemon-reload || die 'daemon-reload failed'
systemctl show -p LoadState --value proxy-egress.service || die 'LoadState query failed'

# 6) enable 状态按备份原文恢复，并用原文精确核对
case $(cat "$bk/enable-state") in
    enabled)  systemctl enable proxy-egress.service || die 'systemctl enable failed' ;;
    disabled) systemctl disable proxy-egress.service || die 'systemctl disable failed' ;;
    *) die "升级前的 enable 状态无法用 enable/disable 还原：$(cat "$bk/enable-state")" ;;
esac

# 6b) 动态对象（启动前）：/etc/proxy-egress 已整棵换回备份副本，此刻它必须与
#     $bk/config.json 逐字节一致——证明换回的是备份时的现场。启动后它会被
#     ExecStartPre 重新渲染，旧字节从那一刻起不再适用（见 7b）。
cmp -s "$bk/config.json" /etc/proxy-egress/config.json ||
    die 'restored config.json differs from $bk/config.json; 不要启动'

systemctl start proxy-egress.service || die 'systemctl start failed; .rollback.<ts> 保留'

# 7b) 动态对象（启动后）：ExecStartPre 已按“当前”控制端输入重渲染。判据不是
#     旧哈希，而是“用同一组输入现渲染的结果 == 现场”。备份后轮换过中继密钥时，
#     现场必然是新内容，与备份时的字节不同——这不算回滚失败。下面四个输入取自
#     恢复后的 unit 的 Environment=（profile/端口/agent 按实际值改）。
PROXY_EGRESS_TEMPLATE=/opt/proxy-egress/config/egress.template.json \
PROXY_MANAGER_CONFIG=/etc/proxy-manager/config.json \
PROXY_EGRESS_PROFILE=REPLACE_WITH_PROFILE PROXY_EGRESS_PORT=20808 \
PROXY_EGRESS_AGENT=127.0.0.1:10808 \
PROXY_EGRESS_LOG=/var/log/proxy-egress/error.log \
sh /opt/proxy-egress/lib/render.sh --check /etc/proxy-egress/config.json ||
    die 'the restored config.json does not match a fresh render from the current controller inputs'

# 8) 逐项核验：任何一项不符就停下，不要继续"就地修"
[ "$(systemctl is-enabled proxy-egress.service 2>/dev/null)" = "$(cat "$bk/enable-state")" ] ||
    die 'enable state differs from the backup'
# 静态运行集（不含 config.json：它是动态对象，上面 7b 已单独判定）
sha256sum -c --strict --quiet "$bk/sums" || die 'a static file differs from the backup'
while read -r m u g p; do stat -c '%a %u %g %n' "$p"; done < "$bk/attrs" > "$bk/attrs.now" ||
    die 'cannot re-stat the restored files'
diff -u "$bk/attrs" "$bk/attrs.now" || die 'mode/uid/gid differs from the backup'
# status.sh 在解包目录执行；这里期望 0（active + 127.0.0.1:<port> 有监听 + profile 可读），
# 3/4/5 都说明没恢复好
sh status.sh || die 'status.sh did not report a healthy install'

# status.sh 的 0 不证明出口 IP / 上游认证 / 订阅链路，必须再做独立检查
rport=$(sed -n 's/.*"port"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' /etc/proxy-egress/config.json | head -n 1)
[ -n "$rport" ] || die 'cannot read the port for the independent checks'
listen_hits=$(ss -lnt 2>/dev/null | awk -v p=":$rport" 'NR > 1 && $4 ~ ("^127\\.0\\.0\\.1" p "$")' | wc -l) ||
    die 'independent ss check failed'
[ "$listen_hits" -ge 1 ] || die "no independent loopback listener on 127.0.0.1:$rport"
# 出口 IP 必须与操作者给出的预期值比较：只判“非空”会把坏出口当成功。
# expected_exit_ip 从控制端配置/中继信息抄来，不能留空、不能靠猜。
expected_exit_ip=REPLACE_WITH_EXPECTED_EXIT_IP
ip_echo_url=https://ip-echo.invalid/   # 换成控制端可达的 IP 回显地址（占位符）
[ -n "$expected_exit_ip" ] || die 'expected_exit_ip is empty'
got=$(curl --fail --silent --show-error --max-time 15 \
    --proxy "socks5h://127.0.0.1:$rport" "$ip_echo_url") ||
    die 'independent egress check through the restored proxy failed'
[ -n "$got" ] || die 'the restored proxy returned an empty egress IP'
printf 'exit IP: %s (expected %s)\n' "$got" "$expected_exit_ip"
[ "$got" = "$expected_exit_ip" ] ||
    die "exit IP $got != expected $expected_exit_ip"

# 订阅校验必须真实拉取：从控制端私有 sources 目录取每个 *.url，经恢复后的代理
# 走一遍订阅链路。URL 与 token 只以数据形式写进 0600 临时配置（--config 读取），
# 不进命令行参数、不进日志，也不开 set -x。
sources_dir=/path/to/control/sources     # 控制端私有 sources 目录，内含 *.url
set -- "$sources_dir"/*.url
[ -e "$1" ] || die "no source url files under $sources_dir"
for src in "$@"; do
    cfg=$(umask 077; mktemp) || die 'cannot create a private curl config'
    res=$(umask 077; mktemp) || die 'cannot create a private result file'
    chmod 0600 "$cfg" "$res" || die 'cannot tighten permissions on the private files'
    awk 'NF { printf "url = \"%s\"\n", $0; exit }' "$src" > "$cfg" ||
        { rm -f "$cfg" "$res"; die "cannot write the private curl config for $(basename "$src")"; }
    if ! curl --silent --max-time 30 --proxy "socks5h://127.0.0.1:$rport" \
        --config "$cfg" -o /dev/null -w '%{http_code} %{size_download}' > "$res"; then
        rm -f "$cfg" "$res"
        die "subscription fetch failed for $(basename "$src")"
    fi
    read -r code size < "$res"
    rm -f "$cfg" "$res"
    printf 'subscription %s: HTTP %s, %s bytes\n' "$(basename "$src")" "$code" "$size"
    [ "$code" = 200 ] || die "subscription $(basename "$src") returned HTTP $code"
    [ "${size:-0}" -gt 0 ] || die "subscription $(basename "$src") returned no bytes"
done
```

**反例**：出口 IP 与 `expected_exit_ip` 不符 → `die`；IP 回显能通但任一订阅源返回非 `200` 或 `size_download=0` → `die`。只判“出口 IP 非空”、只打一次 IP 回显而不碰真实订阅路径，都会把坏出口或坏订阅误报成“恢复成功”。

核验通过后，`P.rollback2.<ts>` 与升级期间的 `.rollback.<ts>` 都是“恢复前”的副本，确认无误再自行清理；核验不通过时两者都必须保留，那是退回现场的唯一凭据。`$bk` 与 `/var/lib/proxy-egress/backups/<本次>` 同样作为证据保留，不要先删。

### 部分替换状态：按对象状态表恢复（恢复本身也被中断时）

恢复过程本身中断时，对象可能分别处于三种阶段：**未移走**（原对象还在 `P`）、**已移走**（`P` 不存在，旧件在 `P.rollback2.<ts>`，新件在 `P.rollback.<ts>`）、**已换入**（旧件已在 `P`，新件在 `P.rollback2.<ts>`）。不要凭记忆 `mv`，也不要把 `.rollback.<ts>` 当作固定方向：把当前对象往回退副本里搬是反的；目标已存在时直接换回会覆盖掉唯一的旧件。严格按下面五步：

1. **只读盘点**：先把安装器在提交阶段开始写下的计划清单 `$bk/new-manifest`（事务备份目录里的 `new-manifest`）的 `file` 行转成 `$bk/new-sums`（`awk -F'\t' '$1 == "file" { print $3 "  " $4 }' "$bk/new-manifest"`；`dynamic` 行没有固定哈希，不参与）。**不要用现网 `managed.list`**：它是在所有受管文件提交之后才发布的，若提交在发布前失败，现场清单仍是旧表或根本不存在；`new-manifest` 缺失就停止转人工，不要凭记忆补。再对整棵 `/opt/proxy-egress`、`/etc/proxy-egress`（含目录内新增文件、多余文件与 `*.rollback*` 副本）逐对象列出 `present`/`absent`/`extra`、`.rollback.<ts>`/`.rollback2.<ts>` 里是否留有旧件、当前文件 sha+mode 等于新版本还是旧版本。`managed.list` 自己只看 `$bk/managed-list.state`，不进状态表。先跑上面 `0b)` 段生成 `$bk/state-table.*`（`$bk/new-manifest` 由第 `0)` 步从本次事务复制而来），这一步不移动任何东西。
2. **逐对象动作**（只动判定明确的对象）：`P` 存在 → `mv P P.rollback2.<ts>`（名字冲突就依次加 `.1`、`.2`，`mv` 前先确认目标不存在）；对应回退副本里有旧件 → `mv` 回 `P`；旧版本本来不存在 → 不创建 `P`。
3. **无法判定就停止**：任一对象哈希既非新也非旧、类型异常（符号链接、目录/文件错位），或落在两张哈希表之外（状态表的 `extra`：目录里升级新增的文件、多余文件、`*.rollback*` 副本），**立即停止**，不继续移动，把状态表原样输出，交人工判断。
4. **收尾核验**：静态运行集逐文件 sha+mode+uid/gid、`managed.list`、unit `LoadState`、`is-enabled` 原文、`status.sh`，以及**独立**的监听/出口/订阅检查（`ss` 直接看 `127.0.0.1:<port>`；出口 IP 与操作者给出的 `expected_exit_ip` 比较；再从控制端 `sources` 目录真实拉取一次订阅）。`status.sh` 的 `0` 只覆盖 active+回环监听+profile 可读，不能替代出口检查。
5. **恢复过程中再次失败**：恢复中又失败时，**不删任何东西**，保留 `$bk`、所有 `.rollback*` 与状态表，按表人工判断下一步。

`catch` 不到的中断（SIGKILL、断电）同样按第 3 类处理：没有退出码就没有补偿，只有 `$bk` 和事务备份目录能说明现场。

### 卸载

```sh
sh uninstall.sh                # 只删受管清单内、归属仍能证明的对象；保留日志与备份
sh uninstall.sh --purge-logs   # 额外删除受管清单记录的日志文件（安装前已存在且未接管的 error.log 不在清单里，不会被删）
sh uninstall.sh --force        # 仅用于内容已改动/被手改：逐项删除清单内对象，仍不递归删目录
```

`uninstall.sh` 以 `/var/lib/proxy-egress/managed.list` 为唯一所有权凭据。两种受管文件用两种方式证明归属：

- `file` 行（二进制、渲染器、模板、VERSION、unit）：逐文件比对 sha256 与模式后删除。清单缺失或 `file` 内容不匹配时**拒绝卸载**并列出原因。
- `dynamic` 行（`/etc/proxy-egress/config.json`）：这个文件每次启动都由 `ExecStartPre` 重新渲染，**不记固定 sha256**。卸载前（还没停服务时）用清单里记录的渲染器执行 `render.sh --check`，只有“模式与 owner 符合、且内容仍等于用记录的 profile/端口/agent/控制端配置现渲染一遍”才删除。密钥轮换后重启过的文件当然仍等于现渲染结果，所以**正常卸载不需要 `--force`**；被操作者手改过（或模式/owner 不符、成了符号链接）的文件**保留并报告**，同一行的其他对象（以及其它行）照常处理，退出码按“有对象未删”报 `4`。

`--force` 只覆盖“内容不匹配”，不覆盖“没有清单”，也不会跟随符号链接、不删未知文件、不递归删目录；对 `dynamic` 行它表示“即使证明不了是渲染产物也删”。

其余规则不变：目录只 `rmdir` 且必须为空，目录里仍有未知文件时会保留并逐个列出；`systemctl stop`/`disable`/`daemon-reload` 失败会明确报告并返回非零，不会报成功。

重装或升级时，上一版本运行留下的 `error.log` 相对于本次安装属于“既有文件”，默认同样不接管（不会进新清单，`--purge-logs` 不删它）。要让新清单继续管理这个日志，安装时显式给 `--manage-existing-log`。

备份目录 `/var/lib/proxy-egress/backups` **始终保留**（含旧渲染配置与旧密钥），由操作者自行决定何时清理；清单文件也保留，便于复核。卸载结束会逐条列出仍保留的路径。

## 7. 边界

- 本包只提供“控制端的出口”，不是设备侧代理；它不参与订阅评分、排名或设备发布。
- 安装成功只证明它列出的对象：二进制、渲染脚本、模板、版本文件、配置、unit、日志目录。`enable --now` 的退出码只证明 systemd 接受了启动请求，不证明中继实际接受密钥；那要在启动后看 `status.sh` 与出口 IP。
- 443 之外一律走 agent，这是设计取舍：中继只放 TCP/443。
- 单实例、无健康检查、无故障切换；unit 用 `Restart=always` 拉起渲染/启动失败。
- 包内不含任何真实地址、主机名或密钥；profile 名与上游参数一律由控制端配置解析。
