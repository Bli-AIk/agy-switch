# agybox — 账号级隔离沙箱（bwrap + netns 出口锁）

每个 Google 账号一个「槽」：独立的 machine-id、hostname、UID、HOME，加一个
独立网络命名空间，其 nft 规则把**所有** TCP/DNS 透明地强制送进该账号绑定的
SOCKS5 代理。不建 rootfs——宿主文件系统只读挂载，账号 HOME 是沙箱内唯一
可写目录。目标是让 Google 无法从设备指纹或网络出口把多个账号关联起来。

## 架构

```
        ┌──────────── bwrap 沙箱（槽 N）────────────┐
        │ uid 32001+2N · 独立 hostname/machine-id   │
        │ HOME=/home/agy（唯一可写区，含凭据）        │
        │ https_proxy=socks5://127.0.0.1:1080       │
        └──────────────┬─────────────────────────────┘
                       │ netns agyboxN（198.18.252.4N/30）
        nft inet agybox_out：
          translate（nat output -100）
            egress uid 除外 → 全部 TCP 重定向到 :1080
            全部 DNS 重定向到 :1053
          restrict（filter output，policy drop）
            仅放行：lo、本机重定向端口、egress uid → 上行 3128
          slot_relay.py（:1080 SOCKS5 + 透明 / :1053 DNS）
                       │ 帧协议（IPv4 或域名）
        host_uplink.py（宿主 198.18.252.4N+1:3128）
                       │ SOCKS5 CONNECT（域名保真 → 远程解析）
        该账号绑定的代理（agy-switch proxy.json v3 bindings）
```

关键设计：

- **域名保真**：槽内应用（agy）经 `socks5://127.0.0.1:1080` 走 SOCKS5，
  域名原样送达上游（socks5h 语义，远程解析）。域名路径与宿主直连代理行为
  一致——你的 Clash/Mihomo 按域名规则路由，不会因为「裸 IP 连接」落进奇怪
  的节点。
- **透明兜底**：不吃环境变量的工具（git、npm、随便什么）的连接被 nft 透明
  重定向进同一条上行——漏不掉，也出不去别处。
- **fail-closed**：restrict 链默认 DROP，egress uid 只能连上行端口；上游挂了
  就是连不上，绝不回退直连。
- **Clash/Mihomo 共存**：槽网段 198.18.252.0/24 落在 fake-ip 段
  198.18.0.0/15 内，用 pref 5x 的 `ip rule` 把槽↔网关流量钉在 main 表，
  绕开 TUN 策略路由（已在 Mihomo 宿主上实测）。
- **磁盘 ≈ 0**：无 rootfs，只有每槽一个 identity 目录（几 KB）。

## 用法

```bash
# 1. agy-switch 里给账号绑代理（v3 bindings，已在 1.1.0 实现）
agy-switch proxy add                       # 录入代理（SOCKS5）
agy-switch proxy bind <账号> <代理名>

# 2. 把账号凭据导出成 agy-switch profile 快照
#    （agy 1.5.21 在 Linux 上把凭据存进 gnome-keyring，不是文件）
secret-tool lookup service gemini username antigravity \
    > ~/.local/share/agy-switch/profiles/<账号>.json
chmod 600 ~/.local/share/agy-switch/profiles/<账号>.json

# 3. 进沙箱跑 agy（自动建槽、注入身份、复制凭据、锁出口）
agybox.sh run <账号>                  # 交互 TUI
agybox.sh run <账号> -p '...'         # print 模式
agybox.sh run <账号> --shell         # 调试 shell

agybox.sh status / teardown all
```

新账号没有快照时：`agybox.sh run <新账号>` 会提示保留槽内现有凭据——
先 `--shell` 进去跑一次 `agy login` 完成浏览器授权，凭据落在该槽 HOME 的
token 文件里，之后每次 run 都沿用。

## 验收

```bash
sudo bash accept.sh     # 离线，无真实出网，自建假 SOCKS5 fixture
```

24 项断言：双槽出口互不串扰（透明模式 + SOCKS5 域名模式）、DNS 强制经代
理解析、machine-id/hostname/UID/HOME 每槽互异且与宿主不同、agy 可在沙箱内
运行、nft fail-closed 生效。已在真实 Mihomo 上游下完成端到端冒烟
（沙箱内 agy 正常出回复）。

## 已知边界（诚实声明）

- 挡不住账号元数据关联（共用手机号/支付/恢复邮箱）、代理 IP 段质量、
  行为指纹；多账号规避额度也可能违反 Google 服务条款。
- 宿主上行拨上游时走宿主自己的路由（Mihomo 用户 = 经 Mihomo 到你的代理
  服务器，最终出口仍是账号代理）。
- IPv6 未接（v4-only netns）；ICMP 不通（ping 无意义，本就如此）。
- `secret-tool` 导出的瞬间凭据会短暂出现在你的管道里——落文件，别落终端。
  （`secret-tool search --all` 会打印 secret，别用。）

## 文件

| 文件 | 职责 |
|---|---|
| `agybox.sh` | 编排：setup / run / status / teardown（需 sudo） |
| `slot_relay.py` | 槽内中继：SOCKS5 + 透明重定向 + DNS（stdlib 单文件） |
| `host_uplink.py` | 宿主上行：帧协议 → SOCKS5 拨账号代理（stdlib） |
| `accept-fixture-socks.py` | 离线验收用的假 SOCKS5（canned HTTP + DNS 应答） |
| `accept.sh` | 24 项离线验收 |

技术参考：vm2api 开源控制面的净内出口锁思路（Noncommercial 许可，代码
全部重写，无许可证污染）。
