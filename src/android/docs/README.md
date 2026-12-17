# proxy-agent Android 包（v1.1）

Magisk/root 手机上的代理设备端。包自带 arm64 的 Xray、jq 与 geo 数据，运行时只依赖
BusyBox 和 `/system/bin`。核心是共享的 v1.1 事务引擎 `core/apply-v11.sh`，平台差异只写在
`platform/android/v11-hooks.sh`。

## 目录

```text
bin/                    install / apply / upgrade / uninstall / status
contract/               v1.1 契约（与 common 逐字节一致）
core/                   jq 校验、评分、构建、健康探测、事务引擎、base 生成（池可设 filter:none，跳过站点探测直接取 auto 排名）
platform/android/       v11-hooks.sh、guard.sh、firewall.sh、firewall-baseline.sh、service.d 钩子模板
config/                 android.conf 示例与 schema
docs/                   本目录
vendor/android/arm64/   静态 xray、jq 与 geoip.dat、geosite.dat
licenses/               Xray/jq 许可证全文与 BOM.md（版本、来源 URL、sha256）
schema/                 输入 JSON schema
state/                  install-id、applied、generations、receipts、锁
inbox/                  控制端发布的 bundle-*
logs/
```

## 配置

`config/android.conf` 是 root 所有、0600/0400 的 `KEY=VALUE` 文件，由
`lib/paths.sh` 逐行解析，不作为 shell 执行。所有路径、端口、mark 和超时都来自这里。

安装：

```sh
sh bin/install.sh --device DEVICE_ID                 # 使用包内 config/android.conf.example
sh bin/install.sh --config /path/android.conf --device DEVICE_ID
```

安装只发布代码、契约、二进制、base 配置、防火墙基线和 service.d 钩子；不会启动 Xray
或 guard。第一次安装需要 `--device ID`，之后以 `PREFIX/device-id` 为准。

灰阶安装（先在不接管运行面的目录里验证包与配置）：

```sh
sh bin/install.sh --config /path/android.conf --device DEVICE_ID \
    --gray --prefix /data/local/tmp/pm-gray
```

灰阶只做包落位、状态身份、base 生成与 `xray run -test`、`installed.manifest`；
不写 service.d 钩子、不碰防火墙、不启动 Xray，发布的是按该目录重定路径的配置副本，
因此 `PREFIX/bin/uninstall.sh` 可原样清理这棵树。灰阶目录与线上安装隔离：写任何文件之前
就拒绝与线上 `PREFIX`/`STATE_DIR`/`INBOX_DIR`/`LOG_DIR`/包根重叠（相等、在其内部或在其
上级）的路径，拒绝没有 `state/gray` 标记的既有目录，也拒绝与 `--no-base` 组合。

## 运行

service.d 钩子在 late_start 执行：

```sh
sh PREFIX/platform/android/guard.sh --supervise
```

guard 每个 tick 先处理 inbox：存在已提交 bundle（`bundle-*/bundle.json`）且场景干净
（没有 `pending.json`、`claim.json`、`freeze`）时，先用 `bin/apply.sh --published` 跑一次
正常事务（领取、测量、生成、切换、写回执）；锁被现有事务占用（75/76）就跳过本 tick，
失败只在 `state/attention` 记一条 `inbox-apply-failed`，不在 tick 内重试。之后（成功或
失败都一样）继续做只读健康观察：调用一次 `core/apply-v11.sh --guard`。这条路径只在
事务锁可用时读取 active 代并做健康观察；锁忙、没有 active 代或健康失败都不会触发重启
或写状态。

健康观察之后，同一把锁内还会调用 `platform_guard` 修复透明代理面：`firewall.sh status`
不是 `FW ok` 时执行 `firewall.sh ensure`；修复失败只写 `state/attention`
（`firewall-drift-unrepaired`），不改变本 tick 的健康结论，也不会自行重启 Xray。
不带锁的只读观察（`status.sh`、`platform_health`/`platform_healthy`）从不执行 `ensure`。

每个 tick 只抓一次规则面快照：门禁用的 `--check-owned` 抓取结果交给非门禁的
`--check-managed` 复用；后者只是诊断，按 `GUARD_MANAGED_EVERY`（默认 10 个 tick）
降频。健康探测也分频：本机存活证明每个 tick 都跑，外站探测按
`HEALTH_EXTERNAL_EVERY`（默认 300 秒，失败退避 60/120/300 秒）执行。健康本体逐成员
探测：每个成员经一次性隔离 Xray 的独立回环 SOCKS inbound 检查，阈值 `1→1、2→1、
3→2、4→2`，并发 worker 默认 2（`HEALTH_PROBE_WORKERS`，1..8），事务失败/降级证据写入
`state/diagnostics/health-last.log`。细节见 `docs/INSTALL.md` 的「每个 tick 的开销」。

观察失败时 guard 再调 `core/apply-v11.sh --guard-repair`（同一把事务锁）：先验证 active
代，只在验证失败时重启**同一代**；不改 `active`/`applied`、不写回执，没有 active 代、
freeze、pending/claim 或锁忙时不自愈。重启还要求 `applied.json` 存在、其 `gen` 等于
`active`、该代的 meta 仍与 config 字节对应，否则只写 `state/attention`。成功记
`state/guard-repair.log`，仍失败写 `state/attention`。重启前的 pid/starttime/argv 身份由
`platform_restart` 校验。

