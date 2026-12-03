# agy 号池使用说明

面向**其他 AI 代理 / 脚本**的调用规范。目标是：所有批量、自动化、试错性的
`agy -p` 调用都走池子里的账号，**不要消耗主机主账号的额度**。

---

## 1. 一句话规则

> **要跑 `agy -p`，优先用 `agybox.sh ask <槽位> '<提示词>'`；
> 不要在主机上直接跑 `agy -p`。**

主机上直接跑 `agy`（包括 `-p`、TUI、任何脚本里**未经 agybox 包装**的调用）
用的是**主账号**额度——那是留给你本人交互使用的，不是给自动化任务烧的。

---

## 2. 池子里有什么

| 槽位 | 账号 | 出口 | 出口 IP | 说明 |
|---|---|---|---|---|
| `jp2` | `yamamt659@gmail.com`（Google AI Pro） | 日本JP-HY2 | 16.208.74.57 | **唯一在池，自动化用它** |

主账号已移出池（原 slot0 已删除，沙箱里的 token 副本一并清掉）。主账号只在
主机上用，不参与池子调度。

每个槽有独立的设备指纹（machine-id、hostname、UID、HOME、内存/CPU 画像），
所以池内账号之间、以及池内与主账号之间，不会共享设备身份。

查看当前状态：

```bash
sudo /path/to/agybox/agybox.sh status
```

---

## 3. 人工进 agy（自己操作时）

```bash
cd /path/to/your/project        # 这个目录会被原样挂进沙箱
sudo /home/aik/Projects/TempProjects/agy-switch/agybox/agybox.sh run jp2
```

- 进入的是槽内 agy（账号 `yamamt659@gmail.com`，出口 16.208.74.57）；
- 当前目录按**原路径**挂载，agy 看到的文件与主机一致；
- 槽的身份（machine-id / hostname / MAC / 内存与 CPU 画像）是持久的，
  重建 netns 也不会变，不会因此被当成新设备；
- 退出 agy 后槽留在后台，下次直接复用。

## 4. 标准调用方式

```bash
# 单次提问（首选）
sudo /path/to/agybox/agybox.sh ask jp2 '把这段 JSON 转成 CSV'

# 需要更多 agy 参数时
sudo /path/to/agybox/agybox.sh run jp2 -p '你的提示词' --effort low

# 交互式 TUI（人工使用）
sudo /path/to/agybox/agybox.sh run jp2
```

约定：

- **一次一个请求**：同一槽位不要并发起多个 agy 进程（池是串行设计的）。
- **提示词走 argv**，不要拼接成 shell 字符串再交给 `sh -c`。
- **输出就是 agy 的 stdout**，错误在 stderr，退出码原样传递。

---

## 5. 优先级与回退

1. **池内有额度** → 只用 `jp2`（或池内其它槽位），主机 `agy` 完全不动。
2. **池内额度耗尽（429 / quota 提示）** → **停下来报告**，不要自动切回主机
   主账号，也不要偷偷换别的账号。（自动轮换属于二期，尚未实现。）
3. **确实需要用主账号** → 必须由人类明确指示，然后才用主机的 `agy`。

判断额度耗尽：agy 退出码非 0 且 stderr 含 `RESOURCE_EXHAUSTED`、`429`、
`quota`、`Third-party quota reached` 之一。此时**不要重试刷请求**，直接返回
失败原因。

---

## 6. 错误处理（照抄即可）

| 现象 | 含义 | 该怎么做 |
|---|---|---|
| `authentication required` | 槽内 token 失效或被 revoke | 报告人类，需要重新 OAuth；**不要**尝试导出/复制凭据 |
| `Please verify your account in your browser` + 链接 | Google 风控要求设备验证 | 把链接原样交给人类，让他自己开浏览器完成；**不要**代为访问 |
| `RESOURCE_EXHAUSTED` / 429 | 额度窗口耗尽 | 报告并停止 |
| `tls: failed to verify certificate` | 出口链路问题 | 报告，附上 `agybox.sh status` 输出 |
| `Cannot open network namespace` | 槽被清理 | 直接重试一次（会自愈）；仍失败则报告 |

---

## 7. 安全红线（硬性）

1. **不读、不打印、不复制** `profiles/` 与槽内 `antigravity-oauth-token`；
   凭据内容永远不进日志、不进提示词、不进命令行。
2. 不修改 `/var/lib/agybox/` 下任何文件；只通过 `agybox.sh` 子命令操作。
3. 不绕过 agybox 直接在槽外跑 `agy` 去"复用"池账号——那样会退回主账号。
4. 不把池账号的 token 导出到主机使用，也不把主账号 token 导入槽内。
5. 不在提示词里夹带凭据、cookie 或个人信息。

---

## 8. 主账号已移出池

计划：删除 `main` 槽（slot 0），这样池里只剩专用账号，且主机上那份主账号
token 的沙箱副本也一并消失。

已执行：

```bash
sudo agybox.sh teardown main
sudo rm -rf /var/lib/agybox/slots/slot0
```

主账号继续在主机上正常使用（`agy` / `agy-switch use <主账号>`），与池完全隔离。

## 9. 踩过的坑（省得再花时间）

1. **「Authentication successful」不等于账号可用**——那只是应用授权页。
   agy 真正会卡的是 `403 PERMISSION_DENIED: Verify your account to continue.`
2. **账号验证必须让 CLI 进程活着**。验证在手机/浏览器确认后，需要**发起流程
   的那个 CLI 进程**重新检查一次才生效；进程退出后验证结果无人接收，就会
   出现「验了 N 次还是 403」。
3. **验证要落到对的账号**：浏览器如果是主账号登录态，验证会记到主账号头上。
   用无痕窗口只登池账号。
4. **MAC 必须固定**：早期每次重建 netns 都换 MAC，Google 会当成新设备反复
   要验证。现在 MAC 按槽持久化（`slots/slotN/etc/mac`）。
5. **出口 IP 变了也会触发复核**：改代理后第一次调用可能要求重新验证，属正常。
6. 备用美区出口：`/var/lib/agybox-node/us.yaml`（监听 7913，节点
   `美国LA-优化-GPT`），需要时手动起实例；默认不用。
