# agybox 用法

沙箱化的 agy 运行器。一条命令进入隔离环境跑 agy，工作目录挂载在沙箱内。

## 进入交互

```bash
cd /path/to/project
sudo /path/to/agybox/agybox.sh run <slot>
```

- `<slot>` 是槽位名（见 `status`）。
- 当前目录按**原路径**挂载进沙箱，agy 看到的文件与当前目录一致。
- 加 `--shell` 先进入 shell，再自行运行 `agy`。

```bash
sudo /path/to/agybox/agybox.sh run <slot> --shell
```

## 非交互调用

```bash
sudo /path/to/agybox/agybox.sh ask <slot> '<提示词>'
```

等价于在沙箱内执行 `agy -p '<提示词>'`，stdout/stderr/退出码原样传递。
需要透传其它 agy 参数时用 `run`：

```bash
sudo /path/to/agybox/agybox.sh run <slot> -p '<提示词>' --effort low
```

## 查看与清理

```bash
sudo /path/to/agybox/agybox.sh status        # 槽位与网络状态
sudo /path/to/agybox/agybox.sh teardown <slot>   # 停止单个槽
sudo /path/to/agybox/agybox.sh teardown all      # 全部停止
```

槽位身份与状态是持久的，`teardown` 只停运行时，不会重建身份。

## 退出码与错误

| 现象 | 含义 | 处理 |
|---|---|---|
| `authentication required` | 凭据失效 | 重新登录，不要导出/复制凭据 |
| `PERMISSION_DENIED` / `Verification required` | 上游要求账号验证 | 把链接交给人类处理 |
| `RESOURCE_EXHAUSTED` / `429` | 额度窗口耗尽 | 停止并报告，不要重试刷请求 |
| `TLS ... certificate` | 链路问题 | 报告并附 `status` 输出 |
| `Cannot open network namespace` | 槽被清理 | 重试一次（自愈），仍失败再报告 |

## 调用约定

- 同一槽位**串行**使用，不要并发起多个进程。
- 提示词作为 argv 传入，不要拼接成 shell 字符串再交给 `sh -c`。
- 不要读取、打印或转发沙箱内的凭据文件。
- 不要绕过 agybox 在宿主机直接运行 `agy`（会使用另一套凭据与本工具无关）。
