# 安装

本流程在一台带 systemd 的 Linux 主机上安装设备端包。前提是具有 root shell，且主机上已有 Xray unit；xray/jq/curl 与 geo 数据由包内 `vendor/` 提供，本包从不创建、启用或启动 Xray。

## 1. 包清单与安装顺序

四个归档由同一份源码树构建，归档名就是解开后的目录名。

| 归档名 | 解压目录 | 角色 | 安装在哪台机器 |
| --- | --- | --- | --- |
| `proxy-agent-linux-1.0.0.tar.gz` | `proxy-agent-linux-1.0.0/` | 设备包（agent） | Linux 设备 |
| `proxy-agent-android-1.0.0.tar.gz` | `proxy-agent-android-1.0.0/` | 设备包（agent） | Android 设备 |
| `proxy-agent-windows-1.0.0.zip` | `proxy-agent-windows-1.0.0/` | 设备包（agent） | Windows 设备 |
| `proxy-distributor-1.0.0.tar.gz` | `proxy-distributor-1.0.0/` | 控制端 | 控制端主机 |

安装顺序固定：先装三个 agent 包，最后装 `proxy-distributor`。agent 包负责建立 `<package>/inbox`、`<package>/state` 与发布方使用的锁；控制端第一轮要向这些目录发布并取锁，agent 未装好时第一轮直接失败。三个 agent 包之间没有先后要求。同一台机器既作控制端又作设备时，两个包解到各自独立的目录，互不覆盖。

控制端不需要 Ansible：它只用 `ssh` 与 `scp` 连设备，凭据是一对本机私钥/设备 `authorized_keys`，`known_hosts` 里要有每台设备的主机键（首次连接先核对指纹），目标端要给出 sudo 或 root 直接执行的规则（发布、取锁与 `bin/apply.sh` 都需要 root 权限）。

四个归档里三个设备包都自带二进制与 geo 数据，因此归档与安装占用如下（十进制近似值，--without-binaries 时安装占用回落为纯代码）：

| 包 | 归档 | 解压后安装占用 |
| --- | --- | --- |
| `proxy-agent-linux-1.0.0.tar.gz` | ≈41 MB | ≈126 MB（两个架构各一份二进制与 geo） |
| `proxy-agent-android-1.0.0.tar.gz` | ≈21 MB | ≈66 MB |
| `proxy-agent-windows-1.0.0.zip` | ≈29 MB | ≈81 MB |

## 2. 前置条件

主机必须提供：

- systemd 作为 PID 1，且 `systemctl` 可用（`systemctl --version`）。
- 一份 Xray unit。二进制随包交付：`vendor/linux/<arch>/` 已含 `xray`、`jq`、`curl` 与 `geoip.dat`、`geosite.dat`，`bin/install.sh` 默认把它们安装到 `XRAY_BIN`、`JQ_BIN`、`CURL_BIN` 与 `XRAY_ASSET_DIR`，不需要预先下载或另找 release；`--without-binaries` 时才回落到系统版本（此时这三者必须已存在）。交付配置期望：
  - 二进制位于 `XRAY_BIN`（默认 `/usr/local/bin/xray`），可执行；
  - geo 数据位于 `XRAY_ASSET_DIR`（默认 `/usr/local/share/xray`）；
  - unit 位于 `XRAY_UNIT`（默认 `xray.service`），已启用并在运行；
  - 配置位于 `XRAY_CONFIG`（默认 `/usr/local/etc/xray/config.json`），本包将接管它。unit 必须只读这一个文件；`core/apply.sh` 重写它，`platform/linux/reload.sh` 重启该 unit。
- `ss`（iproute2）、`timeout`、`flock`，位于配置中给出的绝对路径。`jq`、`curl` 默认由包内二进制提供；只有在使用 `--without-binaries`（沿用系统二进制）时才必须预先存在，且 `XRAY_ASSET_DIR` 下要有自己的 `geoip.dat`/`geosite.dat`。
- Xray 的 geo 资源通过 systemd drop-in 指向：安装器渲染 `XRAY_ASSET_DROPIN`（默认 `/etc/systemd/system/xray.service.d/10-proxy-manager-assets.conf`），内容为 `Environment="XRAY_LOCATION_ASSET=<XRAY_ASSET_DIR>"`，然后 `daemon-reload`。该文件已存在且内容不同时默认拒绝，`--update-units` 才覆盖；卸载只删本包记录、且字节未变的那一份。
- Xray 配置必须接受构建器输出的结构：`routing.rules`、`routing.balancers`、`observatory` 以及环回入站。`core/apply.sh` 在安装每个候选配置之前都用 `xray run -test` 证明它，因此不兼容的基础配置会 fail-closed，而不会被写入。

