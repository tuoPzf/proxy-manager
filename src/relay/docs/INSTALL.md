# 中转服务器安装与验收

本包在一台甲方自有的**境外 VPS** 上提供中转落地：客户端把流量交给第一跳节点，第一跳再连到本机，本机经代理转发的目标只允许公网 TCP/443（本机自身的 DNS 解析等行为不受这条转发规则约束）。目标站看到的是这台 VPS 的出口 IP。

```
设备 → 第一跳节点 → 本机（proxy-relay）→ 目标站 TCP/443
```

服务端协议是 Shadowsocks-2022（`2022-blake3-aes-256-gcm`）、仅 TCP，不需要域名和证书。**UDP 不提供**，服务端也不会转发 UDP。

## 1. 前置条件

- Linux + systemd 的 VPS，root 权限；`x86_64` 或 `aarch64`。
- 一个**未被占用**的 TCP 端口（≥1024；服务以非 root 用户运行，不能绑特权端口）。安装器先用 `ss -lnt` 取 TCP 监听表并检查其退出码，再解析端口；该 TCP 端口已被其它进程监听时直接拒绝。端口等于 SSH 端口时也会拒绝，避免把操作者锁在门外。
- 32 字节预共享密钥（base64，44 个字符，以 `=` 结尾）。生成方式：

  ```sh
  head -c 32 /dev/urandom | base64 -w0; echo
  ```

  只保留一份，客户端配置里要用同一个值。密钥只能通过 `--password-file` 传入（文件或 stdin），不接受命令行明文。
- 系统里需要这些命令：`ip`（iproute2，带 JSON 输出）、`nft`（nftables）、`ss`、`systemctl`、coreutils、`awk`、`sed`。**`nft` 现在是硬要求**：安装器用 `nft -j list tables` 做结构化查询，用一次 `nft -f` 批次替换/恢复表；没有 nft 就无法判定现场、无法导出快照，也无法证明回滚。
- 出站方向能访问目标站的 TCP/443；入站方向只需放行上面那个端口。
- 不需要 `curl`/`jq`/Python，也不需要联网下载：Xray 二进制在包内，JSON 由包内的 awk 解析器读取。

## 2. 安装

解包后进入目录，按需带入参：

```sh
tar -xzf proxy-relay-1.2.1.tar.gz
cd proxy-relay-1.2.1

# 推荐：密钥放文件，避免出现在 shell 历史与进程参数里
install -d -m 0700 /root/example
install -m 0600 /dev/null /root/example/relay.key
head -c 32 /dev/urandom | base64 -w0 > /root/example/relay.key

sh install.sh --port 18443 --password-file /root/example/relay.key \
  --allow-cidr 203.0.113.0/24 --allow-cidr 2001:db8:1::/48
```

也可以从 stdin 读取密钥，密钥同样不出现在 `ps` 或 shell 历史里：

```sh
sh install.sh --port 18443 --password-file - < /root/example/relay.key
```

stdin 会被读到 EOF：末尾有没有换行都可以（`head -c 32 /dev/urandom | base64 -w0` 产出的无尾换行内容可直接管道进来），但内容里出现换行或非 base64 字符会拒绝，空输入也直接拒绝。随后仍按 44 个字符、解码 32 字节做校验。

| 参数 | 说明 |
| --- | --- |
| `--port N` | 监听端口，必填，1024–65535；必须未被监听且不是 SSH 端口。 |
| `--password-file FILE` | 读取文件第一行作为 PSK（去掉行尾换行），必填；`-` 表示从 stdin 读到 EOF，允许最后一行没有换行，空输入直接拒绝。 |
| `--allow-cidr CIDR` | 第一跳节点的出口网段，可重复；给 IPv4 或 IPv6 均可。每个八位组必须是 0–255，前缀长度按地址族校验（IPv4 ≤32、IPv6 ≤128），并拒绝前导零等歧义写法（如 `010.0.0.0/8`、`10.0.0.01/8`、`10.0.0.0/08`）以及一个以上 `::` 压缩（如 `2001::db8::1`）；不合法时以 `invalid --allow-cidr value` 拒绝，参数层通过后仍会用 `nft -c` 兜底。给了就只允许这些来源访问监听端口。 |
| `--dry-run` | 只跑阶段 A（预检）并打印将要写入的 unit 与配置（密钥打码），退出码 `0` 表示预检通过。不创建或修改 `/opt`、`/etc`、`/var` 及 nft 规则。 |

