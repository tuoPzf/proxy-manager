# proxy-agent-linux 设备端包

一台 Linux 主机上的代理控制面包：收件箱（inbox）驱动的 apply 事务、健康守护、渲染出的 systemd unit 与一个 logrotate 片段。所有路径、unit 名称和数值上限都来自 `config/package.conf`；代码中不含任何部署路径。

## 目录

```
VERSION                    已安装的包版本
MANIFEST.sha256            payload 每个文件的 sha256、权限与相对路径
bin/install.sh             校验 bundle、发布代码、渲染 unit、daemon-reload
bin/upgrade.sh             只替换代码，带 manifest.before/after 与回滚
bin/uninstall.sh           按 install_id+owner+inode+sha 校验后删除受管文件，保留操作者数据
bin/status.sh              key=value 或 --json 状态输出
bin/apply.sh               core/apply-v11.sh 的入口（供 apply unit 调用）
lib/common.sh              文件、权限、manifest 与发布辅助函数
lib/paths.sh               package.conf 解析、校验、派生与 unit 渲染
lib/json.sh                status 使用的 jq 读取函数
core/apply-v11.sh              一次 inbox bundle 的事务化 apply
core/sample.sh             apply 使用的探针调度
core/check-pools.sh        针对已生效配置的健康探测
core/validate.sh           devices/rules/snapshot 的 schema 校验器
core/*.jq                  校验、规范 JSON、评分与配置构建（池可设 filter:none，跳过站点探测直接取 auto 排名）
schema/                    devices、rules 与 snapshot 的 JSON Schema
platform/linux/            guard、健康与 reload 钩子、三个 unit 模板与 Xray geo drop-in 模板
config/package.conf.example      操作者配置模板
config/package.conf.schema.json  lib/paths.sh 强制的键集合
docs/                      本文件、INSTALL.md 与 UPGRADE.md
vendor/linux/{amd64,arm64}/ 静态 xray、jq、curl 与 geoip.dat、geosite.dat
licenses/                   Xray/jq/curl/WinSW 许可证全文与 BOM.md（版本、来源 URL、sha256）
```

整套交付是六个包加一个订阅 URL：三个设备包只领取控制端发布的快照，只有控制端安装时需要订阅 URL 与 `--device` 清单；其余三个是控制端包、中转（relay）包与订阅出口（egress）包——relay 独立安装在中转 VPS 上，egress 安装在控制端本机、为订阅拉取提供回环 SOCKS5，两者都不参与设备发布。

安装后同一棵树位于 `PREFIX` 之下；随包二进制在 `PREFIX/bin`、geo 数据在 `PREFIX/share/xray`，unit 渲染进 `SYSTEMD_UNIT_DIR`，logrotate 片段渲染进 `LOGROTATE_DIR`。

## 配置

`config/package.conf` 是 root 所有的 `KEY=VALUE` 文件，权限 0600 或 0400。它按固定键白名单逐行解析，从不被 source，任何值都不交给 shell 求值。值限定在 `[A-Za-z0-9._:/@+=,-]`，因此无法注入引号、换行或第二条赋值。缺键、未知键、重复键或类型不符的键会在写入任何内容之前终止调用方。

键与 `lib/paths.sh` 的声明顺序一致：

