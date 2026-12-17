# Android 安装与验收（v1.1）

## 0. 六包 + 一个订阅 URL

整套交付是三个设备包（Linux、Android、Windows）、一个控制端包、一个中转（relay）包和一个订阅出口（egress）包。业务输入只有控制端安装时的订阅 URL 与 `--device` 清单；本包不含订阅地址，也不出网拉订阅。控制端采样后把快照通过 `ssh`/`scp` 发布到手机收件箱，本包只负责领取、校验、生成运行代并切换 Xray。手机需要能通过 SSH 登录，并已安装本包。relay 独立安装在中转 VPS 上，egress 安装在控制端本机为订阅拉取提供回环 SOCKS5，两者都不参与设备发布。

## 1. 准备配置

从 `config/android.conf.example` 复制为 root 所有、0600 的
`PREFIX/config/android.conf`。所有路径必须绝对，`PREFIX`、`STATE_DIR`、`INBOX_DIR`、
`LOG_DIR` 必须位于 `PHONE_ROOT` 下。`BUSYBOX_BIN` 必须指向可执行的 BusyBox；`SYSTEM_BIN`
是 `/system/bin`；`XRAY_BIN`、`JQ_BIN` 由包发布或由操作者提供。

示例不带任何设备专属假设：`EXEMPT_UIDS` 默认只有系统 uid 段 `0-9999`，应用 uid 因设备而异，
需在目标机上用 `pm list packages -U`（或 `adb shell pm list packages -U`）查出后自行追加；
`SSHD_BIN`/`SSHD_CONFIG`/`SSHD_LIB` 是保留键：仅为让已有配置继续通过严格解析而保留，当前版本
不监督、不启动、不停止也不向 sshd 发信号，路径存在与否都不影响运行（示例给的是中性占位路径）。

## 2. 安装

```sh
sh bin/install.sh --device PHONE_ID                 # 使用包内 config/android.conf.example
sh bin/install.sh --config /path/android.conf --device PHONE_ID
```

省略 `--config` 时，安装器把包内示例作为默认值渲染到 `PREFIX/config/android.conf`（0600）；显式 `--config` 仍然优先。

可用参数：

- `--with-binaries`（默认）/ `--without-binaries`：是否发布 `vendor/android/arm64`；
- `--replace-binaries`：允许覆盖与包内字节不同的已有 Xray/jq/geo；
- `--adopt-base`：已有 base 配置时备份并登记为 adopted；
- `--no-base`：不生成 base 配置（首次仍建议默认生成）；
- `--prefix DIR`：必须与配置中的 `PREFIX` 一致；
- `--gray`：灰阶安装（需同时给 `--prefix DIR`）。只把包、状态身份、base 配置和
  `installed.manifest` 落到指定目录，并跑一次 `xray run -test`；**不写 service.d 钩子、
  不碰防火墙、不启动任何进程**。灰阶下发布的是按该目录重定路径的配置副本，
  所以 `PREFIX/bin/uninstall.sh` 清理的正是这棵树。`SERVICE_D_DIR`/`HOOK_NAME`
  与防火墙基线在灰阶下不生效。
  灰阶目录必须与线上安装完全隔离：在写任何文件之前，安装器就拒绝与配置的
  `PREFIX`/`STATE_DIR`/`INBOX_DIR`/`LOG_DIR`（以及 `PREFIX/bin`、已安装的包根）
  相等、位于其内部或位于其上级的 `--prefix`，拒绝已存在但没有 `state/gray` 标记的目录，
  并拒绝与 `--no-base` 同时使用。

安装步骤：

1. 校验包 `MANIFEST.sha256`，拒绝清单外文件；
2. 校验配置 key 集与 schema 一致；
3. 锁能力证明（在任何写入之前）：在 `STATE_DIR`（已存在时）或其最近的存在上级目录上证明 `flock` 能真正互斥；不成立就以 **76** 退出，此时包树、状态目录与 payload 都还未创建；
4. 预检（唯一的写入是创建状态目录与一个私有探针目录）：设备 id、payload 目标、二进制目标、base、service.d 钩子、`sync` 能力；探针只写在 `state/.tmp-sync.*`（灰阶写在调用方 `TMPDIR`），结束后删除，绝不写 `PHONE_ROOT` 本身；
5. 预检证明的 `sync` 结论写 `state/sync-mode`；随后在 `state/apply.lock` 的 kernel flock 下写 `install-id`、`params`；
6. 逐文件发布并记录 `sha mode path install_id owner_class dev:ino`；
7. 无 base 时用 `core/base-config.jq` 生成，先 `xray run -test` 通过再发布；
8. 记录防火墙基线 `state/firewall-baseline.json`（见 §4）；
9. 渲染 service.d 钩子；不启动任何进程。

