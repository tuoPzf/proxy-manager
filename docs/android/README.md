# proxy-package for Android

用一份包在一台已 root 的 Android 设备上运行代理控制面：收件箱（inbox）驱动的 apply 事务、健康守护、透明代理数据面、service.d 开机钩子与手机 sshd 看护。所有路径、端口、fwmark、白名单和超时都来自 `config/android.conf`；代码里没有部署路径或缺省端口。

## 目录

```
VERSION                         包版本
MANIFEST.sha256                 payload 每个文件的 sha256、权限与相对路径
bin/install.sh                  校验 bundle、发布代码、渲染钩子，不启动服务
bin/upgrade.sh                  只替换代码，带 manifest.before/after 与回滚
bin/uninstall.sh                只删除哈希匹配的受管文件，保留 state/inbox/device-id
bin/status.sh                   key=value 或 --json
bin/apply.sh                    inbox 事务入口（调用 core/apply.sh）
lib/common.sh                   文件、进程、监听与 Xray 身份等通用函数
lib/paths.sh                    android.conf 解析、校验、派生与模板渲染
lib/lock.sh                     唯一的锁实现（pid/starttime/boot_id 记录）
lib/json.sh                     status 使用的 jq 读取
lib/sshd.sh                     手机 sshd 看护（端口探测、冷却、拉起）
core/apply.sh                   一次 inbox 事务的提交与回滚
core/sample.sh                  测速探针调度
core/check-pools.sh             健康探测
core/validate.sh                输入校验器
core/*.jq                       校验、规范化、评分与配置构建
schema/                         devices / rules / snapshot JSON Schema
platform/android/guard.sh       守护进程（--supervise / --worker）
platform/android/reload.sh      确认数据面后启动 Xray 并检查监听
platform/android/health.sh      只读健康探测
platform/android/firewall.sh    透明代理数据面（iptables/ip rule/sysctl）
platform/android/seed-base.sh   生成或迁移基础 Xray 配置
platform/android/pre-write-gate.sh  替换配置前的最后平台检查
platform/android/service-hook.sh.in service.d 钩子模板（@SYSTEM_BIN@/@PREFIX@）
platform/android/legacy/migrate.sh  可选：从旧体系迁移
config/android.conf.example     配置模板
config/android.conf.schema.json 配置键集合
docs/                           本文件、INSTALL.md、UPGRADE.md
```

安装后同一棵树位于 `PREFIX`。`core/`、`schema/` 只有这一份，升级与安装共用。

## 配置

`config/android.conf` 是 root 所有的 `KEY=VALUE` 文件，权限 0600 或 0400。它逐行解析，只接受白名单内的键；不做 `source`，也不把任何值交给 shell 求值。值限定在 `[A-Za-z0-9._:/@+=,-]` 与空格（空格只用于两个白名单列表），因此值里不会出现引号、换行或第二条赋值。缺键、未知键、重复键、越界值都会在写入任何文件之前终止。

| 键 | 类型 | 含义 |
| --- | --- | --- |
| `PHONE_ROOT` | 路径 | 手机服务树根目录；`PREFIX`、`STATE_DIR`、`INBOX_DIR`、`LOG_DIR` 必须在其下 |
| `PREFIX` | 路径 | 本包安装根目录 |
| `STATE_DIR` | 路径 | 私有 0700 状态目录 |
| `INBOX_DIR` | 路径 | 控制端发布输入目录 |
| `LOG_DIR` | 路径 | guard/firewall 日志目录 |
| `XRAY_BIN` | 可执行 | Xray 二进制；`geoip.dat`/`geosite.dat` 与它同目录，派生出的 `XRAY_ASSET_DIR` 与 `XRAY_LOCATION_ASSET` 由 `lib/paths.sh` 导出 |
| `JQ_BIN` | 可执行 | jq 二进制 |
| `BUSYBOX_BIN` | 可执行 | 所有 shell 工具使用的 BusyBox |
| `SYSTEM_BIN` | 路径 | Android 系统工具目录（sh、ss、curl、iptables、ip、sysctl） |
| `SERVICE_D_DIR` | 路径 | Magisk service.d 钩子目录 |
| `HOOK_NAME` | 名称 | 渲染出的钩子基名（`HOOK_NAME.sh`） |
| `SSHD_BIN` / `SSHD_CONFIG` / `SSHD_LIB` | 路径 | 手机 sshd 的二进制、配置与库目录（只读） |
| `SSHD_PORT` | 端口（可空） | 守护的 sshd 端口；留空或省略表示读 `SSHD_CONFIG` 的 `Port`，两者都得不到端口时记 `sshd=port-unknown` 且不拉起 |
| `SOCKS_PORT` / `HTTP_PORT` / `HEALTH_PORT` / `TPROXY_PORT` | 端口 | 四个环回监听，必须互不相同 |
| `FW_MARK` | mark | 捕获 fwmark 与掩码 |
| `FW_TABLE` / `FW_PRIORITY` | 整数 | 捕获规则使用的路由表与 ip rule 优先级 |
| `FW_CLEAR_MARK` / `FW_SET_MARK` / `FW_CONNMASK` | mark | 豁免与捕获写入的标记及连接标记掩码 |
| `FW_ALIAS_SOCKS_PORT` / `FW_ALIAS_HTTP_PORT` / `FW_ALIAS_HEALTH_PORT` | 端口 | 环回别名重定向端口 |
| `EXEMPT_UIDS` | 列表 | 永远绕过捕获的 uid 或 uid 区间 |
| `EXEMPT_DESTS` | 列表 | 永远绕过捕获的目的地址前缀 |
| `GUARD_TICK` | 秒 | 守护循环间隔 |
| `HEALTH_TIMEOUT` | 秒 | 健康探测超时 |
| `APPLY_SETTLE_SECONDS` | 秒 | 安装候选配置到探测之间的等待 |
| `SSHD_RETRY_SECONDS` | 秒 | 两次 sshd 拉起尝试之间的最小间隔 |
| `ATTEMPTED_ORPHAN_SECONDS` | 秒 | 无回执的已领取 attempt 被归档前的静默窗口 |
| `SAMPLE_PORT_WINDOW_START` / `SAMPLE_PORT_WINDOW_END` | 端口 | 探针端口窗口 `[START, END)` |

