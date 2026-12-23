# 安装（1.2.1）

本流程在一台 Windows 主机上安装设备端包。前提是已提升权限的 Windows PowerShell 5.1 会话；xray/jq/winsw/curl 与 geo 数据由包内 `vendor\windows\` 提供。安装器从不下载、从不启动服务，也不写运行期 Xray 配置。

## 0. 六包 + 一个订阅 URL

整套交付是三个设备包（Linux、Android、Windows）、一个控制端包、一个中转（relay）包和一个订阅出口（egress）包。业务输入只有控制端安装时的订阅 URL 与 `--device` 清单；本包不含订阅地址，也不出网拉订阅。控制端采样后把快照通过 `ssh`/`scp` 发布到设备收件箱，本包只负责领取、校验、生成运行代并切换 WinSW 服务。首轮以控制端 `bin/doctor` 与一次发布的结果为验收点。

## 1. 包与顺序

六个归档由同一份源码树构建，归档名就是解开后的目录名。安装顺序固定：先装三个设备包，再装 `proxy-distributor`；`proxy-relay` 独立安装在中转 VPS 上，不参与这里的发布顺序；`proxy-egress` 独立安装在控制端主机上，读取控制端的 `relay.profiles` 并提供订阅出口，同样不参与设备发布顺序。同一台机器既作控制端又作设备时，两个包解到各自独立目录。

控制端只用 `ssh`/`scp` 连设备；`known_hosts` 需有每台设备的主机键。三个设备包都自带二进制与 geo 数据，Windows 归档约 30 MB、装完约 85 MB（十进制近似）。版本与许可证见 `licenses/BOM.md`，全文在 `licenses/`。

## 2. 前置条件

- Windows 10/11 或 Windows Server 2016+，Windows PowerShell 5.1。
- 提升权限的会话：创建 `CommonApplicationData` 下的受保护目录、写服务定义、注册服务。
- `vendor\windows\` 含静态 `xray.exe`、`jq.exe`、`winsw.exe`、`curl.exe` 与 `geoip.dat`、`geosite.dat`；`curl.exe` 随包提供，`%SystemRoot%\System32\curl.exe` 只作为最后回退。
- 生成配置必须含一个健康入站：`127.0.0.1` 上的 `socks`，tag `pm-health-socks`，`auth: noauth`，`udp: false`。每代在切换前都用 `xray run -test` 证明。

## 3. 放置与校验

```powershell
Expand-Archive .\proxy-agent-windows-1.2.1.zip -DestinationPath C:\
Set-Location C:\proxy-agent-windows-1.2.1
```

解包目录只是包根：`install.ps1` 与 `upgrade.ps1` 从这里执行。安装完成后，查状态和卸载必须用**安装根**（`install_root`，缺省 `C:\ProgramData\proxy-manager`）里的 `status.ps1`、`uninstall.ps1` 副本——解包目录没有 `config\package.config.json`，那里的 `status.ps1` 读不到安装配置，只会提示先进入安装根。

`MANIFEST.json` 列出每个 payload 的 sha256；`install.ps1` 校验全部条目并拒绝未列出的文件；`lib\jq\MANIFEST.sha256` 单独校验。

## 4. 配置

```powershell
New-Item -ItemType Directory C:\proxy-config | Out-Null
Copy-Item .\config\package.config.example.json C:\proxy-config\package.config.json
notepad C:\proxy-config\package.config.json
```

至少设置 `device.id`（必须是控制端 `devices.json` 中 Windows 条目的名字）。`install_root` 可选，缺省为 `CommonApplicationData\proxy-manager`（通常是 `C:\ProgramData\proxy-manager`）。未知键、类型错误、越界值、含 `..` 或逃出 `install_root` 的路径都会在任何写入之前终止安装。

安装根由配置显式指定；缺省为 `CommonApplicationData\proxy-manager`（通常是 `C:\ProgramData\proxy-manager`），其它路径只有在配置里写明时才使用。已存在的目录不按名字判定归属：目标不是普通目录，或已被另一份安装占用时会被拒绝。

`config\package.config.schema.json` 是本包接受的完整键树；`lib\paths.ps1` 逐键解释它。v1.1 已删除旧的就绪/尝试标记、inbox 的固定文件名单与设备端采样预算，不再接受这些键。旧安装留下的 `supervisor.health_timeout_seconds`、`apply.health_timeout_seconds`、`apply.health_timeout_ms`、`health.probe_timeout_seconds`、`health.probe_max_seconds`、`health.retry_delay_seconds`、`health.latency_codes` 七个网络质量叶子键会被精确忽略（其余未知键仍拒绝），升级后原 `config\package.config.json` 不必先改。

## 5. 安装

```powershell
.\install.ps1 -Device DEVICE_ID                      # 使用包内 config\package.config.example.json
.\install.ps1 -Config C:\proxy-config\package.config.json -Device DEVICE_ID
```

省略 `-Config` 时，安装器把包内示例渲染为 `config\package.config.json`（受保护 ACL，等同 POSIX 的 0600），并把 `-Device` 写入 `device.id`；显式 `-Config` 仍然优先。

安装器按顺序执行：

1. 校验 bundle manifest 与 `lib\jq`；
2. 解析配置并拒绝非法值；
3. 规划二进制与 geo 目标位置（已存在不同内容且未加 `-ReplaceBinaries` 时拒绝；只读规划，尚未写入）；
4. **服务名冲突检查**：配置里的服务名已存在且 `installed.manifest.json` 的包装器行不能证明归属时，直接拒绝；此时尚未创建目录、未写 state、未发布任何文件；
5. 创建受保护的安装根与子目录；
6. 建 v1.1 state：`install-id`（随机 32 hex，只创建一次）、`apply.lock`、`receipts`、`generations`、`barriers`、`quarantine`、`diagnostics`、`params`（`platform=windows\0`）；
7. 发布 payload（不同内容不覆盖）；
8. 复制配置到 `paths.package_config`，写入 `state\device-id`；
9. 复制二进制与 geo 资源；
10. 渲染两份 WinSW 定义并复制 WinSW 包装器（包装器已存在且字节不同时保留原文件并告警）；
11. 写 `state\installed.manifest.json`：每个对象的 `path`、`sha256`、`mode`（SDDL）、`install_id`、`owner_class`、`file_id`；
12. 注册服务：不存在的服务以 manual 注册后改为配置的启动类型；本安装已经拥有的服务（重装或升级）重新指向当前包装器并重写 `sc failure`/`failureflag`。

安装不启动任何服务，也不写 `state\base-config.json`；base 由第一个被领取的 bundle 生成。发布前必须按本节末尾「启动 supervisor」手动启动服务。

### 服务名冲突

配置里的服务名属于唯一一份安装。安装时若同名服务已存在，且 `state\installed.manifest.json` 里的包装器行不能证明是本安装所有（install-id、`sha256`、`file_id` 全部一致），安装直接拒绝，且不做任何写入：

`service X already exists and is not managed by this installation; remove it or choose another name`

本包没有接管路径。要复用该名字，先自行停用并 `sc delete` 旧服务，或改配置里的服务名。已存在的 `state\base-config.json` 属于设备数据，安装器既不写入也不接管。

同一份 bundle 配同一份配置重跑报告 `already installed`。树上已是其他版本时拒绝，应使用 `upgrade.ps1`。

### 启动 supervisor（发布前必须完成）

安装器只注册服务、不改变运行态，轮询只在 supervisor 服务运行时才发生。因此在放入第一个 bundle 之前，必须以管理员身份启动该服务并核验状态；未确认 `Running` 就不得进入第 6 步：

```powershell
Start-Service proxy-package
(Get-Service -Name proxy-package).Status    # 必须输出 Running
```

服务名取自配置 `services.supervisor.name`（缺省 `proxy-package`），自定义时替换为实际名字。`Start-Service` 失败会直接报错，先修好包装器路径、权限或依赖再继续——supervisor 没运行时，收件箱里的 bundle 不会被任何进程领取。`-NoServices` 安装没有注册服务，这一条不适用。

## 6. 发布与首个 bundle

把 `snapshot.json`、`devices.json`、`rules.json`、`run.json` 与最后写入的 `bundle.json` 放进 `<paths.inbox>\bundle-<snapshot_id>-<attempt_id>\`。supervisor 检测到已提交目录后运行 `apply.ps1`：

1. 取 `state\apply.lock`（忙则 75，下一轮再试）；
2. 对账 pending/claim/claimed 与全局不变量；
3. `Directory.Move` 领取为 `claimed-<attempt>`，在 `work-<attempt>` 副本上复核哈希与 schema；
4. 首包生成 `state\base-config.json`；
5. 在副本上做设备端对比：原始 `snapshot.json` 留作 `published.json` 并先校验（快照最多 256 个节点），`compare.jq` 生成候选与在用代成员的联合测速计划；每个节点临时起一个 `xray.exe` 探针，只绑 `127.0.0.1` 的高位空闲端口，跑完即停，产出本机排名；`run.json` 不参与建池。每条路径（候选与旧成员、含各 relay 变体）使用同一动态预算：按去重后真实路径总数 N 与实际分片数 K 的最重负载 L=ceil(N/K)，在设备 3600 秒窗口内保留 180 秒宽限与每路径 10 秒进程开销，预算 B=min(60, floor((3600-180-L×10)/L))，B<2 秒则在探测前安全失败；单次延迟/下载/国家/站点上限为 5/10/5/5 秒并受剩余预算约束，超时只计该次失败、已成功数据保留、站点未达 `required` 不放行；分片共享截止为 180+L×(B+10) 秒（不超过控制端 4200 秒）。例如 256 条路径 4 片（L=64）时 B=43 秒、共享截止 3572 秒，最重分片不超过 48 条时取满 60 秒。`decide` 按池算出 `candidate`/`current` 比分，只接受严格更高才应用，平分或更低则写 `skipped`（`stage=score-not-higher`）并保留在用代；
6. 计算摘要与代 ID，用该排名生成 `state\generations\<gen>\{config.json,meta.json,rules.json}`；
7. 写 `pending.json(prepared)`，把 `active` 指向新代，重写 Xray 服务 XML 并 `Restart-Service`；
8. 证明服务子进程、精确配置路径、文件哈希、监听与连接归属（不跑网络质量健康检查）；
9. 写 `applied.json`/`last-good.json`、终态回执（带 `comparison` 比分，恢复后写出的回执也来自 `state\work-<attempt>\comparison.json`）、`installed`，清理 claimed/work/pending/claim。

测速失败、比较/决策结果不合法，或首装没有任何可用候选时写 `failed/measure-failed` 回执与屏障并停在第 5 步，不会生成新代、不会切换。判断不胜出只写 `skipped`（`stage=score-not-higher`），同样不生成新代、不动服务。之后的失败回滚到旧代并写 `failed/rolled-back`；回滚不能证明时写 `freeze` 与 `failed/rollback-unconfirmed`，设备此后只报告。

首次部署时也可手工确认。`status.ps1` 读取的是**安装根**里的配置（缺省 `C:\ProgramData\proxy-manager`）；解包目录里的副本没有 `config\package.config.json`，不能在那里查状态。用绝对路径最稳：

```powershell
Get-Service -Name proxy-package-xray, proxy-package
& "$env:ProgramData\proxy-manager\status.ps1"
& "$env:ProgramData\proxy-manager\status.ps1" -Json
```

也可以先进入安装根，再执行该目录下的副本：

```powershell
Set-Location C:\ProgramData\proxy-manager     # 换成配置里的 install_root
.\status.ps1
.\status.ps1 -Json
```

自定义安装根同理，例如配置里 `install_root` 为 `D:\proxy-manager`：

```powershell
Set-Location D:\proxy-manager
.\status.ps1
```

在解包目录（如 `C:\proxy-agent-windows-1.2.1`）直接执行那里的 `status.ps1` 会以 `cannot locate the installed configuration; run the copy inside the install root` 报错，并列出它期望的配置路径，而不是把默认安装根的空状态报成“未安装”。

## 7. 验证

第一份 bundle 被提交后：

- `active` 为 16 位代 ID，`applied_state=ok`，`applied_snapshot_id` 与控制端记录一致；
- `pending_attempt`/`pending_stage` 为空，`freeze` 为空；
- `xray_state=running`，`base_config=true`；
- `lock_apply` 在空闲时为 `free`。

切换后只验证服务进程身份、配置哈希和监听归属；没有网络质量健康钩子，网络质量只在切换前比较中打分，不作为切换后回滚门禁。

真实主机仍须证明：PowerShell 5.1 执行、WinSW 注册与子进程、ACL/SDDL、文件 ID、连接归属以及一次端到端 apply；这些在无 PowerShell 的构建机上只做了结构检查。

## 8. 升级

```powershell
.\upgrade.ps1 -Source . -Prefix C:\ProgramData\proxy-manager -DryRun
.\upgrade.ps1 -Source . -Prefix C:\ProgramData\proxy-manager
```

在**新包的解包目录**执行（`-Source .` 即该目录）；`-Prefix` 指向现有安装根，自定义时替换，例如 `D:\proxy-manager`。`upgrade.ps1` 从 `-Prefix` 读取安装配置，与当前目录无关——不要先 `Set-Location` 到安装根再以 `-Source .` 运行，那会被当成用安装树自身升级而拒绝。

只替换代码（含 `apply.ps1` 与 `lib\v11\`）、`docs\`、`tests\`、`licenses\`、配置示例/schema 与派生的服务文件。`state\`、`inbox\`、`logs\`、配置、二进制与 install-id 保持不变。有 pending、claim、freeze 或未结算的 `state\upgrade.json` 时拒绝。

升级对每个已存在的替换目标执行身份 CAS：必须是本安装 `installed.manifest.json` 里 `owner_class=package`、install-id、sha256 与 NTFS 文件 ID 全部匹配的已登记对象；未登记路径或被改动的文件在写入前拒绝，不覆盖。`state\install.lock` 与 `state\apply.lock` 在整个过程中持有，预检与 CAS 在持锁后复检。失败时回滚恢复备份文件、删除本次新建文件，并重写 `installed.manifest.json` 记录恢复对象的真实文件 ID；退出码 2/3 表示回滚已验证/未确认。事务与回滚见 `docs/UPGRADE.md`。

## 9. 卸载

卸载脚本以**自身所在目录**为包根：配置取 `.\config\package.config.json`（该文件不存在时再看脚本旁的 `.\package.config.json`），安装记录取配置里 `paths.state`（默认 `state\`）下的 `installed.manifest.json`。解析出的配置只使用一次，后续所有路径、服务与安装记录判断都用同一份解析结果，不会回头改读 `config\package.config.json`。

**脚本必须位于配置指向的安装根内**：解析出 `install_root` 后，脚本会规范化比较自身目录与该值（全路径、去掉尾随 `\`、解析 `..`、大小写不敏感）。两者不一致时，脚本在状态检查、停止服务、删除文件之前就拒绝，并报 `this script is not in the install root it configures`。因此解包目录里即使放了一份指向真实安装的配置，也不能从解包目录触发真实卸载。所以要先进实际的 `install_root`（缺省 `C:\ProgramData\proxy-manager`），再执行该目录下的副本：

```powershell
Set-Location C:\ProgramData\proxy-manager     # 换成配置里的 install_root
.\uninstall.ps1
```

自定义安装根同理，例如配置里 `install_root` 为 `D:\proxy-manager`：

```powershell
Set-Location D:\proxy-manager
.\uninstall.ps1
```

解包目录（如 `C:\proxy-agent-windows-1.2.1`）里的 `uninstall.ps1` 只用于对照，不要在那里执行：它没有 `config\package.config.json`、也没有状态目录，会以 `cannot locate the installed configuration; run the copy inside the install root` 报错退出，而不是当成“没有可卸载内容”。配置存在但读不出时报 `cannot read the installed configuration`；配置可读但脚本目录与其中的 `install_root` 不一致时报 `this script is not in the install root it configures`；配置可读、根也一致但其中 `paths.state` 指向的目录不存在时报 `is not an install root`。

阻止条件：pending、claim、freeze。顺序固定：先确认脚本位于配置指向的安装根内 → 核验两个服务注册的镜像都落在本包 `bin\` 内 → 停止并 `sc delete` 这两个由本安装创建的服务 → 只删除 `owner_class=package` 且 install-id、`sha256`、`file_id` 全部匹配的文件 → 最后删除安装记录。任一服务删除未确认（`sc delete` 非零）时，卸载停在该步，保留全部包文件与安装记录（`paths.state` 下的 `installed.manifest.json`），退出码 `6`；修复该注册（`sc query <name>` 确认状态，必要时 `sc delete <name>`）后重跑同一命令即可继续。配置的 `paths.state`（默认 `state\`）、`paths.inbox`、`paths.logs`、`config\package.config.json` 与设备 base 配置保留；被改过或身份不明的文件保留并列出。`-KeepServices` 只删文件、保留服务注册。

服务名属于本安装：安装时已拒绝任何外来同名服务，因此卸载不需要来源账本，也没有需要写回的接管快照。若某个注册的镜像不在本包 `bin\` 下（例如被改成别的程序），卸载在停止任何服务之前就拒绝并报告，退出码 `6`，不停止、不删除、不删包文件、不删安装记录。

删除服务前逐项核验：注册存在、镜像路径取自注册并落在本包 `bin\` 内（停止后再核验一次，防止停止期间被改指）；不满足即拒绝并保留。只删除 `owner_class=package` 且 install-id、`sha256`、`file_id` 全部匹配的文件。

## 10. 失败与记录

- 安装：校验与规划在首次写入前完成；中途失败保留现场，不写 `installed.manifest.json`，修好原因后重跑同一条命令（相同内容幂等）。已注册的服务会尝试删除并报告未确认项。
- apply：先写 pending，再切换；终态回执只创建一次，绝不被覆盖。`unknown`、`invalid-bundle`、`conflict`、`rollback-unconfirmed`、`measure-failed` 同时写 barrier，阻止同一 attempt 重投（不阻止新 attempt）。
- 冻结：`state\freeze` 一旦存在，apply/guard 只报告；解除须在证据导出并复核后用人工流程清除，不在本包内自动完成。
- 升级：两把锁全程持有，已存在目标做身份 CAS（未登记/被改/身份不符即拒绝，退出码 1）；备份到 `state\upgrade-backup\<token>\tree\`（含 `installed.manifest.before`），逐文件替换；失败按 `manifest.before` 回放、删除新建文件并用恢复后的真实文件 ID 重写 `installed.manifest.json`，退出码 2/3 表示回滚已验证/未确认。
