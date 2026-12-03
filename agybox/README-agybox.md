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

## 用法（顺序很重要）

**先配 IP 和指纹，再登录。** 登录本身就是 Google 观察设备/IP 的时刻——先在本机
登录再把凭据搬进沙箱，等于在登录那一刻就把「这台机器 + 这个 IP」和该账号绑在
一起，沙箱就白做了。正确顺序：

```bash
# 1) 建槽：绑定该账号的出口（IP 由你提供：SOCKS5 host:port[:user:pass]）
#    同时生成该槽独立的 machine-id / hostname / UID / HOME
agybox.sh setup <账号> <socks5_host> <socks5_port> [user] [pass]

# 2) 在槽内登录 —— OAuth 请求从该槽的代理出去
agybox.sh login <账号>

# 3) 把 agy 打印的授权链接交给「同一个槽里的浏览器」打开
agybox.sh browser <账号> 'https://accounts.google.com/...'   # 只打印命令，你自己执行
#    同一 netns 的浏览器 = 同一出口 IP，且回调 localhost:PORT 天然可达；
#    如果回调没接住，agy 会提示 "Paste the authorization code below:"，
#    把浏览器地址栏里的 code 粘回去即可。

# 4) 之后正常使用
agybox.sh run <账号>                  # 交互 TUI
agybox.sh run <账号> -p '...'         # print 模式
agybox.sh run <账号> --shell         # 调试 shell

agybox.sh status / teardown all
```

「绑定 IP」不是 agybox 造 IP，而是**锁出口**：你给一条代理，这个槽的所有
流量（含 DNS）从此只能走它，fail-closed。不同账号给不同代理，就是一号一出口。

已有 agy-switch profile 的场景（可选）：`proxy bind` 之后直接
`agybox.sh run <profile>`，会用 bindings 里的代理自动建槽；但**首次登录仍应
在槽内完成**，不要沿用主机上的登录态。

### 已有账号：免 OAuth 直接导入

老账号的凭据已经在本机（agy ≥1.5.21 存在 gnome-keyring 里），可以跳过 OAuth：

```bash
agybox.sh setup  main  127.0.0.1 7911     # 先定出口（7911 = 只绑 silk 的监听口）
agybox.sh import main                      # keyring → 槽内 token 文件，字节级复制
agybox.sh run    main -p 'hello'          # 直接可用
```

`import` 以你的用户身份读 keyring（root 解锁不了用户密钥环），经 0600 临时
文件交给 root 装进槽内，全程不打印内容。**代价要说清楚**：这个号的登录当初
是在主机上完成的，Google 在那时就见过「这台机器 + 那个出口」的配对；导入只是
让后续会话改从槽的出口出去，不能抹掉那次关联。新号想干净，就走上面的槽内
OAuth。

### 绑定「某个具体节点」的出口

agybox 用的是标准 SOCKS5，所以任何能给出固定出口的东西都行。要把出口钉死在
Clash/Mihomo 的某个节点（例如 `美国·silk`），给 Mihomo 加一个 `listeners`
条目——`proxy:` 字段直接把该监听口绑到那个节点，不影响你其它规则：

```yaml
listeners:
  - name: agybox-silk
    type: socks
    port: 7911
    listen: 127.0.0.1
    proxy: 美国·silk
```

放进 Clash Verge 的 Merge.yaml 可持久化；热加载可用核心的 unix-socket 控制器
（`PUT /configs?force=true`）。验证出口：

```bash
curl -s --socks5-hostname 127.0.0.1:7911 https://api.ipify.org
```

## 验收

```bash
sudo bash accept.sh     # 离线，无真实出网，自建假 SOCKS5 fixture
```

24 项断言：双槽出口互不串扰（透明模式 + SOCKS5 域名模式）、DNS 强制经代
理解析、machine-id/hostname/UID/HOME 每槽互异且与宿主不同、agy 可在沙箱内
运行、nft fail-closed 生效。已在真实 Mihomo 上游下完成端到端冒烟
（沙箱内 agy 正常出回复）。


## 硬件画像伪装（A+，零内存成本）

每个槽生成一套**自洽的假硬件指纹**，在 bwrap 里覆盖 `/proc/meminfo` 与
`/proc/cpuinfo`，并用 `taskset` 把 CPU 亲和性限制成同一核数（否则 `nproc`
读 affinity、cpuinfo 读文件，两者对不上反而成了新指纹）：

| 信号 | 槽间 | 与宿主 |
|---|---|---|
| 内存总量 | 每槽不同 | 不同 |
| CPU 型号 | 每槽不同（且永不等于宿主） | 不同 |
| 核数 / affinity | 与假 cpuinfo 一致 | 可能不同 |
| machine-id / hostname / UID / HOME | 每槽不同 | 不同 |

开销：**0 MB**（只是几个 KB 的文本文件）。不改变 `uname -r`（内核版本）、
TLS 指纹（JA3/JA4）——这两项只有换虚拟机/换二进制才能动。

时区默认沿用宿主真实时区：时区与出口 IP 矛盾本身就是信号，可用
`AGYBOX_TZ=Asia/Tokyo agybox.sh setup ...` 按号覆盖。

## 运维细节

- **槽自愈**：netns/veth/relay 被清理掉后，直接 `run` 会自动重建（按
  `meta.json` 里记录的出口），不需要重新 setup。
- **验收隔离**：`accept.sh` 使用独立 store（`/var/lib/agybox-accept`）、
  独立 netns 前缀（`accbox`）和独立网段（198.18.253.0/24），可以在生产槽
  运行中执行，不会碰真实槽。
- relay 探活是**功能性**的（真连 1080/3128），不信任 pidfile。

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
