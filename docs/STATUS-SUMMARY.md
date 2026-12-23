# 1.2.1 状态摘要

本文件是 `STATUS.md` 的公开摘要，只保留与源码和交付包有关的事实。运行环境的主机名、地址、
订阅来源与账户信息不在此列。

## 版本

- 版本号：`1.2.1`（`build.sh` 单一来源写入六个包；六个 `src/<pkg>/VERSION` 与本文件保持一致）。
- 六个包：`proxy-distributor`、`proxy-agent-linux`、`proxy-agent-android`、
  `proxy-agent-windows`、`proxy-relay`、`proxy-egress`。
- 仓库只包含源码、构建脚本与文档；`vendor/`（第三方二进制与 geo 数据）与 `packages/`
  （构建产物）不随仓库发布，见 `BUILD.md`。

## 本次变更（1.2.1）

- 测量预算：每路径网络预算上限由 20 秒提高到 **60 秒**，单次延迟/下载/国家/站点请求上限由
  2/4/2/2 秒同步放宽到 **5/10/5/5 秒**（三端统一），均受路径剩余预算约束。
- 保持 4 分片（上限 8、不超过节点数）与整轮采样预算缺省 3600 秒；每路径预算仍按实际路径数与
  最重分片负载动态裁剪（扣除分片宽限与每路径进程开销后均分），下限以源码为准：POSIX 端为延迟单次上限 5 秒，
  Windows 端为 2 秒（256 条 4 片时 L=64、B=43 秒），放不下则在探针启动前拒绝，绝不放大超过 60 秒上限。动态裁剪保证分片共享截止不超过整轮
  3600 秒，控制端 `controller.wait_apply` 缺省 4200 秒仍有 600 秒给 SSH 提交、设备应用与回执轮询。
- 版本号：`build.sh` 与六个 `src/<pkg>/VERSION` 统一为 `1.2.1`。

## 1.2.0 基线（随 1.2.1 一并交付）

- 三端统一同轮评分：候选路径与当前代实际在用池成员（含已退订成员）进入同一轮计划，
  同路径只测一次并共享样本；按相同池等权汇总有界 0–100 质量分（可靠性 60、时延 25、吞吐 15）。
  只有候选严格高于在用才切换，平分或更低保留在用代并写 `skipped` 回执
  （`stage=score-not-higher`、带 `comparison`）。
- 缺测与运行代：`measured=false`、预算耗尽或未探测不按零分处理；比较需要计划内每条路径都有
  有效测量行，缺测即写 `failed`/`measure-failed` 回执与屏障，不切换。切换后只证明运行代归属
  （pid/starttime、argv、配置摘要、监听归属），不再按网络健康检查否决或回滚。
- 快照上限：单份快照最多 256 个节点（新装缺省与 schema 上限 256）；已有配置显式写下的
  128 等旧值原样保留，不自动放大。
- 控制端：评分配置与回执契约对齐同轮比分；回执轮询按 1→8 秒指数退避并叠加抖动，
  `controller.wait_apply` 缺省 4200 秒；`doctor` 检查 `sources.json` 中每个已启用 source 的
  `url_file`；分发器引擎注入补齐 `core/compare.jq`。
- 回执契约：failed/invalid-bundle 可输出 `declared_bundle_digest` 绑定待发布 attempt；控制端仅在其匹配声明、
  `stage=work|verify` 且无 `gen`/`local_inputs_digest`/`comparison` 时结算，缺少声明或错配的旧回执不结算。
- 安装/升级入口移除环境变量控制的故障注入/文件篡改测试钩子；相关故障场景改由测试夹具在私有副本注入并在原测试中覆盖。
- 设备端升级：兼容 1.1.1 基线升级，旧配置键按文档接受或忽略；不再交付的旧健康检查文件
  （`core/check-pools.sh`、`platform/linux/health.sh`、`platform/linux/reload.sh`、
  `lib/health.ps1`、`lib/jq/health-plan.jq`）在升级时按包内清单删除。

## 版本兼容与构建

