# codev 使用审计：2026-09-25 至 2026-11-25

结论：近两个月（实际活跃至 `2026-11-16`）codev 在 `ntms`（32 个对象）与 `RoutePlan`（2 个对象）中被持续高频使用（59 个会话目录、419 次调用、2,459 条发现、1,862 行意见记录）。`09-25` 审计回流的台账列/枚举校验、提示词体积门禁与沙盒视野守卫全部达到 100% 合规；本周期暴露的新问题集中在五处：① 每轮固定双 Claude 子 agent（`G1 check` + `G2 self`）累计消耗 3,026 万+ Opus tokens，诱发 10–11 月主账号频繁撞 5 小时/周限额（429）；② 外部模型 ROI 极度分化（`check` + `codex` 贡献 88.8% 独家成立 P1，`reasonix` 花费 113.76 CNY 仅产 6 条独家 P1 且因会话沿用规则在第 2 轮起仍跑了 36 轮，低频 6 家合计仅 2 条独家 P1）；③ 协议 v1/v2 半迁移使 `opinions.tsv` 出现 64.8% 漏记、91.5% 单方橡皮图章重复记账及 165 行非法 UTF-8 字节损坏；④ `codev_classify` 对“先吐开场白到 stdout 再撞限流非零退出”（kimi/grok）与“持续 503 重试撞超时”（gemini）漏判 `quota`，`codev_reset_note` 漏提 Claude Code 无 `at` 的重置时间；⑤ `codev_archive` 跨轮复用会话目录产生 17.4% 陈旧文件残留，且在 worktree 下写进临时工作树导致删分支丢原文。本次已全部回流修复并补齐第 48 节回归测试。

## 1. 数据源与规模概况

- 调用账本 `~/.local/state/codev/ledger.tsv`：窗口内 419 行（`≥09-26` 为 413 行），27 个活跃日、59 个会话目录。
- 发现台账 `findings.tsv`：窗口内 2,459 行（`≥09-26` 为 2,415 行），列数与枚举异常 0 行。
- 意见记录 `opinions.tsv`：窗口内 1,862 行（`≥09-26` 为 1,820 行，覆盖 851 个问题）；检出 165 行非法 UTF-8 字节（`2026-10-31` `mobile-m0a-identity-freeze-design` r1–r4）。
- 轮次归档：`ntms/.superpowers/codev` 主仓 107 个轮次目录 + `.claude/worktrees/*/.superpowers/codev` 内 19 个轮次目录。

按 agent 的调用与发现产出（`≥2026-09-26`，共 413 次调用 / 2,415 条发现 / 376 条独家成立 P1）：

| agent | 调用 | ok | 失败类别 | ok 用时中位 | tokens 中位 | 账面成本 | 总发现/采纳 | 成立/声称 P1 | 独家成立 P1 |
|---|---:|---:|---|---:|---:|---|---:|---:|---:|
| `check`（G1） | 114 | 110 | empty 2、quota 2 | 509s | 131k | - | 818 / 817 | 238 / 238 | 238 (63.3%) |
| `codex` | 112 | 103 | quota 9 | 204s | 78k | - | 545 / 508 | 177 / 191 | 96 (25.5%) |
| `self`（G2） | 98 | 90 | quota 6、empty 2 | 683s | 165k | - | 607 / 580 | 52 / 52 | 31 (8.2%) |
| `reasonix` | 56 | 54 | timeout 2（耗 11.85 CNY） | 422s | 5.36M | 113.76 CNY | 313 / 272 | 24 / 28 | 6 (1.6%) |
| `codebuddy` | 14 | 12 | quota 2 | 426s | 1.23M | 0 | 37 / 34 | 3 / 3 | 1 (0.3%) |
| `qoderclicn` | 10 | 8 | quota 2 | 489s | - | - | 77 / 71 | 10 / 11 | 4 (1.1%) |
| `kimi` | 4 | 2 | error 2（实为 5h 限流） | 835s | 1.96M | - | 8 / 6 | 4 / 4 | 1 (0.3%) |
| `pi` | 3 | 3 | - | 354s | - | - | 10 / 10 | 1 / 1 | 0 |
| `gemini` | 1 | 0 | timeout 1（实为 503 重试） | - | - | - | 0 | 0 | 0 |
| `grok` | 1 | 0 | error 1（实为免费限额） | - | - | - | 0 | 0 | 0 |

## 2. 问题清单与回流状态

### 2.1 额度、选型与协议摩擦

