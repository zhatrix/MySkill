# codev 使用审计报告（2026-11-26 至 2026-12-30）

基于本机跨会话状态台账（`~/.local/state/codev/ledger.tsv`、`findings.tsv`、`opinions.tsv`；`2026-11-26` 起共 1,665 条调用记录、4,028 条发现记录）以及 `ntms`/`crossgo` 归档 `.superpowers/codev/` 错误原文，识别并回流以下真实运行瓶颈与可靠性缺陷：

## 1. 关键实测指标（>= 2026-11-26）

| Agent | 有效/核心样本表现 | P0+P1 亲验 | 独家成立 | 说明 |
|---|---|---|---|---|
| `check`（内部） | 高频主力 | 742/745 成立 | 606 | 内部前置/单子任务闭环主力 |
| `codex` | 主力（`gpt-6-astra` 中位 113s） | 704/712 成立 | 569 | 深层并发/事务/SQL 逻辑最稳 |
| `codebuddy` | `hy4flash-free` **83/84 成功**（0 超时、0 turns） | 309/317 成立 | 135 | 未显式钉模型落到 `codebuddy-default` 时出现 11 次 `Max turns (64)` 与 8 次超时 |
| `dsh` | `deepseek-flash` **14/14 成功**（中位 277s） | 48/48 成立 | 21 | 独家效率 `1.50/run`；1 次 `error` 使用异常模型 `deepseek-dsh`；4/14 漏传 `--json` 缺 token |
| `reasonix` | 累计成本 **140.55 CNY** | - | 77（P0/P1） | 适合 `brainstorm` 发散与全冷却兜底 |
| `opencode`/`kimi`/`grok`/`gemini` | `opencode` 0/11、`kimi` 0/4、`grok` 0/4、`gemini` 15/19 失败 | `gemini` 0 成立 | - | 高发 Free Tier 限流、OAuth 过期、`provider.auth_error` 或长耗时无返回 |

## 2. 暴露问题与已实施优化

1. **沙盒母本 100MB 闸门频发退化与黑盒原因**：`ntms` 仓库仅 tracked/unignored 文件即达 `129,312 KB`，超出原默认 `CODEV_MAX_COPY_KB=102400`，导致沙盒 agent 频繁退回空目录（`退化:无代码视野`）。**已修复**：默认阈值上调至 `512000` KB（500MB），`codev_repo_master`/`codev_repo_copy` 将真实失败原因写入 `codev-master-fail-reason` 并透传至 `codev-degraded-<agent>` 与 `codev_report`。
2. **非交互子 shell `exit=127` 与 `codev_report` 参数省略**：部分隔离会话启动子 shell `PATH` 缺失 `/opt/homebrew/bin`、`~/.local/bin` 等目录，触发 `exit=127`；同时直接调用 `codev_report <agent>` 时未提供 `$2/$3` 默认值。**已修复**：新增 `codev_augment_subshell_path`（仅在启动 CLI 的子 shell 内增量追加，不污染宿主或覆盖现有 precedence），`rc=127` 输出明确排查提示；`codev_report` 默认 `rc=0` 与 `errfile=$CODEV_DIR/codev-err-<agent>.txt`。
3. **限流与鉴权错误误归类**：Gemini `Free Tier rate limit ... Please retry in Xs`、`pi` OAuth refresh 过期、`kimi` `provider.auth_error` / `Upgrade your plan` 曾被泛化为普通 `error`。**已修复**：扩充 `codev_err_lines`、`codev_match_class` 与 `codev_reset_note`（大小写不敏感提取 `Please retry in Xs`）。
4. **`dsh` `--json` 强制、模型/缓存自动抽取与 `CODEV_AGY_CONV_<agent>` 计量**：补齐 `dsh` 缺失 `--json` 的启动守卫拦截；扩展 `codev_unwrap_result` 提取 JSON `model`/`modelUsage`/`cached_tokens` 及 NDJSON `model`/`cachedTokens`，并打通 `codev_metric <agent> model`、`codev_model_of` 回填与 Antigravity `transcript.jsonl` 按 `step_index` 去重的 token/model 抽取。
5. **模型档位、推荐序列与发现台账严谨性**：`codebuddy` 默认固定 `-m hy4flash-free`（`--max-turns` 24/96）；`SKILL.md` A1 推荐序将高胜率 `dsh` 前置于常规外审/备选池；`codev_finding_add` 当场校验 `severity`（`P0..P3`）与 `column`（`A|B`），且 `codev_round_trend`/`codev_stats` 正式纳入 `P0` 计数，消除 `P0` 严重问题被统计静默漏算的盲区。
6. **库测试双环境回归全绿**：`tests/test-lib.sh` 第 27 节同步默认阈值 `512000` 并新增第 50 节覆盖全部修复，确保 `bash` 与 `zsh` 均通过全量测试。
