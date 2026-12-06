# 从源码构建

`build.sh` 把 `src/` 的六个包源码和 `vendor/` 的第三方二进制组装成六个归档，输出到 `out/`，
并逐文件校验内容、权限与清单。

## 1. 前置条件

- `sh`、`python3`、`jq`、`zip`、`sha256sum`
- 将 `vendor/` 按下面布局放到仓库根目录（仓库不发布该目录）

## 2. vendor 布局

`build.sh` 只读取这些路径；文件名与架构目录名必须一致。

```text
vendor/
├── SOURCES.json                     # 组件版本、上游 URL、归档与文件 sha256
├── licenses/
│   ├── LICENSE-Xray-MPL-2.0.txt
│   ├── LICENSE-curl.txt
│   ├── LICENSE-jq-MIT.txt
│   └── LICENSE-WinSW-MIT.txt
├── distributor/
│   ├── xray-amd64
│   ├── xray-arm64
│   ├── jq
│   ├── curl
│   ├── geoip.dat
│   └── geosite.dat
├── linux/
│   ├── amd64/{xray,jq,curl,geoip.dat,geosite.dat}
│   └── arm64/{xray,jq,curl,geoip.dat,geosite.dat}
├── android/arm64/{xray,jq,geoip.dat,geosite.dat}
└── windows/{xray.exe,jq.exe,curl.exe,winsw.exe,geoip.dat,geosite.dat}
```

- Xray-core 取官方 release（MPL-2.0），geo 数据随 Xray release 分发。
- jq 取官方 release（MIT）；curl 取官方构建（curl 许可）；WinSW 取官方 release（MIT）。
- 版本与 sha256 以 `vendor/SOURCES.json` 为准；更换二进制后同步更新该文件和各 `licenses/` 文本。

## 3. 构建

```sh
./build.sh
```

脚本会：

1. 把 `src/<pkg>` 复制到 `.build/proxy-<pkg>-<version>/`，注入共享核心与 vendor 二进制；
2. 把 `vendor/licenses/` 复制进每个包，并按 `SOURCES.json` 生成 `licenses/BOM.md`；
3. 清理 `__pycache__`、`*.pyc`、运行时 `state/`、`logs/`；
4. 重新生成每包 `MANIFEST.sha256`（Windows 为 `MANIFEST.json`）；
5. 打包为 tar.gz/zip，解包后按清单逐文件校验；
6. 写出 `out/SHA256SUMS`。

归档不可复现：tar/gzip 会写入时间戳，同一份源码重建会得到不同 sha；校验以当次
`out/SHA256SUMS` 为准。

## 4. CI

`.github/workflows/build.yml` 在检测到 `vendor/` 时才执行 `./build.sh`；仓库本身不含
`vendor/`，因此在未提供二进制的克隆里 CI 只做检出与静态检查，不产出归档。