安装成功后 `state/installed.manifest` 是卸载的唯一依据。

## 3. 首次验收

```sh
sh PREFIX/bin/install.sh --config PREFIX/config/android.conf --device PHONE_ID
# 控制端把 snapshot.json devices.json rules.json run.json + bundle.json 发布到
# PREFIX/inbox/bundle-<snapshot>-<attempt>/，bundle.json 最后落盘
sh PREFIX/bin/apply.sh --published
sh PREFIX/bin/status.sh
```

期望：

- `state/generations/<gen>/config.json` 为 0400 root；
- `state/xray.stat` 的 pid/starttime/config 与 `state/active` 一致；
- `cat /proc/<pid>/cmdline` 恰好是 `<xray> run -config <gen>/config.json`；
- 健康端口是本进程的 LISTEN socket（`/proc/<pid>/net/tcp{,6}` + fd）；
- `status.sh` 的 `xray=running`、`applied_result=applied|applied-degraded`。

## 4. 守护

service.d 钩子（`@SYSTEM_BIN@/sh @PREFIX@/platform/android/guard.sh --supervise`）在
开机 late_start 执行。Android 没有 apply timer，所以 guard 每个 tick 先看一眼 inbox：
有已提交 bundle（`bundle-*/bundle.json`）且场景干净（无 `pending.json`、`claim.json`、
`freeze`）时，用 `bin/apply.sh --published` 跑一次正常事务（领取、测量、生成、切换、
重启、提交回执）；锁被现有事务占用（75/76）就跳过本 tick，失败只写一条
`state/attention`（`inbox-apply-failed`），不循环重试。随后同一 tick 再做一次健康观察，
观察之后，仍在同一把事务锁内调用 `platform_guard` 检查透明代理面：
`firewall.sh status` 不是 `FW ok` 时执行 `firewall.sh ensure` 修复，修复失败只追加
`state/attention`（`firewall-drift-unrepaired`），不影响本 tick 的健康结论。

观察失败时，同一 tick 再调一次 `core/apply-v11.sh --guard-repair`（同样持事务锁）：
先对 active 代跑 `platform_verify`，通过就结束；不通过才用 `platform_restart` 重启
**同一代**并再次验证。它不改 `active`/`applied`、不写回执、不领取任务；没有 active 代、
freeze、pending/claim 场景或锁忙/锁不可用时都不自愈。重启前还要求场景一致：
`applied.json` 必须存在且可读、其 `gen` 必须等于 `active`、该代的 `meta.json` 必须仍与
`config.json` 字节对应；任一不符只写 `state/attention`
（`guard-repair:applied-missing` / `applied-mismatch` / `generation-unverified`），不重启。
修复成功记 `state/guard-repair.log`，仍失败写 `state/attention`
（`guard-repair:verify-failed` 等）并以非零退出。重启前的进程身份（pid+starttime+argv）
由 `platform_restart` 校验。