| 键 | 类型 | 含义 |
| --- | --- | --- |
| `PREFIX` | 路径 | 包安装根目录 |
| `STATE_DIR` | 路径 | `PREFIX` 之下权限 0700 的私有状态目录 |
| `INBOX_DIR` | 路径 | 控制端发布用的输入目录（收件箱 inbox） |
| `LOG_DIR` | 路径 | guard 日志目录 |
| `XRAY_CONFIG` | 路径 | 本包接管的 Xray 配置文件 |
| `XRAY_ASSET_DIR` | 路径 | `geoip.dat`/`geosite.dat` 所在目录；默认安装把包内副本发布到 `$PREFIX/share/xray` 并把已安装配置的这一项改写过去 |
| `XRAY_ASSET_DROPIN` | 路径 | Xray unit 的 systemd drop-in，导出 `XRAY_LOCATION_ASSET=<XRAY_ASSET_DIR>` |
| `XRAY_BIN`、`JQ_BIN`、`CURL_BIN` | 可执行文件 | 默认安装发布包内二进制到 `$PREFIX/bin/{xray,jq,curl}` 并改写这四项；`--without-binaries` 时按配置值使用 |
| `SS_BIN`、`TIMEOUT_BIN`、`FLOCK_BIN`、`SYSTEMCTL_BIN` | 可执行文件 | 系统工具的绝对路径 |
| `SYSTEMD_UNIT_DIR`、`LOGROTATE_DIR` | 路径 | 渲染目标目录 |
| `XRAY_UNIT` | unit | Xray unit；缺失时安装器创建并 `enable --now`，已有 unit 只有本安装记录其身份时才升级，否则需 `--adopt-service` |
| `UNIT_PREFIX` | 名称 | 本包自有的三个 unit 的前缀 |
| `PLATFORM` | 名称 | `PREFIX/platform/` 下的适配器目录 |
| `GUARD_TICK` | 整数 1..86400 | 守护间隔（秒），同时渲染进 guard unit |
| `HEALTH_TIMEOUT` | 整数 1..3600 | 探测超时（秒） |
| `APPLY_SETTLE_SECONDS` | 整数 0..600 | 安装候选配置到探测之间的等待（秒） |
| `SAMPLE_PORT_WINDOW_START` | 整数 | 探针端口窗口起始（含） |
| `SAMPLE_PORT_WINDOW_END` | 整数 | 探针端口窗口结束（不含） |

没有 `HEALTH_PORT` 键：健康端口是设备属性（`devices.json` 中的 `health_port`），出现在内建的 `pm-health-socks` 入站里。`core/apply-v11.sh` 从设备条目读取它，`check-pools.sh` 从入站读取它。

`config/package.conf.schema.json` 记录同一组键。`bin/install.sh` 会比较两份列表，两者不一致时拒绝安装，因此 schema 不会与解析器脱节。

## Unit

`platform/linux/units/*.in` 是模板。安装器按配置值把它们渲染为：

- `UNIT_PREFIX.service` — 健康守护（`--tick GUARD_TICK`）
- `UNIT_PREFIX-apply.service` — 对已发布 inbox bundle 执行一次性 apply
- `UNIT_PREFIX.timer` — 每分钟触发 apply，领取 inbox 中带 bundle.json 的已提交 bundle

`platform/linux/logrotate.conf.in` 渲染为 `LOGROTATE_DIR/UNIT_PREFIX`。

`platform/linux/units/xray-asset-dropin.conf.in` 渲染为 `XRAY_ASSET_DROPIN`（默认 `/etc/systemd/system/xray.service.d/10-proxy-manager-assets.conf`），内容是：

```
[Service]
Environment="XRAY_LOCATION_ASSET=/opt/proxy-manager/share/xray"
```

（示例值；`XRAY_ASSET_DIR` 由配置决定，默认安装把它渲染为 `$PREFIX/share/xray`，`--without-binaries` 时按配置值。）它是本包唯一告诉 Xray 去哪里找 geo 数据的地方，因此 `xray.service` 本身不用改；已存在且内容不同时安装器拒绝，`--update-units` 覆盖，卸载只在字节仍匹配安装记录时删除该文件。各包的二进制、版本、来源 URL 与 sha256 见各包 `licenses/BOM.md`，许可证全文在 `licenses/`（Xray-core MPL-2.0、jq MIT、curl license、WinSW MIT）；归档约 49 MB，装完约 145 MB（两个架构的静态二进制与 geo 各一份）。

源码模板不含绝对部署路径；渲染出的 unit 是派生产物，记录在 `state/installed.manifest` 中，替换它必须走 `bin/install.sh --update-units`。因此修改 `GUARD_TICK` 需要重新渲染：guard unit 把 tick 显式传参，`guard.sh` 在 unit 中的值与配置中的值不一致时拒绝运行。

## 运行职责

