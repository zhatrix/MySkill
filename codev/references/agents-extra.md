# agents-extra.md — 零成本副审与备选外部 agent 调用参考

> 本文件收纳首轮零成本副审 `codebuddy` 及备选外部 CLI（`pi` / `gemini` / `grok` / `kimi` / `opencode` / `dsh`）。
> **何时读取**：当第 1 轮启用免费 `codebuddy`、用户显式点名调用其中某家，或主力（`codex` / `qoderclicn`）额度受限需换家补位时按需读取。
> 共享函数库、沙盒机制、只读风险总表与启动守卫规则仍在 [agents.md](agents.md)。

---

## codebuddy — 腾讯（Claude Code 分支）

- **调用**（非原生只读，用 `codev_bg_sandboxed`；沙盒内有 `./repo` 只读副本）。
  **显式固定免费模型 `-m hy4flash-free`，`--max-turns` 提档至 `24` / `96`**：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  export CODEV_MODEL_codebuddy=hy4flash-free
  # 轻量咨询 / 纯 diff 意见（不要求逐条进 ./repo 核实）：
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1
  codev_bg_sandboxed codebuddy codebuddy -m hy4flash-free --effort minimal --max-turns 24 --tools "Read,Glob,Grep" --output-format json -p "$(cat "$PROMPT")"
  # 核实型评审（提示词要求"读 ./repo 核实事实"，spec/多轮评审都算）：
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1
  codev_bg_sandboxed codebuddy codebuddy -m hy4flash-free --effort minimal --max-turns 96 --tools "Read,Glob,Grep" --output-format json -p "$(cat "$PROMPT")"
  ```
- **只读保证**：`--tools "Read,Glob,Grep"`（harness 级白名单，MCP 工具同样被挡）+ `-p` 非交互 + 沙盒 + 提示词约束。禁用 `-y` / `--dangerously-skip-permissions` / `--permission-mode bypassPermissions`；别传 `--tools ""`（会连读文件也禁掉）。
- **计量必需 `--output-format json`**：库的 `codev_unwrap_result` 会自动把 `.result` 还原成正文并归一化 `usage`（含 `cached_tokens`）/`total_cost_usd`/`model`；不带则账本 tokens 恒记 `-`。
- **turn 预算与提示词体积（≤ 25KB）**：
  - `--effort minimal` 固定必带（放开曾致无限兜圈）。
  - 实测 `hy4flash-free`（83/84 成功、0 次超时、0 次 turns 耗尽、0 USD），而未固定 `-m` 的 `codebuddy-default` 累计出现 11 次 `Max turns (64) exceeded` 与 8 次超时；故默认显式传 `-m hy4flash-free` 并将默认/核实档 `--max-turns` 放宽至 `24` / `96`。
  - 提示词上限 **25KB**（`codev_prompt_gate` 自动按 25KB 校验），核实清单收窄到 **3-5 条**。
  - 适合作为重型设计第 1 轮配合 `codex` 的零成本副审（抓列名/签名/路径偏差）、`S` 小型计划第 1 轮过滤或 `codex` 限流时的异构补位；深层并发/事务 P1 捕获力不及 `codex`，第 2 轮起自动剔除。

---

## pi — 多供应商（本机走 DeepSeek）

- **调用**（非原生只读，用 `codev_bg_sandboxed`；沙盒内有 `./repo` 只读副本）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1
  export CODEV_MODEL_pi=deepseek-v4-pro
  codev_bg_sandboxed pi pi -p --provider deepseek --model deepseek-v4-pro --thinking high --no-session --no-context-files \
    --tools read,grep,find,ls -- "$(cat "$PROMPT")"
  ```
- **只读保证**：**必须用 `--tools read,grep,find,ls` 白名单**（守卫拒绝旧写法 `--exclude-tools edit,write`，实测旧写法含 shell 可写穿沙盒外）。代价：无 bash，只能读和搜。
- **推理强度与计量**：`--thinking high|xhigh|max`（`--xhigh` 用 `max`）；无 `--metrics`，账本 tokens 记 `-`。
- **超时注意**：曾出现过一次 `CODEV_TIMEOUT=1800` 实际跑 6904s 才退出的异常，调用时用 `Monitor` 盯输出，超限未退手动 `pkill -f 'pi -p'`。

---

## gemini — Google Gemini

- **调用**（原生只读，用 `codev_bg_native`；环境变量走 `env`）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"; cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  export CODEV_MODEL_gemini=gemini-default
  codev_bg_native gemini env GEMINI_CLI_TRUST_WORKSPACE=true gemini -p "$(cat "$PROMPT")" --approval-mode plan
  ```
- **注意事项**：
  - **别钉已下线模型名**（如 `-m gemini-2.5-pro` 会 `ModelNotFoundError`），默认用 CLI 自带模型。
  - **503 过载高发**：免费档/高峰期频繁触发 `This model is currently experiencing high demand`（CLI 内部 `streamWithRetries` 连试 10 次直至撞超时）。库现已将“零正文输出且 stderr 为持续过载/限流”的超时调用归入 `quota`（备注 `超时前持续过载/限流`），遇到后隔段时间再试或换家，勿盲目调高 `CODEV_TIMEOUT`。
  - **只读保证**：`--approval-mode plan` 为 CLI 策略强制只读（不注册 shell，无 OS 沙盒兜底）。

---

## grok — xAI Grok

- **调用**（非原生只读，用 `codev_bg_sandboxed`；沙盒内有 `./repo` 只读副本）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1
  export CODEV_MODEL_grok=grok-default
  codev_bg_sandboxed grok grok -p "$(cat "$PROMPT")" --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --reasoning-effort medium
  ```
