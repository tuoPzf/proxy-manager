# 升级（1.2.1）

升级替换已安装树中的代码，不碰操作者数据，也不重启服务。

## 替换范围

只替换以下相对路径，内容一律来自新 bundle 的 manifest：

```
install.ps1  upgrade.ps1  uninstall.ps1  status.ps1  apply.ps1  VERSION  MANIFEST.json
lib/  platform/  docs/  tests/  licenses/
config/package.config.example.json  config/package.config.schema.json
```

其余保持不变：

- `state\` — install-id、applied/active、generations、pending/claim、receipts、barriers、quarantine、base 配置与锁；
- `inbox\` — 已发布但尚未领取的 `bundle-*` 目录与 `claimed-*` 目录；
- `logs\` — 服务日志；
- `config\package.config.json` — 操作者配置（旧版遗留的七个已退休网络质量叶子键会被忽略，其余未知键仍拒绝）；
- `bin\` — `binaries.*` 指定的可执行文件（默认由安装器从包内 `vendor\windows\` 复制到位）。

新 bundle 不再携带、且旧 manifest 记录为 `owner_class=package` 的代码文件（例如 1.1.x 的 `lib/health.ps1`、`lib/jq/health-plan.jq`）会在身份（sha256 + NTFS 文件 ID + install-id）全部匹配时删除；被修改、身份不明或删不掉的文件保留并报告，其 manifest 行也原样保留，不会变成无记录的孤儿文件。

`bin\` 中另有两个派生产物由升级刷新，而不是随包交付：`<service>.exe`（`binaries.winsw` 的副本）与 `<service>.xml`（由 `service.xml.tmpl`、已安装配置与活动代路径渲染）。服务正在运行的包装器会被跳过并留下提示，因其镜像正处于使用中；重启服务后生效。`binaries.*` 本身从不复制：需要更换 `xray.exe`、`jq.exe`、`curl.exe` 或 `winsw.exe` 时，按官方校验值核对后手动替换，再重启使用它们的服务。

## 过程

在新 bundle 目录执行：

```powershell
.\upgrade.ps1 -Source . -Prefix C:\ProgramData\proxy-manager -DryRun
.\upgrade.ps1 -Source . -Prefix C:\ProgramData\proxy-manager
```

`-Prefix` 指定已安装树，其 `config\package.config.json` 提供本次运行使用的全部路径。在已安装树内执行脚本时，`-Prefix` 缺省为脚本自身位置。`-Source` 是新 bundle（缺省为脚本所在目录）。`-DryRun` 列出会变化的文件与版本变化，不写任何内容，但同样执行下面的记录校验与身份 CAS 检查。

首次写入之前检查（写入前的只读预检与持锁后的复检各执行一次）：

- bundle manifest 校验通过，且没有未列出的 payload 文件；
- `state\installed.manifest.json` 存在、结构完整（六字段行、合法路径/摘要/安装 ID/所有者/文件 ID），`version` 与已安装 `VERSION` 一致，`install_id` 与 `state\install-id` 一致；格式损坏或版本不一致直接拒绝，不重写该记录；
- `state\device-id` 存在且等于配置中的 `device.id`；
- `state\pending.json`、`state\claim.json`、`state\freeze` 均不存在；
- `state\upgrade.json` 不存在，或处于允许再次升级的终态 `complete` / `rolled-back`；`in-progress` / `rollback-unconfirmed` 或未知 phase 会拒绝，提示先调查或恢复；
- 没有其他 install/upgrade 持有 `state\install.lock`，且没有 apply 在运行（`state\apply.lock` 可独占打开）。两把锁在整个事务期间一直持有，不是检查后立即释放。

### 身份 CAS（冲突即拒绝）

对替换范围内每一个**已经存在**的目标路径，升级把自己当成一次 compare-and-swap：该路径必须在 `state\installed.manifest.json` 中有一条记录，且 `owner_class=package`、`install_id` 等于本安装、`sha256` 等于当前文件内容、NTFS 文件 ID（`volume:high:low`）等于记录值。任一不符——未登记路径、被操作者改过的文件、被替换过的文件、符号链接/重解析点或非普通文件——都在写入前拒绝（退出码 1，不写任何文件）。不存在的路径视为新文件，可以创建。

备份完成、每个文件真正替换之前，还会再证明一次目标仍是备份时的那份已登记对象（`identity changed since the upgrade check`），并重新核验源文件字节仍等于 bundle manifest 的摘要；防止检查与写入之间被编辑或被其它进程替换。

## 事务

1. 在持有 `state\install.lock` 与 `state\apply.lock` 时，重新执行静默检查、journal 检查和身份 CAS。
2. 待替换的文件与旧版将被清理的候选废弃文件复制到 `state\upgrade-backup\<token>\tree\`，记录到 `manifest.before`，并保存原 `state\installed.manifest.json` 为 `installed.manifest.before`。
3. 首次替换之前发布 `state\upgrade.json`，`phase=in-progress`。
4. 每个文件读取源字节并复核摘要，先写同目录临时文件、刷盘、保护 ACL 再 rename 到位；随后对整个替换集合重新计算哈希。
5. 处理旧版遗留、新 bundle 已不再携带的代码文件（见上）；保留的文件保留其 manifest 行。
6. 重写 `state\installed.manifest.json`：保留 install-id；替换集合之外的条目逐字段保留（含 operator 的 `owner_class` 与 `file_id`）；替换集合内的条目重算 `sha256`、`mode`、`file_id`，`owner_class=package`。
7. 写入 `manifest.after`，journal 转为 `phase=complete`。

任一步失败都会按 `manifest.before` 逐文件回放，恢复本次已经删除的废弃文件，删除本次升级新建的文件并确认其不存在，重新哈希全部备份文件，然后用恢复后对象的真实 `file_id`/`mode` 重写 `state\installed.manifest.json`（版本字段保持升级前的值）；只有以上全部通过才把 journal 写成 `rolled-back` 并退出 2。`MANIFEST.json` 不列自身摘要，升级以通过校验的 bundle 内 `MANIFEST.json` 字节为期望值，同样替换并登记。

| 退出码 | 含义 |
| --- | --- |
| 0 | 升级完成；替换集合已按新 manifest 验证 |
| 1 | 拒绝；除锁和已存在的备份外没有写入（CAS、状态或记录冲突） |
| 2 | 已回滚；文件哈希回到 `manifest.before`，安装记录已按恢复对象重算 |
| 3 | 回滚未确认；备份、两份 manifest 与 `installed.manifest.before` 保留待查 |

备份目录与 `upgrade.json` 在成功后同样保留，记录改动内容。确认不再需要后手动删除。上一次升级的 `in-progress` 或 `rollback-unconfirmed` journal 不会被自动重放：先按备份与 `installed.manifest.before` 核对现场，再决定恢复或人工收尾，之后才能再次升级。

## 服务定义

`platform\windows\service.xml.tmpl` 作为代码被替换。由于两份 `<bin>\<service>.xml` 由该模板与已安装配置生成，模板渲染结果不同时升级会重新渲染：

```
upgrade: re-rendered service definition proxy-package.xml; restart the service to apply it
```

重新渲染的文件会记录进 `state\installed.manifest.json`。服务在重启之前继续运行已加载的定义：

```powershell
Restart-Service -Name proxy-package
```

Xray 定义的 `<arguments>` 由 `Get-V11RunConfigPath` 决定：存在活动代时继续指向 `state\generations\<gen>\config.json`，否则指向 `paths.config`。这样升级不会把运行中的服务重新指回一个不存在或过期的运行期配置。`<env name="XRAY_LOCATION_ASSET" value="…"/>` 同样由这次重渲染刷新。

若重新渲染失败，升级会报告，并把决定留给操作者：对同版本的树执行 `install.ps1 -Config C:\proxy-config\package.config.json -NoServices` 可以在不动服务的情况下重新渲染。

## 运行中的服务

升级不重启 supervisor 或 Xray。运行中的 supervisor 继续执行已加载的代码；下一次 apply 或 `apply.ps1 -Guard` 运行代校验才使用新代码。新 bundle 改动的行为必须立即生效时，显式重启服务：

```powershell
Restart-Service -Name proxy-package
Restart-Service -Name proxy-package-xray
```

## 手工回滚

升级成功后若主机必须回到旧代码，备份树加 `manifest.before` 就足够：

```powershell
$backup = 'C:\ProgramData\proxy-manager\state\upgrade-backup\<token>'
Get-Content "$backup\manifest.before" | ConvertFrom-Json | Select-Object -ExpandProperty files
```

按记录把每个文件从 `tree\` 复制回原位，核对 sha256，并按恢复后对象的真实文件 ID/SDDL 更新 `state\installed.manifest.json`（`installed.manifest.before` 是升级前的记录；复制后文件 ID 会变，不能只拷回旧记录）。更简单的路径是先 `uninstall.ps1`、再安装旧 bundle：`state\`、`inbox\`、`logs\` 与 `config\package.config.json` 在两次操作中都保留。
