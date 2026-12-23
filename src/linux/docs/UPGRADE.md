# 升级

升级把已安装树的包文件替换成新 bundle 的内容，不碰操作者数据，也不重启运行中的服务。
普通升级一律在**新 bundle** 的目录里用新包的入口执行：

```
cd /path/to/proxy-agent-linux-1.2.1
bin/upgrade.sh --source . --prefix /opt/proxy-manager --dry-run
bin/upgrade.sh --source . --prefix /opt/proxy-manager
```

`--prefix` 指定已安装树，其 `config/package.conf` 提供本次运行使用的全部路径。
`--source` 是新 bundle（缺省为脚本所在目录）。`--dry-run` 列出会变化的文件与版本变化，
不写任何内容。新包的 `bin/upgrade.sh` 会更新随包文件，并清理已经不再交付的旧包文件，
无需手工处理旧副本。

## 替换与清理范围

替换的随包文件（内容一律来自新 bundle 的 manifest）：

```
VERSION  MANIFEST.sha256  bin/  lib/  core/  contract/  schema/  platform/
docs/  tests/  licenses/  config/package.conf.example  config/package.conf.schema.json
```

其余保持不变：

- `STATE_DIR` — applied 状态、上一份可用配置、pending 事务、device id 与锁；
- `INBOX_DIR` — 已发布并提交（带 bundle.json）的 bundle；
- `PREFIX/config/package.conf` — 操作者配置。旧版本写过的
  `HEALTH_TIMEOUT`、`APPLY_SETTLE_SECONDS` 已经废止：解析器仍接受并忽略它们（含旧值），
  所以从 1.1.1 升级时原配置不必先改，其余未知键或重复键仍拒绝；
- `PREFIX/bin/{xray,jq,curl}` 与 `PREFIX/share/xray` — 随包二进制与 geo 数据。它们不是
  bundle payload，不在替换计划里，升级既不移动也不改记录；记录保留意味着卸载仍能按身份
  删除它们。

旧安装中属于本包、但新 bundle 已不再交付的文件（例如 1.1.1 的
`core/check-pools.sh`、`platform/linux/health.sh`、`platform/linux/reload.sh`）会在本次
升级中删除。删除前同样要求身份 CAS：`state/installed.manifest` 必须记录它是本安装的
`owner=package` 对象（同一个 install id），并且磁盘上的 sha256、权限与 `dev:ino` 仍与记录
一致。被改动过、无法证明归属或不是本包记录的对象一律不删，只在 stderr 提示，并在安装
记录里保留原行，由操作者决定去留。

随包文档、配置示例与配置 schema 属于包负载，随升级一起替换（同样要过身份 CAS），因此
由升级一并更新。渲染出的 unit、logrotate 片段与 Xray
drop-in 仍是派生产物：见下文「Unit 模板」。

## 过程

首次写入之前检查：

- bundle manifest 校验通过，且没有未列出的 payload 文件；
- `state/installed.manifest` 存在，说明包确实装在本地；
- `state/pending.json` 不存在（没有未结算的 apply）；
- `INBOX_DIR` 中没有未结算的 claimed-* 目录；
- 同一把内核 flock（`state/apply.lock`）由 install/upgrade/uninstall/apply/guard 共用；拿不到锁（或锁状态不可证明）即拒绝，不写任何内容。

## 事务

1. 待替换与待删除的文件复制到 `STATE_DIR/upgrade-backup/<token>/tree/`，并记录到
   `manifest.before`（`sha256 mode path`）；原 `state/installed.manifest` 另存为
   `<token>/installed.before`，供回滚恢复整份记录。
2. 首次改动之前发布 `STATE_DIR/upgrade.json`，`phase=in-progress`。
3. 每个替换文件先写同目录临时文件，设置 manifest 权限、`chown 0:0`，再 rename 到位；
   随后对整个替换集合重新计算哈希。
