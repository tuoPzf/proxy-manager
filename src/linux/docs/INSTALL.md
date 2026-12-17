# 安装

本流程在一台带 systemd 的 Linux 主机上安装设备端包。前提是具有 root shell；xray/jq/curl 与 geo 数据由包内 `vendor/` 提供。

**安装器会启停 Xray 服务。** 主机上没有 Xray unit 时，安装器按包内模板创建 `XRAY_UNIT`，并执行 `systemctl enable --now`；已有 unit 只有在本安装的记录能证明其身份时才升级，否则拒绝，需显式 `--adopt-service` 接管；接管一个正在运行的 unit 时，安装结束前会重启它一次以加载 drop-in。本包自有的 guard/apply/timer 不会被启用或启动。

## 0. 六包 + 一个订阅 URL

整套交付是三个设备包（Linux、Android、Windows）、一个控制端包、一个中转（relay）包和一个订阅出口（egress）包，全部由同一份源码树构建。业务输入只有一个：控制端安装时给出的订阅 URL（`install.sh --subscription-file`）与 `--device` 设备清单。设备包不含订阅地址，也不自己出网拉订阅——控制端采样后把快照通过 `ssh`/`scp` 推进设备收件箱，设备端只领取、校验并切换。egress 包安装在控制端本机，为控制端拉取订阅提供 `127.0.0.1` 上的回环 SOCKS5 出口，不参与设备发布。

设备端的安装顺序是：先装本机对应的设备包，再由控制端 `--device` 登记并在首轮发布。`bin/doctor` 与首轮 `proxy-distributor` 运行是验收点；失败时按第 10 节回滚。

## 1. 包清单与安装顺序

六个归档由同一份源码树构建，归档名就是解开后的目录名。

| 归档名 | 解压目录 | 角色 | 安装在哪台机器 |
| --- | --- | --- | --- |
| `proxy-agent-linux-1.1.1.tar.gz` | `proxy-agent-linux-1.1.1/` | 设备包（agent） | Linux 设备 |
| `proxy-agent-android-1.1.1.tar.gz` | `proxy-agent-android-1.1.1/` | 设备包（agent） | Android 设备 |
| `proxy-agent-windows-1.1.1.zip` | `proxy-agent-windows-1.1.1/` | 设备包（agent） | Windows 设备 |
| `proxy-distributor-1.1.1.tar.gz` | `proxy-distributor-1.1.1/` | 控制端 | 控制端主机 |
| `proxy-relay-1.1.1.tar.gz` | `proxy-relay-1.1.1/` | 中转（relay） | 甲方自有的境外 VPS |
| `proxy-egress-1.1.1.tar.gz` | `proxy-egress-1.1.1/` | 订阅出口（egress） | 控制端主机 |

安装顺序固定：先装三个 agent 包，最后装 `proxy-distributor`。`proxy-relay` 独立安装在中转 VPS 上，不参与控制端的发布顺序；`proxy-egress` 独立安装在控制端主机上，读取控制端的 `relay.profiles` 并提供订阅出口，同样不参与设备发布顺序。agent 包负责建立 `<package>/inbox`、`<package>/state` 与发布方使用的锁；控制端第一轮要向这些目录发布并取锁，agent 未装好时第一轮直接失败。三个 agent 包之间没有先后要求。同一台机器既作控制端又作设备时，两个包解到各自独立的目录，互不覆盖。

控制端不需要额外的配置管理工具：它只用 `ssh` 与 `scp` 连设备，凭据是一对本机私钥/设备 `authorized_keys`，`known_hosts` 里要有每台设备的主机键（首次连接先核对指纹），目标端要给出 sudo 或 root 直接执行的规则（发布、取锁与 `bin/apply.sh` 都需要 root 权限）。

六个归档里三个设备包都自带二进制与 geo 数据，因此归档与安装占用如下（十进制近似值，--without-binaries 时安装占用回落为纯代码）：

