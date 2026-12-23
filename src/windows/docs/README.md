# proxy-agent-windows 设备端包（1.2.1）

一台 Windows 主机上的代理设备包：收件箱（inbox）里由控制端发布 `bundle-<snapshot>-<attempt>`，设备端在一个独占锁内领取、校验、生成运行代、切换 WinSW 服务并证明新代真的在跑。所有路径、服务名、超时与 ACL 都来自 `config/package.config.json`；包内不含部署路径。

## 目录

```
VERSION                              已安装的包版本
MANIFEST.json                        bundle 清单：每个 payload 文件的 sha256、随包二进制
install.ps1                          校验 bundle、发布 payload、建 state、注册服务
upgrade.ps1                          只替换代码（含 lib/v11），已存在目标做身份 CAS，失败可回滚并保留 install-id/state/config
uninstall.ps1                        只删除身份匹配的包对象，保留 state/config/logs
status.ps1                           key=value 或 -Json 状态输出
apply.ps1                            apply 入口：取锁后运行 v1.1 事务引擎
lib/paths.ps1                        配置解析、校验、派生与进程辅助
lib/acl.ps1                          受保护目录、文件与记录
lib/supervisor.ps1                   WinSW 服务入口：有 bundle 时跑 apply，按间隔跑 guard
lib/v11/digest.ps1                   字节流摘要契约（与 POSIX 同向量）
lib/v11/lock.ps1                     state\apply.lock（FileShare.None）
lib/v11/state.ps1                    state 布局、记录、receipt/barrier/freeze/index
lib/v11/service.ps1                  服务镜像路径解析（卸载核验服务是否仍跑本包 bin 内的镜像）
lib/v11/apply.ps1                    事务引擎：reconcile→claim→…→commit
lib/v11/fileid.ps1                   文件 ID（GetFileInformationByHandle）与 ACL 证明
lib/jq/*.jq                          校验、对比计划、测速与配置构建
lib/jq/schema/*.json                 devices、rules、snapshot 的 JSON Schema
vendor/windows/                      静态 xray.exe、jq.exe、winsw.exe、curl.exe 与 geo 数据
licenses/                            Xray/jq/curl/WinSW 许可证全文与 BOM.md
lib/jq/MANIFEST.sha256               lib/jq 每个资产的 sha256（安装时校验）
platform/windows/v11-hooks.ps1       平台钩子：base、measure、materialize、restart、verify、stop
platform/windows/service.xml.tmpl    带显式占位符的 WinSW 定义模板
config/package.config.example.json   操作者配置模板
config/package.config.schema.json    lib/paths.ps1 接受的键树
tests/run_windows_v11_tests.py       无 PowerShell 环境下的结构测试
docs/                                本文件、INSTALL.md 与 UPGRADE.md
```

安装后同一棵树位于 `install_root` 之下；两份服务定义渲染到 `paths.bin`，名为 `<service>.xml`，旁边是复制过来的 WinSW（`<service>.exe`）。

## 发布与领取

控制端把四个正式文件（`snapshot.json`、`devices.json`、`rules.json`、`run.json`）和提交标记 `bundle.json` 放进 `<inbox>\bundle-<snapshot_id>-<attempt_id>\`。`bundle.json` 最后放入且不含自身哈希。设备端：

- 只把 `bundle.json` 存在且合法的目录视为已提交；缺标记的目录只在 `state\attention` 记一笔，不领取、不删除、不隔离；
- 领取是把目录原子 `Directory.Move` 到 `<inbox>\claimed-<attempt>`，随后在 `state\work-<attempt>` 的副本上重算全部哈希与 schema；
- 两个进程不可能同时领取：`apply.ps1` 在整个事务期间持有 `state\apply.lock`（`FileShare.None`），拿不到就以 75 退出，进程退出由内核释放。

## 状态与事务

```
state\
  install-id                    随机 32 hex，安装时创建一次
  installed                     {"gen":"...","at":"..."}，首次提交后存在
  applied.json last-good.json active
  generations\<gen>\config.json 该代独立配置（受保护 ACL）
  generations\<gen>\{meta,rules}.json
  pending.json claim.json
  receipts\<attempt>.json       只创建一次的终态回执
  attempts.log                  可由 receipts 重建的索引
  barriers\<attempt> quarantine\<attempt>\ freeze attention diagnostics
  base-config.json params       设备自有；首包生成 base
