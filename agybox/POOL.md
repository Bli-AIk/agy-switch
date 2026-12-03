# agybox 用法

沙箱化的 agy 运行器。当前目录会原样挂载进沙箱，agy 看到的文件与你看到的一致。

命令已预授权，**直接用 `sudo -n`，不需要密码、不会弹提示**。

## 非交互调用（自动化首选）

```bash
cd /path/to/project
sudo -n /home/aik/Projects/TempProjects/agy-switch/agybox/agybox.sh ask jp2 '<提示词>'
```

等价于沙箱内 `agy -p '<提示词>'`；stdout / stderr / 退出码原样透传。

需要透传其他 agy 参数时：

```bash
sudo -n .../agybox.sh run jp2 -p '<提示词>' --effort low
```

## 进入交互

```bash
cd /path/to/project
sudo -n .../agybox.sh run jp2          # 直接进 agy TUI
sudo -n .../agybox.sh run jp2 --shell  # 先进 shell
```

## 查看额度

```bash
sudo -n /home/aik/Projects/TempProjects/agy-switch/agybox/agybox.sh quota jp2
```

输出官方 Gemini 额度与第三方（Claude/GPT）额度，含 5h / weekly 两个窗口的剩余百分比和本地重置时间。数据来自 agy 自己的 `/usage`，不额外调接口。

## 状态与清理

```bash
sudo -n .../agybox.sh status
sudo -n .../agybox.sh teardown jp2
sudo -n .../agybox.sh teardown all
```

## 错误处理

| 现象 | 处理 |
|---|---|
| `authentication required` | 报告人类，不要尝试导出凭据 |
| `PERMISSION_DENIED` / `Verification required` | 把链接原样交给人类 |
| `RESOURCE_EXHAUSTED` / `429` | 停止并报告，不要重试刷请求 |
| `TLS ... certificate` | 报告并附 `status` 输出 |
| `Cannot open network namespace` | 重试一次（会自愈），仍失败再报告 |
| `agybox: slot relay died` | 重试一次；仍失败把报错原文交回 |
| 槽内无网络 / `slot relay died` | `teardown <slot>` 后重跑 `run`；仍不行报告 |
| 出口节点掉线 | `systemctl restart agybox-egress@config`（已配 restart=always） |

## 约定

- 同一槽位串行，一次只跑一个进程。
- 提示词作为 argv 传入，不要拼成 shell 字符串交给 `sh -c`。
- 不读取、不打印、不转发沙箱内的凭据文件。
- 不要试图读取工具源码或状态目录（无权限，且没有必要）。