### 两次运行阶段

安装器分成两个阶段，**只有阶段 A 全部通过才会进入阶段 B**。

**阶段 A（预检）**：不创建或修改 `/opt`、`/etc`、`/var` 及 nft 规则；安装器自身的写入只发生在 `mktemp -d` 建出的私有临时目录（`0700`，名字不可预测，不用 `$$`；读取文件仍可能更新 atime）。它完成：参数解析、工具检查、`ss` 监听检查、SSH 端口识别、本机全局地址采集（每个地址族两次结构化查询并互相核对）、`nft -j list tables` 三态判定与快照导出、渲染配置并派生一份测试副本、用包内二进制 `xray run -test` 验证该副本、防火墙规则渲染与 `nft -c`、日志路径可行性判定。**不会创建 `/var/log/proxy-relay`，也不会写正式 `error.log`。**

`xray -test` 用的是**派生副本**：它与正式候选来自同一次渲染，只有 `log.error` 指向私有临时目录。安装器用文本归一化证明两份文件除该字段外逐字节一致，并且该字段各出现一次。因此这一步只证明「配置能通过这个二进制」，**不证明**服务账户能写日志或能绑定端口（后者由 `systemctl start` 后的验收来证明）。

**阶段 B（提交）**：第一个正式写操作（创建备份根）之前写入 `mutation=yes`。此后的顺序是备份根 → `proxy-relay` 组/用户 → `/opt`、`/etc` 下的文件（同目录独占临时文件 + `rename` 发布）→ 日志目录与 `error.log`（不存在则创建）→ 一次 `nft -f` 批次替换或移除表 → unit → `systemctl daemon-reload` 与装入校验 → 写 `/var/lib/proxy-relay/managed.list`。

**阶段 B 内任何可捕获的失败都会执行补偿，不会返回 `1`**（`SIGKILL`、掉电等不可捕获的终止不进入补偿，也没有退出码）：按清单逆序恢复被标记为「已尝试」的对象（`/var/lib/proxy-relay/backups` 若原本已存在，也在清单里，回滚时恢复并核验它原来的 `mode/uid/gid`），用 `cmp` 比较内容、用 `lstat` 比较类型与数字 `uid/gid/mode`；nft 现场用一次批次恢复，再用重放文本和去噪后的结构化导出两份独立表示分别比较；**回滚阶段会重新做一次 `nft -j list tables` 三态查询**，查不到就按退出码 `4` 报告，邻表快照只允许消费这次查询生成的扁平表清单（旧文件不会被复用）；最后 `daemon-reload`，并按「unit 原本是否存在」核对 `LoadState`：原本不存在应为 `not-found`，原本存在应为 `loaded`，读不到就是未知（`4`）。

以下几种情况会在阶段 A 直接拒绝（消息以 `not committed` 结尾，表示**本次没有提交任何 relay 变更**；它不承诺「整机未改动」）：

- `ss -lnt` 执行失败（退出码非 0）：不能把“查询失败”当成“端口空闲”。
- `ip -j -4|-6 addr show` 任一失败、stderr 非空（含 `Dump was interrupted`）、JSON 坏、字段非法，或 `scope global` 查询与全量查询（自行按 `scope` 过滤）结果不一致。
- IPv4/IPv6 两族都没有全局地址。
- `nft -j list tables` 查询失败或无法解析（`unknown`）；表存在但无法导出可重放文本或比较快照；无法导出邻表快照。
- 缺少 `nft`、`ip`、`ss` 等必需命令。
- 渲染出的两份配置除 `log.error` 之外还有差异，或该字段不是恰好出现一次。
- `xray run -test` 拒绝配置；`nft -c` 拒绝规则。
- `/var/log/proxy-relay` 是符号链接、存在但不是目录、不可写（只读文件系统）；`error.log` 是符号链接或不是普通文件。
- `systemctl is-active proxy-relay.service` 的退出码既不是 `0`（在运行）也不是 `3`（未运行）：查询失败按未知处理，不当作「未运行」继续安装。
- `/var/lib/proxy-relay` 或 `/var/lib/proxy-relay/backups` 是符号链接、存在但不是目录、不属于 root，或不可写：拒绝写穿或写到别人可控的位置。
- 将要发布为普通文件的目标（`/opt/proxy-relay/xray`、`/opt/proxy-relay/config.template.json`、`/opt/proxy-relay/VERSION`、`/opt/proxy-relay/status.sh`、`/etc/proxy-relay/config.json`、`/etc/proxy-relay/firewall.nft`、unit 文件）**已存在但不是普通文件**（符号链接、目录、设备、FIFO 等）：阶段 A 直接拒绝。否则 `mv` 会把候选文件搬进同名的目录，回滚只能恢复目录属性，残留文件却不影响“已恢复”的判定。提交阶段的 `publish` 在 `rename` 前会再确认一次；若目录类对象在回滚时仍留有本次 `.proxy-relay-publish.*` 临时文件，会逐条列入残留清单而不是隐藏。