| 包 | 归档 | 解压后安装占用 |
| --- | --- | --- |
| `proxy-agent-linux-1.1.1.tar.gz` | ≈49 MB | ≈145 MB（两个架构各一份静态二进制与 geo） |
| `proxy-agent-android-1.1.1.tar.gz` | ≈20 MB | ≈66 MB |
| `proxy-agent-windows-1.1.1.zip` | ≈30 MB | ≈85 MB |
| `proxy-distributor-1.1.1.tar.gz` | ≈36 MB | ≈105 MB |
| `proxy-relay-1.1.1.tar.gz` | ≈25 MB | ≈68 MB（两个架构各一份 Xray 与 geo） |
| `proxy-egress-1.1.1.tar.gz` | ≈25 MB | ≈68 MB（同上） |

## 2. 前置条件

主机必须提供：

- systemd 作为 PID 1，且 `systemctl` 可用（`systemctl --version`）。
- Xray unit 与配置。二进制随包交付：`vendor/linux/<arch>/` 已含 `xray`、`jq`、`curl` 与 `geoip.dat`、`geosite.dat`。默认安装（`--with-binaries`）把它们装进包内目录 `$PREFIX/bin` 与 `$PREFIX/share/xray`，并把已安装 `package.conf` 里的 `XRAY_BIN`、`JQ_BIN`、`CURL_BIN`、`XRAY_ASSET_DIR` 渲染成这些路径；不需要预先下载或另找 release，也不会写 `/usr/bin`、`/usr/local/bin` 或系统 Xray 资源目录，目标机已有同名文件不影响首次安装。交付配置期望：
  - Xray 可执行文件位于 `XRAY_BIN`：随包安装时即 `$PREFIX/bin/xray`；`--without-binaries` 时为配置里写的系统路径（默认 `/usr/local/bin/xray`），必须已存在且可执行；
  - geo 数据位于 `XRAY_ASSET_DIR`：随包安装时即 `$PREFIX/share/xray`；`--without-binaries` 时为配置值（默认 `/usr/local/share/xray`），且该目录需已有 `geoip.dat`/`geosite.dat`；
  - unit 位于 `XRAY_UNIT`（默认 `xray.service`）。缺失时安装器创建它并执行 `systemctl enable --now`；已存在时只有本安装的记录能证明其身份才升级，否则拒绝，需 `--adopt-service` 接管；接管且原 unit 正在运行时，安装结束前会重启一次以加载 drop-in（见 §5）。
  - 配置位于 `XRAY_CONFIG`（默认 `/usr/local/etc/xray/config.json`），本包接管它；渲染出的 unit 通过 `EnvironmentFile` 读取 `PM_XRAY_CONFIG`，安装时它指向 `BASE_CONFIG`，每次 apply 由 `core/apply-v11.sh` 调用的平台钩子原子地重新指向该代的 `config.json`，随后 `platform/linux/reload.sh` 重启该 unit。
- `ss`（iproute2）、`timeout`、`flock`，位于配置中给出的绝对路径。`jq`、`curl` 默认由包内二进制提供；只有在使用 `--without-binaries`（沿用系统二进制）时才必须预先存在，且 `XRAY_ASSET_DIR` 下要有自己的 `geoip.dat`/`geosite.dat`。
- Xray 的 geo 资源通过 systemd drop-in 指向：安装器渲染 `XRAY_ASSET_DROPIN`（默认 `/etc/systemd/system/xray.service.d/10-proxy-manager-assets.conf`），内容为 `Environment="XRAY_LOCATION_ASSET=<XRAY_ASSET_DIR>"`，然后 `daemon-reload`。该文件已存在且内容不同时默认拒绝，`--update-units` 才覆盖；卸载只删本包记录、且字节未变的那一份。
- Xray 配置必须接受构建器输出的结构：`routing.rules`、`routing.balancers`、`observatory` 以及环回入站。`core/apply-v11.sh` 在安装每个候选配置之前都用 `xray run -test` 证明它，因此不兼容的基础配置会 fail-closed，而不会被写入。