```

一个 apply 的固定顺序：`lock → reconcile → claim → work → verify → dedupe → measure → generation → pending(prepared) → activate → restart → verify-run → pending(verified) → commit(applied/last-good) → receipt → installed → cleanup`。每次切换前先写 `pending.json`；验证通过才写 `applied.json` 与回执。失败按契约回滚到旧代并写回执/屏障；回滚不能证明时写 `freeze`，此后设备只报告、不再切换。回执词汇不变，实际失败的步骤另记一笔 `state\attention`（`apply-fail:<reason>:<attempt>`）。

## 本机测速与建池

去重之后、生成代之前，`Invoke-V11Comparison` 在同一轮里测本快照的候选路径与活动代当前在用路径（含已从新快照移除的成员），再按池比较：候选严格高分才应用，平分或更低保留在用代。原始发布的 `snapshot.json` 以 `published.json` 留在私有对比目录里先做 schema 校验，`compare.jq prepare` 从它生成联合计划 `snapshot.json`；`run.json` 仍只是投递摘要。每测一个节点都用 `xray.exe` 起一个临时探针，只绑定 `127.0.0.1` 上一个当前空闲的高位端口（避开全部现有 LISTEN 与设备健康端口），带随机密码，跑完立即结束。探测口径与 POSIX 采样一致：同一份 `rules.json`、3 次延迟请求（200/204）、全部下载轮次、随后做国家与站点探测（`codes` 与 `protected_rounds`）；没有“延迟或下载成功数不足就跳过”的门禁，完整采样即使全部不可用也照常产出 `measured` 行。

测速按快照索引的余数类分片并行，与三端 shell 版一致：默认 `V11_MEASURE_SHARDS=4`（上限 8，自动收敛到节点数），每片是一个独立子进程，带自己的 work 副本（`snapshot.json` 只含本片节点）、自己的输出和临时目录，探针状态与端口互不共享；某片端口被兄弟进程抢走时换端口重试。每片的行键仍是原始全局索引，全部子进程成功后才按快照顺序归并并按全局打分排序一次；任一片非 0、超时或缺输出即整体失败，不丢节点。`V11_MEASURE_SHARDS=1` 时走原来的单进程路径（不 spawn）。

测速输出是该设备自己测出的排名数组（`measured`/`rtt`/`speed`/`reliability`/`eligible`/`sites` 加共享打分 `score`）；`compare.jq decide` 校验每行都已测量，再产出 `comparison`（只有 `candidate`/`current`/`decision` 三个键，两个分数都在 0..100，且 `decision` 必须与 `candidate > current` 一致）和候选的 `measurements`。该 `comparison` 原子写入 `state\work-<attempt>\comparison.json`，供后续（含重启恢复后）的回执带上同一份比分；排名数组经 `V11_MEASUREMENTS` 交给 `platform_materialize`。首装没有任何可用候选（零分）时比较直接失败；判断不胜出（`keep`）时先把 claim 的身份重新绑定到保留的在用代，再写 `skipped` 回执（`stage=score-not-higher`，不带错误码）并保留在用代，不生成新代、不切服务；这样即使在回执与清理之间崩溃，claim 与回执的六项身份仍一致、恢复不会误冻结。测速失败、结果不是数组或比较/决策形状不合法时写 `failed` + `measure-failed` 回执与屏障，隔离本包、清理工作副本，**不**切代、不动正在运行的服务。

每条被测路径（候选与在用代旧成员、含 relay 中转路径完全相同）共享同一条动态预算，上限 60 秒：按去重后的真实新旧路径总数 N 与实际分片数 K，取最重余数类负载 L=ceil(N/K)，保留每路径 10 秒进程开销与 180 秒分片宽限后，预算 B=min(60, floor((3600-180-L×10)/L))；延迟单次上限 5 秒、下载单次上限 10 秒、国家查询与每个站点每次尝试上限 5 秒，且都不得超过剩余预算。单次超时或非 0 只算该次尝试失败，已成功的延迟/下载/站点结果继续保留，站点未凑满 `required` 就保持未通过；只有探针进程/监听异常才中止整轮，且不会把未测行当作零分发布（`measured:false` 行会被比较拒绝）。若 B<2 秒，测速在拉起探针或子进程前安全失败（`failed/measure-failed`），不伪造零分。分片共享截止时间为 180+L×(B+10) 秒并被限制在控制端 4200 秒内；例如 256 个候选 × 3 种 relay 路径为 768 条，加 3 条旧成员共 771 条，默认 4 片时 L=193、B=7 秒、共享截止 3461 秒；256 条（每片 64 条）为 B=43 秒、共享截止 3572 秒，仍未到 60 秒上限；只有最重分片不超过 48 条（如 192 条 4 片）才取满 60 秒（共享截止 180+48×70=3540 秒）；单分片 256 条缩到 3 秒仍可测，771 条单分片则安全失败。

建池时 `pools[]` 可选 `filter`：缺省 `site` 沿用站点探测与 `match` 过滤；`filter: "none"` 跳过站点探测和名单过滤，直接取与 auto 池相同的排名前 `take` 个成员（站点路由规则仍保留）。

对账分两级：先按 attempt 处理 pending/claim/claimed（恢复或冻结），再检查 `applied × active × installed` 的一致性；正常替换 active 与写 applied 之间的瞬态不会误判为损坏。

## 运行代证明

每一代有自己的 `config.json`。`platform_restart` 重写 Xray 服务的 WinSW XML，把参数指向该代路径，然后 `Restart-Service`；记录 run proof 后还会等该子进程自己的健康端口进入 LISTEN（≤10s），读不到健康端口或超时就用身份核验的 stop 清理并返回失败。`platform_verify` 证明：

- 服务 `Win32_Service.ProcessId` 与重启时记录的一致；
- 服务的**直接子进程**里恰好一个 `xray.exe`（多于一个是失败）；
- `Win32_Process.CommandLine` 以精确 argv 元素包含该代配置路径；
- `config.json` 的 sha256 仍等于 `meta.json`，且 ACL 只允许配置的系统身份；
- 健康端口由该子进程 LISTEN；一次请求期间 `Get-NetTCPConnection -State Established -OwningProcess <child>` 能观测到归它所有的连接，请求前后服务 PID 与子进程 PID/创建时间不变。

切换后只验证服务进程身份、配置哈希和监听归属；没有网络质量健康钩子，网络质量只在切换前比较中打分，不作为切换后回滚门禁。

## 服务

- `services.supervisor.name` — `powershell.exe -File <lib>\supervisor.ps1 -Device <id>`；有已提交 bundle/残留 claim/pending 时运行 `apply.ps1`，按 `supervisor.health_interval_seconds` 运行 `apply.ps1 -Guard`（只读运行代校验）。开机时若 Xray 服务已停止且未禁用，supervisor 启动它。
- `services.xray.name` — 安装时渲染为 `xray.exe run -config <paths.config>`，第一次成功提交后由事务改为指向活动代的 `state\generations\<gen>\config.json`。定义带 `<env name="XRAY_LOCATION_ASSET" .../>`。

安装本身**不启动**任何服务；Xray 在第一次成功提交后开始运行。

## 所有权与初始化

- `install-id` 与 `state\installed.manifest.json` 记录每个包对象：`path`、`sha256`、`mode`（SDDL，审计用）、`install_id`、`owner_class`（package/operator）、`file_id`（NTFS volume:index）。
- `install.ps1` 不启动 Xray，不写运行期配置；首个 bundle 生成 `state\base-config.json`（`platform_prepare_base`）。它同样不启动 supervisor，安装结束会打印下一步 `Start-Service <supervisor>`；发布前必须按 `docs\INSTALL.md` 手动启动并确认 `Running`。
- 服务名属于唯一一份安装，**冲突即拒绝**：同名服务已存在且包装器行不能证明归属（install-id、`sha256`、`file_id`）时，安装在任何写入之前报 `service X already exists and is not managed by this installation; remove it or choose another name` 并停止。本包没有接管路径；本安装已拥有的服务在重装/升级时重新指向当前包装器并重写故障恢复动作。已存在的 `state\base-config.json` 属设备数据，安装器不写、也不接管。
- 升级：只替换代码、文档、测试、许可证与配置 schema/示例；对已存在目标做身份 CAS（`owner_class=package`、install-id、sha256、NTFS 文件 ID 全匹配才替换），全程持有 `state\install.lock` 与 `state\apply.lock`；失败回滚文件、删除新建文件并重写 `installed.manifest.json` 的恢复对象真实文件 ID。操作者配置、state、inbox、logs 与二进制保留。
- 卸载默认保留 `state\`、`inbox\`、`logs\` 与 `config\package.config.json`，只删除 `owner_class=package` 且 install-id、sha256、file_id 全部匹配的对象；其余保留并列出。两个服务由本安装创建，卸载前先核验其镜像在 `bin\` 内，再停止并 `sc delete`；镜像不在本包内则整次拒绝（退出码 6）。任一 `sc delete` 未确认时同样停在该步：包文件与 `state\installed.manifest.json` 全部保留，退出码 6，修好注册后重跑同一命令。卸载脚本必须从实际 `install_root` 执行，解包目录里的副本会以 `run the copy inside the install root` 报错。

## 退出码

- `apply.ps1`：0 applied/skipped/idle/guard-ok（旧版 `applied-degraded` 提交记录在同一 0 路径对账完成；本版不再产生该结果），1 failed，2 usage/参数状态，10 frozen 或对账拒绝，75 锁忙，76 锁不可用/state 缺失，78 state/回执写入失败。
- `install.ps1`：0 已安装或完全一致，1 拒绝且未写入。
- `upgrade.ps1`：0 成功，1 拒绝（含记录校验/身份 CAS 冲突），2 已回滚并验证，3 回滚未确认。
- `uninstall.ps1`：0 已删除或无可删除，1 拒绝，5 有受管文件被保留，6 服务镜像不在本包 `bin\` 内或 `sc delete` 未确认（未继续删除文件与安装记录）。

## 状态

`status.ps1` 输出：`prefix`、`version`、`platform`、`device`、`install_id`、`config`、`config_file`、`state_dir`、`inbox_dir`、`log_dir`、`bin_dir`、`base_config`、`active`、`applied_state`、`applied_snapshot_id`、`applied_gen`、`applied_result`、`last_good_snapshot`、`pending_attempt`、`pending_stage`、`freeze`、`last_result`、`last_error`、`inbox_committed`、`inbox_claimed`、`quarantine`、`supervisor_service`、`supervisor_state`、`xray_service`、`xray_state`、`lock_apply`、`lock_install`。

## 验证边界

构建机没有 PowerShell 宿主，因此本包以结构测试加 jq 运行时用例验证，而不是实际执行 PowerShell：函数/参数/调用存在性、摘要向量（Python 独立实现）、schema/示例键树一致、XML 模板渲染、JSON 记录字段、旧协议残留、MANIFEST 完整性，以及用包内 `compare.jq`/`measure-fill.jq`/`measure-rank.jq`/`build.jq` 跑通的首装零分失败、旧代重测、严格高分应用、平分保留、分片归并与回执 `comparison` 形状/恢复持久化。`tests/run_windows_v11_tests.py` 会明确列出尚未验证的运行时项。真实主机仍须证明：PowerShell 5.1 执行、WinSW 注册、ACL/SDDL、文件 ID、服务子进程与连接归属、一次端到端 apply。