**SSH 端口识别**：优先 `sshd -T`，其次 `/etc/ssh/sshd_config` 里显式的 `Port`。两者都拿不到时**不猜测 22**，而是把状态记为未知并在结果里说明：此时安装器只对 `ss` 实际看到的监听负责（端口若被 sshd 监听，仍会被 `ss` 检查拦下）。

**本机地址采集**：`ip` 的 `scope global` 查询与全量查询各做一次，分别捕获 stdout/stderr/退出码后由包内 awk 严格解析，两套结果必须一致；**两次查询一致报告的接口 global 地址**去重后按 `/32`、`/128` 写进黑洞列表。这条证明的边界必须说清：两套查询同时漏掉的地址（某些容器/隧道/策略路由环境下地址不出现在 `ip addr` 输出里）发现不了，NAT 之后的公网地址也不是本机接口地址、不在拒绝列表里；**部署方必须按实际网络自行验收**（见 §6.1）。iproute2 6.1 在 `scope global` 过滤多地址接口时会在 `addr_info` 里留下一个**完全空的对象**占位（实测于 tailscale 接口）；安装器只容忍这种「零字段空对象」，其余缺字段、字段类型不对、族不对、`scope` 不是 `global` 的记录一律拒绝。

**日志对象**：安装器只管理两个固定对象——日志目录本身和配置里显式的 `log.error` 文件；文件不存在时创建一个空的 `0640 proxy-relay:proxy-relay` 文件（失败时随事务回滚一并删除），已存在时只归一化属主/权限、不动内容。目录里其它既有文件**不读、不改、不删、不改名**。

退出码：

| 退出码 | 含义 |
| --- | --- |
| `0` | 安装并逐项核验成功；或 `--dry-run` 预检通过。 |
| `1` | 阶段 A 拒绝，**本次未提交**（消息含 `not committed`）。 |
| `2` | 参数用法错误。 |
| `3` | 阶段 B 失败后已补偿并逐项核验：清单内文件/目录、nft 现场、邻表快照均与安装前一致；本次新建且允许保留的残留（`proxy-relay` 用户/组、备份目录、本次 publish 临时文件等）会尝试在 stderr 逐条列出（stderr 不可写时无法显示；`result` 记录同样是 best-effort，见下条）。 |
| `4` | 状态未知：某项恢复失败或无法核验（例如回滚阶段 nft 查询报权限错误、恢复后的规则与快照不一致、邻表快照对不上、unit 的 `LoadState` 读不到或与预期不符）。重试前先人工检查。 |

一旦提交并通过核验，安装器在打印收尾信息前就已把结果固定为成功。脚本启动时忽略 `SIGPIPE`，收尾写入已关闭的管道只会得到一次失败的 `write`（被忽略），不会因信号终止进程；stdout 指向已满设备、stderr 不可写，也都不会把结果变成 `1`（`1` 专指阶段 A 拒绝、本次未提交）。**准确的说法是：提交并核验后，安装器会显式 `exit 0`；但以下情形仍可能拿不到 `0`——被不可捕获的信号杀死（如 `SIGKILL`）、掉电，或在 `trap` 解除后的收尾窗口内被信号杀死。** 阶段 A 被 `SIGTERM`/`SIGINT` 中断时由 trap 转为 `130`；阶段 B 被这两个信号中断时会进入补偿流程，按补偿结果返回 `3` 或 `4`（补偿本身无法完成时是 `4`），不是 `130`。被信号杀死或连接中断时调用方拿不到退出码，只能按“状态未知”处理：先查备份目录下的 `result` 文件与现场，再决定是否重试。

