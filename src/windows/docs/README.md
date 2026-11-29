# proxy-agent-windows 设备端包

一台 Windows 主机上的代理控制面包：收件箱（inbox）驱动的 apply 事务、健康 supervisor、两份渲染出的 WinSW 服务定义，以及一套 jq/schema 树。所有路径、服务名、端口窗口与超时都来自 `config/package.config.json`；payload 自身不含部署路径。

## 目录

```
VERSION                              已安装的包版本
MANIFEST.json                        版本、每个 payload 文件的 sha256、操作者二进制
install.ps1                          校验 bundle、发布 payload、渲染并注册服务
upgrade.ps1                          只替换代码，带 manifest.before/after 与回滚
uninstall.ps1                        删除哈希匹配的受管文件，保留操作者数据
status.ps1                           key=value 或 -Json 状态输出
lib/paths.ps1                        配置解析、缺省值、校验、派生与进程辅助函数
lib/jq-helper.ps1                    唯一的 jq 入口（Invoke-Jq、Get-CanonicalHash）
lib/apply.ps1                        一次 inbox bundle 的事务化 apply
lib/sample.ps1                       apply 使用的设备端本地探针
lib/health.ps1                       针对已生效配置的只读健康探测
lib/supervisor.ps1                   WinSW 服务入口：inbox 轮询、健康、reload 恢复
lib/inbox.ps1                        inbox 协议：ready 标记、私有副本、attempt 记录
lib/acl.ps1                          受保护目录、文件与记录
lib/jq/*.jq                          校验、规范 JSON、评分、配置构建与健康计划
lib/jq/schema/*.json                 devices、rules 与 snapshot 的 JSON Schema
lib/jq/MANIFEST.sha256               lib/jq 每个资产的 sha256（安装时校验）
platform/windows/reload.ps1          重启 Xray 并证明健康监听属于它
platform/windows/service.xml.tmpl    带显式占位符的 WinSW 定义模板（含可选 XRAY_LOCATION_ASSET 环境项）
config/package.config.example.json   操作者配置模板
config/package.config.schema.json    lib/paths.ps1 接受的键树
docs/                                本文件、INSTALL.md 与 UPGRADE.md
```

安装后同一棵树位于 `install_root` 之下。两份服务定义渲染到 `paths.bin`，名为 `<service>.xml`，各自旁边是一份复制过来的 WinSW，名为 `<service>.exe`——WinSW 要求包装器与其 XML 同名。

## 配置

`config/package.config.json` 按 JSON 读取，从不被 dot-source。未知键、类型错误、越界数值以及逃出 `install_root` 的路径，都会在写入任何内容之前终止调用方。`paths.*` 与 `binaries.*` 可以引用先前的键，形如 `{install_root}`、`{paths.bin}`。

`install_root` 是唯一没有字面缺省值的键：它由 `[Environment]::GetFolderPath('CommonApplicationData')` 加 `\proxy-package` 派生，因此任何盘符或前缀都能直接使用，无需改代码。显式设置它可以移动安装位置。

键与 `config/package.config.schema.json` 的声明一致：

