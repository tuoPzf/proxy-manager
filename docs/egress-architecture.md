# 订阅出口（egress）架构

控制端（`proxy-distributor`）拉取订阅时必须经过一个代理：订阅主机对直连来源有地域/来源限制，
而且同一家订阅在不同出口下返回的节点集不同。这个出口是**控制面自己的依赖**，不属于任何被管设备。

本文记录 1.1.0 引入的**独立出口实例**（`proxy-egress`），以及为什么不再借用设备侧的本机代理。

## 1. 之前的状态与问题

在独立实例之前，`sources.egress` 指向本机 agent 换代时留下的一个 xray 实例（后来被当成残留清理掉），
于是所有源 `download-failed`，整轮以 `all-sources-failed` 失败。临时把出口改到本机另一个本地端口恢复，
但那样控制面就依赖了「本机 agent 必须先在跑」这个隐含前提：

- 本机 agent 做 apply / 换代 / 收敛时，拉取会跟着一起抖；
- 出口节点随池排名变化，订阅返回的节点集不可复现；
- 排障时分不清「源挂了」还是「本机代理挂了」。

## 2. 现在的拓扑

```
proxy-distributor  --socks5-->  127.0.0.1:20808 (proxy-egress, 独立 unit)
                                      |
                                      +-- 目标端口 443   --> <relay-host>:18443 (SS2022)
                                      |                      固定出口，使用方自有
                                      |
                                      +-- 其它端口       --> 127.0.0.1:10808 (本机 agent 的梯子)
```

- **443（绝大多数订阅）**走 relay 上的 `proxy-relay`，出口 IP 固定。
  这条路不依赖任何设备端服务，也不随池排名漂移。
- **非 443** 走本机 agent 梯子。原因见 §4。
- 监听地址只有回环 `127.0.0.1:20808`，不对局域网/公网暴露。

## 3. 组件

| 路径 | 作用 |
|---|---|
| `/usr/local/lib/proxy-egress/render.sh` | 从 `/etc/proxy-manager/config.json` 的 `relay.profiles.<profile>` 渲染出口配置 |
| `/etc/proxy-egress/config.json` | 渲染产物，`0600`，**不手改**（`ExecStartPre` 每次启动重写） |
| `/etc/systemd/system/proxy-egress.service` | 独立 unit，`Restart=always`、`ProtectSystem=strict`、只允许写 `/etc/proxy-egress` 与 `/var/log/proxy-egress` |
| `/var/log/proxy-egress/error.log` | xray 日志 |

渲染脚本的设计取舍：上游凭据只在控制端配置里存一份。中继密码轮换后，重启 unit 即重新读取，
不会留下过期副本。渲染失败（缺 profile、配置不可读、jq 报错）时**不替换**现有配置并以非零退出，
unit 直接起不来 —— 宁可明显失败，也不要带着旧凭据继续跑。

可覆盖的环境变量：`PROXY_MANAGER_CONFIG`、`PROXY_EGRESS_CONFIG`、`PROXY_EGRESS_PROFILE`（默认取安装时的 `--profile`）、`PROXY_EGRESS_AGENT`（默认 `127.0.0.1:10808`）、`PROXY_EGRESS_PORT`（默认 `20808`）。

## 4. 为什么中继只承载 443

`proxy-relay` 的规则是「只放 TCP/443 出去」，其余端口、私网、回环、元数据地址、UDP 全部阻断——
这是中继作为落地时的加固姿态，不是可以为了订阅源放宽的东西。

而部分订阅源的地址是非 443 端口：

- 走中继 → 该端口被中继阻断，拉不到；
- 走本机真实直连 → 订阅主机对**本机自己的公网 IP** 返回 `403`（注意：shell 里的
  `HTTP(S)_PROXY` 变量会让 `curl` 默认走别的端口，直接 `curl` 测出的 200 是假象，
  探针必须显式 `--proxy` 或不带代理环境变量）；
- 走梯子（订阅自己的落地节点）→ `200`。

因此非 443 只能走梯子。代价是：本机 agent 挂掉时，只有非 443 的那一个源拿不到，
走 443 的源仍走中继正常拉取；反过来中继挂掉时，走中继的源失败、
非 443 源仍能拉到。两个故障域互不覆盖。

## 5. 验证

```sh
# 出口 IP 应为中转服务器的地址（替换 <relay-ip>）
curl -s --proxy socks5h://127.0.0.1:20808 https://api.ipify.org; echo

# 同一订阅在两条路径下应返回同样大小的正文
for s in <source-a> <source-b> <source-c>; do
  U=$(cat /var/lib/proxy-manager/distributor/sources/$s.url)
  printf '%s  20808=' "$s"
  curl -s -A 'clash-meta/1.0' -o /dev/null -w '%{http_code}/%{size_download}  ' \
       --proxy socks5h://127.0.0.1:20808 "$U"
  printf '10808='
  curl -s -A 'clash-meta/1.0' -o /dev/null -w '%{http_code}/%{size_download}\n' \
       --proxy socks5h://127.0.0.1:10808 "$U"
done
```

渲染与自愈：

```sh
systemctl restart proxy-egress          # ExecStartPre 重新渲染
systemctl show proxy-egress -p Restart --value   # always
journalctl -u proxy-egress -n 20 --no-pager
```

负例：`PROXY_EGRESS_PROFILE=<absent> /usr/local/lib/proxy-egress/render.sh` → `rc=1`，
报 `relay profile <absent> is absent`，现有 `config.json` 保持不变。

## 6. 切换控制端出口

```sh
cp -a /etc/proxy-manager/config.json /root/config.bak-$(date -u +%Y%m%dT%H%M%SZ)
jq '.sources.egress = {mode:"socks5", host:"127.0.0.1", port:20808}' \
   /etc/proxy-manager/config.json > /tmp/cfg.new
chmod 600 /tmp/cfg.new && mv /tmp/cfg.new /etc/proxy-manager/config.json
```

`doctor --skip-remote` 按 `sources.json` 中每个已启用 source 的 `url_file` 检查路径、存在与权限，
不再固定要求 `default.url`；只有某个已启用 source 指向的文件缺失或权限不符时才会报告该源的问题。

## 7. 回滚

```sh
jq '.sources.egress = {mode:"socks5", host:"127.0.0.1", port:10808}' ...   # 回到借用本机 agent
systemctl disable --now proxy-egress                                      # 停掉独立出口
```

两条路都可用时优先用独立出口；不要同时删掉两个出口，否则拉取必然 `all-sources-failed`。

## 8. 交付形态

1.1.0 起该实例由独立包 `proxy-egress-1.1.0` 提供（渲染脚本、schema、单元文件、安装/卸载/状态脚本、
测试与 MANIFEST）。包内不写入真实中继地址与密钥，profile 名称与上游参数一律由控制端配置解析。
安装细节见 `src/egress/docs/INSTALL.md`。
