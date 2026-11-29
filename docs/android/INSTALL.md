# 安装

在一台已 root、带 Magisk 的 Android 设备上从零安装设备端包。以下命令都在 `su` shell 中执行。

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

四个归档里三个设备包都自带二进制与 geo 数据，因此归档与安装占用如下（十进制近似值，`--without-binaries` 时安装占用回落为纯代码）：

| 包 | 归档 | 解压后安装占用 |
| --- | --- | --- |
| `proxy-agent-linux-1.0.0.tar.gz` | ≈41 MB | ≈126 MB |
| `proxy-agent-android-1.0.0.tar.gz` | ≈21 MB | ≈66 MB |
| `proxy-agent-windows-1.0.0.zip` | ≈29 MB | ≈81 MB |

二进制版本与许可证见包根 `THIRD-PARTY-LICENSES.md`：Xray-core（MPL-2.0）、jq（MIT）、curl（MIT）、WinSW（MIT，仅 Windows 包使用）。

## 2. 前置条件

本包不安装 Magisk、不安装 BusyBox，也不编译 Xray（xray/jq 与 geo 数据随包交付）；也不改 SELinux 策略。以下条件必须自己先满足。

### 2.1 root 与 SELinux

- 所有入口都调用 `require_root`，非 uid 0 直接拒绝；`/data/adb` 必须可写。
- SELinux 处于 `enforcing` 时，本包不写 sepolicy、不调 `magiskpolicy`。guard 必须在 Magisk 的 su 域（通常是 `u:r:magisk:s0`）里执行，该域已被 Magisk 放开 `iptables`/`ip`/`sysctl` 与绑定 socket 的权限。换成受限域时数据面会以 EPERM 失败，`logs/guard.log` 里是 `transparent data plane ... failed`，`dmesg | grep avc` 能看到拒绝记录——这是环境问题，包内无法兜住。

先做只读确认，全部有输出再继续：

```
su -c 'id -u; getenforce'
su -c 'iptables -t nat -L -n >/dev/null && echo iptables-ok'
su -c 'ip6tables -t nat -L -n >/dev/null && echo ip6tables-ok'
su -c 'sysctl net.ipv4.conf.all.route_localnet'
su -c 'ip rule show'
```

### 2.2 BusyBox applet

Magisk BusyBox 提供全部 shell 工具（本包不依赖 toybox 之外的实现，`system/bin` 的 toybox 只用于 `iptables`/`ip`/`sysctl` 这类系统工具）。运行期实际用到的 applet：

```
awk cat chgrp chmod chown cmp cp cut date dirname find flock grep head id
mkdir mktemp mv readlink realpath rm rmdir sed setsid sha256sum sleep sort
stat sync tail timeout tr wc
```

`bin/install.sh` 会枚举 `bb --list` 并强制检查其中一部分，还会对 `mv -nT`、`mv -fT`、`flock -n`、`setsid`、`timeout -k`、`stat -c`、`mktemp -d` 做能力自检（applet 存在但选项被裁剪也算失败），任何一项缺失都拒绝安装并打印 `tool capability check failed: <项>`。

```
su -c '/data/adb/magisk/busybox --list | grep -x -e flock -e setsid -e timeout -e sha256sum -e realpath'
```

### 2.3 Xray 二进制与 geo 数据

二进制随包交付，不需要下载：`vendor/android/arm64/` 已含 `xray`、`jq`、`geoip.dat`、`geosite.dat`。`bin/install.sh` 默认把它们安装到 `XRAY_BIN`、`JQ_BIN` 与 `XRAY_ASSET_DIR`；目标已存在不同内容时默认拒绝，`--replace-binaries` 覆盖，`--without-binaries` 回到只用手工放置的二进制。

- 版本：包内副本对应上游 `XTLS/Xray-core` 的正式 release（Android arm64 构建）与 `jqlang/jq` 的 arm64 构建，具体版本记录在 `THIRD-PARTY-LICENSES.md`（Xray-core MPL-2.0、jq MIT）。
- 校验：安装器对包内 xray 做可执行位、ELF 与 `xray version` 自检，落位后仍可用下面命令复核：

