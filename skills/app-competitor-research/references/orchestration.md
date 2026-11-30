# 协调执行方

本文件讲执行方是 Codex、由主导方在 Herdr（herdr-core，命令 `hc`）里启动的情况。启动和等待执行方只用本技能 `scripts/` 下的两个脚本，以绝对路径调用；其他 `hc` 命令的细节查 `hc <命令> --help`。执行方是 subagent 时，把任务书原文作为它的 prompt；阻塞处理、交接、切换设备、测试服务几节照样适用。

主导方要运行在 herdr-core 的终端里（`$HC_TERMINAL_ID` 已设置），并且 `jq` 可用。开工检查时在调研仓库里启动一个试探终端：`start-worker.sh codex-probe <调研仓库> "Reply with exactly: ok" -- codex --no-daemon`。它报告 `started` 后 `hc kill codex-probe`、`hc rm codex-probe`。报告 `blocked` 时多半是目录信任这类启动弹窗，问用户；报告没有状态时，等待对它无效，不能当执行方，告诉用户。Codex 必须带 `--no-daemon`，否则它执行的命令跑在 hc 之外。

直接用 `hc wait` 等执行方有几个坑：带着任务启动的 Agent 一启动，等待就会返回；一次完成消息只报告一次，可能被另一个等待（包括已被终止的等待）取走，之后的等待一直挂着。两个脚本绕开了这些坑：
- `start-worker.sh <终端名> <工作目录> "<消息>" -- <启动命令>`：启动执行方，等它就绪后发出第一条消息。执行方显示在主导方所在的 Herdr space 里，带着 `herdr.architect=<主导方终端地址>` 标签。失败时按输出处理。
- `wait-workers.sh`：等到带这个标签的终端有一个停下，报告此前没报告过的每个停下的终端：名字、状态和屏幕末尾。shell 工具能后台运行并在命令结束时唤醒你时（如 Claude Code 的 `run_in_background`），后台运行它，然后结束本轮；不能时前台运行 `wait-workers.sh --once <短于工具超时的秒数>`。执行方连续工作两小时时它返回 `Check-in`，扫一眼屏幕确认没有卡住再接着等。
- 不要自己用 `hc wait`、`hc send --wait`、sleep 或轮询等执行方。同一时间只能有一个 `wait-workers.sh`：重复启动的会直接退出，原来那个照常报告。

## 派任务和终端

- **一个模块一个终端**：每次派单（R1、每个 R2 模块或小节、第二台设备对照、整理）都启动一个新的执行方终端：`start-worker.sh <终端名> <调研仓库> "<一句话：轮次、当前设备、读取哪份任务书>" -- codex --no-daemon`。

  终端名用 `r1`、`r2-import`、`r2-reader-1`、`tidy` 这类名字（小写字母、数字、`-`、`_`，最多 32 个字符）。进度靠文件延续（任务书、事实文件、notes.md），不依赖上下文记忆。主导方的会话意外退出时，执行方和它正在做的测试不跟着结束。