`result` 只是 **best-effort** 记录，不是提交凭证：备份目录可能尚未建立，备份目录或临时目录所在文件系统可能不可写，信号与掉电也可能让记录来不及落盘。每次进入提交阶段都会**尝试**在事务备份目录写 `result`（`state=installed|compensated|unknown`、`rc=`、`backup=`、`session=`、`date=`），并在临时目录再写一份；两处都可能失败。若备份目录写成功，安装器会尝试删除临时目录（删除本身也可能失败，会在 stderr 报告）；若备份目录写失败，安装器会保留临时目录并**尝试**擦除其中所有可能含密钥的文件，再在 `result` 末尾追加 `cleanup=ok` 或 `cleanup=failed`——后者表示擦除未完成，临时目录里可能仍有密钥材料，安装器不会声称已清除。**没有退出码、也没有可信 `result` 记录时，一律按“状态未知”处理**，先人工核查备份目录、`/etc/proxy-relay`、unit 与 nft 现场，再决定是否重试；**缺少 `result` 不等于未提交**，也不等于已回滚。

**安装器不会启动服务，也不会 `enable`。** 确认无误后显式执行：

```sh
systemctl enable --now proxy-relay
systemctl status proxy-relay --no-pager
```

配置里已经写死：入站 `0.0.0.0:<port>`、`network: tcp`；经代理转发的出站目标只允许 TCP/443；回环、RFC1918、CGNAT（100.64.0.0/10）、链路本地（含云元数据 169.254.169.254）、组播/保留段、文档网段一律被黑洞，**两次 `ip` 查询一致报告的接口 global 地址**也会写进拒绝列表。后者只覆盖 `ip` 报告的本机接口地址：共同遗漏的地址与 NAT 后的公网地址不在证明范围内，需要部署方按实际网络核对；`loglevel: warning`，访问日志关闭。本机自身的 DNS 解析不属于这条转发规则，未被 `ip` 拒绝列表显式覆盖。

## 3. 文件权限

| 路径 | 权限 | 说明 |
| --- | --- | --- |
| `/etc/proxy-relay/config.json` | `0640 root:proxy-relay` | 服务用户需要读权限；不是 `0600 root:root`。 |
| `/etc/proxy-relay/firewall.nft` | `0644 root:root` | 不含密钥；unit 启动前由 root 加载。 |
| `/var/log/proxy-relay/` | `0750 proxy-relay:proxy-relay` | 日志目录；安装器只管理这一个目录。 |
| `/var/log/proxy-relay/error.log` | `0640 proxy-relay:proxy-relay` | 不存在时由安装器创建一个空文件；已存在时只归一化属性，内容不动。 |
| `/opt/proxy-relay/xray` | `0755 root:root` | 包内二进制。 |
| `/opt/proxy-relay/config.template.json` | `0644 root:root` | 渲染模板；重装时按新版本覆盖。 |
| `/opt/proxy-relay/VERSION` | `0644 root:root` | 包版本，`status.sh` 读取；属于受管文件，失败回滚时按清单恢复（原本不存在则删除）。 |
| `/opt/proxy-relay/status.sh` | `0755 root:root` | 只读状态脚本。安装时随包发布到这里，运维**直接运行 `/opt/proxy-relay/status.sh`**，不需要回到解包目录；与 `VERSION` 一样属于受管文件，失败回滚时按清单恢复（原本不存在则删除，原本存在则逐字节恢复旧副本与 `mode/uid/gid`）。 |
| `/var/lib/proxy-relay/backups/` | `0700 root:root` | 安装事务备份，可能含旧配置与旧密钥。原本已存在时不删除，安装时收紧为 `0700`；若本次失败回滚，恢复到安装前的 `mode/uid/gid`。 |
| `/var/lib/proxy-relay/managed.list` | `0644 root:root` | 受管清单（`kind<TAB>mode<TAB>sha256<TAB>路径`）；安装成功时写出，重装时整份重写，卸载只删其中登记且核验通过的对象。 |
| `/var/lib/proxy-relay/accounts` | `0644 root:root` | 账号归属记录，每行 `type:name:state:install-id=HEX32[:uid=N]:gid=N`（`state` 为 `created`/`reused`/`deleted`）；安装成功时写出，卸载删掉账号后把对应行改写为 `deleted` 并保留 uid/gid。卸载只在 `created`、记录里的 `install-id` 与 `install-id` 文件一致、且当前 uid:gid 仍与记录一致时删账号，其余（`reused`、`deleted`、记录缺失、身份不符）一律保留并报告。 |
| `/var/lib/proxy-relay/install-id` | `0644 root:root` | 32 位十六进制的安装身份。第一次使用 `state` 目录时生成，重装、升级和卸载都保留；`accounts` 的记录行带上它，用来证明“这条归属是这份安装写的”。属于受管文件，失败回滚时按清单恢复（原本不存在则删除）。 |

