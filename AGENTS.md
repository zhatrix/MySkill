<!-- steward:worktree-rules:start -->
# Repository Agent Guidelines (`MySkill`)

## 1. 主干只读与强制 Worktree 隔离铁律

1. **严禁直接修改 `main` 分支或主仓根工作区（Main Checkout）**：主目录 `/Users/zenyu/Project/MySkill` 永久锚定为只读 `main` 基线，仅允许执行 `git fetch` 与 `git pull --ff-only origin main` 快进同步；大总管只读工作树位于 `.claude/worktrees/myskill-coord`（`--detach`）。
2. **所有代码与文档修改一律进入独立 Git Worktree**：动手前必须创建并切入 `.claude/worktrees/<slug>` 独立工作树与非主干分支（`feat/*`、`fix/*`、`opt/*`、`docs/*`），通过 Pull Request 与 `steward lane` 合入主干；严禁直推 `origin/main` 或使用 `--no-verify` 绕过本地钩子。
3. **旧项目迁入防损规程**：旧项目迁入 worktree 模式前，未提交改动必须先在原分支提交，再使用 `git worktree move` 或同盘 `mv` 迁入，严禁使用 `git stash` 或 `cp` 覆盖。
<!-- steward:worktree-rules:end -->

## 2. `codev` 工程质量硬门禁

1. **POSIX / Bash + Zsh 双 Shell 兼容性与卫生铁律**：
   - `codev/bin/codev-lib.sh` 与 `codev/tests/test-lib.sh` 必须在 `bash` 与 `zsh` 下表现完全一致；
   - 严禁将局部变量命名为 `path`（`zsh` 会将 `$path` 绑定至 `$PATH`）；`PATH` 与 `umask` 修改严格收进子 shell 内；变量展开与 glob 须安全加引号且禁用仅单边支持的语法（不用 bash 数组下标或 zsh 独有语法）。
2. **双 Shell 全量回归必跑门禁**：
   - 任何涉及 `codev` 的逻辑或测试改动，提交前必须在独立 worktree 内运行并确认双边全绿（`fail=0`）：
     ```bash
     bash codev/tests/test-lib.sh && zsh codev/tests/test-lib.sh
     ```
3. **变更日志同步要求**：
   - 每次修改 `codev` 源码、规程、测试或文档，须按 `codev/references/changelog.md` 规范同步更新 `codev/CHANGELOG.md` 并随同提交。
