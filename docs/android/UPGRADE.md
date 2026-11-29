# 升级

升级只替换已安装树里的代码，不碰运行数据，也不重启服务。

## 替换范围

只替换以下相对路径，内容一律来自新 bundle 的 manifest：

```
core/  schema/  platform/  bin/  lib/  VERSION
```

其余不动：

- `STATE_DIR` — applied 状态、last-good、pending、device-id、锁与迁移证据；
- `INBOX_DIR` — 已发布 bundle 与 `.ready` / `.attempted`；
- `LOG_DIR`；
- `PREFIX/config/android.conf` — 操作者配置；
- `SERVICE_D_DIR/HOOK_NAME.sh` — 只在内容仍是本包上次渲染的字节时才刷新。

安装器记录的 `installed.manifest` 与 `PREFIX/MANIFEST.sha256` 随升级一起更新。

`XRAY_LOCATION_ASSET` 不是配置文件：它在运行期由 `lib/paths.sh` 从 `XRAY_BIN` 所在目录派生并导出，`xray run -test`、`reload.sh` 启动的 Xray 与 `seed-base.sh` 都用同一个值，因此随代码升级自然生效，没有单独的 drop-in 或环境文件需要刷新。

## 过程

在新 bundle 目录执行：

```
bin/upgrade.sh --source . --prefix /data/adb/phone-services/package --dry-run
bin/upgrade.sh --source . --prefix /data/adb/phone-services/package
```

`--prefix` 指定已安装树，配置从该树的 `config/android.conf` 读取。`--source` 是新 bundle（缺省为本脚本所在目录）。`--dry-run` 列出会替换的文件和版本变化，不写任何东西。

开始写入前检查：

- 新 bundle manifest 校验通过，且没有未列出的文件；
- `state/installed.manifest` 存在；
- `state/pending.json`、`INBOX_DIR/.ready`、`INBOX_DIR/.attempted` 都不存在；
- 没有别的 install/upgrade 持有 `state/install.lock.d`，且 `state/apply.lock.d` 不是 busy。

## 事务

1. 待替换的现有文件复制到 `STATE_DIR/upgrade-backup/<token>/tree/`，并记录 `manifest.before`（`sha256 mode 绝对路径`）。
2. 写入 `STATE_DIR/upgrade.json`，`status=in-progress`，并 sync。
3. 每个文件先写同目录临时文件，设权限、`chown 0:0`，再 rename 到位；随后对整个替换集合重新校验哈希与权限。
4. 更新 `PREFIX/MANIFEST.sha256` 与 `state/installed.manifest`。
5. 刷新 service.d 钩子：旧文件仍与记录匹配才替换；被改过则只提示。
6. 写 `manifest.after`，`status=complete`。

任一步失败都会按 `manifest.before` 逐文件回放，删除本次新增的文件，并重新哈希验证。

| 退出码 | 含义 |
| --- | --- |
| 0 | 升级完成，替换集合已按新 manifest 验证 |
| 1 | 拒绝，除锁与计划外没有写入 |
| 2 | 已回滚，树哈希回到 `manifest.before` |
| 3 | 回滚未确认，备份与两份 manifest 保留待查 |

备份目录与 `upgrade.json` 在成功后也保留，作为改动证据；确认不再需要后手动删除。

## 运行中的服务

升级不会重启 guard 或 Xray：运行中的 guard 继续执行已加载的代码，下一次 apply 或 reload 才用新代码。若新版本必须立即生效：

```
sh /data/adb/service.d/HOOK_NAME.sh
```

该命令会因 guard 锁已被占用而直接退出；需要重启 supervisor 时，先让当前 guard 停止（例如卸载或重启手机），不要手动杀进程。

## 钩子模板

`platform/android/service-hook.sh.in` 属于代码，会被替换；渲染出的 `SERVICE_D_DIR/HOOK_NAME.sh` 是派生文件。升级时若模板渲染结果与现有钩子不同，只有现有字节仍等于上次记录时才替换，否则保留并提示。需要强制重渲染时重跑 `bin/install.sh --config ...`（它会拒绝覆盖不同内容的普通 payload，但允许替换自己记录的钩子）。

## 手工回滚

升级成功后要回到旧代码，备份树加 `manifest.before` 足够：

```
cd /data/adb/phone-services/package/state/upgrade-backup/<token>
# manifest.before 每行：sha256 mode 绝对路径
```

从 `tree/` 复制回每个文件，恢复记录的权限并核对 sha256。更简单的路径是卸载后安装旧 bundle：`state/`、`inbox/`、`logs/`、device-id 与 `config/android.conf` 都会保留。