1. **双子 agent 耗尽 Claude 主账号限额**：`check`（1,517 万 tokens）+ `self`（1,509 万 tokens）合计 3,026 万+ Opus tokens，10–11 月 8 次触发 Claude Code 5 小时/周限额（`11-14` 至 `11-16` 最后 6 次 `self` 中 4 次 429），跨夜等待重置还留下 13 条 `1.8h–15.0h` 耗时记录。**已回流**：默认关闭每轮固定 `G2 self`，仅在外部主力限流缺席或用户点名时启用；跨时段恢复耗时自动打备注。
2. **跨轮沿用规则与 A1 降配冲突导致 `reasonix` 低效空转**：54 轮有效调用中 48 轮 0 独家 P1（第 2 轮起 36 轮仅 3 条独家 P1）。**已回流**：同会话后续轮次默认自动剔除 `reasonix`/`codebuddy`，收敛为 `codex`（+ 前置 `G1 check`），除非传 `--keep-all-agents`。
3. **低频 CLI 占用大量主文档上下文**：6 个低频 CLI 合计仅 2 条独家 P1。**已回流**：详细调用拆至 `references/agents-extra.md` 按需读取，库守卫保留不变。
4. **`opinions.tsv` 半迁移空转与损坏**：64.8%（1,565/2,414）漏记，已记问题中 91.5% 为单判断者橡皮图章，且出现把“评审未提及”误记为 `判断 未返回` 的回放假死锁；`10-31` 因 Bash `"见 spec 回流（$desc）"` 全角括号吞字节 + 裸字节直写产生 165 行非法 UTF-8。**已回流**：单判断者默认只写 `findings.tsv`，仅显式双判断者时写 `opinions.tsv`；`codev_tsv_append` 增加 UTF-8 清洗；本机 `opinions.tsv` 已备份并按同编号台账精确修复全部 165 行。
5. **多轮文档评审震荡**：4 个对象跑了 6–8 轮（如 `image-upload-display-design` 第 7 轮反弹至 5 条 P1）。**已回流**：`codev_round_trend` 新增第 3 轮起 P1 反弹与多轮未收敛告警，`synthesis.md` §6.3 补范围震荡停机规则。

### 2.2 共享库与脚本缺陷

6. **`codev_classify` 漏判流式开场白后的限流及超时过载**：`kimi`/`grok` 先吐 66–252B 开场白到 stdout 后撞配额以 `rc=1` 退出被判 `error`；`gemini` 连试 10 次 503 撞 1800s 被判 `timeout`。**已回流**：无评审结论标记且 `rc≠0` 时优先按 `stderr` 归类 `quota`/`auth`/`turns`；`Attempt N failed:` 纳入错误行抽取；零输出且 `stderr` 为限流/过载的超时归 `quota`（备注 `超时前持续过载/限流`）。
7. **`codev_reset_note` 漏提 Claude Code 重置时间**：`resets 12:10am (Asia/Taipei)` 无介词 `at` 导致 8 次 429 备注为空。**已回流**：补无介词 `resets <time>` 与 `current <N>-hour window ends` 提取规则。
8. **`codev_archive` 17.4% 跨轮残留与阶段后缀受限**：主仓 407 份归档 `out` 文件中 71 份为前序轮次未参评 agent 的陈旧残留；`r4-check`/`r3-post`/`challenge` 被数字校验拒收。**已回流**：按 `(aroot, slug)` 记录每轮 agent 文件与准备戳签名，跨轮自动过滤未重跑残留并保持同轮幂等；放行 `*-check` / `*-post` / `challenge`。
9. **Worktree 下归档随分支删除丢失**：归档写进 worktree `$root` 导致 `driver-dispatch-status-linkage-design` 原文随 worktree 清理丢失。**已回流**：经 `--git-common-dir` 定位并统一归档到主仓库根 `.superpowers/codev/`。
10. **`G1 check` 提示词漏落盘、子 agent 漏传 token 与 BSD `mktemp -t` 双后缀**：`check` 113/115 行 `prompt_bytes=0`；`self`/`check` 12 次 `ok` 但 `tokens=0`；35/59 会话名为 `codev.XXXXXX.<rand>`。**已回流**：G1 要求落盘 `codev-prompt-check.txt`；`codev_report` 对 `self`/`check` 缺 token 打 `⚠️` 警告；Step 0 改用 `mktemp -d "${TMPDIR:-/tmp}/codev.XXXXXX"`。