使用 `--without-binaries` 时，缺少任何工具应先安装（含 `XRAY_ASSET_DIR` 里的 geo 数据）；配置中指定的可执行文件不存在时安装器拒绝运行。包内二进制的版本与许可证见包根 `THIRD-PARTY-LICENSES.md`：Xray-core（MPL-2.0）、jq（MIT）、curl（MIT）、WinSW（MIT，仅 Windows 包使用）。

## 3. 放置与校验

把包解到目标 `PREFIX` 之外的任意目录，例如：

```
tar -xzf proxy-agent-linux-1.0.0.tar.gz -C /root
cd /root/proxy-agent-linux-1.0.0
```

bundle 自带校验：`MANIFEST.sha256` 列出每个 payload 文件的 sha256 与权限。`bin/install.sh` 校验全部条目，任何不一致都拒绝，manifest 未列出的 payload 文件同样拒绝。

## 4. 配置

```
cp config/package.conf.example /root/package.conf
chmod 600 /root/package.conf
```

编辑 `/root/package.conf`：

- `PREFIX` — 包的安装位置。由安装器创建，不能是 `/`、`/usr`、`/etc`、`/var`、`/opt`、`/root` 或 `/home`。
- `STATE_DIR`、`INBOX_DIR`、`LOG_DIR` — 通常位于 `PREFIX` 之下；以 0700 创建，必须保持 root 所有。
- `XRAY_BIN`、`XRAY_CONFIG`、`XRAY_UNIT` — 必须与第 2 步中已有的 Xray 安装一致。
- `XRAY_ASSET_DROPIN` — Xray 的 geo 资源 drop-in，默认 `/etc/systemd/system/xray.service.d/10-proxy-manager-assets.conf`；只在 Xray 单元不在 `SYSTEMD_UNIT_DIR/xray.service` 时需要改。
- `UNIT_PREFIX` — 命名本包自有的三个 unit。
- 其余工具路径与上限通常无需修改。

文件必须 root 所有、权限 0600 或 0400。安装器拒绝其他属主或权限、未知键、重复键以及超出允许字符集的值。`config/package.conf.schema.json` 记录同一组键；`bin/install.sh` 把它与 `lib/paths.sh` 对比，两者不一致时拒绝安装。

## 5. 安装

```
bin/install.sh --config /root/package.conf --device DEVICE_ID
```

默认同时安装包内二进制（`--with-binaries`）。使用 `--without-binaries` 回到只用系统二进制的旧行为；当目标位置已有不同内容的二进制时，默认拒绝，显式 `--replace-binaries` 才覆盖。

`DEVICE_ID` 会一次性写入 `STATE_DIR/device-id`（0600）。后续运行必须使用同一个 id；`devices.json` 中本机条目必须是这个值。

安装器按顺序执行：

1. 校验 bundle manifest（内容、权限，且无未列出文件）；
2. 按 schema 检查配置的键集合；
3. 在配置的路径上探测 `systemctl`、`ss`、`timeout`、`flock`（用 `--with-binaries` 时不再要求预置 Xray/jq/curl）；
4. 创建 `PREFIX`、`STATE_DIR`、`INBOX_DIR` 与 `LOG_DIR`；
5. 发布 `config/package.conf`（0600），不覆盖不同内容的同名文件；
6. 发布 payload，不同内容不覆盖（`vendor/` 是二进制来源，不复制进 `PREFIX`）；
7. 安装包内 `xray`、`jq`、`curl` 与 geo 数据到 `XRAY_BIN`、`JQ_BIN`、`CURL_BIN`、`XRAY_ASSET_DIR`，并运行 `xray version` / `jq --version` 自检；
8. 写入 device id；
9. 渲染三个 unit 与 logrotate 片段；
10. 渲染 Xray geo 资源 drop-in（`XRAY_ASSET_DROPIN`，不存在则创建其目录；内容不同需 `--update-units`）；
11. 把每个已发布文件（含 drop-in）记录进 `state/installed.manifest`；
12. 执行 `systemctl daemon-reload`。

它不启用也不启动任何东西。同一份 bundle 配同一份配置重跑是幂等的。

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

