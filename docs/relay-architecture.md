# 可选中转（relay）层：架构说明

> 状态：1.1.0 起作为独立包 `proxy-relay` 提供，默认关闭；启用哪个池、哪台中转都由控制端配置决定。
> 本文是架构文档的一部分：任何 review / 部署 / 回滚都应先读这里。

## 1. 为什么要这一层

默认链路是「设备 → 池里选中的节点 → 目标站」，目标站看到的是**代理节点**的 IP。
中转（relay）层在节点之后再加一跳，由中转服务器（使用方自建、境外）落地：

```
设备 → 节点（第一跳）→ 中转落地（第二跳）→ 目标站
```

目标站看到的是中转服务器的 IP。中转是**每个设备、每个池的可选项**，默认关闭；
服务器地址、端口、协议、凭据**只存在于控制端私有配置**，不进交付包、不进仓库、不进日志。

## 2. 链路实现（Xray）

- 落地出站用 `streamSettings.sockopt.dialerProxy = "<第一跳节点 tag>"`：
  落地拨号时走第一跳，第一跳只需能连「落地 host:port」的 TCP，**不持有落地密钥**。
- `dialerProxy` 只能填**真实出站 tag**，不能填 balancer。因此池里选中的 N 个节点会生成 N 条链：
  - `pm--hop-<pool>-<i>`：原节点出站的副本（内部用，selector 前缀不能撞）；
  - `pm-<pool>-<i>`：落地出站，`dialerProxy` 指向对应的 `pm--hop-…`；
  - 该池的 balancer 只在 `pm-<pool>-<i>` 里选。
- **命名约束**：Xray 的 balancer selector 是**前缀匹配**，`pm--hop-` 前缀是有意选的（任何合法池名前缀都不会匹配到它）。
- 落地协议：**Shadowsocks-2022 / TCP**（`2022-blake3-aes-256-gcm`），不需要域名与证书；
  因此该池的 **UDP/443（QUIC）必须显式阻断**，否则应用会走 QUIC 绕过中转、泄漏真实出口。

## 3. 配置与下发

控制端私有配置（`/etc/proxy-manager/config.json`，不进包；示例中的值都是占位符）：

```json
"relay": {
  "profiles": {
    "<profile-name>": {
      "host": "<relay-host>", "port": 18443,
      "protocol": "shadowsocks",
      "method": "2022-blake3-aes-256-gcm",
      "password": "<base64 32 字节>",
      "network": "tcp"
    }
  }
}
```

设备条目（`devices.json`）：

```json
"pool_relays": { "<pool>": { "enabled": true, "profile": "<profile-name>" } }
```

`publish.py` 生成每台设备的 `devices.json` 时，把该设备启用池的 profile **解析成完整参数**注入
（设备端不做 lookup），未启用的池不出现任何字段。

默认关闭时，配置生成必须与改动前**逐字节等价**；开关变更必须发**新快照**（同一 snapshot 改
bundle 字节会被判 `conflict`）。

## 4. 探测与失败语义

- `pm:health`、`pm:probe:<pool>` 与 observatory 都走各自 balancer，因此启用后会自然走完整链。
- 验收必须用**出口 IP 回显**证明落地确实生效，不能只看 204/401。
- 落地不可达时该池 **fail-closed**：不回落单跳、不直连、不 WARP。
- 启用 relay 的池不要沿用可能掉到无 relay `auto` 的 `empty_policy: fallback`。

## 5. 中转服务器（独立包）

`proxy-relay-<version>` 与三端 agent 同构（`install.sh` / `uninstall.sh` / `status.sh` /
`MANIFEST.sha256` / `VERSION`），内含：

- 静态 xray 二进制（`amd64` 与 `arm64`）；
- SS2022 服务端配置模板（密钥由安装参数给出，不写死）；
- systemd unit（专用非 root 用户、`NoNewPrivileges`、`PrivateTmp`）；
- 默认只允许公网 TCP/443 出站，拒绝回环/私网/元数据；只监听一个非标 TCP 端口。

安装与验收细节见 `src/relay/docs/INSTALL.md`。

## 6. 风险

1. 双跳增加首包延迟；吞吐取最慢一段。
2. 单台中转是所有链的共同故障点。
3. 机房 IP 的「洁净度」不由本层解决；能否被目标站接受取决于对方风控、地区与账号资格，属使用方判断。
4. UDP 若未阻断会绕过中转（已用显式 block 规则处理）。

## 7. `filter: none` 语义

`pools[]` 新增可选 `filter`，枚举 `"site"`（缺省）与 `"none"`：

- `"site"`：与原来完全一致——只从对该池站点 URL 探测通过、且满足 `match`
  （国家 / 来源 / 排除）的节点里取前 `take` 个，并生成 `pm:probe:<pool>` 站点探测规则。
- `"none"`：不做站点探测、不看 `match`，直接取该设备排名（与 auto 池相同的 `$rank`）
  的前 `take` 个作为成员；不生成 `pm:probe:<pool>`，站点路由规则
  `pm:site:<pool>` 仍保留并指向该池 balancer。
- 与中转组合：`filter: "none"` + `pool_relays.<pool>` 让这些成员各自生成
  `pm--hop-*` / `pm-*` 链，balancer 只在落地出站里选，等价于「auto 池的成员，但走中转链」。
- 健康检查把没有 probe 路径的 `filter: none` 池报为 `unfiltered`（本地探测仍须通过），
  不按 `unverified` 失败处理；`filter: "site"` 的空 probe 路径仍是失败。
- 缺省或 `"site"` 时生成结果与加这个字段前逐字节一致。