- 升级顺序与安装一致：先升级三个设备端包，再升级控制端（新控制端的回执/比分契约依赖已升级 agent）。
- `build.sh` 构建前校验六个 `src/<pkg>/VERSION` 均等于构建版本；归档校验逐包核对
  `VERSION`、清单内容与权限；分发器归档补齐 `sample.sh` 依赖的 `compare.jq`。
- 构建只在独立副本执行；仓库内不保留 `vendor/`、`out/` 或 `.build/`。

## 1.2.1 隔离构建、离线回归与真机部署验收（2026-12-22/23）

- 在独立隔离副本（全量源树 + 独立 `vendor/` 副本，只读宿主，私有 `/dev`、`/tmp`、`/proc`、`/run`）完成
  打包构建：`build.sh` rc=0，六个归档与 `SHA256SUMS` 经内置校验与 `sha256sum -c` 全部通过。
- 最终发布集（六包 + `SHA256SUMS`）SHA-256：
  `proxy-distributor-1.2.1.tar.gz` `3cd071e5c7d38f88de7985bcdbb91e410f60d4e08c3f1c09dd06c89ae5c4bf3a`；
  `proxy-agent-android-1.2.1.tar.gz` `0dfebb163b507dd19273dfb4a92ad424595f556f2d1a66c7e5b80c46e307f131`；
  `proxy-agent-linux-1.2.1.tar.gz` `d8334e71c52eebdc4378131d7a1451462fe1f834fccaa610a7773c792adf803d`；
  `proxy-egress-1.2.1.tar.gz` `8985808936190b544d5b131cd1fec7350472558b49496fe8a3a25009f4f76e4a`；
  `proxy-relay-1.2.1.tar.gz` `f967b758dda651b197ba4b719faa719062edcbdf97d1ba63e52e16f7edc26bbc`；
  `proxy-agent-windows-1.2.1.zip` `8ac4a753507585553fbbd7a47274164354a49e140076650d50452d1db0e888d2`；
  `SHA256SUMS` `7eb84bd3522fe25a71f062d82289a909f5652811ef9c5d950ad75b2fe8e4688a`。
  其中 distributor 与 android 由最终源树（含未使用历史定义清理）重建，其余四包载荷逐成员比对一致，沿用原已验归档。
- 离线回归（隔离、无网络外联）：common 1078 PASS / 0 FAIL、compare 41 OK、linux 515 PASS / 0 FAIL、
  android 1246 PASS / 0 FAIL（含 mksh 与 `setpriv` 非特权断言）、windows 1024 passed / 0 failed、
  relay 全部通过、egress 124 checks passed；首轮失败 2 项（缺 `/dev/stdin`、测试基跨挂载硬链接 EXDEV）
  为隔离布局问题，修订隔离后复测全过。
- 构建后原输入绑定与产物清单前后一致；**真机部署验收完成**：六组件 1.2.1 部署确认，Android 设备应用成功。
- 独立模块 [`phone_openssh`](https://github.com/tuoPzf/phone-openssh) 3.1.0（私有仓库，需授权访问）已安装并验收通过，修复 Android 发布 SSH 无响应（独立仓库与发布）。

## 验证边界

- 1.1.1 已交付批次的测试数字与交付证据保留在 `DELIVERY-v1.1.md`（历史记录，不再代表当前版本）。
- 1.2.1 完成隔离构建、离线回归与真机部署验收（六组件 1.2.1 部署确认、Android 应用成功）；
  未做长期稳定性或故障注入验证。
- Windows 套件为静态结构测试与 jq 运行时用例（无 PowerShell 运行时）；离线通过不能替代
  真实设备、整机重启、GUI 或鉴权 API 验证。

## 未验证项

- 1.2.1 的长期稳定运行与故障注入表现（含 relay/egress 数据面）。
- 1.2.1 同轮评分、256 候选、60 秒/路径（单次 5/10/5/5 秒）与预算分片在故障注入下的表现。
- Windows 完整安装/卸载/崩溃恢复；归档不可复现。