重装或回滚时，安装器会记录并在失败时恢复**已存在**的 `/opt/proxy-relay`、`/etc/proxy-relay`、`/var/log/proxy-relay`、`/var/lib/proxy-relay/managed.list`、`/var/lib/proxy-relay/accounts`、`/var/lib/proxy-relay/install-id` 及已存在的 `error.log`、`/opt/proxy-relay/VERSION`、`/opt/proxy-relay/status.sh` 的 `mode/uid/gid`（本次新建的 `error.log`、清单、归属记录与 `install-id` 在回滚时删除）；任一项恢复或 `lstat` 核验失败，回滚按退出码 `4` 报告，不会声称完整回滚。目录里其它文件的属性不参与安装事务。

## 4. 防火墙

给了 `--allow-cidr` 时，安装器生成 `/etc/proxy-relay/firewall.nft`，并在 unit 里加一行 `ExecStartPre=+nft -f ...`：每次服务启动先原子替换独立表，再启动 Xray。安装时也会用**同一个批次文件**立即替换旧表，所以改完 `--allow-cidr` 重装即可生效，不必等到下一次服务启动。`--allow-cidr` 的取值先在参数层校验（八位组 0–255、前缀长度按族、无前导零），渲染出的规则再交给 `nft -c`；两层都通过才进入提交阶段。批次以 `add table inet proxy_relay` + `delete table inet proxy_relay` 开头，再给出表定义：一次 `nft -f` 内完成替换，不会出现「先删掉、再应用失败」的空窗。

没给 `--allow-cidr` 时，安装器会用一次性批次**删除**可能残留的 `table inet proxy_relay`（表本就不存在时该批次同样成功），并移除 `/etc/proxy-relay/firewall.nft`；主机侧不再限制来源（仍受云安全组、上游网络与主机上其它规则影响）——请自行用云安全组或宿主机防火墙限制。**不要把来源限制只做在云安全组**：安全组规则和主机规则是两套东西，这里给的是主机侧兜底。

规则形态（示例，端口 18443，来源 203.0.113.0/24）：

```nft
table inet proxy_relay {
  chain input {
    type filter hook input priority -10; policy accept;
    iifname "lo" accept
    ip saddr 203.0.113.0/24 tcp dport 18443 accept
    tcp dport 18443 drop
  }
}
```

查看与手工重放：

```sh
nft list table inet proxy_relay
nft -c -f /etc/proxy-relay/firewall.nft   # 只检查，不生效
```

判定与回滚都基于结构化查询：`nft -j list tables` 里精确匹配 `family=inet`、`name=proxy_relay`，不解析英文报错，也不读 `/proc`。表原本存在时，安装前会导出两份东西——可重放的 `nft list table` 文本（回滚时作为批次体）和去掉 handle/计数器的结构化导出（独立比较用）；回滚后用同一批次恢复，并把两份表示分别与旧快照比较，任何一处不一致就是退出码 `4`。表原本不存在时，删除后必须由结构化查询确认 `absent`，报权限错误或解析失败都算「未知」（`4`）。

安装器还会在安装前后各导出一次**除 `proxy_relay` 以外**的所有 nft 表（名字 + 内容），并逐字节比较：邻表在这期间不应发生变化，回滚若发现不一致按 `4` 处理。它只证明「这两次导出里邻表内容相同」，不能证明是哪一方造成了变化，也不证明整机 nft 状态未被其它进程改动。

安装结束会打印 `nftables table inet proxy_relay: present` 或 `absent`。来源网段应是**第一跳节点的出口 IP/网段**，不是本机、不是目标站。第一跳换 IP 后要改 `--allow-cidr` 重装（配置会被重新渲染，旧文件在 `/var/lib/proxy-relay/backups/`）。