控制端把 `snapshot.json`、`rules.json`、`devices.json` 及其引用的片段写入 `INBOX_DIR`，最后创建 `INBOX_DIR/.ready`。timer 启动 `UNIT_PREFIX-apply.service`，它执行 `bin/apply.sh --published`。apply 只领取一次 `.ready`，校验全部输入、采样节点、构建候选、用 `xray run -test` 证明它、安装、reload Xray 并做一次健康探测。

检查结果：

```
bin/status.sh
bin/status.sh --json
```

`applied_snapshot_id` 是生效快照，`last_result` 为 `applied`、`applied-degraded`、`skipped` 或失败码，`pending` 必须为 `false`。`pending=true` 表示某次 apply 未结算；在它收敛之前不要发布新的 bundle。

不写任何文件的手工演练：

```
bin/apply.sh --dry-run --out /root/candidate.json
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
bin/upgrade.sh --source . --prefix /opt/proxy-package --dry-run
bin/upgrade.sh --source . --prefix /opt/proxy-package
```

升级只替换 `core/`、`schema/`、`platform/`、`bin/`、`lib/` 与 `VERSION`；`STATE_DIR`、`INBOX_DIR` 与 `PREFIX/config/package.conf` 保持不变。升级不重启 guard、timer 或 Xray；需要立即生效时显式 `systemctl restart` 对应 unit。事务、退出码与手工回滚见 `docs/UPGRADE.md`。

## 9. 卸载

```
bin/uninstall.sh
```

它禁用并停止自己渲染的三个 unit，只删除字节与权限仍匹配 `state/installed.manifest` 的文件，重载 systemd 并清理空目录。Xray 的 geo 资源 drop-in 同样按记录删除：只有它仍与安装记录一致时才移除，`xray.service.d` 目录也只在这次卸载后为空时才 `rmdir`；操作者自己放进去的其他 drop-in 不会被碰。`STATE_DIR`、`INBOX_DIR` 与 `config/package.conf` 保留，因此之后的安装可以沿用同一个 device id 与 applied 状态。操作者改过的文件留在原处并列出。

## 10. 失败与回滚

每个写操作先留下足以判定当前状态的记录，再改文件；不确定时不假装成功。

- 安装：manifest 校验、键集合校验与可执行文件探测都在首次写入之前完成，失败即退出且不写入。发布阶段只写不存在或字节相同的目标，不同内容不覆盖；中途失败会保留已发布文件，但不会写入 `installed.manifest`，状态是"未记录的部分安装"——修好原因后重跑同一条命令即可（相同内容被接受，幂等）。
- apply：`core/apply.sh` 在替换运行期配置之前先落 `state/pending.json` 屏障，替换后用 `xray run -test` 与一次健康探测判定；失败时恢复上一份可用字节，无法确认时保留 pending 并写入明确的未确认状态。`pending=true` 期间不领取新发布。
- 升级：先备份到 `STATE_DIR/upgrade-backup/<token>/tree/` 并写 `manifest.before`，再逐文件替换；任一步失败按 `manifest.before` 回放、删除本次新增文件并重新哈希。退出码 0 成功、1 拒绝（除锁外未写）、2 已回滚并验证、3 回滚未确认（备份与两份 manifest 保留待查）。
- 拒绝类失败：`install.sh` 与服务脚本的 1 号退出码都在未改动状态下产生；出现 1 时应先修正前置条件，不要重复强制运行。
- 不可确认的回滚：不得当作已恢复处理。按保留的备份与 manifest 人工比对盘上字节，确认一致后再继续。

在不动线上主机的前提下做端到端演练：复制配置，把 `PREFIX`、`STATE_DIR`、`INBOX_DIR`、`LOG_DIR`、`SYSTEMD_UNIT_DIR`、`LOGROTATE_DIR`、`XRAY_ASSET_DIR`、`XRAY_ASSET_DROPIN`（连同上一条提到的二进制路径）指向临时目录，把 `SYSTEMCTL_BIN` 设为一个只记录参数的桩，依次执行 `bin/install.sh --config FILE --device test`、`bin/status.sh --json`、`bin/uninstall.sh`。临时 prefix 最终只应剩下 `state/`、`inbox/` 与 `config/package.conf`，drop-in 与它的空目录应被删除；桩的日志里应各出现一次 `daemon-reload`（安装与卸载各一次）。