4. 逐文件删除身份 CAS 仍成立的旧包文件（重命名前/后都重新核对身份）。
5. 重写 `state/installed.manifest`：替换文件的行取自新 manifest，已删除旧文件的行删除；
   被改动而保留的旧文件、操作者对象与随包二进制等计划外条目保留原行。记录会先整体校验：
   缺字段（旧五字段格式）、未知 owner 或坏身份一律拒绝升级；存在 `state/pending.json`
   也在锁内再次拒绝。
6. 写入 `manifest.after`，journal 转为 `phase=complete`。

任一步失败都会按 `manifest.before` 逐文件回放（包括已删除的旧文件）、删除本次升级新建的
文件，按 `installed.before` 恢复安装记录并重新记录恢复后文件的真实 `dev:ino`，然后重新
哈希整棵树。退出码：

| 退出码 | 含义 |
| --- | --- |
| 0 | 升级完成；替换集合已按新 manifest 验证 |
| 1 | 拒绝；除锁之外没有写入 |
| 2 | 已回滚；树哈希回到 `manifest.before` |
| 3 | 回滚未确认；备份与两份 manifest 保留待查 |

备份目录与 `upgrade.json` 在成功后同样保留，作为改动证据。确认不再需要后手动删除。

## 运行中的服务

升级不重启 guard、timer 或 Xray。运行中的 guard 继续执行已加载的代码；下一次 apply 或 reload 才使用新代码。若新 bundle 改动的行为必须立即生效，显式重启 unit：

```
systemctl restart UNIT_PREFIX.service
systemctl restart UNIT_PREFIX.timer
```

## Unit 模板

`platform/linux/units/*.in` 与 `logrotate.conf.in` 作为代码随新 bundle 替换，但
`SYSTEMD_UNIT_DIR`、`LOGROTATE_DIR` 与 `XRAY_ASSET_DROPIN` 中已渲染的文件不会由升级重写：
已安装的 unit 或 drop-in 可能被主机上的人改过。若模板现在的渲染结果不同，`bin/upgrade.sh`
会报告，并把决定留给操作者：

```
bin/install.sh --update-units
```

该路径只重渲染派生文件，且只在已渲染文件的当前字节仍与 `state/installed.manifest` 记录
一致时才替换；被改过的 unit 会被拒绝。代码与文档仍由新包的 `bin/upgrade.sh` 更新，不需要
卸载或删除文件。之后重跑 `systemctl daemon-reload`（安装器会做）。

Xray 的 geo 资源 drop-in（`XRAY_ASSET_DROPIN`，导出 `XRAY_LOCATION_ASSET`）属于同一类派生文件：升级只会报告它的渲染差异，不直接改写；`XRAY_ASSET_DIR` 变更后必须显式 `bin/install.sh --update-units` 才会重渲染。

## 从系统路径布局迁移

旧布局把随包二进制写进 `/usr/bin/jq`、`/usr/local/bin/xray` 等系统路径。当前版本的默认安装把它们放在 `$PREFIX/bin`，`bin/upgrade.sh` 只替换包文件，不做搬移。这类旧布局仍按 `docs/INSTALL.md` §5 用同一份配置执行一次安装器完成迁移：

```
bin/install.sh --config PREFIX/config/package.conf --device DEVICE_ID --update-units
```

安装器会渲染配置中的四个包内路径、发布二进制、并（凭 `--update-units` 与仍一致的身份记录）重渲染 unit 与 geo drop-in。迁移完成后，后续版本升级继续使用新 bundle 的 `bin/upgrade.sh`。旧布局写过的系统副本不再属于新记录，需要时人工核对后清理。

## 手工回滚

升级成功后若主机必须回到旧代码，备份树加 `manifest.before` 就足够：

```
cd /opt/proxy-manager/state/upgrade-backup/<token>
# manifest.before 每行：sha256 mode /absolute/path
```

从 `tree/` 逐个复制回原位，恢复记录的权限并核对 sha256；已删除的旧文件也在这份
`manifest.before` 与 `tree/` 里，按同一方式恢复。`installed.before` 是升级前的完整安装
记录，恢复后按实际文件重新核对 `dev:ino` 与哈希。手工回滚只按这份备份恢复，不经过卸载或安装事务。