| 键 | 类型 | 含义 |
| --- | --- | --- |
| `install_root` | 路径 | 包安装根目录 |
| `device.id` | id | 本次安装服务的设备；必须是 `devices.json` 中 Windows 条目的名字 |
| `paths.state` | 路径 | 状态目录：`applied.json`、`pending.json`、`last-good.json`、锁、`device-id` |
| `paths.inbox` | 路径 | 由发布方所有的收件箱（inbox） |
| `paths.config` | 路径 | 本包接管并替换的 Xray 配置文件 |
| `paths.package_config` | 路径 | 本文件的安装副本 |
| `paths.logs` | 路径 | WinSW 服务日志 |
| `paths.bin` | 路径 | WinSW 包装器及其 XML |
| `paths.lib` | 路径 | `lib/*.ps1` 与 `lib/jq` |
| `paths.platform` | 路径 | `reload.ps1` 与 `service.xml.tmpl` |
| `binaries.xray`、`binaries.jq`、`binaries.curl`、`binaries.winsw` | 路径 | 缺省从包内 `vendor\windows\` 复制到位的可执行文件；`-BinarySource` 可覆盖来源 |
| `binaries.powershell`、`binaries.sc` | 路径 | 系统工具；缺省位于 `SystemRoot` 下 |
| `services.supervisor.name` | 名称 | supervisor 服务 id |
| `services.supervisor.description` | 文本 | supervisor 服务描述 |
| `services.xray.name` | 名称 | Xray 服务 id；必须与 supervisor 名不同 |
| `services.xray.description` | 文本 | Xray 服务描述 |
| `services.start_type` | 枚举 | supervisor 的启动类型：`Automatic`、`Manual` 或 `Disabled` |
| `services.xray_start_type` | 枚举 | Xray 服务的启动类型 |
| `services.log_mode` | 枚举 | WinSW `<log mode>`：`roll-by-size`、`roll` 或 `roll-by-time` |
| `services.log_size_kb`、`services.log_keep` | 整数 | WinSW 轮转大小与保留文件数 |
| `services.stop_timeout` | 文本 | WinSW `<stoptimeout>`，例如 `15 sec` |
| `services.recovery_actions`、`services.recovery_reset_seconds` | 文本/整数 | `sc failure` 动作与重置周期 |
| `supervisor.poll_seconds` | 整数 | inbox 轮询间隔 |
| `supervisor.health_interval_seconds` | 整数 | supervisor 两次健康检查之间的间隔 |
| `supervisor.health_timeout_seconds` | 整数 | 单次健康检查的包装器上限 |
| `supervisor.reload_timeout_seconds` | 整数 | supervisor reload 尝试的包装器上限 |
| `apply.jq_timeout_ms` | 整数 | 单次 jq 调用的包装器上限 |
| `apply.settle_seconds` | 整数 | 安装候选配置到探测之间的等待 |
| `apply.health_timeout_seconds` | 整数 | apply 健康探测的时间预算 |
| `apply.health_timeout_ms` | 整数 | 该次探测的包装器上限 |
| `apply.reload_timeout_ms` | 整数 | 事务内 reload 的包装器上限 |
| `apply.xray_test_timeout_ms` | 整数 | `xray run -test` 的包装器上限 |
| `apply.sample_timeout_base_ms`、`apply.sample_timeout_per_node_ms`、`apply.sample_timeout_max_ms` | 整数 | 采样预算：基数、每节点增量与上限 |
| `health.probe_timeout_seconds` | 整数 | 探测总时间预算 |
| `health.probe_max_seconds` | 整数 | 单次 curl 请求上限 |
| `health.retry_delay_seconds` | 整数 | 唯一一次传输重试前的等待 |
| `health.latency_codes` | 数组 | 视为可达的 HTTP 状态码 |
| `sample.port_window_start`、`sample.port_window_end` | 整数 | 探针使用的环回端口窗口 |
| `sample.latency_attempts`、`sample.latency_timeout_seconds` | 整数 | 延迟探测次数与上限 |
| `sample.download_timeout_seconds`、`sample.site_timeout_seconds` | 整数 | 下载与站点探测上限 |
| `sample.ready_attempts`、`sample.ready_interval_ms` | 整数 | 等待探针监听就绪的次数与间隔 |
| `inbox.files` | 数组 | 三件套文件名 |
| `inbox.ready_marker`、`inbox.attempted_marker` | 名称 | `.ready` 与 `.attempted` 标记名 |
| `inbox.lock_file`、`inbox.apply_lock_file`、`inbox.work_lock_file` | 名称 | `paths.state` 之下的锁文件名 |
| `inbox.max_entries`、`inbox.max_bytes` | 整数 | 单次发布 bundle 的条目数与字节上限 |
| `log.level` | 枚举 | 写入新基础配置的 Xray loglevel |
| `acl.owner_sid` | SID | 所有新建对象强制属主 |
| `acl.allowed_sids` | 数组 | 允许出现在新建对象上的唯一一组身份 |
| `acl.rights` | 枚举 | 授予这些身份的权限 |

`config/package.config.schema.json` 既是接受的键树也是校验器：`lib/paths.ps1` 解释它（类型、模式、范围、枚举、数组元素），schema 未声明的键一律拒绝。`config/package.config.example.json` 提供回退值；交付测试会比较它的键集合与 schema，两者无法在无人察觉时脱节。`install_root` 是示例唯一省略的键：它在代码中派生，这也是针对字面部署路径的 grep 能保持干净的原因。

二进制随包交付：`vendor\windows\`（`xray.exe`、`jq.exe`、`winsw.exe`、`geoip.dat`、`geosite.dat`）由 `install.ps1` 复制到 `binaries.*` 与 `paths.config` 同目录，`-BinarySource DIR` 可改用自备构建。归档约 29 MB，装完约 81 MB；版本与许可证见包根 `THIRD-PARTY-LICENSES.md`（Xray-core MPL-2.0、jq MIT、curl MIT、WinSW MIT）。

## 服务

由 `platform/windows/service.xml.tmpl` 渲染出两个 WinSW 服务：

- `services.supervisor.name` — `powershell.exe -File <lib>\supervisor.ps1 -Device <id>`。轮询 inbox、执行 apply，并在每个间隔做一次健康/reload 检查。
- `services.xray.name` — `xray.exe run -config <paths.config>`。开机时若它已停止且未被禁用，由 supervisor 启动。它的定义带 `<env name="XRAY_LOCATION_ASSET" value="<paths.config 的父目录>"/>`，WinSW 2.x 把该变量放进子进程环境，Xray 因此能从 geo 数据已复制到的目录加载 `geoip.dat`/`geosite.dat`。

`service.xml.tmpl` 不含部署路径：`@SERVICE_ID@`、`@SERVICE_NAME@`、`@SERVICE_DESCRIPTION@`、`@EXECUTABLE@`、`@ARGUMENTS@`、`@WORKING_DIRECTORY@`、`@LOG_PATH@`、`@LOG_MODE@`、`@LOG_SIZE_KB@`、`@LOG_KEEP_FILES@` 与 `@STOP_TIMEOUT@` 全部取自配置；`@XRAY_ASSET@` 是可选的环境项值，渲染 Xray 服务时填入资产目录，渲染 supervisor 时整行删除。渲染后仍残留占位符属于安装错误。

## 运行职责

- `lib/apply.ps1` 是运行期 Xray 配置与 `state\applied.json` 的唯一写入方。`state\pending.json` 存在时它拒绝运行；事务失败时要么恢复上一份可用字节，要么留下明确的未确认状态。
- `lib/supervisor.ps1` 在工作期间持有 `state\service-work.lock`；`state\apply.lock` 归 `apply.ps1` 所有，supervisor 遇到它时让位。
- `platform/windows/reload.ps1` 重启 Xray 服务，并证明健康端口属于它的子进程，而不是无关监听者。
- `lib/health.ps1` 只读：0 健康、2 已验证降级、1 失败、124 超时、125 前置条件不可用。
- `lib/inbox.ps1` 在 apply 读取之前把 `.ready` bundle 复制进私有运行目录，记录这次 attempt，并只在得到终态结果后撤下标记。

## 退出码

`install.ps1`：0 已安装或完全一致，1 拒绝且未写入任何内容。

`upgrade.ps1`：0 升级完成，1 拒绝，2 已回滚并验证，3 回滚未确认（备份与两份 manifest 保留在 `state\upgrade-backup\`）。

`apply.ps1`：0 已应用、applied-degraded、跳过或禁用；75 表示 apply 锁被占用（inbox 轮次把该 bundle 记为延后并重试）；其他为 1，并由 `state\last_result` 与 `state\last_error` 描述结果。未结算的 `state\pending.json` 同样阻止新的 apply，此时 supervisor 暂停自动工作而不是重试。

`uninstall.ps1`：0 已删除或无可删除，1 拒绝。

## 状态

`status.ps1` 每行输出一个键；`-Json` 把同样的键输出为一个对象。键：`prefix`、`version`、`platform`、`device`、`config`、`config_file`、`state_dir`、`inbox_dir`、`log_dir`、`bin_dir`、`applied_version`、`applied_snapshot_id`、`last_result`、`last_error`、`health_port`、`pending`、`inbox_ready`、`inbox_attempted`、`supervisor_service`、`supervisor_state`、`xray_service`、`xray_state`、`lock_apply`、`lock_install`。

## 无回归装置时的验证

构建机上没有 PowerShell 宿主，因此交付以结构检查与模拟回放验证，而非实际执行：

- 每个 `.ps1` 检查引号、花括号、圆括号与 here-string 是否配对；
- 每个 jq 程序都编译一次（`jq -n -L lib/jq -f ...`），三个构建程序针对随包示例与 schema 实跑；
- `config/package.config.schema.json` 与 `config/package.config.example.json` 都做校验，并比较两者的键集合（示例只允许省略 `install_root`）；
- install、upgrade、status 使用的判定表用 Python 针对同样的键名与退出码回放。

`docs/INSTALL.md` 列出真实主机仍须证明的项目：PowerShell 5.1 执行、WinSW 注册、ACL 生效以及一次端到端 apply。