透明代理面的接管有基线门禁，`platform_restart` 与 `platform_guard` 两条会跑 `ensure` 的
路径（以及 `--guard-repair` 重启走的那条）都要先过同一道门禁：安装时把
`iptables`/`ip rule`/`ip route`/sysctl/豁免集合导出为
`state/firewall-baseline.json`（任一工具读取失败即安装失败，绝不把"读不到"记成"没有"）。
没有 `state/firewall-plane`（本包尚未拥有规则面）时，先跑
`firewall-baseline.sh --check`，与基线不一致就拒绝 `ensure` 并写 `state/attention`
（`firewall-baseline-drift`），无基线时同样拒绝（`firewall-baseline-missing`，没有配置豁免项），
读取失败写 `firewall-probe-failed`。有 `pending.json`/`claim.json` 打开时不改规则，只写
`firewall-transaction-open`——每个打开的场景对象都必须属于该次事务（引擎导出的
`V11_TXN_ATTEMPT`），只有其中一个不属于也一样拒绝。接管后规则归本包：`apply` 完成时
把当时的规则面记进 `state/firewall-plane-baseline.json`，并在 `state/firewall-plane`
写入该抓取的摘要；此后每次 `ensure` 前都重新校验标记：`schema` 必须是 2，
`baseline_sha256`/`plane_sha256`/`chains_sha256` 三个摘要必须齐全，参考抓取与基线文件的
现算摘要必须与记录一致，托管链摘要还必须用参考抓取重算后一致（防止抓取被就地改写后只改
`plane_sha256`）。`platform_guard` 现采现比，只判本包自有的对象（`firewall-baseline.sh
--check-owned`）：5 条链（v4 nat 的 `PH_BG_NAT`、v4/v6 mangle 的
`PH_BG_OUT`/`PH_BG_PRE`，按有序内容、存在性与重复数量）、5 条入口跳转（必须在对应链第 1
条且只有一条）、`plane.priority` 之前的所有 `ip rule`（按完整文本、顺序与数量比较：
优先级更小的规则可能在我们的查表前终止路由）、`plane.priority` 上唯一一条规则（文本必须
精确等于 `from all fwmark <mark> lookup <table>`，且 `fwmark`/`lookup` 相符）、专用表的
完整路由集合（必须保留终止性 `local default dev lo`，且不得有 `throw`）、两个 sysctl、
豁免集合与 IPv6 状态。比较前两边都要先过这些不变量：基线自身不满足就返回 2（坏基线不能
放行），实时不满足就是 `firewall-owned-drift`。任一项变化都写
`state/attention`（`firewall-owned-drift`）且不执行 `ensure`；采集不可读或无法判定写
`firewall-probe-failed` 并拒绝。其它链、优先级更高的 `ip rule`、其它表（netd/厂商规则）
的变化不再阻塞切换，只在 `firewall.log` 留一行诊断；接管前的 `--check` 仍比较整份规则面。
这些判据只保证抓包平面自身的路由/打标/捕获不变量成立，不声称整机防火墙语义不变：自有链
`RETURN` 后的同 hook 规则、其它表或其它 hook 仍可能影响流量。标记不合法、
参考抓取被改动、托管链摘要不符、抓取失败分别记 `firewall-plane-unverified`、
`firewall-plane-reference-changed`、`firewall-plane-chains-mismatch`、
`firewall-probe-failed`。

### 4.1 每个 tick 的开销

一个 tick 只抓一次规则面快照。`--check-owned` 判完自己那份对象后，把这次抓取的字节用
`--capture-out` 落到 `TMPDIR` 下的临时文件，供非门禁的 `--check-managed` 用 `--live`
直接读取并分类，不再把厂商链、`ip rule`、路由表和 sysctl 重读一遍（此前每 tick 两次
assemble，是手机整夜发热的可优化项）。门禁判据没有变：`--check-owned` 仍然每个 tick
现采现比，自有对象漂移仍立即写 `state/attention`（`firewall-owned-drift`）并拒绝
`ensure`；`firewall.sh status` 不是 `FW ok` 时仍立即 `ensure` 修复。

进程数与体积无关，按表读取：`firewall-baseline.sh` 的每次 capture 从"每链一次
`iptables -S <chain>`"（v4 mangle/nat + v6 mangle 共 20+7+20 条链）改为"每表一次
`iptables -S -t <table>`"，在同一个 jq 进程里切分链、跟随 `-j/-g` 闭包。抓取对象仍是
旧版逐链输出的逐字节结果（同样的链头、`rc`、`present/absent`、`count`、有序 `lines`），
`schema` 保持 1，旧基线可直接与新采集比较，不需要迁移标记。`firewall.sh status` 的
`check_family` 同样改为每表一次 dump，在单个 awk 进程里按链、按字段判定全部期望规则
（含地址/mark 的规范化）；缺规则、改字段、缺链、dump 失败仍然一律 `FW drift`，不做
"无需修复"的猜测。

判定结果按"表 dump 的 sha256 + 期望集合签名"缓存在
`state/firewall-check-<family>-<table>.cache`（0600，原子替换，TTL 30 秒）。记录带判定
逻辑版本（`FW_CHECK_VERSION`）和覆盖整条记录的 sha256 校验行；版本不符、记录被截断/
多出字段/改动判定或校验、签名不符或过期都按未命中处理并立即重算，只有完整且版本一致
的记录才会被复用。缓存写入失败只退化为每次重算，不影响判据。测试夹具里一个健康 tick 的
`iptables` 调用从 status 的 43 次 + capture 的 17 次降到 3 + 3 次（再加 `_pdm_absent` 的
3 次冷启动探测，共 9 次）。