- `core/apply-v11.sh` 是运行期 Xray 配置与 `state/applied.json` 的唯一写入方。`state/pending.json` 存在时它拒绝运行；事务失败时要么恢复上一份可用字节，要么留下明确的未确认状态。
- `platform/linux/guard.sh` 探测健康，每次失败 reload 一次 Xray；它持有与 apply 相同的 `state/apply.lock` 记录，两者不会重叠。
- `platform/linux/reload.sh` 对 `XRAY_UNIT` 执行 `systemctl try-restart`，随后确认 unit 处于 active。
- `platform/linux/health.sh` 只读：退出码 0 健康、2 降级（按设计 fail-closed）、1 失败、124 超时、125 前置条件不可用。
- `core/check-pools.sh` 逐成员探测：每个池成员通过一次性隔离 Xray 的独立回环 SOCKS inbound 探测，不经过生产 balancer；relay 成员按 `dialerProxy` 把 hop 一并纳入。阈值 `1→1、2→1、3→2、4→2`，低于阈值返回 1 并回滚；可证明的 fail-closed 空池返回 2。并发 worker 受 `HEALTH_PROBE_WORKERS`（默认 2，范围 1..8）限制，`HEALTH_TIMEOUT` 预算覆盖预处理、端口选择、Xray 启动与探测。输出保留 `HEALTH/POOLS/PROTECTED/UNVERIFIED` 并逐成员输出 `MEMBER`、逐池输出 `SITE`；失败/降级证据写入 `STATE_DIR/diagnostics/health-last.log`。

## 退出码

`install.sh`：0 已安装或完全一致，1 拒绝且未改动任何内容。

`upgrade.sh`：0 升级完成，1 拒绝，2 已回滚并验证，3 回滚未确认（备份与两份 manifest 保留在 `STATE_DIR/upgrade-backup/`）。

`apply.sh`：0 已应用或跳过，75 apply 锁忙，其余为 core 的失败码（apply unit 把 75 视为正常退出）。

`uninstall.sh`：0 已删除（或无可删除），1 拒绝，3 停止失败，4 接管恢复未证明，5 有受管文件被改动而保留，6 unit 身份不符（服务未停、记录保留），7 安装记录格式非法。

## 状态

`bin/status.sh` 每行输出一个键；`--json` 把同样的键输出为一个对象。键：`prefix`、`version`、`platform`、`device`、`xray_unit`、`xray_config`、`state_dir`、`inbox_dir`、`applied_version`、`applied_snapshot_id`、`last_result`、`last_error`、`pending`、`inbox_ready`、`inbox_attempted`、`service`、`apply_service`、`timer`、`lock_apply`、`lock_install`。

## 无回归套件时的验证

本包不附回归套件，payload 中也没有 `core/test/` 目录。早期按平台划分的测试装置为一份 Linux 包已不再需要的投递路径复制了多份夹具，保留它只会让同一组断言在每个平台各存一份。验证改为针对文档化契约执行：

```
for f in bin/*.sh lib/*.sh core/*.sh platform/linux/*.sh; do sh -n "$f" || exit 1; done
jq -n -L core -jr 'include "canonical-json"; 1' >/dev/null
jq -n -L core -L schema --arg kind snapshot -f core/validate-input.jq </dev/null >/dev/null 2>&1
[ $? -ne 3 ] || exit 1
echo '[]' | jq -n -L core -f core/score.jq >/dev/null 2>&1
[ $? -ne 3 ] || exit 1
jq -n -L core --slurpfile snapshot /dev/null --slurpfile rules /dev/null \
    --slurpfile devices /dev/null --slurpfile measurements /dev/null \
    -f core/build.jq /dev/null >/dev/null 2>&1
[ $? -ne 3 ] || exit 1
for f in config/*.json schema/*.json core/sample-example.json; do jq -e . "$f" >/dev/null || exit 1; done
systemd-analyze verify <rendered units>
bin/install.sh --config FILE --device test   # 指到临时 PREFIX
bin/status.sh --json
bin/uninstall.sh
```

install/status/uninstall 这一串是端到端检查：证明 manifest、渲染器、安装器、记录器与卸载器对同一文件集合的判断一致，且没有写到临时 `PREFIX` 以外的路径。