`platform_restart` 在启动 Xray 前先执行 `firewall.sh ensure`：规则面没建起来就不启动，
返回失败交给引擎回滚；`ensure` 幂等，失败后重试一次并在 `logs/firewall.log` 记录。
`platform_restart` 和 `platform_guard` 都会先过同一道门禁：打开
`pending.json`/`claim.json` 时不改规则（只写 `firewall-transaction-open`，每个打开的对象
都必须属于该事务）；没有 `state/firewall-plane` 时要求
`platform/android/firewall-baseline.sh --check state/firewall-baseline.json` 与基线一致，
否则拒绝接管并写 `state/attention`；基线缺失同样拒绝（没有配置豁免项），读取失败写
`firewall-probe-failed`。接管后 `apply` 会把建好时的规则面记进
`state/firewall-plane-baseline.json`，摘要在 `state/firewall-plane`；此后每次 `ensure`
前都重新校验标记（schema=2、三个摘要齐全、参考抓取与基线现算一致、托管链摘要用参考抓取
重算一致），`platform_guard` 现采现比，只判本包自有的对象（`firewall-baseline.sh
--check-owned`）：5 条链（v4 nat 的 `PH_BG_NAT`、v4/v6 mangle 的
`PH_BG_OUT`/`PH_BG_PRE`，按有序内容、存在性与重复数量）、5 条入口跳转（必须在对应链第 1
条且只有一条）、`plane.priority` 之前的所有 `ip rule`（按完整文本、顺序与数量比较：优先级
更小的规则可能在我们的查表前终止路由）、`plane.priority` 上唯一一条规则（文本必须精确等于
`from all fwmark <mark> lookup <table>`，且 `fwmark`/`lookup` 相符）、专用表的完整路由集合
（必须保留终止性 `local default dev lo`，且不得有 `throw`）、两个 sysctl、豁免集合与 IPv6
状态。比较前两边都要先过这些不变量：基线自身不满足返回 2，实时不满足即
`firewall-owned-drift`。任一项变化写 `state/attention`（`firewall-owned-drift`）且不
`ensure`；采集不可读或无法判定写 `firewall-probe-failed` 并拒绝。其它链、优先级更高的
`ip rule`、其它表的变化不再阻塞，只在 `firewall.log` 留一行诊断；接管前的 `--check` 仍比较
整份规则面。这些判据只保证抓包平面自身的路由/打标/捕获不变量成立，不声称整机防火墙语义
不变：自有链 `RETURN` 后的同 hook 规则、其它表或其它 hook 仍可能影响流量。
`platform_stop` 不拆规则（静态规则，卸载时才由 `firewall.sh remove` 拆除）。

事务入口：

```sh
sh PREFIX/bin/apply.sh --published     # 领取并应用一份已提交 bundle
sh PREFIX/bin/apply.sh --dry-run --out candidate.json
```

`--published` 由控制端发布后的调用方执行；引擎在 `state/apply.lock`（kernel flock）
下完成领取、校验、生成、切换、重启、运行代验证、健康和提交。失败回执、回滚和
freeze 由引擎负责，包内没有第二套事务或锁。

## 状态

`state/` 保留 `install-id`、`applied.json`、`last-good.json`、`active`、
`generations/<gen>/{config.json,meta.json}`、`receipts/`、`barriers/`、
`quarantine/`、`freeze`、`attempts.log` 与 `installed.manifest`。
`state/xray.stat` 记录本包启动的 Xray 的 pid、starttime 与 generation 配置路径。
所有记录都是 tmp+rename 加 flush 写入。

## 卸载

```sh
sh PREFIX/bin/uninstall.sh
```

只删除 `installed.manifest` 中 owner_class=package、install_id 相同，且 sha256、
mode 与 `(st_dev, st_ino)` 都仍匹配的文件。adopted/operator 对象（例如被采纳的 base
配置）保留；`state/`、`inbox/`、`logs/`、device-id 和 `config/android.conf` 保留。
卸载前先按 pid+starttime+argv 身份停止本包启动的 Xray；无法确认停止时保留 manifest
并以非零退出。

## 升级

```sh
sh bin/upgrade.sh --source /path/new-bundle
```

只替换代码目录（`contract/ core/ schema/ platform/ bin/ lib/ VERSION`），不动配置、
状态和 base。先做身份 CAS，再备份并替换；失败按 `manifest.before` 回滚，回滚后把
真实 inode 写回 installed.manifest。

## 验证

```sh
sh PREFIX/bin/status.sh
sh PREFIX/bin/status.sh --json
python3 -B src/android/tests/run_android_tests.py
```

测试全部在本机 `/tmp/opencode/v11-c-android-suite`（可用 `V11_TEST_BASE` 改路径）的 fake
root 中运行，不接触真实手机、`/data/adb` 或真实 Xray/sshd；`platform/android/firewall.sh`
在测试包里换成记录调用的假脚本，不执行真实 iptables/ip/sysctl。
