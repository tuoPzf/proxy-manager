# proxy-manager v1.1.0 交付说明

版本 1.1.0 · 交付日期 2026-12-06 · 对象：甲方（订阅 URL 由甲方提供）

本文说明本版交付包的内容、安装顺序、验证结果与已知限制。文中结论以本轮实测输出和审计记录为据；未验证的项目在第 6 节单列，不作推断。

## 1. 交付物与校验

六个归档文件，配合同目录的 `SHA256SUMS` 一并交付。

| 归档 | SHA256 |
|---|---|
| `proxy-agent-android-1.1.0.tar.gz` | `99f2e926ede58fb3f76d03fe09a361332e7108a5fcf5bef417cf399f52c7901d` |
| `proxy-agent-linux-1.1.0.tar.gz` | `08fe54e05704d1400c6feb0e3e53369274df866cc5b4fb00c5f3a8b86852385f` |
| `proxy-distributor-1.1.0.tar.gz` | `3e6e5118e29c8ec2117734168f69ce3ba0466f6aa3c877e5b69b11f15de040f2` |
| `proxy-egress-1.1.0.tar.gz` | `f05b38f4ddcb6ae0f0d06f16ea5bb7294d7e266a7f8cd346313bbe70ee0263e0` |
| `proxy-relay-1.1.0.tar.gz` | `a987b0ac78bcbfe09facacb0fe98db47aeced55ce4439f0c698a489911fde003` |
| `proxy-agent-windows-1.1.0.zip` | `4777799d85747e55b1b906a61c5549c3bf7b5f073e61104b4ecfafc1eb18e85f` |

**校验方式**：在与 `SHA256SUMS` 同目录执行 `sha256sum -c SHA256SUMS`，本轮结果 6/6 通过。各包内另有 `build.sh` 生成的 `MANIFEST.sha256` 与 `MANIFEST.json`，供安装与自检使用。

**归档不可复现**：tar/gzip 会写入打包时间戳，同一份源码重新构建会得到不同 sha。交付与验收一律以本组 SHA256 为准，不要用“重新构建后 sha 不同”判断包内容是否被改动。

## 2. 各包分工与前置条件

| 包 | 角色 | 前置条件 |
|---|---|---|
| `proxy-distributor` | 控制端：拉取订阅、评分、构建快照、经 SSH 发布到设备、收集 apply 回执 | Linux + python3 + jq + 到设备的 SSH 免密（或指定 key）；一份订阅 URL |
| `proxy-agent-linux` | Linux 设备端：接管或创建 Xray unit，领取并应用快照 | root + systemd；随包自带 xray/jq/curl，不再写入系统 `/usr/bin` |
| `proxy-agent-android` | Android 设备端：guard 守护、领取/应用、防火墙校验 | root + Magisk + busybox；透明代理需设备支持 iptables |
| `proxy-agent-windows` | Windows 设备端：WinSW 服务托管、领取/应用 | 管理员权限 + PowerShell 5.1 |
| `proxy-relay`（可选） | 中转落地：xray SS2022，仅开放 TCP/443 出站 | Linux + nft + ss + 一个可用端口（默认请自选 ≥1024） |
| `proxy-egress`（可选） | 控制端专用订阅出口（回环 SOCKS5），443 走 relay、其它端口走本机 agent | Linux + systemd + jq；依赖 distributor 配置中的 `relay.profiles` |

除控制端与至少一台设备端外，relay 与 egress 均为可选项；只用前四个包即可完成“订阅 → 快照 → 设备应用”的闭环。

## 3. 安装顺序

1. **控制端**装 `proxy-distributor`：
   `sh install.sh --subscription-file <url.txt> --device 'id=...,platform=...,host=...,port=...,user=...,key=...,sudo=yes'`
   `--device` 可重复多次；正式执行前先加 `--dry-run` 看计划。