```
su -c 'sha256sum /data/adb/phone-services/proxy/xray'
su -c '/data/adb/phone-services/proxy/xray version'   # 首行形如 Xray <version> ...
```

- 位置：二进制与 `geoip.dat`、`geosite.dat` 放在**同一个目录**（默认 `/data/adb/phone-services/proxy/`）。`XRAY_ASSET_DIR` 就是 `XRAY_BIN` 的所在目录；`lib/paths.sh` 据此导出 `XRAY_LOCATION_ASSET`，`bin/apply.sh` 的 `xray run -test`、`reload.sh` 启动的 `xray run` 与 `seed-base.sh` 的自检都在该环境里执行。
- geo 数据：`geoip.dat`/`geosite.dat` 随包交付，同样用 sha256 比对。本包自己生成的规则只用字面 domain/IP 列表，不引用 `geoip:`/`geosite:`；这两个文件只有在 base config 或 owner 规则里出现 geo 类别时才必需。缺文件不会被静默忽略：`seed-base.sh` 的 `xray run -test` 不通过就不会生成 base config。

### 2.4 其余二进制与系统工具

- `jq` 二进制随包交付（默认 `/data/adb/phone-services/bin/jq`），装完自检：

```
su -c '/data/adb/phone-services/bin/jq --version'
```

- 手机 sshd（可选）：二进制、配置与库目录已由手机自己的方案提供。本包只按配置拉起它，从不改写 `sshd_config`；端口取配置键 `SSHD_PORT`，留空时取 `sshd_config` 的 `Port`，两者都拿不到就记 `sshd=port-unknown` 并且不拉起（不会猜端口）。
- `system/bin` 中必须有 `sh`、`ss`、`curl`、`iptables`、`ip6tables`、`ip`、`sysctl`；安装器逐个检查。

## 3. 放置与校验

本文只讲 Android 设备包。把 `proxy-agent-android-1.0.0.tar.gz` 解到 `PREFIX` 之外的任意目录，例如：

```
tar -xzf proxy-agent-android-1.0.0.tar.gz -C /data/local/tmp
cd /data/local/tmp/proxy-agent-android-1.0.0
```

`MANIFEST.sha256` 每行是 `sha256 权限 相对路径`，列出全部 payload；`bin/install.sh` 逐个校验内容与权限，并拒绝 manifest 未列出的文件。它和 `sha256sum -c` 的单字段格式不同，用 `bin/install.sh` 校验即可。

## 4. 配置

```
cp config/android.conf.example /data/local/tmp/android.conf
chmod 600 /data/local/tmp/android.conf
```

按本机实际路径修改：

- `PHONE_ROOT`、`PREFIX`、`STATE_DIR`、`INBOX_DIR`、`LOG_DIR`：后四个必须在 `PHONE_ROOT` 之下；
- `XRAY_BIN`、`JQ_BIN`、`BUSYBOX_BIN`、`SYSTEM_BIN`；
- `SERVICE_D_DIR`（Magisk 为 `/data/adb/service.d`）与 `HOOK_NAME`；
- `SSHD_BIN`、`SSHD_CONFIG`、`SSHD_LIB`、`SSHD_PORT`：后一个可留空，空表示读 `sshd_config` 里的 `Port`；声明了就优先用它。两者都拿不到端口时 guard 记 `sshd=port-unknown` 且不拉起 sshd。
- 四个监听端口、`FW_*` 标记/表/优先级与别名端口；
- `EXEMPT_UIDS`、`EXEMPT_DESTS`；
- 其余超时与探针窗口一般不需要改。

配置文件必须 root 所有、0600 或 0400。缺键、未知键、重复键、越界值或含非法字符的值都会被拒绝——`SSHD_PORT` 是唯一可以缺省或留空的键。装好后这份文件位于 `PREFIX/config/android.conf`，之后以安装副本为准。

