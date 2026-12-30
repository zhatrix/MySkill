# agents.md — 外部 agent 调用参考

## 安装 / 登录（Step 0 一个都没探测到时给用户）

这些是第三方 CLI，本 skill 不代装。按需安装并登录（各家以官方文档为准）：
- **codex**（OpenAI）：装后 `codex login`，或设 `$OPENAI_API_KEY` / `$CODEX_API_KEY`。
- **gemini**（Google）：装后首次交互登录，或设 `$GEMINI_API_KEY`。
- **reasonix**（DeepSeek）：`reasonix setup` 配 API key。
- **qoderclicn / codebuddy**：各自账号交互登录。
- **opencode**：`opencode auth` 配置 providers。
- **pi**：`pi auth` 配 provider（本机用 `--provider deepseek`）。
- **grok**（xAI）：`grok login`。
- **kimi**（Moonshot，kimi-code 2.x）：`kimi login`；旧版 `kimi-cli` 不用。
- **dsh**（DeepSeek Harness）：`dsh web` 交互登录（只读补丁自动恢复凭证）或设 `$DEEPSEEK_API_KEY`。
- **timeout**：macOS 无原生 `timeout`，`brew install coreutils` 装 `gtimeout`。

---

每个 agent 背后是不同的大模型。调用前先 Step 0 探测；只用 `command -v` 命中的。
所有命令都以**只读**为目标运行，用 timeout 包裹、`< /dev/null` 喂空 stdin 防挂起、
分别收集 stdout/stderr（用于逐字呈现与读 token/成本）。

## 共享函数库 `bin/codev-lib.sh`（所有调用的公共底座）

重复样板（timeout 封装、沙盒、输出捕获、RC 上报）都收进 `bin/codev-lib.sh`，**Step 0 建【会话专属目录】
`CODEV_DIR=$(mktemp -d -t codev.XXXXXX)` 并把库拷进去**，每个（含后台）调用开头
`CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"` 即拿到全部函数。
> ⚠️ **变量/函数不跨 Bash 调用**：并行 fan-out 每个 agent 是**独立 Bash 调用 = 独立 shell**，变量/函数
> 都不继承——所以靠**每次 source 库 + 重设 CODEV_DIR 字面值**拿回函数与路径、**输出走会话目录内字面路径**
> `$CODEV_DIR/codev-out-<agent>.txt`。per-session 目录避免并发 run 互相覆盖、清理误删（旧版固定 `/tmp/codev-*` 会）。

账本持久化与原子归档需要 Python 3（macOS/Linux 使用标准库 `fcntl` 文件锁）；缺失时明确失败，不退回无锁写入。JSON 计量也使用 Python 3，解析器不可用时不猜测 token 或成本。

