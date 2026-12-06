# 升级

升级替换已安装树中的代码，不碰操作者数据，也不重启运行中的服务。

## 替换范围

只替换以下相对路径，内容一律来自新 bundle 的 manifest：

```
core/  schema/  platform/  bin/  lib/  VERSION
```

其余保持不变：

- `STATE_DIR` — applied 状态、上一份可用配置、pending 事务、device id 与锁；
- `INBOX_DIR` — 已发布并提交（带 bundle.json）的 bundle；
- `PREFIX/config/package.conf` — 操作者配置；
- `PREFIX/bin/{xray,jq,curl}` 与 `PREFIX/share/xray` — 随包二进制与 geo 数据。它们不是 bundle payload，不在替换计划里，升级既不移动也不改记录；记录保留意味着卸载仍能按身份删除它们。

文档、配置示例与配置 schema 随 bundle 交付，但升级不会重新发布它们。若已安装主机上需要更新，先删掉旧副本再用 `bin/install.sh` 重装，或有意识地直接编辑已安装文件。

## 过程

在新 bundle 目录执行：

```
bin/upgrade.sh --source . --prefix /opt/proxy-manager --dry-run
bin/upgrade.sh --source . --prefix /opt/proxy-manager
```

`--prefix` 指定已安装树，其 `config/package.conf` 提供本次运行使用的全部路径。`--source` 是新 bundle（缺省为脚本所在目录）。`--dry-run` 列出会变化的文件与版本变化，不写任何内容。

首次写入之前检查：

- bundle manifest 校验通过，且没有未列出的 payload 文件；
- `state/installed.manifest` 存在，说明包确实装在本地；
- `state/pending.json` 不存在（没有未结算的 apply）；
- `INBOX_DIR` 中没有未结算的 claimed-* 目录；
- 同一把内核 flock（`state/apply.lock`）由 install/upgrade/uninstall/apply/guard 共用；拿不到锁（或锁状态不可证明）即拒绝，不写任何内容。

## 事务

1. 待替换的文件复制到 `STATE_DIR/upgrade-backup/<token>/tree/`，并记录到 `manifest.before`（`sha256 mode path`）。
2. 首次替换之前发布 `STATE_DIR/upgrade.json`，`phase=in-progress`。
3. 每个文件先写同目录临时文件，设置 manifest 权限、`chown 0:0`，再 rename 到位；随后对整个替换集合重新计算哈希。
4. 重写 `state/installed.manifest`：替换计划之外的条目保留，计划内的条目取自新 manifest。随包二进制（`PREFIX/bin/xray` 等）不在任何 bundle manifest 里，因此永远属于"计划之外"，升级不会丢掉它们的所有权记录。记录会先整体校验：缺字段（旧五字段格式）、未知 owner 或坏身份一律拒绝升级；存在 `state/pending.json` 也在锁内再次拒绝。
5. 写入 `manifest.after`，journal 转为 `phase=complete`。

任一步失败都会按 `manifest.before` 逐文件回放、删除本次升级新建的文件，并重新哈希整棵树。退出码：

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

`platform/linux/units/*.in` 与 `logrotate.conf.in` 作为代码被替换，但 `SYSTEMD_UNIT_DIR`、`LOGROTATE_DIR` 与 `XRAY_ASSET_DROPIN` 中已渲染的文件不会由升级重写：已安装的 unit 或 drop-in 可能被主机上的人改过。若模板现在的渲染结果不同，`bin/upgrade.sh` 会报告，并把决定留给操作者：

```
bin/install.sh --update-units
```

该路径只在已渲染文件的当前字节仍与 `state/installed.manifest` 记录一致时才替换；被改过的 unit 会被拒绝。之后重跑 `systemctl daemon-reload`（安装器会做）。

Xray 的 geo 资源 drop-in（`XRAY_ASSET_DROPIN`，导出 `XRAY_LOCATION_ASSET`）属于同一类派生文件：升级只会报告它的渲染差异，不直接改写；`XRAY_ASSET_DIR` 变更后必须显式 `bin/install.sh --update-units` 才会重渲染。

## 从系统路径布局迁移

旧布局把随包二进制写进 `/usr/bin/jq`、`/usr/local/bin/xray` 等系统路径。当前版本的默认安装把它们放在 `$PREFIX/bin`，`bin/upgrade.sh` 只换代码，不做搬移。迁移方式是按 `docs/INSTALL.md` §5 重跑安装器：

```
bin/install.sh --config PREFIX/config/package.conf --device DEVICE_ID --update-units
```

安装器会渲染配置中的四个包内路径、发布二进制、并（凭 `--update-units` 与仍一致的身份记录）重渲染 unit 与 geo drop-in。旧布局写过的系统副本不再属于新记录，需要时人工核对后删除。

## 手工回滚

升级成功后若主机必须回到旧代码，备份树加 `manifest.before` 就足够：

```
cd /opt/proxy-manager/state/upgrade-backup/<token>
# manifest.before 每行：sha256 mode /absolute/path
```

从 `tree/` 逐个复制回原位，恢复记录的权限并核对 sha256。旧 bundle 仍在时更简单的路径是 `bin/uninstall.sh` 之后重装旧 bundle；`STATE_DIR`、`INBOX_DIR` 与 `config/package.conf` 在两次操作中都保留。
