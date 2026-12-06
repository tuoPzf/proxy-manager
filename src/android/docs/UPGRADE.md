# Android 升级（v1.1）

```sh
sh bin/upgrade.sh --source /path/new-bundle [--prefix DIR] [--dry-run]
```

只替换代码目录：`contract/`、`core/`、`schema/`、`platform/`、`bin/`、`lib/`、
`VERSION`。`state/`、`inbox/`、`logs/`、`device-id` 和 `config/android.conf` 属于操作者，
升级不会触碰。

## 过程

1. 校验新 bundle 的 `MANIFEST.sha256` 与文件集；
2. 在 `state/apply.lock` 的 kernel flock 下做身份 CAS：计划替换的每个已存在文件必须是
   installed.manifest 中本安装的 package 对象且身份仍匹配，否则拒绝；
3. 备份到 `state/upgrade-backup/<token>/`（`manifest.before`、`manifest.after`），
   写 `state/upgrade.json` 标记 in-progress；
4. 逐文件 tmp+rename 替换，校验全部字节；
5. 重写 installed.manifest 中受影响行，登记新的 `(st_dev, st_ino)`；
6. 失败时按 `manifest.before` 回滚，并同样登记恢复后的真实身份；退出码 2 表示已回滚，
   3 表示回滚未确认（保留备份和现场）。

## 注意

- 升级不重启 Xray，也不启动 guard；下一轮事务或下一次重启会使用新代码。
- service.d 钩子是渲染产物：模板渲染变化只提示，不自动覆盖；需要时重新运行
  `bin/install.sh`。
- `--dry-run` 只列出会变化的文件，不写任何东西。