## 5. 安装

```
bin/install.sh --config /data/local/tmp/android.conf --device DEVICE_ID
```

`DEVICE_ID` 写入 `STATE_DIR/device-id`（0600），之后不可改成别的设备；`devices.json` 中本机条目必须使用同一个 id。

安装器按顺序执行：

1. 按 `MANIFEST.sha256` 校验内容、权限，并拒绝未列出的文件；
2. 比较 `lib/paths.sh` 的键集合与 `config/android.conf.schema.json`；
3. 检查配置的二进制与系统工具，执行 BusyBox 能力自检；
4. 创建 `PREFIX`、`STATE_DIR`、`INBOX_DIR`、`LOG_DIR`；
5. 发布 `config/android.conf`（0600，不覆盖不同内容）；
6. 发布 payload（不同内容不覆盖，替换是 upgrade 的职责）；
7. 写入 device-id；
8. 渲染 `SERVICE_D_DIR/HOOK_NAME.sh`（0755 root:root）；
9. 记录 `STATE_DIR/installed.manifest`；
10. 结束。

它不启动 guard 或 Xray。同一份 bundle 重跑是幂等的。

## 6. 启动

### 6.1 生成基础配置

全新设备（从未跑过旧体系）：

```
/data/adb/phone-services/package/platform/android/seed-base.sh --skeleton
```

从旧体系迁移时用不带 `--skeleton` 的模式，它会从旧 generation 复制并改写日志路径；输出一行 `seeded`、`unchanged` 或 `refused:<原因>`。骨架配置会先用 `xray run -test` 自检，通过后才成为 `STATE_DIR/base-config.json`。

### 6.2 启动 guard

两条等效路径：

```
sh /data/adb/service.d/proxy-package.sh
```

或重启手机，`service.d` 在 `late_start` 自动拉起。guard 会先建数据面，再启动 Xray；收件箱（inbox）为空时只维持健康检查。

## 7. 验证

```
/data/adb/phone-services/package/bin/status.sh
/data/adb/phone-services/package/bin/status.sh --json
```

期望 `xray=running`、`firewall=ok`、`pending=false`，`guard_lock=busy` 表示 supervisor 在运行。`sshd_port` 显示 `SSHD_PORT` 或 `sshd_config` 里的端口；显示 `unknown` 表示两处都没有可用端口，此时 `sshd_listening=unknown`，属预期状态而不是故障。

`bin/status.sh` 只读：不启动、不停止、不改配置。

控制端不需要 Ansible，用 `ssh`/`scp` 把 `snapshot.json`、`devices.json`、`rules.json` 写入 `INBOX_DIR`，最后创建 `INBOX_DIR/.ready`。guard 领取后调用 `bin/apply.sh`，校验、采样、构建、`xray run -test`、替换配置、reload、健康探测。

查看结果：

```
/data/adb/phone-services/package/bin/status.sh
```

`applied_snapshot_id` 是生效快照，`last_result` 为 `applied` 或 `applied-degraded`，`pending` 必须为 `false`。`pending=true` 时先结算事务，不要发布下一份。

不写任何文件的演练：

```
/data/adb/phone-services/package/bin/apply.sh --dry-run --device DEVICE_ID --inbox INBOX_DIR
```

静态检查：

```
for f in bin/*.sh lib/*.sh core/*.sh platform/android/*.sh platform/android/legacy/*.sh; do
    sh -n "$f" || exit 1
done
jq -e 'type' config/android.conf.schema.json core/sample-example.json schema/*.json >/dev/null
jq -n -L core -jr 'include "canonical-json"; 1' >/dev/null
```

离线演练：复制配置，把 `PHONE_ROOT`、`PREFIX`、`STATE_DIR`、`INBOX_DIR`、`LOG_DIR`、`SERVICE_D_DIR` 指向临时目录，`XRAY_BIN` 等指向可执行桩，依次跑 `bin/install.sh --config FILE --device test`、`bin/status.sh --json`、`bin/uninstall.sh`。沙箱里只应留下 `state/`、`inbox/`、`logs/`、`config/android.conf` 与（若被改过）钩子。

