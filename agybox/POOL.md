# agybox 用法

沙箱化的 agy 运行器。当前目录会原样挂载进沙箱，agy 看到的文件与你看到的一致。

命令已预授权，**直接写 `agybox`，不用 sudo、不会弹密码**。

## 槽位

```bash
agybox list            # 列出槽位（一行一个，可直接喂 fzf）
agybox quota           # 只有一个槽位时自动选中
agybox ask '提示词'     # 同上，单槽自动选中
```

多槽时会调起 fzf 选择；非交互环境下请显式给槽位（`agybox ask jp2 '...'`）。
沙箱化的 agy 运行器。当前目录会原样挂载进沙箱，agy 看到的文件与你看到的一致。

命令已预授权，**直接用 `sudo -n`，不需要密码、不会弹提示**。

## 非交互调用（自动化首选）

```bash
cd /path/to/project
agybox ask jp2 '<提示词>'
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
agybox quota jp2
```

输出示例：

```
Gemini Models          Weekly Limit Remaining       87%   reset 12-10 18:48
Gemini Models          Five Hour Limit Remaining   100%   reset 12-04 11:48
Claude and GPT models  Weekly Limit Remaining      100%   reset -
Claude and GPT models  Five Hour Limit Remaining   100%   reset -
```

说明：

- 数据来自 agy 自己的 `/usage`，在槽内执行，用池账号的凭据与出口；
- `Gemini Models` 是官方额度，`Claude and GPT models` 是第三方额度，两者都要看；
- `reset` 是窗口重置时间（本地时区）；第三方的重置时间上游没给，显示 `-`；
- token 过期会自动刷新（先跑一次 `agy models`），不需要手动处理；
- 额度耗尽时调用会返回 `RESOURCE_EXHAUSTED` / `429`，报错里带 `Resets in ...`，以那个为准。

## 导出会话

```bash
agybox export jp2 <session-id 或前缀> [输出目录]
```

默认输出到 `./agybox-export-<id>/`，包含：

- `transcript.md` — 人类可读的对话记录（用户/助手/工具步骤，带时间）
- `transcript.jsonl` / `transcript_full.jsonl` — 原始结构化记录
- `conversation.db` — agy 自己的会话库（含工具调用明细）

会话 ID 用 `agybox run jp2 --shell` 进去跑 `agy conversations list` 查。

## 与主机共享（默认关闭）

**默认隔离**：沙箱只挂当前工作目录和槽自己的 HOME，看不到主机其它路径，
`agy mcp list` 为空，skills 也没同步。

按需开启（选项写在子命令前）：

```bash
agybox --share-mcp    run jp2     # 共享 ~/.gemini/config、MCP 缓存、skills
agybox --share-skills run jp2     # 只共享 skills
agybox --mount-home   run jp2     # 整个 home 按原路径挂入（含上面全部）
agybox --isolated     run jp2     # 显式关闭以上全部
```

等价环境变量：`AGYBOX_SHARE_MCP=1`、`AGYBOX_SHARE_SKILLS=1`、
`AGYBOX_MOUNT_HOME=1`（=1 时隐含 share-mcp）。

开启后 `agy mcp list`、MCP 服务器路径、项目绝对路径、`--dangerously-skip-permissions`
的行为都与主机一致；槽仍然只有自己的凭据和出口。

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
| `Waiting for authentication… paste the authorization code` 后超时 | token 刷新失败；已自动预热刷新，仍失败时用 `agybox login jp2` 重新登录 |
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
