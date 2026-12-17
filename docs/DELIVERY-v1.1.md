# proxy-manager v1.1.1 交付说明

版本 1.1.1 · 交付日期 2026-12-17 · 对象：甲方（订阅 URL 由甲方提供）

本文说明本版交付包的内容、安装顺序、验证结果与已知限制。文中结论以本轮实测输出和源码/包验证为据；未验证的项目在第 7 节单列，不作推断。

## 1. 交付物与校验

六个归档文件，配合同目录的 `SHA256SUMS` 一并交付。

| 归档 | SHA256 |
|---|---|
| `proxy-agent-android-1.1.1.tar.gz` | `2fc3a159ac269c031086c5dc0c4eb0ffedd604cfb5e56aae7cb99a82341a125e` |
| `proxy-agent-linux-1.1.1.tar.gz` | `2eaf89834193ec122169556925803ad08825150a814d1f9d21d1c5269da3d59d` |
| `proxy-distributor-1.1.1.tar.gz` | `2697a771aa147ff12ad2c8114abdf2ef19d6b9ea5ca086fd17f4fc42fff7f22e` |
| `proxy-egress-1.1.1.tar.gz` | `8c259f5d4bda415d73a852f7573b5e7508039a581c691d2e68a91a511b3d61b4` |
| `proxy-relay-1.1.1.tar.gz` | `c377330de5df7ca2c84413c6a49dedede23af169e84aa743839f2a3523693325` |
| `proxy-agent-windows-1.1.1.zip` | `7014403d14f53bd4c08b5ae8b22f6e13881ad40ae43c2a331950cecd949b2c3a` |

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

## 4. 1.1.1 健康检查变更

本版改动集中在三个设备端的逐成员健康探测，统一规则如下：

- **逐成员探测**：单个临时 Xray 实例为每个成员建立独立的回环 SOCKS inbound；relay 成员按 `dialerProxy` 将中转 hop 一并纳入探测。单成员失败不影响同池其它成员。
- **阈值与失败语义**：最低可用成员数初始为 `1→1、2→1、3→2、4→2`，达到阈值即通过；低于阈值返回退出码 1 并回滚。可证明的 fail-closed 空池返回退出码 2，状态为 `applied-degraded`。
- **并发与超时**：worker 数由 `HEALTH_PROBE_WORKERS` 控制，默认 2，范围 1..8；超时预算覆盖预处理、端口选择、Xray 启动与探测。
- **输出与证据**：保留 `HEALTH/POOLS/PROTECTED/UNVERIFIED`，新增逐成员 `MEMBER` 行与逐池 `SITE` 行。设备端失败/降级证据写入各自 `state/diagnostics/health-last.log`；guard 只读 tick 不写入该日志。
- **Android**：本轮补齐 Android 事务证据。

distributor、relay、egress 本轮未改源码。

## 5. 测试结果（本轮实际数字）

| 套件 | 结果 |
|---|---|
| common | 1030 PASS |
| linux | 含 vendor 的完整交付树 444/444 PASS；无 vendor 的仓库树 435/436，唯一失败项 `install-replace-binaries/bin/vendor-present`（环境项，缺 vendor） |
| android | 1176/1177 PASS；本机无 mksh，唯一失败项 `lock-shell-mksh/mksh/available`（环境项，安装 mksh 后可全过） |
| windows | 775 条结构断言 PASS，**无 PowerShell 运行时** |
| distributor | ctl 88 / publish 210 / allow 23 / root 78 / cleanup 119 / relay 46（本轮未改源码，沿用既有数字） |
| relay | 本机 fault-injection ok=99 fail=3（与 root/crontab/挂载环境相关，源码未改）；包内 102 项沿用 |
| egress | 本机 fault-injection ok=120 fail=2（与 root/crontab/挂载环境相关，源码未改）；包内 124 项沿用 |

以上为源码级与包内测试结果，不等同于真机全流程验证；真机覆盖面见第 7 节。

## 6. 已满足的交付要求