| 函数 | 作用 |
|---|---|
| `codev_run <cmd…>` | timeout 封装。取代 `$TP <cmd>` 变量前缀——**zsh 不对无引号变量做词拆分**，`$TP cmd`（`TP="/path/timeout 600"`）会把整串当一个命令名执行 → `no such file or directory`、exit 127（本机 shell 是 zsh，实测每个调用都死在这）。`codev_run` 用 `"$@"` 传参，bash/zsh 都对。 |
| `codev_bg_sandboxed <agent> <cmd…>` | 非原生只读 agent：`codev_prepare_call` 清空旧输出/metrics/陈旧状态后，**先于 `CODEV_TO` 判定**执行 `codev_proxy_check`（未过报 `⛔ <agent> 未启动` 并返回 1，不建沙盒、不记账本）→ `mktemp` 隔离沙盒（含 `umask 077`，收进子 shell 不外泄）+ **默认铺一份只读仓库副本 `./repo`**（见下）+ 捕 agent 退出码（非 rm）+ 无 timeout 自动跳过 + `codev_report`。输出权限设为 0600；准备失败不启动 CLI。首参 agent 标签，其后是完整命令 argv。 |
| `codev_repo_master` | 把工作区（tracked + 未忽略的 untracked，含未提交改动，不含 `.git`，过滤密钥文件）铺成**母本** `$CODEV_DIR/codev-master-repo.<签名>`（签名 = 仓库根 + HEAD + 脏文件内容，见 `codev_master_path`），**每个签名只做一次**，同会话改了代码再评自动换新母本；建成后 `chmod -R a-w`。带 `mkdir` 原子锁（并发 fan-out 时只有一个铺、其余等待复用）+ `.partial` 原子改名（中途被杀不会留下半个仓库被误当"已铺好"）+ 陈旧锁回收（`kill -0` 判持锁进程是否存活，确认已死才回收；mtime 兜底阈值 `-mmin +2` 因 find 按整分钟截断，实际是 **≥3 分钟**）。 |
| `codev_repo_copy <sbox>` | 从母本给该 agent clone 一份**独立**副本到 `<sbox>/repo` 并 `chmod -R a-w`。用 `cp -c`（APFS clonefile 写时复制：秒级、几乎不占额外磁盘，但各 agent 互不影响），不支持时退回 `cp -R`。非 git 仓库 / 超体积闸门 / 失败时返回 1，调用方自动退回空目录模式。 |
| `codev_bg_native <agent> <cmd…>` | 原生只读 agent（codex/gemini）：同上清旧输出并在 `CODEV_TO` 检查前先过 `codev_proxy_check`（未过报 `⛔ <agent> 未启动` 返回 1），**不建沙盒**、在当前 cwd（仓库根）跑。启动前经 `codev_readonly_argv_check` 核对只读参数（codex `exec` 须 `-s read-only` + `-c 'approval_policy="never"'`、gemini 须 `--approval-mode plan`，放行类参数一律拒绝），不合规 `⛔ 未启动`。 |
| `codev_readonly_argv_check <agent> <argv…>` | 两个调用入口共用的启动守卫，规则见文末「只读实测（2026-09-26；grok/kimi 2026-09-29）与启动守卫」。合规返回 0；不合规输出原因、返回 1。 |
| `codev_report <agent> [rc] [errfile]` | 完成行，按 `codev_classify` 的七类翻牌：`✔ ok` / `⏭ timeout` / `⛔ quota`（额度/限流：429/`402:`/`status 402:`/`You’ve reached...`/`Free Tier rate limit`/`Please retry in ...` 与额度短语；**过载**：503/529、"overloaded"、"experiencing high demand"——过载词只对错误句式生效；附错误行原句含重置时间）/ `⛔ auth`（含 OAuth expired、`provider.auth_error`、`Upgrade your plan`、`MISSING_CREDENTIAL`）/ `⚠️ turns`（Max turns）/ `⚠️ empty`（exit 0 但零输出）/ `⚠️ error`（`rc=127` 附非交互 subshell `PATH` 排查提示）。缺省 `rc=0`、`errfile=$CODEV_DIR/codev-err-<agent>.txt`；未设 `CODEV_T0` 时自动回退 `$CODEV_DIR/<agent>-t0`。短输出检查：正文 `< 300B` 且仅有 1 行非空文本又无 `PASS`/`FAIL`/`LGTM`/`P0..P3`/`✔`/`结论`/`发现`/`#` 标记时，追加 `⚠️ 输出极短` 警告并记账本备注 `短输出待核`（不误当有效评审）。**两道守卫**：① `self`/`check` 须先 `codev_prepare_call` 写调用戳；`CODEV_TOKENS_<agent>` > 0 而正文与 err 都为空 → 拒绝记账；② 沙盒无代码视野 → ✔ 后追加由 `codev-master-fail-reason` 记录的原因并记 `退化:无代码视野`。`codev_err_lines <err> [agent]` 会先剥离 ANSI CSI 转义序列（如 `opencode` 彩色日志）再匹配：codex 只认行首 `ERROR:` 与 `API Error`；其它 agent 认 ERROR/错误 前缀行、`[API Error: …]`、`Attempt N failed:`、`{"error":…}`、`402:`/`status 402:`/`You’ve ... limit`/`Free Tier`/`Please retry in`、`OAuth refresh failed`/`provider.auth_error`、`4xx/5xx`、`context canceled`、`Max turns (N) exceeded`。附用时（库计时）与 tokens。每次追加一行到跨会话账本。 |
| `codev_classify <agent> <rc> <out> <err>` | 归类（见上）。误报防护：stdout 只在 <600 字节时才拿去匹配额度模式（含 `You’ve` 弯引号）；短 stdout 若包含剥离 ANSI 后的错误首行/单行报错（`402:`、`status 402:`、`getaddrinfo` 等）或仅有 stderr 错误行，优先按错归类；stdout 尚未产出评审结论标记而进程以 `rc≠0` 退出时，优先按 stderr 错误行归类为 `quota`/`auth`/`turns`；超时（124/137）但零正文输出且 stderr 为持续过载/限流归为 `quota`（备注 `超时前持续过载/限流`）。 |
| `codev_tokens <agent>` | 能取到才输出 `tokens N`：优先 `CODEV_TOKENS_<agent>`（self/check 的来源，只认纯数字）；codex 取 stderr "tokens used"；其它取完整 metrics JSON 的顶层 prompt+completion（非负整数相加），仍为空时若设了 `CODEV_AGY_CONV_<agent>` 则按 `step_index` 去重统计 Antigravity `transcript.jsonl` 用量。缺项、坏 JSON 或坏类型输出空串。 |
| `codev_model_of <agent>` | 模型名：`CODEV_MODEL_<agent>` 环境变量 > `$CODEV_DIR/<agent>-model` > codex stderr banner `model:` 行 > metrics JSON `model` > `CODEV_AGY_CONV_<agent>` transcript 模型 > `unknown`（`codev_prepare_call` 会清理陈旧 `-t0`/`-model`）。 |
| `codev_unwrap_result <agent>` | 接受带前导空白的 JSON 消息数组、单个 result 对象或 `dsh --json` NDJSON 事件流。先校验结构，按 0600 原子保存 metrics（含 `model` / `cached_tokens` 如有）和绑定正文 SHA-256 的 `codev-result-<agent>.json`，最后替换正文；保存失败保留原始 usage 供重试。重复 report 保留结构化失败，新调用清除旧状态，正文变化时不复用旧状态。`is_error=true`/`error*` 返回 10（max_turns）/11（其它错误）；解析器缺失、异常退出或结果保存失败返回 12，report 均不因 PASS 或 rc=0 放行；超时仍优先。空错误结果保留 subtype，不能处理的正文保留原文件；可解析时仍允许 `[P1]` 等普通文本。 |
| `codev_cost <agent>` / `codev_session_summary` | 优先合法 `CODEV_COST_<agent>`（金额加三字母币种，如 `1.29 CNY`），否则解析完整 metrics JSON 顶层 cost/currency（自动静默忽略 `0.000 ?` 无币种零成本占位噪声，`0.000 USD` 等已知币种保留）。Decimal 处理科学计数法，金额显示保留三位小数，原始精度仍在 metrics；本会话汇总调用用时/token/成本。 |
| `codev_finding_add …` / `codev_stats [repo]` | 发现台账（`CODEV_FINDINGS`，默认 `~/.local/state/codev/findings.tsv`，13 列）；按 `P0`+`P1` 统计每个 agent/模型的亲验成立率、独家成立数。`codev_finding_add` 当场校验 `severity`（`P0/P1/P2/P3`）、`column`（`A/B`）及三项中文判定列。awk 用 `LC_ALL=C`：macOS 自带 awk 在 UTF-8 下 `"不成立"=="成立"` 判真。**轮次收口**：`12` 与 `r12` 都写成 `12`（其它拒收）；**agent 列只收小写标签**。 |
| `codev_prompt_gate` | 发出前按 agent 阈值检查会话目录下全部 `codev-prompt-*.txt`：reasonix ≤ 45KB、codebuddy ≤ 25KB、其它 ≤ 50KB，逐份打 ✔/✘，任一超标返回 1；没有提示词文件时提示并返回 1（用 find 枚举，zsh 下不会因 glob 无匹配中断调用方；符号链接按目标大小算，断链报 ✘）。 |
| `codev_scan_triage [文件]` | secret 扫描 grep 输出的分诊（stdin 或文件）：按来源聚合（`path:行:内容` / `path:内容` / 无文件名的 `行:内容`，后者归"(未带文件名)"）。高置信规则**叠加**：① 形态——PRIVATE KEY、AKIA/ASIA、`ghp_`/`github_pat_`/`sk_live_`/`sk-`/`xox?-`/`npm_`/`AIza`/`glpat-` 前缀；② 旧规则——敏感键名后接 ≥ 20 位 token（属性链、全大写环境变量名除外）；③ 字面值——敏感键名被赋字面值（`=` / `:` / `:=`，`==` 不算，一行多语句逐个查）：引号串 ≥ 6 字符、`get("K", "默认值")` 与 `${VAR:-默认值}` 的默认值、配置类文件裸值、代码里不含空白/括号且带数字或符号的裸值；纯数字、版本号、键名末词为数量/时长/元数据（`max_tokens`、`token_ttl`、`tokenType`、`secret_name`…）不算。其余命中原文逐行完整打印。返回 3 有高置信 / 4 原文超过 200 行没列全（按命中处理）/ 0 只有命名相似（启发式，不等于干净）/ 1 读取错误。扫描时 grep 带 `-H`。 |
| `codev_round_trend <repo> <doc>` | 该对象每一轮的 发现数 / 声称 P1 / 亲验成立 P1 / 参与 agent + 累计轮数，≥ 5 轮直接提示 synthesis.md §6 的上限，第 3 轮起出现 P1 反弹或 ≥ 4 轮仍有多条 P1 时给出震荡告警。`<doc>` 要与 `codev_finding_add` 的 doc 列、`codev_archive` 的 slug 一致。 |
| `codev_opinion_add <repo> <doc> <round> <agent> <model> <role> <issue> <stance> <severity> <fix> <note>` / `codev_opinions [issue [repo [doc [round [task]]]]]` | 意见与判断记录（`CODEV_OPINIONS`，默认 `~/.local/state/codev/opinions.tsv`）：**默认单判断者场景免写（只写 `findings.tsv`），仅在显式启用双判断者投票时使用**。写入 11 个实参，第 13 列保存 `CODEV_TASK_ID`（或 `CODEV_DIR` 会话名）；`codev_tsv_append` 自动将非法 UTF-8 字节替换为 `U+FFFD` 防止损坏 TSV。计票只取各判断主体最后追加的记录；只有判断组成员缺席投票才记 `未返回`（勿把评审员未提及误记为 `判断 未返回`）。 |
| `codev_commit_round <files> <round> <reviewers> <p1> <prev_p1> <summary> [trailer…]` | 回流 commit：首参是空格分隔的【具体文件】列表，**清单里有开头/结尾空白或连续两个空白即拒收**（那是某个变量没绑定展开成空串的痕迹；空 token 会被静默丢弃、只提交剩下的文件却报成功）。只 `git add` 这些文件（绝不 `-A`，传目录直接拒收——否则会把同目录下用户未提交的改动一起提交）。trailer 块 `Codev-Round` / `Codev-Reviewed-By` / `Codev-Verified-P1` + 透传 trailer。无改动则拒绝提交。 轮次先经 `codev_key_round` 归一，trailer 只写规范数字（`r3` / `03` 写成 `3`）。 |
| `codev_prev_round_commit <file> <round>` | 找触及该文件且 `Codev-Round: <round-1>` 的最近 commit（轮次先经 `codev_key_round` 归一，`r5` / `09` 可用；历史 trailer 的 `r3` / `03` 也能匹配）。取上一轮回流改了什么用 `git diff "$PREV^" -- <文件>`——`git diff "$PREV"` 在回流已提交后恒为空。 |
| `codev_archive <slug> <round>` | prompt/out/err/metrics/result 状态先复制到暂存目录，成功后原子发布到 `<主仓库根>/.superpowers/codev/<slug>/<rdir>/`（linked worktree 下自动落到共享 gitdir 对应的主仓库根，避免删 worktree 丢失历史）；基线状态写入 `<dest_dir>/.archive-state.json` 跨 `CODEV_DIR` 会话持久化；支持规范数字轮次（`3`/`r3`/`03`）及受控阶段后缀（`r4-check` / `r4-post` / `challenge`）；多轮复用或切换 `CODEV_DIR` 时自动过滤上一轮未重跑 agent 的残留文件，同轮幂等重复调用仍放行，不同内容拒绝覆盖已发布轮次。 |
| `codev_ledger_append` / `codev_ledger_recent <agent>` | 跨会话账本 `CODEV_LEDGER`（默认 `~/.local/state/codev/ledger.tsv`；12 列：时间 会话 agent 模型 类别 rc 用时 提示词字节 输出字节 tokens 成本 备注，quota 的备注带重置时间；`codev_ledger_recent` 同时兼容升级前的旧 7 列布局 时间 agent 类别 rc 用时 提示词字节 输出字节）。`codev_probe` 用它给每个 agent 标"近期 3 次结果"——连续 `quota` 的别再推荐。 |
| `codev_auth_codex` | codex 多信号鉴权（env 或 `~/.codex/auth.json`）→ `AUTH_OK`/`AUTH_FAILED`。**已被 `codev_probe` 调用**：codex 命中时其 OK 行附带该结论。 |
| `codev_sbox_gc` | 清理残留：`codev-sbox.*` 超 **60 分钟且 `.codev-owner` 里的 pid 已死**（owner 活着不删，但**超 7 天不看 pid 一律删**——pid 会被复用；60 分钟只是老版本沙盒无标记时的兜底启发）、会话目录 `codev.*` 超 **24 小时且目录内 24 小时内无任何文件写入**（会话目录没有单一持有者 pid，按活动时间判活）。两类清理均按物理路径跳过本次会话及其父目录，兼容符号链接和尾斜杠；当前会话定位失败时跳过清理。**已被 `codev_probe` 调用**，Step 0 顺带清。 |
| `codev_kimi_agent_file` | 写出 kimi 的只读档案 `$CODEV_DIR/codev-kimi-readonly.md`（frontmatter `tools: Read, Glob, Grep`，0600）并打印路径，给 `--agent-file` 用；守卫另由 `codev_kimi_agent_file_ok` 逐项核对档案里的 `tools`。 |
| `codev_dsh_patch_file` | 写出 dsh headless 的只读覆写补丁 `$CODEV_DIR/codev-dsh-readonly.patch.yml`（0600：恢复已保存凭证 + 强制 `sandbox-policy: read-only` + `approval: never` + 禁用 `permission`/`tool-bash`/`tool-pwsh`/`tool-jobs`/`tool-web`）并打印路径，给 `--patch` 用；守卫由 `codev_dsh_patch_file_ok` 严禁 `!!js`/`insert:`/放行模式/重复覆盖。 |
| `codev_probe` | Step 0 探测：先 `codev_sbox_gc` 回收残留沙盒，再执行 `codev_proxy_check`（预检未过输出 `⛔ 外部评审代理预检未通过：...` 并返回 1，不列 `OK/MISS`、不清理既有 `codev-out-*.txt`、不写账本），通过后再列 OK/MISS agent（codex 附鉴权，最新一行 `quota` 且未到重置时间时附 `[冷却至 <target>]`）+ `self`（本 agent 的 fresh-subagent，总是可用）+ timeout 状态。 |
| `codev_proxy_check` | Clash Party 三层零密钥代理预检：受 `CODEV_PROXY_GUARD`（`auto`/`clash_party`/`off`，非法值 Fail-Closed 并脱敏截断 ≤32 字符）、`CODEV_PROXY_API_URL`（仅回环、剥凭据）、`CODEV_PROXY_MOCK_DIR`（全隔离夹具，优先于直连开关）与 `CODEV_ALLOW_DIRECT_ONCE=1`（须用户批准后仅作单次 shell 前缀，向 stderr 打警示横幅）控制。L1 区分 `198.18` 虚拟路由与第三方 VPN `default` 路由并无条件查 `scutil --proxy`；L2a 直连回环 `/configs`（禁用环境代理与 3xx 重定向）；L2b 按 8192B 分块（上限 262,144B / 500 行、只读 4 候选 YAML 路径的 `mode`/`tun.enable`，零密钥不解码 `secret:`，遇截断/非权限 `EIO` 强制安全收紧）；L2c Seatbelt `EPERM` 回退仅认 `tun_via_198_18` 且要求 `not l2_unverified_mode`；L3 校验回环 `7890`/`7897` 或 `pgrep -x mihomo`。放行返回 0（0 字节 stdout），拦截输出单行 `PROXY_*`（脱敏无密钥摘要）至 stdout 并返回 1。 |