## 5. 客户端（第一跳侧）配置要点

服务端不需要知道第一跳是谁；第一跳只需能连本机端口。客户端出站形如：

```json
{
  "tag": "relay",
  "protocol": "shadowsocks",
  "settings": {
    "servers": [{
      "address": "<VPS_IP>",
      "port": 18443,
      "method": "2022-blake3-aes-256-gcm",
      "password": "<同一份 base64 密钥>",
      "network": "tcp"
    }]
  }
}
```

在本机（第一跳）把这条出站挂到需要落地的链上即可。协议、端口、密钥三者必须与服务端一致；`network` 必须是 `tcp`，`method` 只支持 `2022-blake3-aes-256-gcm`。

## 6. 验收

### 6.1 本机侧

```sh
/opt/proxy-relay/status.sh         # 版本、unit、监听、配置权限、来源过滤、最近错误
ss -lntp 'sport = :18443'          # 应只有一个 0.0.0.0:18443 监听
ss -lunp 'sport = :18443'          # 应为空：不提供 UDP
journalctl -u proxy-relay -n 30 --no-pager
```

安装器已把 `status.sh` 发布到 `/opt/proxy-relay/status.sh`（`0755 root:root`），所以验收和日常查看都用这个固定路径，不需要回到解包目录；包内的 `status.sh` 只在还没安装时才有意义。`status.sh` 退出码：`0` 服务 active，`3` 已安装但未能确认运行中（未运行，或 `is-active` 查询失败/不可用；文本里会显示实际状态），`4` 未安装。它只读，不启停任何东西。

**地址拒绝列表要和实际网络对一遍（部署方动作）**：`--dry-run` 打印的 `own:` 条数，应等于这台机器上 `ip` 报告的接口 global 地址去重数：

```sh
sh install.sh --port 18443 --password-file <密钥文件> --dry-run | grep '  own:'
ip -o -4 addr show scope global | awk '{print $4}' | cut -d/ -f1
ip -o -6 addr show scope global | awk '{print $4}' | cut -d/ -f1
```

对不上（例如地址在容器网络命名空间、策略路由后不可见）说明有地址不在拒绝列表里，需要按实际网络另行处理；这条检查本身就是安装器证明不了的那部分。

### 6.2 出口 IP（必须做）

在**第一跳或任意能连到本机的机器**上用包内/同版本 Xray 起一个本地 SOCKS 入口，出站指向上面的 relay，然后看出口 IP：

```json
{
  "inbounds": [{"listen": "127.0.0.1", "port": 1080, "protocol": "socks",
                "settings": {"udp": false}}],
  "outbounds": [{
    "protocol": "shadowsocks",
    "settings": {"servers": [{"address": "<VPS_IP>", "port": 18443,
      "method": "2022-blake3-aes-256-gcm", "password": "<PSK>", "network": "tcp"}]}
  }]
}
```

```sh
xray run -c client.json &
curl --socks5-hostname 127.0.0.1:1080 https://api.ipify.org; echo
```

返回的必须是**这台 VPS 的公网 IP**。只看 204/401 不算验收。

### 6.3 策略是否符合预期

```sh
# 私网目标应失败（被黑洞），而不是超时后成功
curl --socks5-hostname 127.0.0.1:1080 -m 8 http://10.0.0.1/ ; echo "rc=$?"

# 非 443 的公网 TCP 应失败
curl --socks5-hostname 127.0.0.1:1080 -m 8 http://example.com:80/ ; echo "rc=$?"

# 443 正常
curl --socks5-hostname 127.0.0.1:1080 -m 15 -I https://example.com/
```

前两条失败、第三条成功即为符合设计。若第一条成功，说明路由规则未生效，停止使用并检查 `xray run -test` 与 unit 实际加载的配置。

### 6.4 来源过滤（给了 `--allow-cidr` 时）

从**不在允许列表**的机器上 `nc -vz <VPS_IP> 18443` 应超时或被拒绝；从第一跳机器上应可连。安装时已替换表；之后改规则要重装或 `systemctl restart proxy-relay`（`ExecStartPre` 只在服务启动时执行）。

## 7. 升级