- **干净机可安装**：linux 默认把随包 jq/curl/xray 装到 `$PREFIX/bin`，不要求覆盖系统 `/usr/bin/*`；android 默认只豁免系统 UID 段；windows 默认安装根为 `C:\ProgramData\proxy-manager`，服务名冲突时直接拒绝，不接管外来服务。
- **零旧架构依赖**：源码与解包树中 `/opt/proxy-package`、`/data/adb/phone-services`、`LEGACY_PACKAGE_ROOTS`、`state/adopt`、`services.json` 出现次数均为 0（旧架构专名检测代码已删除）。
- **无个人信息**：运营者姓名/账号、自有域名、审计轮次标记、真实 IP、tailnet 节点地址与订阅 token 在源码与包内均为 0；仅保留第三方 curl 许可文本中的作者邮箱（上游版权声明）。
- **冗余清理**：已删除未使用的 `lib/sshd.sh`、windows 接管链（约 500 行）及未用参数；跨包 `contract/*` 副本属“每个包自包含”的设计取舍，未合并。
- **本轮验证**：六包重新构建并按本轮 `SHA256SUMS` 校验；三设备端测试结果见第 5 节，distributor/relay/egress 源码未改。
- **真机升级验证**：四台设备（两台 Linux、一台 Android、一台 Windows）已完成 1.1.0→1.1.1 代码升级并做只读验证：升级前 dry-run 计划与变更数、升级返回码与 `upgrade.json`/事务回执、`VERSION` 与设备端清单版本、变更文件 SHA 与包内容一致、`active` 与 `applied` 保持不变、无 pending/claim/freeze、服务与 xray 进程及加载配置未变、升级临时目录与锁已清理。其中 Linux 端提示 unit 模板差异，未执行 `install --update-units`；Android 与一台 Linux 首次升级遇到 `apply.lock` 被周期任务占用，未写入即退出，随后等到锁释放并加 `--locked` 重试成功。
- **本轮范围限制**：distributor/relay/egress 未重新部署，未发起新一轮发布，未改 timer、服务启停、配置或池规则。

## 7. 未满足或未验证项（交付时必须知悉）

1. Windows 仅有静态结构测试，完整安装/卸载/崩溃恢复仍非自动化验证；1.1.1 升级已在真机执行并验证（版本、清单、变更文件 SHA、服务与进程未变）；首装后必须手动启动 supervisor。
2. 归档不可复现，交付以本组 SHA256 为准；不要用“重新构建后 sha 不同”判断内容变化。
3. relay 只承载 TCP/443；不传 `--allow-cidr` 时没有来源过滤（默认如此）。
4. egress 的 `status.sh` 成功只覆盖“服务 active + 回环监听 + profile 可读”，不证明出口 IP 或订阅链路；回滚前必须定位本次事务目录，无法确认就停手。
5. relay/egress 的事务备份含旧配置与密钥，需按敏感数据保管；备份不自动轮转。
6. 设备 `state/installed.manifest` 历史上有过对齐写入；若要求“记录只能由事务写入”，需重新安装。
7. 手机 guard 每 tick 仍有约 1.4 秒的进程/套接字扫描开销（tick 已调至 120 秒；继续优化的收益不成比例）。
8. relay/egress 数据面本轮未测；本机 fault-injection 存在环境相关失败（见第 5 节），源码未改。
9. Linux 完整测试依赖包含 `vendor/` 的交付树；仓库树缺少该环境项，不计为源码失败。

## 8. 卸载与回滚

- 各包均提供 `uninstall.sh`；relay/egress 需加 `--purge-logs` 才删除日志与账号。卸载按受管清单逐文件核验，未知文件保留不动。
- 反向恢复点为安装时生成的事务备份：`/var/lib/<pkg>/backups`、`state/upgrade-backup`，以及各包 `docs/` 中的回滚章节。
- egress 与 relay 的回滚必须先确认本次事务目录归属，再逐步恢复；无法确认事务边界时停止操作并保留现场。