使用 `--without-binaries` 时，缺少任何工具应先安装（含 `XRAY_ASSET_DIR` 里的 geo 数据）；配置中指定的可执行文件不存在时安装器拒绝运行。包内二进制的版本、来源 URL 与 sha256 见 `licenses/BOM.md`，许可证全文在 `licenses/`：Xray-core（MPL-2.0）、jq（MIT）、curl（curl license）、WinSW（MIT，仅 Windows 包使用）。

## 3. 放置与校验

把包解到目标 `PREFIX` 之外的任意目录，例如：

```
tar -xzf proxy-agent-linux-1.1.1.tar.gz -C /root/example
cd /root/example/proxy-agent-linux-1.1.1
```

bundle 自带校验：`MANIFEST.sha256` 列出每个 payload 文件的 sha256 与权限。`bin/install.sh` 校验全部条目，任何不一致都拒绝，manifest 未列出的 payload 文件同样拒绝。

## 4. 配置

```
cp config/package.conf.example /root/example/package.conf
chmod 600 /root/example/package.conf
```

编辑 `/root/example/package.conf`：

- `PREFIX` — 包的安装位置。由安装器创建，不能是 `/`、`/usr`、`/etc`、`/var`、`/opt`、`/root` 或 `/home`。
- `STATE_DIR`、`INBOX_DIR`、`LOG_DIR` — 通常位于 `PREFIX` 之下；以 0700 创建，必须保持 root 所有。
- `XRAY_BIN`、`XRAY_CONFIG`、`XRAY_UNIT` — 与前一步的 Xray 安装一致。`XRAY_UNIT` 缺失时由安装器创建；已有安装时指向实际 unit 名，接管它需要 `--adopt-service`。
- `XRAY_BIN`、`JQ_BIN`、`CURL_BIN`、`XRAY_ASSET_DIR` — 默认安装（`--with-binaries`）**不按这些值落盘**：随包二进制固定发布到 `$PREFIX/bin`、geo 数据到 `$PREFIX/share/xray`，安装器只把已安装配置的这四项改写成包内路径。要用系统工具请加 `--without-binaries`，此时按配置值使用且必须已存在；`--replace-binaries` 也按配置值写入（可含 `$PREFIX` 外的路径），但仍受安装记录的所有权校验，首次安装无法覆盖外部同名文件。
- `XRAY_ASSET_DROPIN` — Xray 的 geo 资源 drop-in，默认 `/etc/systemd/system/xray.service.d/10-proxy-manager-assets.conf`；只在 Xray 单元不在 `SYSTEMD_UNIT_DIR/xray.service` 时需要改。
- `UNIT_PREFIX` — 命名本包自有的三个 unit。
- 其余工具路径与上限通常无需修改。

文件必须 root 所有、权限 0600 或 0400。安装器拒绝其他属主或权限、未知键、重复键以及超出允许字符集的值。`config/package.conf.schema.json` 记录同一组键；`bin/install.sh` 把它与 `lib/paths.sh` 对比，两者不一致时拒绝安装。

## 5. 安装

```
bin/install.sh --device DEVICE_ID                 # 使用包内 config/package.conf.example
bin/install.sh --config /root/example/package.conf --device DEVICE_ID
```

省略 `--config` 时，安装器把包内示例作为默认值渲染到 `PREFIX/config/package.conf`（0600）；显式 `--config` 仍然优先。

默认同时安装包内二进制（`--with-binaries`）：它们落在 `$PREFIX/bin/{xray,jq,curl}`（0755 root:root）与 `$PREFIX/share/xray`，已安装配置随之指向这些路径，因此目标机已有 `/usr/bin/jq`、`/usr/bin/curl` 或系统 Xray 资源目录都不影响首次安装，那些文件也不会被改动。`--without-binaries` 回到只用系统二进制的旧行为，配置里的 `XRAY_BIN`、`JQ_BIN`、`CURL_BIN` 必须已存在，缺任何一个都在首次写入前明确报错；把这三项指向 `$PREFIX/bin` 时该开关同样拒绝（那里由随包安装管理）。`--replace-binaries` 让安装器写入配置点名的目标（可含 `$PREFIX` 外的系统路径），但目标仍必须是本安装记录过的未改动对象，所以首次安装无法借此覆盖外部同名文件。