`config/android.conf.schema.json` 记录同一组键；`bin/install.sh` 会比较两份列表，不一致就拒绝安装，因此 schema 不会与解析器脱节。

二进制随包交付：`vendor/android/arm64/`（`xray`、`jq`、`geoip.dat`、`geosite.dat`）由 `bin/install.sh` 安装到 `XRAY_BIN`、`JQ_BIN` 与 `XRAY_ASSET_DIR`，`--without-binaries` 时才使用系统/手工放置的版本。归档约 21 MB，装完约 66 MB；版本与许可证见包根 `THIRD-PARTY-LICENSES.md`（Xray-core MPL-2.0、jq MIT、curl MIT、WinSW MIT）。

## 收件箱（inbox）契约

控制端把三件套写入 `INBOX_DIR`，最后创建 `INBOX_DIR/.ready`：

- `snapshot.json` — 节点与版本；
- `devices.json` — 设备条目；本机的 `id`、`platform=="android"`、`paths.config/state/package` 与 `health_port` 必须与安装一致；
- `rules.json` — 站点规则与池。

guard 观察到 `.ready` 且三件套齐全、设备未被禁用后，把 `.ready` 改名为 `.attempted`，把输入冻结到 `STATE_DIR/inbox-run.*`，再调用 `bin/apply.sh`。`core/apply.sh` 的结果写入：

- `STATE_DIR/last_result` — `applied`、`applied-degraded`、`skipped`、`disabled` 或 `failed`；
- `STATE_DIR/last_error` — 失败代码（apply 在 core 之前拒绝时同样写这两个文件，保证回执可分发）；
- `STATE_DIR/applied.json` — 生效版本、快照 id、规则、健康端口与结果；
- `STATE_DIR/pending.json` — 事务未结算时存在，存在期间不再领取新发布。

退出码 0 时删除 `.attempted` 与冻结输入；75（锁忙）时把 `.attempted` 还原为 `.ready`；其他结果保留待查。

## 运行职责

- `guard.sh --supervise` 持有 `state/guard.lock.d`，循环调用 `--worker`；worker 重建漂移的数据面、在上游确定空闲时启动 Xray、消费 inbox、健康探测并在失败时只 reload 一次。
- `reload.sh` 只重启本包自己记录的 Xray 进程，确认监听后按需拉起 supervisor。
- `firewall.sh` 只管理 `PH_BG_*` 链、配置的 ip rule/table 与两个环回 sysctl；`remove` 只删除本包记录过构建的项目。
- `sshd.sh` 只保证配置端口有人监听：不接管、不回收、不发信号。手机 sshd 的树不由本包改写。

## 退出码

`install.sh`：0 已安装或完全一致，1 拒绝且未改动。

`upgrade.sh`：0 升级完成，1 拒绝，2 已回滚并验证，3 回滚未确认（保留备份与 manifest）。

`apply.sh`：0 完成或跳过，75 锁忙，其余为 core 的失败码。

`uninstall.sh`：0 删除完成或无可删除，1 拒绝。

## status

`bin/status.sh` 每行一个 `key=value`；`--json` 输出同键的一个对象。键：

`prefix`、`version`、`platform`、`device`、`config`、`xray_bin`、`state_dir`、`inbox_dir`、`applied_version`、`applied_snapshot_id`、`last_result`、`last_error`、`pending`、`inbox_ready`、`inbox_attempted`、`xray`、`firewall`、`sshd_port`、`sshd_listening`、`guard_lock`、`apply_lock`。

## 旧体系迁移（可选）

`platform/android/legacy/migrate.sh` 只用于从旧手机代理体系迁移到本包：它验证旧 generation、停止旧守护与旧 Xray、备份旧数据面、回滚或提交。企业新装不需要它，常规安装、guard 与 apply 都不会加载它。迁移完成后可以保留该文件，也可以随下一次安装删除。

## 本地验证范围

随包不附回归套件，也不含 `core/test/`。验证按文档契约做：

```
for f in bin/*.sh lib/*.sh core/*.sh platform/android/*.sh platform/android/legacy/*.sh; do
    sh -n "$f" || exit 1
done
for f in config/*.json schema/*.json core/sample-example.json; do jq -e . "$f" >/dev/null || exit 1; done
jq -n -L core -jr 'include "canonical-json"; 1' >/dev/null
```

再用临时 `PHONE_ROOT`/`PREFIX` 沙箱实跑 `bin/install.sh`、`bin/status.sh --json`、`bin/upgrade.sh`、`bin/uninstall.sh`，确认渲染出的钩子、安装记录与卸载删除集合一致，且没有写到沙箱以外。真机上的 mksh、Magisk service.d、iptables/ip6tables 与 Xray 行为不在离线验证范围内。
