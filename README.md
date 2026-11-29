# proxy-manager

一套自建的多设备代理池管理系统：在一台控制端上完成订阅聚合、节点测速与排名、快照构建与分发，三端设备（Linux / Android / Windows）各自在本机测速、构建并应用配置。全部路径、端口、服务名与时间参数由配置驱动，代码内不写死部署环境。

## 组成

| 包 | 角色 | 运行位置 |
|---|---|---|
| `proxy-distributor-1.0.0.tar.gz` | 控制端：订阅拉取、测速、快照、分发、回执汇总、定时调度 | 控制端主机 |
| `proxy-agent-linux-1.0.0.tar.gz` | 设备端：收件箱应用、健康检查、守护 | Linux 主机 |
| `proxy-agent-android-1.0.0.tar.gz` | 设备端：收件箱应用、透明代理数据面、守护 | Android（Magisk/root） |
| `proxy-agent-windows-1.0.0.zip` | 设备端：收件箱应用、服务守护 | Windows 10/11 + PowerShell 5.1 |

四个包相互独立，安装顺序固定：先装三个设备端，最后装控制端。

## 架构

```mermaid
flowchart LR
    subgraph C[控制端]
        S[订阅源] --> F[拉取与解析]
        F --> B[候选集]
        B --> M[本机测速]
        M --> R[排名与筛选]
        R --> K[快照 bundle]
        K --> D[分发器]
        D --> J[回执与 journal]
        T[定时器] --> D
    end

    subgraph L[Linux 设备端]
        LI[收件箱] --> LA[采样/构建/应用]
        LA --> LX[xray]
        LG[守护] --> LA
    end

    subgraph A[Android 设备端]
        AI[收件箱] --> AA[采样/构建/应用]
        AA --> AX[xray + 透明数据面]
        AG[守护] --> AA
    end

    subgraph W[Windows 设备端]
        WI[收件箱] --> WA[采样/构建/应用]
        WA --> WX[xray]
        WG[服务守护] --> WA
    end

    D -->|bundle| LI
    D -->|bundle| AI
    D -->|bundle| WI
    LA -->|回执| J
    AA -->|回执| J
    WA -->|回执| J
```

```mermaid
sequenceDiagram
    participant T as 定时器
    participant C as 控制端
    participant A as 设备端
    T->>C: 触发一轮
    C->>C: 拉取订阅 / 本机测速 / 排名 / 构建快照
    C->>A: 发布 bundle（三份 JSON + .ready）
    A->>A: 认领 .attempted / 本机测速 / 构建 / 健康检查 / 应用
    A-->>C: 回执（applied / applied-degraded / failed / skipped）
    C->>C: 汇总 journal，记录本轮结果
```

## 快速开始

1. 在设备端主机解压对应包，按 `docs/INSTALL.md` 填写配置并安装。
2. 在控制端解压 `proxy-distributor`，配置订阅目录、设备清单与规则。
3. 启动控制端一轮分发，确认三端回执为 `applied` 或 `applied-degraded`。
4. 启用定时器，按配置的周期自动运行。

每个包内附：

- `README.md`：包的结构与能力
- `INSTALL.md`：从零安装步骤
- `UPGRADE.md`：升级与回滚
- `docs/CONTRACT.md`（控制端）：与设备端的快照/回执契约

## 设计原则

- **配置驱动**：路径、端口、服务名、时间阈值、设备身份均来自配置文件，代码只读取配置；默认值仅出现在示例配置与 schema。
- **单一契约**：`bundle`（`snapshot.json` + `devices.json` + `rules.json`）以 `.ready` 原子发布；设备端认领为 `.attempted`；回执字段、终态词表与退出码在控制端与三端一致。
- **失败保守**：健康检查失败不写回执、不冒充成功；未结算事务保留屏障；回执未知时保留现场而不是猜测回滚。
- **最小侵入**：设备端只操作自己的包目录与状态目录；卸载只删除受管且校验一致的文件。
- **可审计**：每次分发生成 journal 与回执；升级带 manifest 前后对照与可回滚记录。

## 安全说明

- 本仓库不包含任何订阅地址、节点凭据、私钥或设备信息；示例配置中的路径均为占位值。
- 运行时凭据（订阅 URL、连接密钥）应放在仓库之外，并按包内文档设置权限（目录 `0700`、文件 `0600`）。
- 设备端与控制端之间的传输依赖既有的 SSH / Ansible 通道；仓库不提供也不存储这些凭据。

## 许可证

MIT，见 `LICENSE`。
