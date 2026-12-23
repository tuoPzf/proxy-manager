# Android 升级（v1.1）

普通升级在新 bundle 的目录里用新包入口执行：

```sh
cd /path/to/proxy-agent-android-1.2.1
sh bin/upgrade.sh --source . --prefix <已安装 PREFIX> [--dry-run]
```

替换的随包文件：`VERSION`、`MANIFEST.sha256`、`bin/`、`lib/`、`contract/`、
`core/`、`schema/`、`platform/`、`docs/`、`tests/`、`licenses/`、
`config/android.conf.example`、`config/android.conf.schema.json`。
`state/`、`inbox/`、`logs/`、`device-id` 和 `config/android.conf` 属于操作者，
升级不会触碰。旧版本写过的 `HEALTH_TIMEOUT`、`APPLY_SETTLE_SECONDS`、
`HEALTH_EXTERNAL_EVERY` 已废止，解析器仍接受并忽略它们，所以 1.1.1 的
`android.conf` 不必先改。

新包已不再交付、但旧安装的 `installed.manifest` 证明属于本安装（同 install id、
`owner=package`、sha256/权限/`dev:ino` 均未变）的文件会被删除，例如 1.1.1 的
`core/check-pools.sh`。被改动过或无法证明归属的旧文件不删除，只在 stderr 提示并
保留在安装记录里。

## 过程

1. 校验新 bundle 的 `MANIFEST.sha256` 与文件集；
2. 在 `state/apply.lock` 的 kernel flock 下做身份 CAS：计划替换或删除的每个已存在
   文件必须是 installed.manifest 中本安装的 package 对象且身份仍匹配，否则拒绝；
3. 备份到 `state/upgrade-backup/<token>/`（`manifest.before`、`manifest.after`、
   原 `installed.before`），写 `state/upgrade.json` 标记 in-progress；
4. 逐文件 tmp+rename 替换，校验全部字节；逐文件删除身份 CAS 仍成立的旧包文件；
5. 重写 installed.manifest 中受影响行（替换文件取新 manifest，已删除旧文件删行，
   计划外与被保留的改动旧文件保留原行），登记新的 `(st_dev, st_ino)`；
6. 失败时按 `manifest.before` 回滚（包括已删除的旧文件），按 `installed.before`
   恢复安装记录并登记恢复后的真实身份；退出码 2 表示已回滚，3 表示回滚未确认
   （保留备份和现场）。

## 注意

- 升级不重启 Xray，也不启动 guard；下一轮事务或下一次重启会使用新代码。
- service.d 钩子是渲染产物：模板随新包替换，但已渲染钩子只在当前字节仍与安装记录
  一致时才会被重新渲染；升级只提示差异，需要时由新包的 `bin/install.sh` 显式处理。
- `--dry-run` 只列出会变化的文件，不写任何东西。