```sh
systemctl stop proxy-relay
tar -xzf proxy-relay-<新版本>.tar.gz
cd proxy-relay-<新版本>
sh install.sh --port <原端口> --password-file <原密钥文件> [原 --allow-cidr ...]
sh tests/run_relay_tests.sh        # 可选：离线自检（含故障注入；非 root 或没有 mount namespace 时跳过故障注入部分）
systemctl start proxy-relay
/opt/proxy-relay/status.sh
```

**升级必须重新提供端口与密钥**：安装器不把端口或密钥另存为独立状态文件，它们只出现在渲染后的 `/etc/proxy-relay/config.json` 以及含旧配置的备份里，所以升级时无法从安装器状态中读回。`--allow-cidr` 不给就等于取消了来源限制，安装器会删除旧表和旧规则文件。`/opt/proxy-relay` 与 `/etc/proxy-relay` 是固定路径，旧版本文件会被覆盖；安装器只写这一个 unit 路径，不会另建第二份，但其它路径上已有的同名 unit 不在它的管理范围。覆盖前的文件副本在 `/var/lib/proxy-relay/backups/`；失败时安装器按退出码 `3`/`4` 报告补偿结果。重装/升级会整份重写 `/var/lib/proxy-relay/managed.list`，卸载只认最近一次成功安装登记的对象；`/var/lib/proxy-relay/accounts` 也整份重写，但只有记录里的 `install-id` 与 `install-id` 文件相同、且当前 uid:gid 仍与记录一致时，`created` 归属才会沿用（不会被重装降级成 `reused`）；身份对不上的一律按 `reused` 重记。

## 8. 卸载

安装成功时会在 `/var/lib/proxy-relay/managed.list` 留下受管清单，每行是 `kind<TAB>mode<TAB>sha256<TAB>绝对路径`，登记本次安装写入的 xray、config.template.json、VERSION、status.sh、config.json、unit、firewall.nft（给了 `--allow-cidr` 时）以及本次新建的 error.log。卸载只按这份清单逐项核对类型、权限和 sha256 后删除；核对不上、或清单里根本没有的文件和目录一律保留，并在输出里逐个列出。整个脚本没有递归删除，目录只在空的时候才 `rmdir`。

```sh
sh uninstall.sh                 # 删清单里的程序、配置、unit、nft 表；日志、用户、备份保留
sh uninstall.sh --purge-logs    # 另外删清单里登记的日志文件；目录空了才 rmdir；再删由本包创建的用户和组
```

停服是门禁而不是走过场：`systemctl stop` 失败时会独立执行 `systemctl show -p ActiveState -p SubState`，只有 `ActiveState` 为 `inactive` 或 `failed`、且 `SubState` 不属于 `start*`/`stop*`/`reload*`/`auto-restart` 才继续。`ActiveState` 仍是 `active`/`activating`/`deactivating`，`SubState` 仍停在 `start*`/`stop*`/`reload*`/`auto-restart`（例如 `failed` + `auto-restart`），以及查询本身失败（无法判断状态），都中止且不删任何文件。这里不用 `is-active --quiet`：inactive、activating、deactivating 和查询失败在它那里都可能是同一个非 0 退出码，区分不了“已停”和“停到一半”。`disable` 失败、以及第一次删除之前那次 `daemon-reload` 失败同样中止。找不到 `managed.list`（早期安装，或安装没走完）时，卸载不删任何东西，只报错退出。

**用户与组只在由本包创建、且现场仍能对上时删除。** 安装成功时会在 `/var/lib/proxy-relay/accounts` 留下归属记录，每行是 `type:name:state:install-id=HEX32[:uid=N]:gid=N`，同时把 32 位安装身份写进 `/var/lib/proxy-relay/install-id`（第一次使用该 state 目录时生成，之后重装、升级、卸载都保留）。安装时按三种情形判定：

1. **没有记录**：按 `getent` 的结果记 `created`（本次调用 `groupadd`/`useradd` 建的）或 `reused`（同名账号本次之前就在），并写下它当时的 uid/gid 与本次安装的 `install-id`。
2. **有记录，且 `getent` 得到的 uid/gid 与记录一致、`install-id` 也与 `install-id` 文件一致**：沿用记录里的 `created`/`reused`。所以重装不会把自己建的账号降级成 `reused`，也不会把别人的账号升级成 `created`。
3. **有记录，但 uid/gid 与记录不一致（典型是账号被删后又被外部重建）、`install-id` 不是这份安装的、或记录已是 `deleted`**：一律记 `reused`，并在 stderr 写明“疑似外部重建”，同时打印记录里的旧 uid/gid 与 `install-id`。旧记录的 `created` 归属绝不转移给新账号。

