# 升级

升级替换已安装树中的代码，不碰操作者数据，也不重启服务。

## 替换范围

只替换以下相对路径，内容一律来自新 bundle 的 manifest：

```
install.ps1  upgrade.ps1  uninstall.ps1  status.ps1  apply.ps1  VERSION  MANIFEST.json
lib/  platform/  docs/
config/package.config.example.json  config/package.config.schema.json
```

其余保持不变：

- `state\` — install-id、applied/active、generations、pending/claim、receipts、barriers、quarantine、base 配置与锁；
- `inbox\` — 已发布但尚未领取的 `bundle-*` 目录与 `claimed-*` 目录；
- `logs\` — 服务日志；
- `config\package.config.json` — 操作者配置；
- `bin\` — `binaries.*` 指定的可执行文件（默认由安装器从包内 `vendor\windows\` 复制到位）。

新 bundle 不再携带、且旧 manifest 记录为 `owner_class=package` 的代码文件（例如 v1.0 的 inbox/sample/reload 模块）会在身份（sha256 + file ID + install-id）全部匹配时删除；被修改或身份不明的文件保留并报告。

`bin\` 中另有两个派生产物由升级刷新，而不是随包交付：`<service>.exe`（`binaries.winsw` 的副本）与 `<service>.xml`（由 `service.xml.tmpl`、已安装配置与活动代路径渲染）。服务正在运行的包装器会被跳过并留下提示，因其镜像正处于使用中；重启服务后生效。`binaries.*` 本身从不复制：需要更换 `xray.exe`、`jq.exe`、`curl.exe` 或 `winsw.exe` 时，按官方校验值核对后手动替换，再重启使用它们的服务。

## 过程

在新 bundle 目录执行：

```powershell
.\upgrade.ps1 -Source . -Prefix C:\ProgramData\proxy-manager -DryRun
.\upgrade.ps1 -Source . -Prefix C:\ProgramData\proxy-manager
```

`-Prefix` 指定已安装树，其 `config\package.config.json` 提供本次运行使用的全部路径。在已安装树内执行脚本时，`-Prefix` 缺省为脚本自身位置。`-Source` 是新 bundle（缺省为脚本所在目录）。`-DryRun` 列出会变化的文件与版本变化，不写任何内容。

首次写入之前检查：

- bundle manifest 校验通过，且没有未列出的 payload 文件；
- `state\installed.manifest.json` 存在，说明包确实装在本地；
- `state\device-id` 存在且等于配置中的 `device.id`；
- `state\pending.json` 与 `state\claim.json` 不存在，`state\freeze` 不存在；
- 没有其他 install/upgrade 持有 `state\install.lock`，且没有 apply 在运行（`state\apply.lock` 不是 busy）。

## 事务

1. 待替换的文件复制到 `state\upgrade-backup\<token>\tree\`，并记录到 `manifest.before`。
2. 首次替换之前发布 `state\upgrade.json`，`phase=in-progress`。
3. 每个文件先写同目录临时文件再 rename 到位；随后对整个替换集合重新计算哈希。
4. 重写 `state\installed.manifest.json`：保留 install-id；替换集合之外的条目逐字段保留（含 operator 的 owner_class 与 file_id），替换集合内的条目重算 `sha256`、`mode`、`file_id`，`owner_class=package`。
5. 写入 `manifest.after`，journal 转为 `phase=complete`。

任一步失败都会按 `manifest.before` 逐文件回放、删除本次升级新建的文件，并重新哈希整棵树。

| 退出码 | 含义 |
| --- | --- |
| 0 | 升级完成；替换集合已按新 manifest 验证 |
| 1 | 拒绝；除锁之外没有写入 |
| 2 | 已回滚；树哈希回到 `manifest.before` |
| 3 | 回滚未确认；备份与两份 manifest 保留待查 |

备份目录与 `upgrade.json` 在成功后同样保留，记录改动内容。确认不再需要后手动删除。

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

升级不重启 supervisor 或 Xray。运行中的 supervisor 继续执行已加载的代码；下一次 apply、健康检查或 reload 才使用新代码。新 bundle 改动的行为必须立即生效时，显式重启服务：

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

按记录把每个文件从 `tree\` 复制回原位，并核对 sha256。更简单的路径是先 `uninstall.ps1`、再安装旧 bundle：`state\`、`inbox\`、`logs\` 与 `config\package.config.json` 在两次操作中都保留。