`firewall.sh status` 的判定边界要说准：它只回答"本包列出的每条期望规则是否存在于对应
链，且字段匹配"（缺规则、改字段、缺链即 drift），并不是对整张表逐条执行 `iptables -C`
的全面等价检查——它不校验规则顺序，不发现额外规则，也不统计重复。顺序、额外规则和重复
数量由 `platform_guard` 的 owned capture（`firewall-baseline.sh --check-owned`）与
`state/firewall-plane-baseline.json` 的 diff 负责（见 §4）。IPv6 的记录状态同样按三态
处理：`on` 才检查 v6，`off` 跳过；记录缺失时只有明确读到 v6 链不存在才跳过，dump
失败/为空/不可解析或记录损坏都记 `v6-unknown` drift，交给 `ensure` 修复并重新记录。

`--check-managed` 的结论只是 `firewall.log` 里的一行诊断（不参与门禁），因此默认降频为
每 `GUARD_MANAGED_EVERY` 个 tick 一次（默认 10 个 tick，`GUARD_TICK=30` 时约 5 分钟；
`1` = 每个 tick，恢复旧行为）。计数保存在 `state/guard-managed-sample`，因为每个 tick
都是新进程；`ensure` 修复成功后计数清零，下一个 tick 立即采样。非采样 tick 只在每个
采样间隔的**第一个** tick 往 `firewall.log` 追加一行
`drift: not sampled this tick`（每 tick 都写会让日志按 tick 节奏增长），不写
`state/attention`：这是正常的降频状态，不是需要人工处理的事件。

健康探测同样分频。本机存活证明（pid、starttime、`/proc/<pid>/cmdline`、监听端口在
该 pid 网络命名空间里的 socket inode）每个 tick 都跑，不降频；外站 204 探测由
`HEALTH_EXTERNAL_EVERY` 控制（默认 300 秒，`0` = 每个 tick）。失败后按
60 → 120 → 300 秒退避（300 秒封顶），成功、active 代变更或重启（`platform_restart`
/ `platform_stop` 会删掉记录）立即重置并在下一个 tick 重探。记录在
`state/health-external`（`gen`/`next`/`delay`/`last`），只有 guard tick
（`V11_HEALTH_SAMPLE=1`，仅在 `--guard` 那一层导出）会用它：正常事务
（apply/回滚/dedupe）仍然每次现探，因为那里的结论决定 `applied` 还是
`applied-degraded`。`platform_healthy`（`status.sh` 一类的只读观察）保持现探、不写状态。

健康探测本体由共享 `core/check-pools.sh` 执行：每个成员通过一次性隔离 Xray 的独立
回环 SOCKS inbound 探测，不经过生产 balancer；relay 成员按 `dialerProxy` 把 hop
一并纳入。阈值 `1→1、2→1、3→2、4→2`，单成员失败不影响其它成员，低于阈值返回 1
并回滚；可证明的 fail-closed 空池返回 2 并提交 `applied-degraded`。并发 worker 受
`HEALTH_PROBE_WORKERS`（默认 2，范围 1..8）限制，`HEALTH_TIMEOUT` 预算覆盖预处理、
端口选择、Xray 启动与探测。事务探测失败/降级时，完整输出（含逐成员 `MEMBER` 与逐池
`SITE` 行）保存在 `state/diagnostics/health-last.log`；guard 采样路径只读，不写该证据。

```sh
# 降频键（都可省略，省略即用括号里的默认值）
GUARD_MANAGED_EVERY=10   # 非门禁漂移诊断每 N 个 tick 一次（1 = 每 tick）
HEALTH_EXTERNAL_EVERY=300  # 外站 204 探测间隔秒数（0 = 每 tick）
```

事务由 `bin/apply.sh` 或控制端调用执行。

如需手工检查一个 tick：

```sh
sh PREFIX/platform/android/guard.sh --tick 30 --once
```

## 5. 发布协议

控制端在 `INBOX_DIR` 下创建 `bundle-<snapshot_id>-<attempt_id>/`，文件名固定为
`snapshot.json`、`devices.json`、`rules.json`、`run.json`、`bundle.json`；
`bundle.json` 最后移入，设备只把存在该标记的目录视为已提交。引擎在事务锁内领取、
在副本上重算全部哈希，再进入 generation 流程。

## 6. 升级与卸载

升级只换代码，先做身份 CAS；失败按备份回滚。卸载只按 installed.manifest 的
install-id/owner/sha/mode/dev:ino 删除本包对象，保留 state/inbox/logs/device-id/
配置文件。详见 README。

## 7. 离线测试

```sh
python3 -B src/android/tests/run_android_tests.py
```

全部在 `/tmp/opencode/v11-c-android-suite`（`V11_TEST_BASE` 可改）的 fake root 中运行；
使用假 Xray（ELF）、假 curl、假 system 目录和记录调用的假 `firewall.sh`，不访问
`/data/adb`，不执行真实 iptables/ip/sysctl，不启停真实服务。
