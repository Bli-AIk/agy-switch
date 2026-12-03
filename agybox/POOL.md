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
| `jp2` | 池账号（第二号） | 日本JP-HY2 | 16.208.74.57 | **默认用于自动化** |
| `main` | 主账号 | silk | 37.123.192.216 | 计划移出池，见第 6 节 |

每个槽有独立的设备指纹（machine-id、hostname、UID、HOME、内存/CPU 画像），
所以池内账号之间、以及池内与主账号之间，不会共享设备身份。

查看当前状态：

```bash
sudo /path/to/agybox/agybox.sh status
```

---

## 3. 标准调用方式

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

## 4. 优先级与回退

1. **池内有额度** → 只用 `jp2`（或池内其它槽位），主机 `agy` 完全不动。
2. **池内额度耗尽（429 / quota 提示）** → **停下来报告**，不要自动切回主机
   主账号，也不要偷偷换别的账号。（自动轮换属于二期，尚未实现。）
3. **确实需要用主账号** → 必须由人类明确指示，然后才用主机的 `agy`。

判断额度耗尽：agy 退出码非 0 且 stderr 含 `RESOURCE_EXHAUSTED`、`429`、
`quota`、`Third-party quota reached` 之一。此时**不要重试刷请求**，直接返回
失败原因。

---

## 5. 错误处理（照抄即可）

| 现象 | 含义 | 该怎么做 |
|---|---|---|
| `authentication required` | 槽内 token 失效或被 revoke | 报告人类，需要重新 OAuth；**不要**尝试导出/复制凭据 |
| `Please verify your account in your browser` + 链接 | Google 风控要求设备验证 | 把链接原样交给人类，让他自己开浏览器完成；**不要**代为访问 |
| `RESOURCE_EXHAUSTED` / 429 | 额度窗口耗尽 | 报告并停止 |
| `tls: failed to verify certificate` | 出口链路问题 | 报告，附上 `agybox.sh status` 输出 |
| `Cannot open network namespace` | 槽被清理 | 直接重试一次（会自愈）；仍失败则报告 |

---

## 6. 安全红线（硬性）

1. **不读、不打印、不复制** `profiles/` 与槽内 `antigravity-oauth-token`；
   凭据内容永远不进日志、不进提示词、不进命令行。
2. 不修改 `/var/lib/agybox/` 下任何文件；只通过 `agybox.sh` 子命令操作。
3. 不绕过 agybox 直接在槽外跑 `agy` 去"复用"池账号——那样会退回主账号。
4. 不把池账号的 token 导出到主机使用，也不把主账号 token 导入槽内。
5. 不在提示词里夹带凭据、cookie 或个人信息。

---

## 7. 主账号移出池（待执行）

计划：删除 `main` 槽（slot 0），这样池里只剩专用账号，且主机上那份主账号
token 的沙箱副本也一并消失。

执行后：

```bash
sudo agybox.sh teardown main
sudo rm -rf /var/lib/agybox/slots/slot0
```

主账号继续在主机上正常使用（`agy` / `agy-switch use <主账号>`），与池完全隔离。