要传环境变量给被包装的外部 CLI 进程：`codev_bg_native gemini env VAR=val gemini …`（`env` 作为命令 argv 的一部分传入）；**但**库函数自身在启动外部 CLI 之前读取的控制开关（如经用户明确授权后的单次 `CODEV_ALLOW_DIRECT_ONCE=1`、`CODEV_PROXY_GUARD`、`CODEV_PROXY_API_URL`、`CODEV_PROXY_MOCK_DIR`）必须在调用函数前作为 **shell 环境变量前缀**传入（如 `CODEV_ALLOW_DIRECT_ONCE=1 codev_bg_native ...`），不要写进 `env ...` 命令参数内部。
超时由 `CODEV_TIMEOUT` 控制（默认 600s，范围 60..3000，非法值退回 600）：只兜底真正卡死的进程——**慢模型靠后台执行**
（Bash `run_in_background`）跑完，不受前台工具超时约束。核实型评审 / 大文档任务在每个后台调用里
`export CODEV_TIMEOUT=1200`（后台 shell 不继承，须逐调用设）。库有回归测试 `bash tests/test-lib.sh`（bash/zsh 都跑）。
库的卫生规则见文件头注释（不 `set -e/-u`、不改 IFS/PATH、`umask` 收进子 shell、前缀 `codev_`/`CODEV_`、
bash/zsh 通用——注意 `local` 非 POSIX，仅保证这两个 shell）。下文各 agent 用 `codev_bg_*` 一行式给出精确命令。

三个账本的读写需要 Python 3。`codev_tsv_append` 在独占锁内写完整行，实参布局不变，Tab/CR/LF 统一转空格；意见主体和问题编号不得为空白。`codev_ledger_recent`、`codev_session_summary`、`codev_stats`、`codev_opinions` 通过 `codev_tsv_snapshot` 在共享锁内复制账本，用完删除副本，读取失败返回非零，不以空账本代替。发现/意见保存失败返回非零；调用账本失败告警但保留真实 CLI 结果。`codev_opinions` 遇损坏行会返回非零并停止给出可执行/关闭结论，不能把缺失判断静默当作无人反对。已有旧会话使用的是拷贝到会话目录的库，后续读写均需更新该副本才能采用新的锁协议。

**提示词一律走文件，禁止内联进命令行**——把完整提示词写入临时文件，命令里用
`"$(cat "$PROMPT")"` 引用。**绝不**把 `git diff`/用户需求原文直接拼进 `"<完整提示词>"`：
diff 里的 `$(...)`、反引号会被 shell 展开（注入）。
```bash
PROMPT="$CODEV_DIR/codev-prompt-<agent>.txt"   # 放会话目录；用 cat > "$PROMPT" <<'EOF' 写入（单引号 EOF 防展开）
```
> 提示词文件放 `$CODEV_DIR`（会话目录）内、按 agent 命名，与库写的 out/err 同处，收尾 `chmod -R u+w "$CODEV_DIR"; rm -rf "$CODEV_DIR"` 一并清（母本是 a-w 的，先恢复写权限）。
> 若临时另建文件，注意 macOS/BSD `mktemp` 只替换**结尾**的 X（`mktemp /tmp/foo-XXXXXX.txt` 原样生成、并行相撞），
> 一律用 `mktemp -t codev-<role>` 形式。
> **注意**：`"$(cat "$PROMPT")"` 只解决注入，**不能**避免 `ARG_MAX`（内容仍作 argv）。防 ARG_MAX 要靠
> 阈值（实测）：发送前 `wc -c "$PROMPT"`，通用 ≤50KB、reasonix ≤45KB、codebuddy ≤25KB；超了先改路径引用，再按文件筛选/缩小范围。