`--purge-logs` 时，只有同时满足“记录为 `created`、记录里的 `install-id` 等于 `install-id` 文件、当前 uid:gid 仍等于记录 uid:gid”的账号才会被 `userdel`/`groupdel`；其余全部保留并说明原因（`reused`、`deleted`、无记录、身份不符各不相同）。**删除成功后，脚本会把对应记录改写为 `deleted` 并保留 uid/gid 供审计**，这样下一次安装不会把旧的 `created` 认领交给届时占用该名字的账号，下一次卸载也不会再按 `created` 动手。`userdel` 顺带删除同名私有组（`USERGROUPS_ENAB`）时，脚本按删除前抓到的 gid 核对，同样记 `deleted`。记录缺失、`install-id` 缺失或被改坏时，按“无归属证明”处理：用户和组都保留并报告，不按名字猜。不带 `--purge-logs` 时账号一律不动，只在输出里提示保留原因。

日志的删除同样以清单为准：`managed.list` 里登记的是日志文件的权限与 sha256，`--purge-logs` 也只删摘要仍与登记一致的那一份 `error.log`。日志被写过（内容摘要变化）时，即使给了 `--purge-logs`，该文件也会保留并在 stderr 列出，日志目录因非空而不会被 `rmdir`；目录里其它程序的日志从来不在清单里，同样保留。

退出码：`0` 清单里的对象都处理完（可能留有未受管文件）；`1` 中止，未执行删除；`2` 用法错误；`3` 有登记对象因被改动、删不掉或不在受管根目录而保留，nft 表、最后一次 `daemon-reload`、用户/组删除失败也计入这一类，具体条目都在 stderr 上。

**手工清理残留**（`/var/lib/proxy-relay` 默认保留，里面是事务备份和清单，可能含旧密钥）：

1. `systemctl stop proxy-relay; systemctl disable proxy-relay`
2. `rm -f /etc/systemd/system/proxy-relay.service && systemctl daemon-reload`
3. `nft list table inet proxy_relay` 能看到就先 `nft delete table inet proxy_relay`
4. 确认没有别的程序在用之后，删 `/opt/proxy-relay`、`/etc/proxy-relay`（含密钥）、`/var/log/proxy-relay`
5. `/var/lib/proxy-relay` 按敏感数据处理，确认不再需要再删
6. 需要时 `userdel proxy-relay; groupdel proxy-relay`

最常见的未受管项是日志目录里别的程序写的日志、`/opt/proxy-relay` 下自己放的文件、以及手工加的 drop-in；它们都会保留并列出，不会因为卸载消失。

卸载不删云安全组规则，也不回滚你在第一跳上做的客户端配置。

## 9. 边界与注意

- 安装成功的输出只证明**它列出的对象**：二进制、模板、配置、unit、防火墙文件、日志目录、nft 表。`daemon-reload` 成功只证明 systemd 重新读取了 unit，不证明其它 unit 未变；邻表比较只覆盖 nft 表，不覆盖整机状态。
- 预检不证明服务用户能绑定端口或写日志；这两点只能通过启动后验收。
- 单台中转是共用它的链路的共同故障点；本包不做多实例、故障切换或健康检查。
- 只承载 TCP/443。HTTP/80、其他端口、UDP/QUIC、DNS over UDP 都不通；需要这些的流量不要挂到本中转。
- 访问日志已关闭；`loglevel: warning` 的错误日志在拨号失败时可能包含目标地址，日志在 `/var/log/proxy-relay/error.log`，默认保留到显式 `--purge-logs`。
- 本包不做用户管理：一个端口一份密钥，所有使用方共享同一出口。要区分使用方就多开实例/端口并分别指定 `--allow-cidr`。
- 机房 IP 是否被目标站接受取决于对方风控与账号资格，不在本包保证范围内。
- 密钥只通过 `--password-file`（文件或 stdin）传入；命令行明文参数已被移除。
- 备份目录在重装时含旧配置（包括旧密钥），权限 `0700 root:root`，按敏感数据处理；首次安装的事务备份通常不含配置文件，渲染后的密钥仍在 `/etc/proxy-relay/config.json`。