`DEVICE_ID` 会一次性写入 `STATE_DIR/device-id`（0600）。后续运行必须使用同一个 id；`devices.json` 中本机条目必须是这个值。

安装器按顺序执行：

1. 校验 bundle manifest（内容、权限，且无未列出文件）；
2. 按 schema 检查配置的键集合；
3. 在配置的路径上探测 `systemctl`、`ss`、`timeout`、`flock`（用 `--with-binaries` 时不再要求预置 Xray/jq/curl）；
4. 创建 `PREFIX`、`STATE_DIR`、`INBOX_DIR` 与 `LOG_DIR`（与后续每一步同在一个事务日志内，失败按逆序回滚）；
5. 发布 `config/package.conf`（0600）：随包安装时 `XRAY_BIN`/`JQ_BIN`/`CURL_BIN`/`XRAY_ASSET_DIR` 渲染为包内路径，其余字节保持操作者原样；已安装文件与渲染结果不同、且也不是本次来源的原文时拒绝；
6. 发布 payload，不同内容不覆盖（`vendor/` 是二进制来源，不复制进 `PREFIX`）；
7. 安装包内 `xray`、`jq`、`curl` 到 `$PREFIX/bin`（0755）与 geo 数据到 `$PREFIX/share/xray`，并运行 `xray version` / `jq --version` 自检（`--without-binaries` 时跳过）；
8. 写入 device id；
9. 渲染三个 unit 与 logrotate 片段；
10. 渲染 Xray geo 资源 drop-in（`XRAY_ASSET_DROPIN`，不存在则创建其目录；内容不同需 `--update-units`）；
11. 把每个已发布文件（含 drop-in）记录进 `state/installed.manifest`；
12. 执行 `systemctl daemon-reload`；
13. 新建的 Xray unit 执行 `systemctl enable --now`；本次接管且正在运行的 Xray unit 执行一次 `systemctl restart` 以加载 drop-in。任一步失败都按事务逆序回滚。

本包自有的 guard/apply/timer 不启用也不启动；只有 Xray unit 会按上面的规则创建、启用或重启。同一份 bundle 配同一份配置重跑是幂等的。

已有 Xray unit 的接管。默认只接受本安装记录过的 unit（重装或升级）；遇到未记录的同名 unit，安装器在首次写入前拒绝。`--adopt-service` 会先记录原 unit 的字节、权限、owner/group、ACL、enabled/active 状态与全部 drop-in，复核这些对象在抓取期间没有变化后，安装一个 drop-in 接管（不修改操作者的 unit 文件）；接管失败时恢复原 drop-in 与服务状态，无法证明恢复时保留证据并中止。接管成功后的 unit 在后续安装/升级中按记录刷新，不需要再次给开关。

## 6. 启动

```
systemctl enable --now UNIT_PREFIX.timer
systemctl enable --now UNIT_PREFIX.service
```

默认 `UNIT_PREFIX=proxy-package` 时即 `proxy-package.timer` 与 `proxy-package.service`。timer 每分钟轮询一次 `INBOX_DIR`；guard 每 `GUARD_TICK` 秒探测一次健康。

确认两者：

```
systemctl is-active proxy-package.timer proxy-package.service
```

## 7. 验证

控制端把 `snapshot.json`、`rules.json`、`devices.json`、`run.json` 以 `bundle-<snapshot>-<attempt>/` 提交到 `INBOX_DIR`（以 `bundle.json` 为提交标记）。timer 触发 `UNIT_PREFIX-apply.service`，它执行 `bin/apply.sh --published`；apply 每次最多领取一个已提交 bundle，校验全部输入与摘要、用 `core/build.jq` 生成候选、`xray run -test` 证明、切换 generation 并重启 Xray、做运行代证明与健康探测。