2. **各设备端**按各自 `docs/INSTALL.md` 安装。Linux/Android 装完即进入领取循环；Windows 装完**必须手动启动 supervisor**，否则不会领取任务。
3. **（可选）** 中转 VPS 装 `proxy-relay`，把生成的 profile 写入控制端配置 `relay.profiles.<name>`。
4. **（可选）** 控制端本机装 `proxy-egress`：`sh install.sh --profile <name> --port 20808 ...`，再把控制端 `sources.egress` 指向 `127.0.0.1:20808`。
5. **发起一轮发布**：`systemctl start proxy-distributor`。该 unit 为 oneshot，跑完自动结束。

## 4. 测试结果（本轮实际数字）

| 套件 | 结果 |
|---|---|
| common | 1030 PASS |
| linux | 434 PASS |
| android（`V11_MKSH=` 指定 mksh 运行） | 1182 PASS |
| windows | 762（包内 768）条结构断言 PASS，**无 PowerShell 运行时** |
| distributor | ctl 88 / publish 210 / allow 23 / root 78 / cleanup 119 / relay 46 |
| relay（包内 shell 测试） | 102 项通过 |
| egress（包内 shell 测试） | 124 项通过 |

以上为源码级与包内测试结果，不等同于真机全流程验证；真机覆盖面见第 6 节。

## 5. 已满足的交付要求

- **干净机可安装**：linux 默认把随包 jq/curl/xray 装到 `$PREFIX/bin`，不要求覆盖系统 `/usr/bin/*`；android 默认只豁免系统 UID 段；windows 默认安装根为 `C:\ProgramData\proxy-manager`，服务名冲突时直接拒绝，不接管外来服务。
- **零旧架构依赖**：源码与解包树中 `/opt/proxy-package`、`/data/adb/phone-services`、`LEGACY_PACKAGE_ROOTS`、`state/adopt`、`services.json` 出现次数均为 0（旧架构专名检测代码已删除）。
- **无个人信息**：运营者姓名/账号、自有域名、审计轮次标记、真实 IP、tailnet 节点地址与订阅 token 在源码与包内均为 0；仅保留第三方 curl 许可文本中的作者邮箱（上游版权声明）。
- **冗余清理**：已删除未使用的 `lib/sshd.sh`、windows 接管链（约 500 行）及未用参数；跨包 `contract/*` 副本属“每个包自包含”的设计取舍，未合并。
- **审计**：默认模型 reviewer 对六个包分别出具 PASS WITH NOTES；运行态（v71）同样为 PASS WITH NOTES。

## 6. 未满足或未验证项（交付时必须知悉）

1. Windows 仅有静态结构测试，未在真机执行安装、升级、卸载与崩溃恢复；首装后必须手动启动 supervisor。
2. 归档不可复现，交付以本组 SHA256 为准；不要用“重新构建后 sha 不同”判断内容变化。
3. relay 只承载 TCP/443；不传 `--allow-cidr` 时没有来源过滤（默认如此）。
4. egress 的 `status.sh` 成功只覆盖“服务 active + 回环监听 + profile 可读”，不证明出口 IP 或订阅链路；回滚前必须定位本次事务目录，无法确认就停手。
5. relay/egress 的事务备份含旧配置与密钥，需按敏感数据保管；备份不自动轮转。
6. 设备 `state/installed.manifest` 历史上有过对齐写入；若要求“记录只能由事务写入”，需重新安装。
7. 手机 guard 每 tick 仍有约 1.4 秒的进程/套接字扫描开销（tick 已调至 120 秒；继续优化的收益不成比例）。

## 7. 卸载与回滚

- 各包均提供 `uninstall.sh`；relay/egress 需加 `--purge-logs` 才删除日志与账号。卸载按受管清单逐文件核验，未知文件保留不动。
- 反向恢复点为安装时生成的事务备份：`/var/lib/<pkg>/backups`、`state/upgrade-backup`，以及各包 `docs/` 中的回滚章节。
- egress 与 relay 的回滚必须先确认本次事务目录归属，再逐步恢复；无法确认事务边界时停止操作并保留现场。