- **启动失败**：`start-worker.sh` 报告 `blocked` 时多半停在启动弹窗上，按[阻塞处理](#阻塞处理)办，用户处理后用 `hc send` 发出那条消息。报错的发送也可能已经送达，先读屏幕再决定是否重发。
- **等待**：派完后继续做不依赖它的事；无事可做时运行 `wait-workers.sh`，然后结束本轮。
- **读结果**：输出里列出的每个终端都要处理。屏幕末尾不够判断时，再 `hc read <终端名> --lines 40`。`done` 表示这一轮结束，读回复判断是完成还是在提问；`blocked` 表示它在等人处理，见[阻塞处理](#阻塞处理)；`error` 先读屏幕找原因；屏幕显示 `429` 或额度用完的提示时，见[中断与交接](#中断与交接)。
- **同一模块内续接**：审核要求补测、回答执行方的提问，都用 `hc send <终端名> "<指令>"` 发给这个模块的终端，再照上面等待。模块审核通过后 `hc kill <终端名>`、`hc rm <终端名>` 关掉它。只清理自己启动的终端：`hc ls` 里还有用户的其他工作。
- **主导方会话恢复后**：上下文被压缩或会话恢复时，先用 `hc ls` 和 `hc get <终端名>` 核对执行方的实际状态，再发消息。主导方换到了新终端时，对原来的执行方运行 `hc label <终端名> herdr.architect=$HC_TERMINAL_ID`，`wait-workers.sh` 就照常等到它。

## 阻塞处理

`hc get` 显示 `blocked` 时（通常 `kind` 是 `permission`，即 Codex 的权限确认框），`hc send` 会拒绝发送。读屏幕，把弹窗原文和选项转给用户，由用户决定；不要用 `send --force` 绕过权限决定。

执行方在回复里提问时，直接 `hc send` 回答。它停在选项界面上、需要回答选项以外的内容时，先 `hc interrupt <终端名>` 中断当前回合，再用 `hc send` 发一条新指令说明怎么处理、怎么继续，上下文不受影响。

下表是执行方在设备和环境上遇到的阻塞：

| 阻塞 | 处理 |
|---|---|
| 系统权限弹窗 | 按任务书里的权限策略处理；首次遇到时补进 r2-common.md |
| 设备锁屏（`wda status` 显示 `LOCKED`，或报错末尾带 `device LOCKED`） | 只能用户解锁。用户不在时，让执行方把剩下的项写进 untested.md 后收尾，不再操作设备 |
| WDA 连不上且自动恢复失败 | 主导方按 ios-wda 的故障表处理；需要用户插线、信任或重新签名时，记进 user-followups.md |
| App 内部的密码或 PIN 设置页 | 执行方点关闭；要不要设测试密码，记进 user-followups.md 等用户决定 |
| 需要服务器或账号 | 主导方搭本地服务，或者记进 user-followups.md |

## 中断与交接

额度用尽（429）时：
1. 执行方的终端保持不关。按用户指定的间隔设后台计时器（比如 `sleep 7200`，后台运行），时间到了用 `hc send <终端名>` 发一条短指令，试探执行方能不能回复；用户说额度已经重置时，直接撤掉计时器。
2. 空档期间主导方可以用 `wda` 操作设备，比如做校准、复核。操作前，先 `wda shot` 保存中断时的界面作为证据，写 `_process/handoff-<模块>.md`：中断时的界面、已完成和未完成的检查项、主导方改了哪些状态（进度、设置、WDA 配置）。
3. 恢复时用 `hc send <终端名>` 让执行方先读交接说明，再继续原来的任务书；原来的终端已经退出时，按[派任务和终端](#派任务和终端)启动一个新终端，派单指令里写明先读交接说明。

## 切换设备

同一时间只连一台设备做测试。换到另一台设备时：
1. 等执行方这一轮结束（需要提前停时用 `hc interrupt <终端名>`），主导方运行 `wda stop`。
2. 运行 `wda setup --udid <新设备的 UDID>`（UDID 用 `wda devices` 查），再运行 `wda start`。第一次在新设备上安装时，可能要用户去"VPN 与设备管理"里信任开发者。
3. 用 `wda status` 确认型号、锁屏状态和前台 App 后，再派任务；派单指令里写明当前设备。

两台设备要同时保持可用时，按 ios-wda 的说明给每台设备单独设 `WDA_HOME` 和端口，并在任务书里写明执行方要带哪个 `WDA_HOME`。

## 本地测试服务

服务器或网络源类的功能，在 Mac 上搭一个本地服务，内容就用测试素材。设备需要先授予 App 本地网络权限。

- WebDAV（端口 8090，用户名 test，密码 test1234）和 HTTP 直链（端口 8091）：`hc run --bg --no-parent --name sources research/tools/serve_sources.sh <素材目录>`。`--no-parent` 让它不随主导方结束，也不往主导方的终端里打字；它不带 `herdr.architect` 标签，`wait-workers.sh` 不等它。
- Komga：用 Apple container 运行：

  ```bash
  container run -d --name <名称> -m 4G -c 4 -e JAVA_TOOL_OPTIONS=-Xmx3g -p 0.0.0.0:25600:25600 -v /tmp/komga-config:/config -v <素材目录>:/data gotson/komga:latest
  ```

  约 1 分钟后可用。先 `POST /api/v1/claim`（请求头带 X-Komga-Email、X-Komga-Password）创建管理员，再 `POST /api/v1/libraries` 建书库。派任务前，用 `GET /api/v1/books?size=200` 确认每本书的 `media.status` 都是 READY（故意损坏的素材是 ERROR）。默认 2GB 内存下，超大图生成缩略图时会内存溢出，后台任务卡死，后面的书一直是 UNKNOWN；执行方会把这种环境故障当成 App 的行为记录下来。
- 在 Mac 上用 curl 验证局域网地址时加 `--noproxy '*'`：本机有代理环境变量时，不加会返回代理的 503。
- SMB 需要在 Mac 的系统设置里配置共享，由用户决定。
- 调研结束时清理：停掉并删除容器，`hc kill sources`、`hc rm sources` 结束服务，删除临时配置目录。