每个 generation 目录除 `config.json`、`meta.json` 外还保存本次 bundle 的 `rules.json`（0400），健康探测用**本 generation** 的池计划逐成员判断结果：每个启用池的成员通过一次性隔离 Xray 的独立回环 SOCKS inbound 探测，relay 成员按 `dialerProxy` 带上 hop。单成员失败不影响同池其它成员；阈值 `1→1、2→1、3→2、4→2`，可用成员数达到阈值即通过，低于阈值返回 1 并回滚；只有可证明的 fail-closed 空池才提交 `applied-degraded`。并发 worker 受 `HEALTH_PROBE_WORKERS`（默认 2，范围 1..8）限制，`HEALTH_TIMEOUT` 预算覆盖预处理、端口选择、Xray 启动与探测。输出中除 `HEALTH/POOLS/PROTECTED/UNVERIFIED` 外，逐成员有 `MEMBER <pool> <tag> status=... code=...`、逐池有 `SITE <name> mode=... path=... status=... available=N required=M`。失败/降级时的完整状态行保存在 `STATE_DIR/diagnostics/health-last.log` 作为证据（guard 的只读 tick 不写）。

检查结果：

```
bin/status.sh
bin/status.sh --json
```

`applied_snapshot_id` 是生效快照，`last_result` 为 `applied`、`applied-degraded`、`skipped` 或失败码，`pending` 必须为 `false`。`pending=true` 表示某次 apply 未结算；在它收敛之前不要发布新的 bundle。

不写任何文件的手工演练：

```
bin/apply.sh --dry-run --out /root/example/candidate.json
```

静态检查：

```
for f in bin/*.sh lib/*.sh core/*.sh platform/linux/*.sh; do sh -n "$f" || exit 1; done
jq -e 'type' config/package.conf.schema.json core/sample-example.json schema/*.json >/dev/null
jq -n -L core -jr 'include "canonical-json"; 1' >/dev/null
systemd-analyze verify /etc/systemd/system/proxy-package.service \
    /etc/systemd/system/proxy-package-apply.service /etc/systemd/system/proxy-package.timer
```

`sh -n` 证明 shell 源码可解析；jq 那行证明共享模块可编译；三个构建程序（`validate-input.jq`、`score.jq`、`build.jq`）由 `bin/apply.sh --dry-run` 针对真实 inbox 端到端跑通。

## 8. 升级

```
bin/upgrade.sh --source . --prefix /opt/proxy-manager --dry-run
bin/upgrade.sh --source . --prefix /opt/proxy-manager
```

升级只替换 `core/`、`schema/`、`platform/`、`bin/`、`lib/` 与 `VERSION`；`STATE_DIR`、`INBOX_DIR`、`PREFIX/config/package.conf` 与随包二进制保持不变。升级不重启 guard、timer 或 Xray；需要立即生效时显式 `systemctl restart` 对应 unit。事务、退出码与手工回滚见 `docs/UPGRADE.md`。

从旧布局（二进制写在 `/usr/bin/jq`、`/usr/local/bin/xray` 等系统路径）迁到包内目录不走 upgrade：upgrade 只换代码。按 §5 用同一份配置重跑

```
bin/install.sh --config PREFIX/config/package.conf --device DEVICE_ID --update-units
```

安装器会把已安装配置重渲染为 `$PREFIX/bin`、发布随包二进制、重渲染 unit 与 geo drop-in（`--update-units` 只在已渲染文件仍与安装记录一致时才替换）。旧布局写过的系统副本不再属于新记录，需要时请人工核对后删除。

## 9. 卸载

```
bin/uninstall.sh
```

它先整体校验 `state/installed.manifest`：任何一行缺少字段（旧的五字段格式）、owner 未知或身份字段不合法，都在停服务与删除之前拒绝并保留整份记录（退出码 7）。每台 unit 只有在 install id、owner、sha256、权限与 dev:ino 全部仍与记录一致时才被停止；不一致就不停服务、不删对象并保留记录（退出码 6）。停止后确认 `is-active`：`inactive`（rc 3）是正常结果，查询本身失败（其他非零）按失败处理（退出码 3），不会被当成"已停"。