真机上的 mksh、Magisk service.d、iptables/ip6tables 与 Xray 行为必须单独验证。

## 8. 升级

```
bin/upgrade.sh --source . --prefix /data/adb/phone-services/package --dry-run
bin/upgrade.sh --source . --prefix /data/adb/phone-services/package
```

升级只替换代码树，`STATE_DIR`、`INBOX_DIR`、`LOG_DIR`、device-id 与 `PREFIX/config/android.conf` 保持不变；service.d 钩子只在字节仍为上次渲染结果时刷新。升级不重启 guard 或 Xray。事务、退出码与手工回滚见 `docs/UPGRADE.md`。

## 9. 卸载

```
/data/adb/phone-services/package/bin/uninstall.sh
```

它只删除 `state/installed.manifest` 中哈希与权限仍匹配的文件；先删除仍在字节上匹配记录的 service.d 钩子，并让 firewall 移除本包记录过构建的数据面。`STATE_DIR`、`INBOX_DIR`、`LOG_DIR`、device-id 与 `config/android.conf` 保留。被改过的文件留在原处并列出。手机 sshd 不会被停止或发信号。

卸载依赖安装记录：连字节未变的 service.d 钩子也会在每次（含幂等）重装时刷新进 `installed.manifest`，因此重装后卸载仍能删除它；被外部修改的文件不会被删除，只留在原处并列出。

## 10. 失败与回滚

每个写操作都先留下足以判定"当前处于哪一态"的记录，再改文件；不确定时不假装成功。

- 安装：`MANIFEST.sha256` 在写任何东西之前校验；`publish_file` 只写不存在或字节相同的目标，不同内容不覆盖。中途失败会退出非 0 并保留已发布的文件，但不会写入 `installed.manifest`，因此状态是"未记录的部分安装"——修好原因后重跑同一条命令即可（相同内容被接受，幂等）。
- 升级：`bin/upgrade.sh` 先把当前代码树备份到 `STATE_DIR/upgrade-backup/<token>/`，并在 `STATE_DIR/upgrade.json` 写入 in-progress 事务，然后才逐文件替换；失败按 `manifest.before` 回放。退出码 `0` 成功、`1` 拒绝（未写）、`2` 已回滚、`3` 回滚未确认（备份与两份 manifest 留在原处，需人工处理）。`state/`、`inbox/`、`logs/`、device-id、`config/android.conf` 不参与升级，也不会被升级回滚。
- 发布（apply）：替换 base config 之前会落 `state/pending.json` 屏障，然后 reload、健康探测。失败时回滚到 `state/last-good.json` 并写 `last_result=rolled-back`；如果连回滚本身都无法确认（配置已换、reload 失败、文件又被第三方改动），写 `last_result=rollback-unconfirmed` 且**保留 pending**：此时不要发布下一份，先按 `state/pending.json` 里记录的 `last_good_sha256`/`candidate_sha256` 与当前 `base-config.json` 的实际 sha256 对照，确认盘上是哪一份，再人工收敛。
- 卸载：只删哈希与权限仍匹配安装记录的文件，被改过的留在原处并列出；`STATE_DIR`、`INBOX_DIR`、`LOG_DIR`、device-id 与 `config/android.conf` 保留。要彻底回到干净基线，在确认 guard 已停、数据面已移除后手工删掉 `PREFIX`——这一步本包不做，也不会自动做。
- 数据面：firewall 记录了自己建立的 iptables 链、ip rule、路由表与改动前的 sysctl 原值；`uninstall.sh` 与 `firewall.sh remove` 只撤自己记录过的东西，别人的规则不动。
- sshd：端口不可知（`SSHD_PORT` 空且 `sshd_config` 里没有可用 `Port`）时只记一次 `sshd=port-unknown`，不启动也不报故障；本包对 sshd 只拉起、不接管、不发信号。