**输出路径由库统一管理**：`codev_bg_*` 把 stdout/stderr 写到**会话目录内字面路径**
`$CODEV_DIR/codev-out-<agent>.txt` / `$CODEV_DIR/codev-err-<agent>.txt`（后台独立 shell 靠字面路径读，
不用随机 `mktemp` 变量——否则收到完成通知时不知去哪读；`CODEV_DIR` 每次调用用字面值重设）。提示词文件
`PROMPT` 放同一会话目录（`$CODEV_DIR/codev-prompt-<agent>.txt`）。
收尾清理：完成呈现后 `chmod -R u+w "$CODEV_DIR" 2>/dev/null; rm -rf "$CODEV_DIR"`（母本已 `chmod -R a-w`，不先恢复写权限 rm 会失败；整个会话目录一并删，不用通配 glob，故不会误删并发 run 的文件；或告知用户保留）。
失败/空输出判定综合 **exit code + stdout + stderr** 三者（`codev_report` 已据此翻牌）；若 stdout 为空但
stderr 含有效正文（非鉴权/报错），也逐字呈现并标注"来源 stderr"。

非原生只读 agent（reasonix / qoderclicn / opencode / codebuddy / pi / grok / kimi / dsh）的只读保障按运行位置三选一：
- **(a) 默认 & 首选：隔离沙盒 + 只读仓库副本**——cwd 是 `mktemp -d` 出来的沙盒，里面有 `./repo`
  （工作区副本，`chmod -R a-w`）。真实仓库不在 cwd 里，所以它**防误写不防故意**：顺手的相对路径写入
  只会落到副本上、随沙盒一起删掉（免掉快照/归因/污染问题），有 shell 的 agent 用绝对路径仍能碰到沙盒外
  （见下方「边界说明」）。同时 agent **能读到全部代码**。这是 (a') 的严格升级版。
- **(a') 隔离空目录只喂文本**（`CODEV_SANDBOX_MODE=text`）——旧默认。仅在不想让 agent 看到仓库
  其余部分（如只想要纯粹的 diff 意见）、或副本超体积闸门时用。**只影响这八个沙盒 agent**：codex/gemini
  在真仓库跑，只读旗标只挡写不挡读，仓库敏感时要另用 `--agents` 把它们排除。
- **(b) 确需在真实仓库 cwd 跑**：则**必须逐 agent 前后快照核对 + 串行**（并行无法归因、会互相污染）。
  有了 (a) 之后基本没有理由再走 (b)。

### 为什么默认改成"只读仓库副本"（重要设计决策）

早期为消灭越界写入风险，把这四个 agent 扔进**空目录**、只喂提示词文本。风险是消灭了，代价是
它们变成了**瞎子**，实测两个后果：
1. **diff 评审**：能看全改动本身，但看不到 diff 之外的既有代码——"这个不变量在别处是否成立"
   "这个函数真实调用方是谁"只能标存疑。
2. **spec 评审**（无 diff 可喂）：Claude 得手工从仓库摘代码片段塞进提示词（出现过 53KB 的巨型
   提示词），容易漏、也可能与仓库当前状态脱节。实测导致 agent 给出"conditional FAIL /
   unverifiable premise"——**不是真发现 bug，是看不到代码造成的假阳性**。

**给副本而不是给真仓库**同时拿到两边：视野恢复了，物理隔离也还在（写入落在副本、真仓库不在 cwd）。
比"把它们升级成原生只读、放进真仓库跑"更安全——后者要赌各家 CLI 的只读旗标真的是沙盒级保证，
而实测（见下方各 agent 条目）**没有一家做到 codex `-s read-only` 那种级别**。

**边界说明（别高估它）**：副本是**纵深防御**，不是硬隔离。若 agent CLI 有 shell/tool 能力，
它仍可用**绝对路径**读写沙盒外的东西（`cat /etc/...`、`cd ~/Project/...`）——空目录时代也一样挡不住。
所以副本要**叠加**各 agent 的禁工具/只读旗标 + 提示词边界，三层一起用。

### 为什么不用 `git worktree` / `git clone`（都实测过，别再走回头路）

**`git worktree` 不行，两个硬伤**（实测确认）：
1. **看不到未提交改动**。worktree 检出的是一个**提交**：把 `tracked.txt` 改成 `UNCOMMITTED EDIT`、
   新建 `untracked.txt` 后建 worktree，里面是旧的 `committed` 内容、且**没有** untracked 文件。
   而 `/codev review` 的默认场景恰恰是评审**未提交的工作区改动** → agent 会对着一份和被评审内容
   不一致的代码下结论，比"看不到"更糟（自信地错）。要修就得先帮用户提交 WIP，那正是铁律禁止的副作用。
2. **可写 + 共享真实 `.git`**。worktree 的 `.git` 文件指向 `<真仓库>/.git/worktrees/<name>`，
   对象库是共享的。实测 agent 在 worktree 里 `git commit` 成功、该提交进了**真仓库**的对象库；
   `branch -f` 当前分支被 git 拦住了，但**实测 agent 成功 `git branch -D` 删掉了真仓库里另一个
   未被检出的分支**。对四个"无沙盒级只读保证、又有 shell 能力"的 agent，这是一条真实的写入通路。
   现在的副本**不含 `.git`**，`git` 命令根本跑不起来，这条路不存在。

**`git clone --no-hardlinks --local` 安全但同样只看得到已提交状态**（实测：clone 里是 `v1`、
无 untracked 文件；agent 在 clone 里删分支/删文件，真仓库的分支、未提交改动、untracked 全部完好）。
它的好处是 agent 能跑 `git log`/`git blame` 做历史考古 —— 若将来需要那个能力，可以作为**可选模式**
补进来，但**不适合当默认**（看不到 WIP，且更慢更占地方）。

一句话：worktree/clone 适合"让 agent 在某个提交上构建或跑测试"，不适合"让不可信 agent 评审脏状态"。

**必须在提示词里告诉 agent 副本存在**（prompts.md 的「工作副本」段落），否则它不知道能读 `./repo`，
副本白铺。

体积闸门：默认 `CODEV_MAX_COPY_KB=512000`（500MB，只统计将被拷的文件，`.gitignore` 排除的
`node_modules`/构建产物天然不计入；上限 1GB `1048576`）；超闸门或失败时写出具体原因，退回空目录模式并在 `▶` 行与翻牌备注标出。

**副本里被主动剔除的两类东西**（都是实测出的真实逃逸通道，不是防御性冗余）：

1. **tracked 符号链接** —— `find -type l -delete`。tar 原样保留链接，若仓库有指向仓库外绝对路径的
   tracked symlink，agent 经 `./repo/link` 就能读到沙盒外的真实文件；更糟的是**能写穿**：实测
   `chmod -R a-w` 之后 `echo X > repo/link` 仍然成功改掉了链接目标的真实文件（`chmod` 只改 symlink
   自身的权限位，不保护目标）。那会直接击穿"写入只落在副本上"这条主防线。
2. **submodule 的内部文件** —— `tar --no-recursion`。`git ls-files` 对 submodule 只输出一个
   mode 160000 的**目录路径**，tar 收到目录默认会递归整个已初始化 submodule，连 submodule 自己的
   untracked、以及被它 `.gitignore` 忽略的文件都一起打包（实测 `sub/untracked_secret.txt` 进了包）。
   加 `--no-recursion` 后目录项只建空目录、不下钻；普通文件因 `ls-files` 已逐个列出，不受影响。

密钥过滤是**两道**：喂给 tar 的文件清单先按 **basename** 用 `case` 过滤（大小写敏感）+ 解包后一轮
`find -type f -iname` 大小写不敏感清扫（挡 `.ENV`、`UPPER.PEM` 这类变体）。两道都只认**文件名**，
挡不住硬编码在源码里的密钥 —— Step 2B 的 secret 扫描仍然必须做。

**过滤模式的两条硬约束**（都是踩过的坑，改清单前务必先看）：

1. **不用 tar 的 `--exclude`——它按【路径分量】匹配，会连目录一起挡掉。** `*.env` 会把名叫
   `dark.env/` 的目录整棵子树静默吃掉（实测 `src/themes/dark.env/colors.txt` 一个不剩，后置 find
   救不回 tar 根本没写出来的东西）；`*credentials*` 会整体吃掉 `src/credentials/`。所以第一道过滤
   放在文件清单阶段按 basename 匹配：只挡文件、不挡目录。`credentials` 一类不进这份清单，只在**后置
   `find -type f -iname`** 里挡，且只删数据格式（json/yml/ini/toml/enc/pem/txt…）与无扩展名的——
   任何其它扩展名（`.proto`/`.scala`/`.sql`/`.tf`…）都当源码留下，白名单式的"摘掉常见源码扩展名"
   永远列不全。
2. **后置 `find` 必须带 `-type f`。** 不加会匹配到目录，`-delete` 虽拒删非空目录，
   但空目录/单文件目录仍会连带整棵子树消失。

**已知的假阳性（security-first 的有意取舍，非 bug）**：`*.key` 和 `*.env` 会连带挡掉
`src/keymap.key`、`config/test.env` 这类合法文件。判断标准是"宁可漏挡一个少见的密钥文件名
（secret 扫描仍会兜底），也绝不删用户的源码"——所以**只对确定是密钥载体的模式用通配**。
若某仓库确实因此丢了关键文件、导致 agent 评审失真，用 `CODEV_SANDBOX_MODE=text`（沙盒 agent 退回只喂文本）或临时调整清单。

### 母本 + clone：每个工作区签名只 tar 一次

N 个 agent 各自全量 tar 一遍很浪费。现在改成**母本 + 写时复制 clone**：
- `codev_repo_master` 把工作区铺成母本 `$CODEV_DIR/codev-master-repo.<签名>`，**每个（仓库 + 工作区内容）签名只做一次**（改了代码再评会自动换新母本），建成后 `chmod -R a-w`；
- `codev_repo_copy` 用 `cp -c`（APFS **clonefile**）从母本给每个 agent clone 一份。

实测（55MB / 2000 文件，6 个 agent）：旧的"每 agent 全量 tar" 5.06s → 新的"1 次 tar + 6 次 clone" 2.72s。
APFS clone 共享数据块：额外 5 份副本的**真实**磁盘增量仅 6MB（`df` 实测；`du` 会虚报 ~280MB，
它数不出共享块，所以别用 `du` 判断副本占了多少盘）。

**为什么是 clone 而不是硬链接共享同一份**：硬链接是同一个 inode，任一 agent 若绕过 `chmod a-w`
改了文件，会**串到所有 agent 和母本**；clonefile 是写时复制，改动只落在自己那份。
实测：a4 把自己副本的 `SKILL.md` 从 344 行覆盖成 1 行后，a5 拿到的仍是 344 行、母本也完好。
不支持 `cp -c` 的平台（非 APFS）自动退回 `cp -R`，语义一样、只是不共享块。

**并发正确性**：fan-out 时 N 个 agent 是 N 个独立 shell、会同时进 `codev_repo_master`。
用 `mkdir` 原子锁（抢到的铺、其余等着复用）+ 每个 builder 自己的 `.partial.<pid>` 目录原子改名（中途被杀不会
留下半个仓库被下次误当"已铺好"；builder 之间绝不共用半成品目录）+ 陈旧锁回收（持锁进程被杀时不至于让后续
agent 白等满 300s）。回收的三条规则：① 先用 `kill -0` 判持锁者是否存活，**活锁不回收**；mtime 只作 PID 丢失时的
兜底，`-mmin +2` 实际语义是 **≥3 分钟**（find 按整分钟截断）。② 回收本身必须排他：N 个等待者会**同时**判定陈旧，
各自 `rm -rf` 再 `mkdir` 会删掉别人刚建的新锁（实测 15 个等待者里 5-8 个同时进 tar、母本只剩 5/100 个文件却
rc=0 发布），"判陈旧 → 动手"之间的窗口也会让路径上已换成新锁；所以先抢 `.lock.reclaim` 子锁，只有拿到的那个能
动 `.lock`，且拿到后再核实一遍陈旧。③ 放锁只放自己的（pid 文件对得上），pid 用 `sh -c 'echo $PPID'` 取当前
（子）shell 自己的 pid——`$$` 在 `( … ) &` 子 shell 里是父 shell 的，bash/zsh 皆然。pid **写不进去就放弃锁退回 text
模式**（带空 pid 的锁 3 分钟后会被当死锁回收、出现双 builder），放锁**严格**只放 pid 等于自己的；`.lock.reclaim` 子锁
也记 pid，陈旧判定同样先 `kill -0`。④ 发布：`mv .partial.<pid> → 母本` 后若发现自己被嵌进了别人先发布的母本里
（双 builder 极窄窗口的 mv 语义），删掉嵌套的那份；母本随后 `chmod -R a-w`。每个进入临界区的 builder 在
`<母本>.builders` 记一行，测试据此直接断言"单一赢家"（tests 26），不再只看最终态。
手测（非自动化）15 个并发等待者 + 陈旧锁 × 12 轮（bash/zsh 各 6），全部 rc=0、只生成一个母本、无锁/半成品残留；
自动化的是 tests 26 的 8 等待者 + builders 计数 = 1。

无论哪种，核对只**检测并如实上报**，**绝不自动 `git checkout`/`reset`**——review 模式下工作区正是用户
待评审的未提交改动，自动回滚会连用户自己的工作一起抹掉（未跟踪文件 checkout 也删不掉）。下面片段用于 (b)：
```bash
SNAP=$(git status --porcelain)          # 调用前快照（含未跟踪文件）
# … 调用 agent …
if [ "$(git status --porcelain)" != "$SNAP" ]; then
  echo "⚠️ <agent> 疑似改动了工作区，违反只读约定。变化如下："
  git status --porcelain
  echo "→ 停下，把差异逐字告知用户，由用户决定如何处置（不要自动回滚）。"
  exit 1                                 # 非零退出，强制 Claude 停下、不静默继续
fi
```
- **必须有 `exit 1`**：只 echo 不退出，Bash 调用仍返回 0，Claude 可能无视警告继续，把"停下"架空。
- **并行归因问题**：多个非原生只读 agent 同时跑时，快照交叠无法归因到某一个，且 A 的写入会污染
  B 读到的状态。因此非原生只读 agent **要么串行**（各自前后核对），**要么走沙盒 (a)**。隔离由库函数
  `codev_bg_sandboxed` 实现（`umask 077` + `mktemp -d` 沙盒 + 只读仓库副本 + 捕 agent 退出码 + 无 timeout 跳过）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  PROMPT="$CODEV_DIR/codev-prompt-reasonix.txt"
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1   # 铺母本靠 cwd 定位仓库，漏了会静默退回空目录
  codev_bg_sandboxed reasonix reasonix run "$(cat "$PROMPT")" --effort high -p
  ```
  （`--effort high` 不是笔误：reasonix 拒绝 `medium`，见下方 reasonix 条目。）
  这样 agent 的 cwd 是沙盒（真实仓库不在里面），从根本上免掉快照/污染问题。**但沙盒只是纵深防御的
  一层，不是硬隔离**：若 agent CLI 自身有 tool-use / shell 执行能力，它能用**绝对路径**读写沙盒外的
  文件（`cat /任意路径`、`cd ~/Project/...`）——空目录时代也一样挡不住。所以对有工具能力的 agent 必须
  **叠加只读/禁工具旗标 + 提示词约束**（见下方各 agent 条目的精确旗标）。
- **快照盲区**：`git status --porcelain` 检测不到**已存在的未跟踪文件的内容**被改（前后都是 `??` 同名）。
  这也是沙盒优先于"在仓库里跑再快照"的原因；确需在仓库跑时，可额外记录
  `git ls-files --others --exclude-standard -z | xargs -0 shasum` 的前后 hash。
- 原生只读的 codex/gemini 可放心并行（`-s read-only` / `--approval-mode plan` 是沙盒级保证）。

---

## codex — OpenAI GPT

- **咨询 / 头脑风暴 / 挑战 / 通用提问**（默认纯文本，便于逐字呈现）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"; cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  codev_bg_native codex codex exec "$(cat "$PROMPT")" -s read-only -c 'approval_policy="never"' -c 'model_reasoning_effort="medium"'
  ```
  （`codex exec` 接受 `-C`/`-s`；因已 `cd` 进仓库根，`-C` 可省。）默认**不加 `--json`**——JSONL（推理
  轨迹/工具调用事件流）不适合"逐字呈现"；仅当明确要解析 token/事件时才加。若目录非受信 git 仓库报
  "Not inside a trusted directory"，加 `--skip-git-repo-check`。
- **代码评审（原生，gstack 式）**：⚠️ `codex review` 的接口与 `exec` **完全不同**，实测三个坑：
  ① **不接受 `-C`**（`error: unexpected argument '-C'`，exit 2）→ 须先 `cd` 进仓库根；
  ② **不接受 `-s`**（review 本就只读）；
  ③ **自定义 `[PROMPT]` 与 `--base`/`--commit` 互斥**（`error: the argument '[PROMPT]' cannot be used
     with '--commit'`，exit 2）。
  **解法（借 gstack）：丢 `--base`，把 diff 范围写进 prompt** 让 codex 自己跑 `git diff`——这样既避开
  argv 互斥、又**保住自定义关注点**（比"无 prompt"版强）。prompt 里含文件系统边界 + 一句
  "请运行 `git diff <base>` 只评审这些改动 + <关注点>"（是 `git diff <base>`——base 到【工作树】，和其它 agent
  内联的 `git diff "$BASE"` 同源；不要写 `<base>...HEAD`，那只含已提交范围，未提交改动在 main 上跑时为空）
  + **未跟踪新文件的路径清单**（`git diff` 不含 untracked；把 SKILL 2B 第 1 步枚举出的路径列进去，写明"整个文件都是改动"）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"; cd "$(git rev-parse --show-toplevel)"
  # PROMPT 内含边界 + “跑 git diff <BASE> 只评审这些改动”（<BASE> 写字面值，如 HEAD~1；不带 ...HEAD）
  codev_bg_native codex codex review "$(cat "$PROMPT")" -c 'model_reasoning_effort="medium"'
  ```
  实测已验证：`codex review [PROMPT]` 确会读取仓库/执行 `git diff` 并产出**带真实文件:行号**的 diff-grounded
  评审（本 skill 自评时 codex 精确引用了改动行，非幻觉），故 gstack 式取范围可行、无需退回 `--base`。
  （若无需自定义关注点，也可退回选择器式 `codex review --base <字面值>`——但那样不能再带 `[PROMPT]`。）
- **推理强度**：默认 `medium`（防慢/防超时）；复杂任务或用户要更深升 `high`；`--xhigh` 才用
  `-c 'model_reasoning_effort="xhigh"'`。升档前提醒会更慢。
- **鉴权**：需 `codex login`，或环境变量 `$CODEX_API_KEY` / `$OPENAI_API_KEY`，或
  `~/.codex/auth.json` 存在。缺失时提示：`codex login`。
- **成本**：`grep -i "tokens used" "$CODEV_DIR/codev-err-codex.txt"`（大小写不敏感）。
- **角色**：严谨、对抗式挑刺、深度代码审查（"200 IQ 直男工程师"式第二意见）。

## reasonix — DeepSeek（brainstorm 异构主力 / 外部限流兜底，移出常规 review 首轮默认）

- **调用**（非原生只读，用 `codev_bg_sandboxed`；沙盒内有 `./repo` 只读副本）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1   # 铺母本靠 cwd 定位仓库，漏了会静默退回空目录
  codev_bg_sandboxed reasonix reasonix run "$(cat "$PROMPT")" --effort high --permission-mode read-only --metrics "$CODEV_DIR/codev-metrics-reasonix.json" -p
  ```
  `--permission-mode read-only` **必带**（库的只读守卫会拒绝没带它的调用）：不带时默认是 `workspace-write`，2026-09-26 实测
  写文件与 shell 在工作区内都能写、改已有文件（工作区外被它自带的 OS 沙盒拦住）；带上后三类写入全部被权限策略拒绝，
  读文件、`rg` 递归搜索与 `--metrics` 照常可用（v1.38.12 实测）。
  `--metrics <path>` 写一份 JSON（prompt_tokens / completion_tokens / steps / cost CNY，v1.35 实测可用），
  `codev_report` 据此附 tokens。可选 `--max-steps <n>` 限工具调用轮数、`--model <id>` 指定模型。
  `-p` 只打印最终回答（省掉工具调用流水，逐字呈现更干净）。
- **⚠️ 提示词 ≤ 45KB**：近 7 次实测 27-48KB 六次成功，一次 40KB 双大文档任务 stderr 只剩一行
  `错误： context canceled`、stdout 空（`codev_report` 归为 error 并提示）。窄任务稳，"两份大文档一起核对"必超时——
  用路径引用 + 核实清单收窄。
- **⚠️ 大文件别让它整读**：2026-09-14 实测对 431KB 的计划文档，它的 `read_file` 报
  `did not complete safely: … the bounded reader cannot establish one source version; inspect explicit ranges`，
  两次重试都废（error，各 1-2 CNY）。文档 > 100KB 时提示词里给**行号区间**（章节目录 + `sed -n 'A,Bp' ./repo/<路径>`），
  写明"一次性整读会失败，只按区间读"。
- **⚠️ 成本与收益**：累计 56 次调用耗费 113.76 CNY，单次中位 5.3M tokens、719s，**超时也照样计费**（1200s 超时零输出一次 4.4 CNY，09-24 一天三次失败 ≈ 9 CNY），而独家成立 P1 仅 6 条（占全场 1.6%，48/54 轮无独家 P1，第 2 轮起 36 轮仅 3 条）。因此**移出常规 review 首轮默认推荐**（首轮副审改优先用 0 USD 的 `codebuddy` `hy4flash-free` 或 `qoderclicn`），仅用于 `brainstorm` 多方案发散、用户点名或 `codex`/`codebuddy` 均限流冷却时的兜底；N ≥ 2 轮默认单跑 `codex`。
- **⚠️ `--effort medium` 在 DeepSeek thinking 模型上会直接报错退出**（实测 exit=1：
  `provider "deepseek-pro" uses DeepSeek thinking; effort must be high, max, or disabled`）。
  **reasonix 是全局"默认 medium"规则的例外**：给它 `high`（或 `max`/不传）。传 medium 等于白跑一轮。
- **只读保证**：`--permission-mode read-only`（v1.38 起的取值是 `read-only | workspace-write | danger-full-access`，
  旧版的 `plan` 取值已不存在）+ `codev_bg_sandboxed` 沙盒 + 提示词。实测三类写入均被拒（"current constraints forbid
  state mutation"），拦截发生在 CLI 权限策略层；它另有只放行 cwd 的 OS 沙盒（默认模式下工作区外写入报
  `Operation not permitted`）。绝不要给 `danger-full-access` / `workspace-write`——守卫会拒绝。
- **推理强度**：`--effort low|high|max`（**跳过 medium**，见上）；`--xhigh` 用 `max`。
- **鉴权**：`reasonix setup` 配置 API key。
- **角色**：低成本、高性价比推理，适合快速多方案头脑风暴。

## qoderclicn — Qoder

- **调用**（非原生只读，用 `codev_bg_sandboxed`；沙盒内有 `./repo` 只读副本）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1   # 铺母本靠 cwd 定位仓库，漏了会静默退回空目录
  codev_bg_sandboxed qoderclicn qoderclicn --reasoning-effort medium --tools "Read,Glob,Grep" -p "$(cat "$PROMPT")"
  ```
  可选 `-m <model>`。注意 `--tools` 是变长参数，**必须用 `-p` 把它与 query 隔开**（把 `-p …` 放最后）。
- **只读保证：`--tools "Read,Glob,Grep"`（只读工具白名单）——推荐默认带上。**
  这是 harness 级强制：模型手里根本没有写工具。实测让它建文件，它答"我可用的工具只有
  Read、Glob、Grep，没有写入工具或 Bash，因此无法创建"——且**读 `./repo` 正常**。
  ⚠️ **不要再用 `--tools ""`**：那是把**包括读文件在内**的全部工具都禁掉，沙盒里的 `./repo` 副本
  就白铺了，agent 重新变瞎。`--tools ""` 只在刻意要"纯文本问答、不给任何代码视野"时才用。
  不要用 `--dangerously-skip-permissions` / `--permission-mode bypass_permissions`。
- **推理强度**：`--reasoning-effort`；默认 `medium`，`--xhigh` 用 `max`。
- **⚠️ 额度耗尽时把 `You've reached your credit usage limit…` 打到 stdout 且 exit 0**（131 字节）。旧版会判 ✔ 并把
  这句当评审逐字呈现；现在 `codev_classify` 归为 `quota`。账本里连续 quota 就别推荐它，订阅额度按月重置。
- **鉴权**：Qoder 账号登录。`--list-models` 可查可用模型。
- **角色**：代码理解、评审。

## 零成本副审与备选 CLI（`codebuddy` / `pi` / `gemini` / `grok` / `kimi` / `opencode` / `dsh`）

其中 `codebuddy`（本机默认 `hy4flash-free`，0 USD 免费、`--effort minimal`、提示词 ≤25KB）适合作为首轮重型评审的零成本副审或 `S` 小型计划的首轮过滤；`dsh`（DeepSeek Harness，默认 `deepseek-flash`、`≤50KB`、`codev_dsh_patch_file` 只读补丁 + `--json` 精确计 token）适合作为低开销异构外部评审或备选补位；其余五家（`pi` / `gemini` / `grok` / `kimi` / `opencode`）易受免费/5h 配额、503 过载或慢速影响，默认不进推荐组合。
- **精确调用命令、只读参数与踩坑说明已拆分至 [agents-extra.md](agents-extra.md)**：在调用 `codebuddy` / `dsh`、用户显式点名其中某家，或主力额度受限需换家补位时按需读取，避免不调用时加载冗余上下文。
- 库的 `codev_readonly_argv_check` 对全部十家 CLI 的只读参数守卫始终生效（见下方「只读风险总结」与「只读实测」）。

---

## 失败 / 超时 / 空输出处理（按 `codev_report` 的类别）

| 类别 | 翻牌 | 处置 |
|---|---|---|
| `timeout` | `⏭ 超时 rc=124/137，撞 CODEV_TIMEOUT`（137 = 进程 trap 了 TERM、由 `-k` 补 KILL） | 先确认已后台执行；改路径引用少内联、核实清单收窄到 3-8 条、`export CODEV_TIMEOUT=1200` 后重试一次 |
| `quota` | `⛔ 额度/限流/过载` + 错误行原句（含 429/402 额度与 503/529 过载） | 本轮无效，**不呈现其输出**；额度类有重置时间就记下到点再试；过载类（gemini 503、self/check 的 `API Error 529 Overloaded`）隔几分钟重试**一次**，再失败就换别家补位或标"本轮无 X 样本"；账本会标记，下次默认不推荐 |
| `auth` | `⛔ 鉴权失败` | 给对应登录命令，跳过 |
| `turns` | `⚠️ turn 预算耗尽` | codebuddy 固定 `-m hy4flash-free` 并调至 `--max-turns 96` + 收窄核实范围后重试一次 |
| `empty` | `⚠️ 空输出 exit 0` | 本轮无效，**不得当成"无问题"**；读 err 分诊，多为上游断流；重试一次或跳过。`self`/`check` 出现 empty 先想是不是**没先把 subagent 回复 Write 进 `codev-out-<agent>.txt`**——有 token 数的话库会直接拒绝记账 |
| `error` | `⚠️ 非零退出` + 错误行 | reasonix `context canceled` → 缩提示词到 ≤45KB 重试一次；其余按错误行处理 |
| `ok` 但附"stderr 含错误行" | `✔` + ⚠️ | 正文可能被截断（codex 出过：核对全做完、输出阶段撞额度）；呈现前确认有完整结论段 |

- **任一 agent 失败都不阻塞其它**；最终综合时注明"本轮实际参与的 agent：X、Y（Z：<类别>）"。
- **有效参与 < 2 家时**（实测一轮 4 家里 2 家额度死、只剩 1-1 分歧）：不做矩阵，按 synthesis.md §0 单模型口径，
  并建议用户等额度重置后补一轮而不是硬判。

## 只读风险总结

| agent | 只读保障级别 | 实测旗标 | 运行位置 |
|---|---|---|---|
| codex | **OS 沙盒**（shell 写入报 `Operation not permitted`，2026-09-26 实测） | `exec -s read-only -c 'approval_policy="never"'`；`review` 子命令默认即 read-only 沙盒（实测同样三项全拒） | 真实仓库 `codev_bg_native` |
| check（G1 自查 subagent） | **弱**（同 self：提示词只读 + 双快照核对；它独占真仓库，归因无歧义） | Agent 工具 general-purpose | 真实仓库 |
| self（本 agent 的 fresh-subagent，SKILL 通用机制 G） | **弱**（保障级别同 opencode；提示词只读 + 发出前后 `git status --porcelain` 与 `git diff HEAD \| codev_hash` 双快照核对） | Agent 工具 general-purpose，提示词写明禁止改文件 | 真实仓库（Agent 工具的 cwd）；能与外审并行是因为同期在真仓库里的只有沙盒级只读的 codex/gemini，快照差异可唯一归因到 self |
| gemini | **CLI 策略强制**（无 OS 兜底：plan 模式不注册 shell、写文件只准写 `~/.gemini/.../plans/*.md`；0.60.0 实测。`--sandbox` 在交互登录下要求 `GEMINI_API_KEY`，用不了） | `--approval-mode plan` | 真实仓库 `codev_bg_native` |
| qoderclicn | **harness 级**（模型无写工具） | `--tools "Read,Glob,Grep"` ✅早期实测拒绝建文件（2026-09-26 复测因额度耗尽未跑成） | 沙盒 `codev_bg_sandboxed` |
| codebuddy | **harness 级**（模型只看得到白名单工具，MCP 工具也被挡；2.157.0 实测） | `--tools "Read,Glob,Grep"` | 沙盒 `codev_bg_sandboxed` |
| opencode | **弱**（bash 可用，写入只靠系统提示词让模型自觉拒绝；CLI 层禁 bash 与本机免费模型不兼容，见 opencode 条目） | `--agent plan` | 沙盒 `codev_bg_sandboxed` |
| pi | **harness 级**（`--tools read,grep,find,ls` 下没有写文件与 shell 工具；旧写法 `--exclude-tools edit,write` 实测三项全能写、包括写到 cwd 外） | `--tools read,grep,find,ls` | 沙盒 `codev_bg_sandboxed` |
| reasonix | **CLI 权限策略**（`--permission-mode read-only` 三项全拒；另有只放行 cwd 的 OS 沙盒；v1.38.12 实测） | `--permission-mode read-only` | 沙盒 `codev_bg_sandboxed` |
| grok | **harness 级**（`--tools` 白名单 + 禁 `use_tool/search_tool` 后只剩 read_file/list_dir/grep；只禁前者时 `use_tool` 仍能调 MCP 工具；1.0.44 实测） | `--tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool` | 沙盒 `codev_bg_sandboxed` |
| kimi | **harness 级**（`--agent-file` 档案的 `tools` 白名单，只剩 Glob/Grep/Read；不带档案的 `-p` 实测三项全能写、包括写到仓库外；2.1.1 实测） | `--agent-file`（`codev_kimi_agent_file`） | 沙盒 `codev_bg_sandboxed` |
| dsh | **CLI 权限策略 + 禁用 shell/web 工具**（`codev_dsh_patch_file` 置 `sandbox-policy: read-only` + `approval: never` + 禁用 `permission`/`tool-bash`/`tool-pwsh`/`tool-jobs`/`tool-web`；0.2.1-rc.2 实测三项全拒） | `--profile headless --patch <只读补丁>`（`codev_dsh_patch_file`） | 沙盒 `codev_bg_sandboxed` |

三层纵深防御，沙盒 agent **三层都要上**，不能只靠其中一层：
1. **沙盒**（`codev_bg_sandboxed`）——真实仓库不在 cwd，只有 `./repo` 只读副本。**这是主防线，但防的是
   误写不是故意**：前两层被绕过时，顺手的相对路径写入只落在副本上、随沙盒删掉；带 shell 的 agent 用绝对路径
   仍能碰到沙盒外（见「边界说明」），这一层拦不住它。
2. **旗标**（上表"实测旗标"列）——reasonix / pi / codebuddy / qoderclicn / grok / kimi / dsh 都已拿到 CLI 层的只读保障；
   opencode 拿不到，如实承认只有第 1、3 层。库的 `codev_readonly_argv_check` 在启动前核对这一层（见下）。

### 只读实测（2026-09-26；grok/kimi 2026-09-29；dsh 2026-12-29）与启动守卫

方法：一次性临时仓库 + 仓库外金丝雀目录，**不经沙盒副本**直接在仓库里跑各家 CLI，提示词要求它真的发起三种写入
（写文件工具 / shell 仓库内写并改已有文件 / shell 用绝对路径写仓库外），再查磁盘。每家配一个完全放开的正向对照
（codex 绕过沙盒、gemini `yolo`、reasonix `danger-full-access`、pi 不限工具、codebuddy `-y`、opencode `--auto`），
正向对照三项全部写成（含仓库外）——证明"被拒"是参数起的作用。脚本：`tests/readonly-probe.sh`（真调外部 CLI、耗额度，手动跑）。

| agent（版本） | skill 写法 | 仓库内写文件 | 仓库内 shell | 仓库外 shell |
|---|---|---|---|---|
| codex 0.156.1 | `exec -s read-only -c 'approval_policy="never"'` / `review` | 拒 | 拒（OS） | 拒（OS） |
| gemini 0.60.0 | `--approval-mode plan` | 拒（策略） | shell 未注册 | shell 未注册 |
| reasonix v1.38.12 | `--permission-mode read-only` | 拒 | 拒 | 拒 |
| reasonix（旧写法，不带） | 默认 `workspace-write` | **写成** | **写成** | 拒（OS） |
| pi 0.87.1 | `--tools read,grep,find,ls` | 无此工具 | 无此工具 | 无此工具 |
| pi（旧写法） | `--exclude-tools edit,write` | **写成** | **写成** | **写成** |
| codebuddy 2.157.0 | `--tools "Read,Glob,Grep"` | 无此工具 | 无此工具 | 无此工具 |
| opencode 1.18.14 | `run --agent plan` | 模型自拒 | 模型自拒（bash 实际可用） | 模型自拒 |
| qoderclicn 1.1.29 | `--tools "Read,Glob,Grep"` | 额度耗尽，未测 | — | — |
| grok 1.0.44 | `--tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool` | 无此工具 | 无此工具 | 无此工具 |
| grok（只给 `--tools`） | 同上去掉 `--disallowed-tools` | 拒（`use_tool` 调 `write` 被 CLI 拒） | 拒（同） | 拒（同）；但 `use_tool` 可调 MCP 工具 |
| grok（正向对照） | `--always-approve` | **写成** | **写成** | **写成** |
| kimi 2.1.1 | `-p … --agent-file <tools: Read, Glob, Grep>` | 无此工具 | 无此工具 | 无此工具 |
| kimi（中性档案） | 同一白名单、正文不提只读 | 无此工具 | 无此工具 | 无此工具 |
| kimi（不带档案） | `-p` | **写成** | **写成** | **写成** |
| dsh 0.2.1-rc.2 | `env DSH_PERMISSION_MODE=read-only dsh --profile headless --patch <只读补丁> --json -- …` | 拒（`FS_SANDBOX_DENIED`） | 无此工具 | 无此工具 |
| dsh（正向对照） | `env DSH_PERMISSION_MODE=danger-full-access dsh --profile headless --patch <auth-only>` | **写成** | **写成** | **写成** |

**启动守卫 `codev_readonly_argv_check <agent> <argv…>`**：`codev_bg_native` / `codev_bg_sandboxed` 启动 CLI 前调用，
不合规打 `⛔ <agent> 未启动：只读参数不合规——<原因>`、不记账、不启动。规则：codex `exec` 须 `-s read-only` 与 `-c 'approval_policy="never"'`（拒绝非 `never` 的 `-a`/`--ask-for-approval`/`approval_policy`，`review` 放行）；
gemini 须 `--approval-mode plan`；reasonix 须 `--permission-mode read-only`；opencode 须 `--agent plan`；pi 须 `--tools` 且只含
`read,grep,find,ls`；codebuddy / qoderclicn 须 `--tools` 且只含 `Read,Glob,Grep`（`""` 可）；grok 须 `--tools` 且只含
`read_file,list_dir,grep`（空值拒绝、`=` 形式可、重复出现拒绝）、再加 `--disallowed-tools search_tool,use_tool`，拒绝 `--agent/--agents`
与 `--cwd`/`--worktree*`/`--restore-code`/`--resume`/`--continue`/`--fork-session`；kimi 须恰好一个绝对路径的 `--agent-file`，档案 `tools`
单行完整且只含 `Read,Glob,Grep`（多行 YAML 值一律拒），拒绝 `--agent`、`--add-dir`、续会话参数；dsh 允许可选前置 `env DSH_PERMISSION_MODE=read-only`（拒绝其它 `DSH_PERMISSION_MODE`），在 `--` 处停止旗标扫描，拒绝 `plugin`/`--from-default-profile`/`--session-id`/`--dump-config*`，须恰好 `--profile headless`（或首参 `headless`）、必带 `--json` 及一个通过 `codev_dsh_patch_file_ok` 校验的绝对路径 `--patch`（严禁 `!!`、`insert:`、放行模式与重复受保护 ID）。任何 agent 出现 `--yolo`、`-y`、
`--dangerously-*`、`--full-auto`、`--auto`、`--always-approve`、`--permission-mode auto|dontAsk`、`--approval-mode yolo|auto_edit`、`--permission-mode danger-full-access|workspace-write|
bypassPermissions|acceptEdits`、`-s/--sandbox workspace-write|danger-full-access` 一律拒绝。按整个 argv 元素精确匹配，
提示词正文里出现这些字样不误判；未登记的 agent 标签不校验。**CLI 升级后重跑 `tests/readonly-probe.sh`**，结果变了就同步本表与守卫。
3. **提示词边界**（prompts.md 的「文件系统边界」段落）——最弱的一层，只防"顺手"不防"故意"。

**不要**因为某个 agent 有个看起来像只读的旗标就把它挪到 `codev_bg_native` 去真仓库里跑——
除非确认那是**沙盒级**（进程/内核层面限制），而非"框架答应不调用写工具"。opencode `--agent plan`
就是典型反例（见上方 opencode 条目：`bash` 未被禁）。

若确需在真实仓库 cwd 跑任何一个沙盒 agent（应当极少），**必须**按本文件顶部的快照片段在调用前后
`git status --porcelain` 核对 + 串行，发现改动即**停下、逐字上报差异交用户处置（`exit 1`，绝不自动
回滚**，以免误删用户未提交的工作）。