随后只删除字节与权限仍匹配记录的文件，重载 systemd 并清理空目录。随包二进制（`$PREFIX/bin/{xray,jq,curl}` 与 `$PREFIX/share/xray`）随 `PREFIX` 一起删除；系统路径上的同名文件不在记录里，不会被碰。Xray 的 geo 资源 drop-in 同样按记录删除：只有它仍与安装记录一致时才移除，`xray.service.d` 目录也只在这次卸载后为空时才 `rmdir`；操作者自己放进去的其他 drop-in 不会被碰。`STATE_DIR`、`INBOX_DIR` 与 `config/package.conf` 保留，因此之后的安装可以沿用同一个 device id 与 applied 状态。操作者改过的文件留在原处并列出（退出码 5）。

## 10. 失败与回滚

每个写操作先留下足以判定当前状态的记录，再改文件；不确定时不假装成功。

- 安装：manifest 校验、键集合校验与可执行文件探测都在首次写入之前完成，失败即退出且不写入。锁本身需要一个已存在的文件，因此 `STATE_DIR` 与其空的 `apply.lock` 是唯一在锁外创建的对象（同样记入事务日志，锁拿不到时在回滚中删除）；其余一切都在锁内。取得 `state/apply.lock` 之后，目录创建、权限修改、每个新文件/替换文件、sync-mode 与状态写入、以及新建 unit 的 `enable --now` 都记录在事务日志里；任一步失败按逆序回滚（删新文件与新目录、恢复被替换字节与旧权限、停用本次启动的 unit、恢复被接管 unit 的 drop-in 与服务状态），回滚无法证明完成时会保留事务日志并明确报告。发布阶段只写不存在或字节相同的 **本安装已记录** 目标；字节相同但记录里没有的文件不会被自动收编，需要先人工删除（或显式 `--adopt-service` / `--adopt-base`）。唯一例外是配置迁移：已安装的 `config/package.conf` 与本次来源逐字节相同、只是缺少随包二进制路径的渲染时，安装器带备份替换它（失败按事务日志恢复原文），这也是旧布局就地迁移的路径。
- apply：`core/apply-v11.sh` 在替换运行期配置之前先落 `state/pending.json` 屏障，替换后用 `xray run -test` 与一次健康探测判定；失败时恢复上一份可用字节，无法确认时保留 pending 并写入明确的未确认状态。`pending=true` 期间不领取新发布。
- 升级：先备份到 `STATE_DIR/upgrade-backup/<token>/tree/` 并写 `manifest.before`，再逐文件替换；任一步失败按 `manifest.before` 回放、删除本次新增文件并重新哈希。退出码 0 成功、1 拒绝（除锁外未写）、2 已回滚并验证、3 回滚未确认（备份与两份 manifest 保留待查）。
- 拒绝类失败：`install.sh` 与服务脚本的 1 号退出码都在未改动状态下产生；出现 1 时应先修正前置条件，不要重复强制运行。
- 不可确认的回滚：不得当作已恢复处理。按保留的备份与 manifest 人工比对盘上字节，确认一致后再继续。

在不动线上主机的前提下做端到端演练：复制配置，把 `PREFIX`、`STATE_DIR`、`INBOX_DIR`、`LOG_DIR`、`SYSTEMD_UNIT_DIR`、`LOGROTATE_DIR`、`XRAY_ASSET_DIR`、`XRAY_ASSET_DROPIN`（连同上一条提到的二进制路径）指向临时目录，把 `SYSTEMCTL_BIN` 设为一个只记录参数的桩，依次执行 `bin/install.sh --config FILE --device test`、`bin/status.sh --json`、`bin/uninstall.sh`。临时 prefix 最终只应剩下 `state/`、`inbox/` 与 `config/package.conf`，drop-in 与它的空目录应被删除；桩的日志里应各出现一次 `daemon-reload`（安装与卸载各一次）。