- **只读保证**：`--tools read_file,list_dir,grep` + `--disallowed-tools search_tool,use_tool` **两个都必带**（只给 `--tools` 时 `use_tool` 仍能调从 Claude 插件发现的 MCP 工具；守卫同时拒绝 `--agent*`、`--cwd`、`--worktree*`、`--restore-code`、`--resume`、`--continue`、`--fork-session`、`--always-approve` 及重复的 `--tools`/`--disallowed-tools`）。
- **推理强度与上下文注意**：`--reasoning-effort low|medium|high|xhigh`（`max` 报错）；会自动加载 `~/.claude/CLAUDE.md` 发往 xAI，敏感仓库勿用。免费 Grok Build 额度较易触顶（吐一句开场白后 stderr 报 `free Grok Build usage limit`，库已归为 `quota`）。

---

## kimi — Moonshot Kimi（kimi-code 2.x）

- **调用**（非原生只读，用 `codev_bg_sandboxed`；沙盒内有 `./repo` 只读副本）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1
  export CODEV_MODEL_kimi=kimi-default
  codev_bg_sandboxed kimi kimi -p "$(cat "$PROMPT")" --agent-file "$(codev_kimi_agent_file)"
  ```
- **只读保证**：必须使用新版 `kimi`（kimi-code 2.x，不用旧版 `kimi-cli`），且必须通过 `codev_kimi_agent_file` 生成绝对路径的 0600 只读档案（frontmatter 单行 `tools: Read, Glob, Grep`）。不带档案的 `-p` 会放行全部写工具，`-p` 也不能与 `--plan` 同用。
- **配额注意**：受 5 小时窗口额度限制（中途撞 `provider.auth_error: 403 You've reached your 5-hour usage limit` 时 stdout 常已有数十字开场白，库现已识别 stderr 错误行归为 `quota` 并提取窗口提示）。

---

## opencode — 多供应商

- **调用**（非原生只读，用 `codev_bg_sandboxed`；沙盒内有 `./repo` 只读副本）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1
  codev_bg_sandboxed opencode opencode run --agent plan "$(cat "$PROMPT")"
  ```
- **只读与耗时警告**：`--agent plan` 只禁了 `edit` 未禁 `bash`，写入仅靠模型自觉拒绝，属**最弱一档**，严禁移入真实仓库；且本机实测极慢（常撞 600s 超时），仅在用户明确点名时使用。

---

## dsh — DeepSeek Harness（官方 CLI，默认 deepseek-flash）

- **调用**（非原生只读，用 `codev_bg_sandboxed`；沙盒内有 `./repo` 只读副本）：
  ```bash
  CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
  root=$(git rev-parse --show-toplevel 2>/dev/null) && [ -n "$root" ] && cd "$root" || exit 1
  export CODEV_MODEL_dsh=deepseek-flash
  codev_bg_sandboxed dsh env DSH_PERMISSION_MODE=read-only dsh --profile headless --patch "$(codev_dsh_patch_file)" --json -- "$(cat "$PROMPT")"
  ```
- **只读保证（四重收口，2026-12-29 `0.2.1-rc.2` 实测三项写入全拒）**：
  - `dsh --profile headless` 默认开启 `workspace-write`、`bash` 与 `web` 工具，且关闭凭证存储；**必须**通过 `codev_dsh_patch_file` 写出 0600 覆写补丁 `--patch <绝对路径>`：强制 `sandbox-policy.config.mode: read-only` + `approval.config.policy: never` + 禁用 `permission`（消除 preset 失配告警）+ 禁用 `tool-bash` / `tool-pwsh` / `tool-jobs` / `tool-web`（只保留只读文件与搜索能力）。
  - 守卫同时允许可选前置 `env DSH_PERMISSION_MODE=read-only`（拒绝 `workspace-write` / `danger-full-access`）、在 `--` 处停止旗标扫描、仅允许 `--profile headless`（或首参 `headless`）、拒绝 `plugin` / `--from-default-profile` / `--session-id` / `--dump-config*`，并强制恰好一个通过 `codev_dsh_patch_file_ok` 核验的绝对路径 `--patch`（严禁 `!!js` 标签、`insert:`、重复保护 ID）。
- **计量与分类**：必须带 `--json`。`codev_unwrap_result` 自动解析 NDJSON 事件流，累加各 `step_end.usage.{inputTokens,outputTokens}` 写入 `codev-metrics-dsh.json` 并将无损 `final.text` 写回正文；`dsh: reasoning:` 不触发 stderr 错误行告警；`MISSING_CREDENTIAL` 归 `auth`，`429`/限流归 `quota`，不被结构化 `unwrap_rc=11` 降级覆盖。
- **鉴权与体积**：`codev_dsh_patch_file` 已恢复 `credentials`/`authorization`/`deepseek-account`，复用 `dsh web` 登录态或 `$DEEPSEEK_API_KEY`；提示词上限 **≤ 50KB**。
