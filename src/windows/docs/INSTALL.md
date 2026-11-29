# 安装

本流程在一台 Windows 主机上安装设备端包。前提是已提升权限的 Windows PowerShell 5.1 会话；xray/jq/winsw 与 geo 数据由包内 `vendor\windows\` 提供，安装器从不下载、启动服务，也不写运行期 Xray 配置。

## 1. 包清单与安装顺序

四个归档由同一份源码树构建，归档名就是解开后的目录名。

| 归档名 | 解压目录 | 角色 | 安装在哪台机器 |
| --- | --- | --- | --- |
| `proxy-agent-linux-1.0.0.tar.gz` | `proxy-agent-linux-1.0.0/` | 设备包（agent） | Linux 设备 |
| `proxy-agent-android-1.0.0.tar.gz` | `proxy-agent-android-1.0.0/` | 设备包（agent） | Android 设备 |
| `proxy-agent-windows-1.0.0.zip` | `proxy-agent-windows-1.0.0/` | 设备包（agent） | Windows 设备 |
| `proxy-distributor-1.0.0.tar.gz` | `proxy-distributor-1.0.0/` | 控制端 | 控制端主机 |

安装顺序固定：先装三个 agent 包，最后装 `proxy-distributor`。agent 包负责建立 `<package>/inbox`、`<package>/state` 与发布方使用的锁；控制端第一轮要向这些目录发布并取锁，agent 未装好时第一轮直接失败。三个 agent 包之间没有先后要求。同一台机器既作控制端又作设备时，两个包解到各自独立的目录，互不覆盖。

控制端不需要 Ansible：它只用 `ssh` 与 `scp` 连设备，凭据是一对本机私钥/设备上的 `authorized_keys`，`known_hosts` 里要有每台设备的主机键（首次连接先核对指纹），目标端要给出 sudo 或 root/管理员直接执行的规则（发布、取锁与 apply 都需要提升权限）。

四个归档里三个设备包都自带二进制与 geo 数据，因此归档与安装占用如下（十进制近似值，`-BinarySource` 改用自备二进制后安装占用随之变化）：

| 包 | 归档 | 解压后安装占用 |
| --- | --- | --- |
| `proxy-agent-linux-1.0.0.tar.gz` | ≈41 MB | ≈126 MB |
| `proxy-agent-android-1.0.0.tar.gz` | ≈21 MB | ≈66 MB |
| `proxy-agent-windows-1.0.0.zip` | ≈29 MB | ≈81 MB |

二进制版本与许可证见包根 `THIRD-PARTY-LICENSES.md`：Xray-core（MPL-2.0）、jq（MIT）、curl（MIT）、WinSW（MIT）。

## 2. 前置条件

主机必须提供：

- Windows 10、Windows 11 或 Windows Server 2016 及以上，带 Windows PowerShell 5.1（`$PSVersionTable.PSVersion` 报告 5.1）。
- 已提升权限的会话：安装器会在 `CommonApplicationData` 下创建受保护目录、写入服务定义并注册服务。
- 二进制随包交付，不需要另行下载：`vendor\windows\` 已含 `xray.exe`、`jq.exe`、`winsw.exe`、`geoip.dat`、`geosite.dat`，`install.ps1` 默认把它们复制到 `binaries.*` 与 `paths.config` 所在目录。`curl.exe` 不随包交付，安装器回退到 `%SystemRoot%\System32\curl.exe`。要用自备构建时把文件放进一个目录并用 `-BinarySource DIR` 指向它；版本与许可证见包根 `THIRD-PARTY-LICENSES.md`（Xray-core MPL-2.0、jq MIT、curl MIT、WinSW MIT）。
- 构建器输出的 Xray 配置中必须有一个健康入站：`127.0.0.1` 上的 `socks`，tag 为 `pm-health-socks`，`auth: noauth`，`udp: false`。`lib/apply.ps1` 在安装每个候选配置之前都用 `xray run -test` 证明它，因此不兼容的基础配置会 fail-closed，而不会被写入。

本包从不安装、下载、启用或升级这些二进制；geo 资源位置通过渲染出的服务定义传给 Xray（见第 4 节）。

## 3. 放置与校验

把交付归档展开到目标安装根目录之外，例如：

```powershell
Expand-Archive .\proxy-agent-windows-1.0.0.zip -DestinationPath C:\
Set-Location C:\proxy-agent-windows-1.0.0
```

bundle 自带校验：`MANIFEST.json` 列出每个 payload 文件的 sha256。`install.ps1` 校验全部条目，manifest 未列出的 payload 文件同样拒绝。

## 4. 配置

二进制随包交付，位于解压目录下的 `vendor\windows\`：

```
vendor\windows\xray.exe
vendor\windows\jq.exe
vendor\windows\winsw.exe
vendor\windows\geoip.dat
vendor\windows\geosite.dat
```

`install.ps1` 默认从这里复制：`xray.exe`、`jq.exe`、`winsw.exe`、`curl.exe` 到配置的 `binaries.*`，`geoip.dat`/`geosite.dat` 到 `paths.config` 所在目录（`paths.config` 的父目录）。目标已存在且哈希不同则默认拒绝，需显式 `-ReplaceBinaries`。若要改用自己准备的可执行文件，把这些文件放进同一目录并用 `-BinarySource DIR` 指向它，同名文件优先于包内副本；`curl.exe` 未随包交付时会回退到 `%SystemRoot%\System32\curl.exe`。

geo 数据所在目录同时写进 Xray 服务的环境：渲染 `<bin>\<services.xray.name>.xml` 时加入 `<env name="XRAY_LOCATION_ASSET" value="<paths.config 的父目录>"/>`，WinSW 2.x 会把该变量传给 `xray.exe`。supervisor 服务的定义不带这一行，渲染器在没有资产目录时整行丢弃而不是留空。

生成配置文件：

```powershell
New-Item -ItemType Directory C:\proxy-config | Out-Null
Copy-Item .\config\package.config.example.json C:\proxy-config\package.config.json
notepad C:\proxy-config\package.config.json
```

至少设置：

- `device.id` — 本机对外的设备 id；必须是控制端发布的 `devices.json` 中 Windows 条目的名字。示例值 `replace-with-device-id` 是占位符，必须替换。
- `install_root` — 可选。缺省时由 `[Environment]::GetFolderPath('CommonApplicationData')` 加 `\proxy-package` 派生。要装到其他位置或盘符时显式设置；它不能是盘根或系统目录。
- `binaries.*` — 仅当可执行文件最终不在缺省路径时需要修改。
- `services.supervisor.name` 与 `services.xray.name` — 仅当这些服务 id 与主机上已有服务冲突时需要修改。

每个值在使用前都经过校验：未知键、重复键、类型错误、越界数值、含 `..` 的路径、逃出 `install_root` 的路径，都会让安装器在未写入任何内容的情况下退出。

## 5. 安装

```powershell
.\install.ps1 -Config C:\proxy-config\package.config.json -Device DEVICE_ID
```

`-Device` 在这里是可选的，因为 `device.id` 已经携带它；两者同时给出时必须一致。`-BinarySource` 也可省略，缺省使用包内 `vendor\windows\`；需要覆盖时再加。安装器按顺序执行：

1. 校验 bundle manifest（内容，且无未列出 payload）；
2. 解析配置并拒绝每个非法值；
3. 规划包内二进制与 geo 资源的目标位置（已存在不同内容且未加 `-ReplaceBinaries` 时拒绝），然后创建受保护的安装根目录及其子目录；
4. 发布 payload，不同内容不覆盖；
5. 把配置复制到 `paths.package_config` 并写入 `state\device-id`；
6. 把每个二进制复制到配置路径、geo 数据复制到 `paths.config` 同目录；
7. 渲染两份 WinSW 定义（Xray 的定义带 `XRAY_LOCATION_ASSET` 环境项），并把 WinSW 复制为 `<bin>\<service>.exe`，与 `<bin>\<service>.xml` 并列；
8. 把每个已发布文件记录进 `state\installed.manifest.json`；
9. 先以 manual 注册两个服务，应用 `services.recovery_*` 的恢复动作，再设置为配置的启动类型。

同一份 bundle 配同一份配置重跑会报告 `already installed` 且不做改动。树上已是其他版本时拒绝：应使用 `upgrade.ps1`。

## 6. 启动

```powershell
Start-Service -Name proxy-package-xray
Start-Service -Name proxy-package
Get-Service -Name proxy-package-xray, proxy-package
```

开机时由 supervisor 自己启动 Xray 服务（当它已停止且未被禁用），因此重启后只需 supervisor 为自动启动（缺省即如此）。两个服务先以 manual 注册、之后才改成配置的启动类型，所以被打断的安装不会在重启时被连带拉起。

## 7. 验证

```powershell
.\status.ps1
.\status.ps1 -Json
```

第一份 bundle 到达之前，`applied_version` 与 `last_result` 为空，`pending` 为 `false`，两个服务均报告 `running`。

控制端把 `snapshot.json`、`devices.json`、`rules.json` 与 `.ready` 发布到 `paths.inbox` 后，supervisor 复制 bundle、记录这次 attempt 并执行 apply。完成后：

- `applied_snapshot_id` 是生效快照；
- `last_result` 为 `applied`、`applied-degraded`、`skipped` 或失败码；
- `pending` 必须为 `false`。

降级结果表示有成员的池没有探针路径，或 fail-closed 的池给出了结构化应答；它属于正常结果，不是安装错误。

真实主机在首次部署时还必须确认：

- `install.ps1` 在 Windows PowerShell 5.1 下运行且 payload 校验通过；
- 两个服务注册成功且 `Start-Service` 成功；
- 渲染出的 `<bin>\<service>.xml` 与配置一致，Xray 定义里有 `<env name="XRAY_LOCATION_ASSET" value="…"/>`，WinSW 能启动其中命名的包装器；
- `install_root`、`state`、`inbox` 与 `logs` 上的 ACL 只列出配置的身份；
- 一份已发布 bundle 走到 `applied`，且 `status.ps1 -Json` 报告的 snapshot id 与控制端记录一致。

## 8. 升级

```powershell
.\upgrade.ps1 -Source . -Prefix C:\ProgramData\proxy-package -DryRun
.\upgrade.ps1 -Source . -Prefix C:\ProgramData\proxy-package
```

升级只替换代码、`docs/`、配置示例与 schema，以及两个派生的服务文件；`state\`、`inbox\`、`logs\`、`config\package.config.json` 与 `bin\` 中的操作者二进制保持不变，升级也不重启服务。事务、退出码、服务定义重渲染与手工回滚见 `docs/UPGRADE.md`。

## 9. 卸载

```powershell
.\uninstall.ps1
```

它停止并删除两个服务，然后只删除字节仍与 `state\installed.manifest.json` 匹配的文件。`state\`、`inbox\`、`logs\` 与 `config\package.config.json` 保留，因此之后的安装可以沿用同一个 device id 与 applied 状态。操作者改过的文件留在原处并列出。

`-KeepServices` 删除文件但保留服务注册。

## 10. 失败与回滚

每个写操作先留下足以判定当前状态的记录，再改文件；不确定时不假装成功。

- 安装：manifest 校验、配置解析与二进制定位都在首次写入之前完成，失败即退出且不写入。发布阶段只写不存在或字节相同的目标，不同内容不覆盖；中途失败会保留已发布文件，但不会写入 `installed.manifest.json`，修好原因后重跑同一条命令即可（相同内容被接受，幂等）。
- apply：替换运行期配置之前先落 `state\pending.json`，随后用 `xray run -test` 与一次健康探测判定；失败时恢复上一份可用字节，无法确认时保留 pending 并写 `last_result` 描述结果。`pending` 存在期间 supervisor 暂停自动工作，不领取新 bundle。
- 升级：先备份到 `state\upgrade-backup\<token>\tree\` 并记录 `manifest.before`，再逐文件替换；任一步失败按 `manifest.before` 回放、删除本次新增文件并重新哈希。退出码 0 成功、1 拒绝（除锁外未写）、2 已回滚并验证、3 回滚未确认（备份与两份 manifest 保留）。
- 服务定义：模板改动的重渲染只在渲染结果与现有字节不同时发生；服务在重启之前继续运行已加载的定义。
- 不可确认的回滚：不得当作已恢复。按保留的备份与 manifest 人工比对盘上字节与哈希，确认一致后再继续。
