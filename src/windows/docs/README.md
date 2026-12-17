# proxy-agent-windows 设备端包（v1.1）

一台 Windows 主机上的代理设备包：收件箱（inbox）里由控制端发布 `bundle-<snapshot>-<attempt>`，设备端在一个独占锁内领取、校验、生成运行代、切换 WinSW 服务并证明新代真的在跑。所有路径、服务名、超时与 ACL 都来自 `config/package.config.json`；包内不含部署路径。

## 目录

```
VERSION                              已安装的包版本
MANIFEST.json                        bundle 清单：每个 payload 文件的 sha256、随包二进制
install.ps1                          校验 bundle、发布 payload、建 state、注册服务
upgrade.ps1                          只替换代码（含 lib/v11），保留 install-id 与 state
uninstall.ps1                        只删除身份匹配的包对象，保留 state/config/logs
status.ps1                           key=value 或 -Json 状态输出
apply.ps1                            apply 入口：取锁后运行 v1.1 事务引擎
lib/paths.ps1                        配置解析、校验、派生与进程辅助
lib/acl.ps1                          受保护目录、文件与记录
lib/health.ps1                       针对某一代配置/规则池计划的只读健康探测
lib/supervisor.ps1                   WinSW 服务入口：有 bundle 时跑 apply，按间隔跑 guard
lib/v11/digest.ps1                   字节流摘要契约（与 POSIX 同向量）
lib/v11/lock.ps1                     state\apply.lock（FileShare.None）
lib/v11/state.ps1                    state 布局、记录、receipt/barrier/freeze/index
lib/v11/service.ps1                  服务镜像路径解析（卸载核验服务是否仍跑本包 bin 内的镜像）
lib/v11/apply.ps1                    事务引擎：reconcile→claim→…→commit
lib/v11/fileid.ps1                   文件 ID（GetFileInformationByHandle）与 ACL 证明
lib/jq/*.jq                          校验、配置构建与健康计划
lib/jq/schema/*.json                 devices、rules、snapshot 的 JSON Schema
vendor/windows/                      静态 xray.exe、jq.exe、winsw.exe、curl.exe 与 geo 数据
licenses/                            Xray/jq/curl/WinSW 许可证全文与 BOM.md
lib/jq/MANIFEST.sha256               lib/jq 每个资产的 sha256（安装时校验）
platform/windows/v11-hooks.ps1       平台钩子：base、materialize、restart、verify、health、stop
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

一个 apply 的固定顺序：`lock → reconcile → claim → work → verify → dedupe → measure → generation → pending(prepared) → activate → restart → verify-run → health → pending(verified) → commit(applied/last-good) → receipt → installed → cleanup`。每次切换前先写 `pending.json`；验证通过才写 `applied.json` 与回执。失败按契约回滚到旧代并写回执/屏障；回滚不能证明时写 `freeze`，此后设备只报告、不再切换。回执词汇不变，实际失败的步骤另记一笔 `state\attention`（`apply-fail:<reason>:<attempt>`）。

## 本机测速与建池

去重之后、生成代之前，`Invoke-V11PlatformMeasure` 对本快照的节点在本机测速：每个节点用 `xray.exe` 起一个临时探针，只绑定 `127.0.0.1` 上一个当前空闲的高位端口（避开全部现有 LISTEN 与设备健康端口），带随机密码，跑完立即结束。探测口径与 POSIX 采样一致：同一份 `rules.json`、3 次延迟请求（200/204）、至少 2 次成功才下载、下载轮数与字节数取自 `probe`、站点按 `codes` 与 `protected_rounds` 判定。

测速按快照索引的余数类分片并行，与三端 shell 版一致：默认 `V11_MEASURE_SHARDS=4`（上限 8，自动收敛到节点数），每片是一个独立子进程，带自己的 work 副本（`snapshot.json` 只含本片节点）、自己的输出和临时目录，探针状态与端口互不共享；某片端口被兄弟进程抢走时换端口重试。每片的行键仍是原始全局索引，全部子进程成功后才按快照顺序归并并按全局打分排序一次；任一片非 0、超时或缺输出即整体失败，不丢节点。`V11_MEASURE_SHARDS=1` 时走原来的单进程路径（不 spawn）。

输出是该设备自己测出的排名数组（`rtt`/`speed`/`reliability`/`eligible`/`sites` 加共享打分 `score`），路径经 `V11_MEASUREMENTS` 交给 `platform_materialize`；`run.json` 只是控制端的投递摘要，不参与建池。测速失败或结果不是数组时写 `failed` + `measure-failed` 回执与屏障，隔离本包、清理工作副本，**不**切代、不动正在运行的服务。

建池时 `pools[]` 可选 `filter`：缺省 `site` 沿用站点探测与 `match` 过滤；`filter: "none"` 跳过站点探测和名单过滤，直接取与 auto 池相同的排名前 `take` 个成员（站点路由规则仍保留）。

对账分两级：先按 attempt 处理 pending/claim/claimed（恢复或冻结），再检查 `applied × active × installed` 的一致性；正常替换 active 与写 applied 之间的瞬态不会误判为损坏。

## 运行代证明

每一代有自己的 `config.json`。`platform_restart` 重写 Xray 服务的 WinSW XML，把参数指向该代路径，然后 `Restart-Service`；记录 run proof 后还会等该子进程自己的健康端口进入 LISTEN（≤10s），读不到健康端口或超时就用身份核验的 stop 清理并返回失败。`platform_verify` 证明：

- 服务 `Win32_Service.ProcessId` 与重启时记录的一致；
- 服务的**直接子进程**里恰好一个 `xray.exe`（多于一个是失败）；
- `Win32_Process.CommandLine` 以精确 argv 元素包含该代配置路径；
- `config.json` 的 sha256 仍等于 `meta.json`，且 ACL 只允许配置的系统身份；
- 健康端口由该子进程 LISTEN；一次请求期间 `Get-NetTCPConnection -State Established -OwningProcess <child>` 能观测到归它所有的连接，请求前后服务 PID 与子进程 PID/创建时间不变。

`platform_health` 对该代自己的 `rules.json` 跑逐成员健康计划：每个成员经一次性隔离 Xray 的独立回环 SOCKS inbound 探测（relay 成员按 `dialerProxy` 带 hop），阈值 `1→1、2→1、3→2、4→2`，低于阈值返回 1 并回滚；可证明的 fail-closed 空池返回 2 并以 `applied-degraded` 提交。并发 worker 由 `HEALTH_PROBE_WORKERS` 控制（默认 2，1..8）；`health.ps1` 用单一 Stopwatch 把预处理、端口选择、Xray 启动、探测和清理放在同一 `TimeoutSeconds` 预算内。输出 `HEALTH/POOLS/PROTECTED/UNVERIFIED` 以及逐成员 `MEMBER`、逐池 `SITE` 行；非 guard 的失败/降级证据写入 `state\diagnostics\health-last.log`，成功时清理旧证据，guard tick 不写状态。`health.ps1` 退出码：0 健康、1 失败、2 降级、124 超时、125 前置条件不可用。

## 服务

- `services.supervisor.name` — `powershell.exe -File <lib>\supervisor.ps1 -Device <id>`；有已提交 bundle/残留 claim/pending 时运行 `apply.ps1`，按 `supervisor.health_interval_seconds` 运行 `apply.ps1 -Guard`（只读健康）。开机时若 Xray 服务已停止且未禁用，supervisor 启动它。
- `services.xray.name` — 安装时渲染为 `xray.exe run -config <paths.config>`，第一次成功提交后由事务改为指向活动代的 `state\generations\<gen>\config.json`。定义带 `<env name="XRAY_LOCATION_ASSET" .../>`。

安装本身**不启动**任何服务；Xray 在第一次成功提交后开始运行。

## 所有权与初始化

- `install-id` 与 `state\installed.manifest.json` 记录每个包对象：`path`、`sha256`、`mode`（SDDL，审计用）、`install_id`、`owner_class`（package/operator）、`file_id`（NTFS volume:index）。
- `install.ps1` 不启动 Xray，不写运行期配置；首个 bundle 生成 `state\base-config.json`（`platform_prepare_base`）。它同样不启动 supervisor，安装结束会打印下一步 `Start-Service <supervisor>`；发布前必须按 `docs\INSTALL.md` 手动启动并确认 `Running`。
- 服务名属于唯一一份安装，**冲突即拒绝**：同名服务已存在且包装器行不能证明归属（install-id、`sha256`、`file_id`）时，安装在任何写入之前报 `service X already exists and is not managed by this installation; remove it or choose another name` 并停止。本包没有接管路径；本安装已拥有的服务在重装/升级时重新指向当前包装器并重写故障恢复动作。已存在的 `state\base-config.json` 属设备数据，安装器不写、也不接管。
- 卸载默认保留 `state\`、`inbox\`、`logs\` 与 `config\package.config.json`，只删除 `owner_class=package` 且 install-id、sha256、file_id 全部匹配的对象；其余保留并列出。两个服务由本安装创建，卸载前先核验其镜像在 `bin\` 内，再停止并 `sc delete`；镜像不在本包内则整次拒绝（退出码 6）。任一 `sc delete` 未确认时同样停在该步：包文件与 `state\installed.manifest.json` 全部保留，退出码 6，修好注册后重跑同一命令。卸载脚本必须从实际 `install_root` 执行，解包目录里的副本会以 `run the copy inside the install root` 报错。

## 退出码

- `apply.ps1`：0 applied/applied-degraded/skipped/idle/guard-ok，1 failed，2 usage/参数状态，10 frozen 或对账拒绝，75 锁忙，76 锁不可用/state 缺失，78 state/回执写入失败。
- `install.ps1`：0 已安装或完全一致，1 拒绝且未写入。
- `upgrade.ps1`：0 成功，1 拒绝，2 已回滚并验证，3 回滚未确认。
- `uninstall.ps1`：0 已删除或无可删除，1 拒绝，5 有受管文件被保留，6 服务镜像不在本包 `bin\` 内或 `sc delete` 未确认（未继续删除文件与安装记录）。

## 状态

`status.ps1` 输出：`prefix`、`version`、`platform`、`device`、`install_id`、`config`、`config_file`、`state_dir`、`inbox_dir`、`log_dir`、`bin_dir`、`base_config`、`active`、`applied_state`、`applied_snapshot_id`、`applied_gen`、`applied_result`、`last_good_snapshot`、`pending_attempt`、`pending_stage`、`freeze`、`last_result`、`last_error`、`inbox_committed`、`inbox_claimed`、`quarantine`、`supervisor_service`、`supervisor_state`、`xray_service`、`xray_state`、`lock_apply`、`lock_install`。

## 验证边界

构建机没有 PowerShell 宿主，因此本包以结构测试验证，而不是实际执行：函数/参数/调用存在性、摘要向量（Python 独立实现）、schema/示例键树一致、XML 模板渲染、JSON 记录字段、旧协议残留、MANIFEST 完整性。`tests/run_windows_v11_tests.py` 会明确列出尚未验证的运行时项。真实主机仍须证明：PowerShell 5.1 执行、WinSW 注册、ACL/SDDL、文件 ID、服务子进程与连接归属、一次端到端 apply。
