# Clash Party proxy guard preflight across codev external review invocations — 可执行实施计划（Plan）

- **Task ID**: `codev-clash-proxy-guard`
- **Version**: v1.1
- **Spec Version**: v1.8
- **Type / Complexity**: `opt` / `S`
- **Spec Ref**: `docs/superpowers/specs/2026-12-30-codev-clash-proxy-guard-spec.md`

## 1. 背景、根因与允许改动边界

当前 `codev` 外部评审调用链路（`codev_probe`、`codev_bg_sandboxed`、`codev_bg_native`）在启动外部 CLI 前缺少 Clash Party 代理就绪与非直连（non-`direct`）校验：当代理未开启或处于 `direct` 模式时，`codev_probe` 仍会继续枚举外部 CLI，后台启动器仍会建沙盒并拉起外部网络请求。同时，`codev_bg_*` 若不先清理上轮产物再拦截，残留的 `codev-out-<agent>.txt` 可能被误判为本轮有效评审。

本计划严格对照冻结 Spec v1.8 落地零密钥三层代理预检 `codev_proxy_check`，仅限修改以下 5 个允许路径（主干工作区保持只读，全部改动在独立 linked worktree 内完成）：
1. `codev/bin/codev-lib.sh`（共 2539 行）
   - L82–95 区间（紧接 L94 `CODEV_OPINIONS` 后）新增源码加载期默认变量赋值（`CODEV_PROXY_GUARD` / `CODEV_PROXY_API_URL`），不新增任何 source 阶段外部命令执行。
   - L2354（`codev_prepare_call` 结束 `}`）后、L2356 注释前新增 `codev_proxy_check`（含纯 shell 内建 `off` 旁路、子 shell `umask 077` + `codev_augment_subshell_path` + `py_bin` 解析、显式 `export` 后调用 `"$py_bin" - <<'CODEV_PROXY_PY'` 模块化零密钥探测）。
   - L2369 后（`codev_bg_sandboxed` 内 `codev_prepare_call "$agent" || return 1` 之后、L2370 `[ -z "$CODEV_TO" ]` 检查之前）插入预检拦截块。
   - L2437 后（`codev_bg_native` 内 `codev_prepare_call "$agent" || return 1` 之后、L2440 `[ -z "$CODEV_TO" ]` 检查之前）插入预检拦截块。
   - L2521 后（`codev_probe` 内 `codev_sbox_gc` 之后、L2522 `for c in ...` 循环之前）插入预检拦截块。
2. `codev/tests/test-lib.sh`（共 1759 行）
   - L12 后、L13 `source "$LIB"` 前插入 `export CODEV_PROXY_GUARD=off`，确保 §1–§51（含 L1037、L1502 `PATH=/nonexistent` 用例）保持离线确定性。
   - L1757（`chmod -R u+w "$CODEV_DIR"`）之前插入 **§52（`52a`–`52e`）**，覆盖开关、URL 校验与脱敏、Mock 优先级、L1–L3 真值表、分块 YAML 截断/状态机/多候选冲突/EIO 注入、回环 HTTP（含 Seatbelt `bind` 回退）、Seatbelt `EPERM` 与三大入口集成门禁。
3. `codev/SKILL.md`（共 644 行）
   - L82–87（Step 0 `codev_probe` 调用块及注释）补充代理预检拦截后立即停下并用 `AskUserQuestion` 请用户确认（启动 Clash Party 或显式单次前缀 `CODEV_ALLOW_DIRECT_ONCE=1`），严禁编排器自行设定或持久化该变量。
   - L299（机制 C `- **无 timeout 时**：`）补充 `codev_proxy_check` 先于 `CODEV_TO` 跳过判定执行，缺 `timeout` 时若代理未就绪仍直接 `⛔` 拦截并返回 `1`。
   - L310（机制 C `**⛔ 未启动**：`）补充代理预检拒绝处置、环境变量契约与单次前缀规范。
4. `codev/references/agents.md`（共 426 行）
   - L37（`codev_bg_sandboxed`）、L40（`codev_bg_native`）、L61（`codev_probe`）同步预检行为，并在函数表新增 `codev_proxy_check` 条目。
   - L63（`要传环境变量给库函数：`）明确 CLI `env` 参数仅作用于子进程，而 `CODEV_ALLOW_DIRECT_ONCE=1` / `CODEV_PROXY_*` 必须作为库函数调用前的 shell 前缀（禁止写入 CLI `env` 参数或持久化 `export`）。
5. `codev/CHANGELOG.md`（共 116 行，L26 为 `### 🚀 Added` 末尾 `[C095]`，L116 为 `### 🐛 Fixed` 末尾 `[C096]`）
   - 在 `## [Unreleased]` 的 `### 🚀 Added` 底部（L26 之后）追加 `[C097]` 变更条目，遵循既有 changelog 规程。

## 2. 分步改动与子任务拆分

| Subtask ID | 子任务目标与改动文件 | 关联任务测试 |
|---|---|---|
| `S1` | `codev/bin/codev-lib.sh` 新增 `codev_proxy_check`（开关、URL 校验、Mock 隔离、L1/L2a/L2b/L2c/L3 零密钥探测、可注入 `read_fn`/`opener_factory` 生产函数与单次直连横幅）及 `codev_bg_sandboxed`、`codev_bg_native`、`codev_probe` 三处拦截钩子（严守零 `local path`，`PATH`/`umask` 收进子 shell） | `T03, T04` |
| `S2` | `codev/tests/test-lib.sh` 顶部设 `export CODEV_PROXY_GUARD=off` 隔离 §1–§51，新增 §52（`52a..52e`）全矩阵双 Shell 单元测试与入口集成断言 | `T03, T04` |
| `S3` | 同步更新 `codev/SKILL.md`、`codev/references/agents.md` 及 `codev/CHANGELOG.md`（`## [Unreleased]` 新增 `[C097]`） | `T04` |

## 3. 双层测试验证矩阵

| Case ID | 层级 | 类型 | 关联目标 | 执行命令 | 期望结果与不适用理由 |
|---|---|---|---|---|---|
| `T01` | `task` | `api` | `AC-1` | `N/A` | `纯本地 Shell/Python CLI 函数库变更，不新增或修改服务端 HTTP API 路由接口（回环客户端探针由 T03/T04 覆盖）` |
| `T02` | `task` | `page` | `AC-1` | `N/A` | `纯命令行 Shell 共享库与开发文档变更，无前端页面组件或浏览器 UI 视图` |
| `T03` | `task` | `unit` | `S1, S2, AC-1, AC-2, AC-4` | `bash codev/tests/test-lib.sh` | `Bash 下 §1–§52 全部断言通过（fail=0），覆盖开关/URL 脱敏/Mock/L1-L3/分块截断/EIO/多候选冲突/EPERM 与零密钥` |
| `T04` | `task` | `integration` | `S1, S2, S3, AC-3, AC-4, AC-5` | `zsh codev/tests/test-lib.sh` | `Zsh 下 §1–§52 全部断言与三大入口（codev_bg_sandboxed/codev_bg_native/codev_probe）通过（fail=0）` |
| `T05` | `overall` | `functional` | `ALL, AC-1, AC-2, AC-3` | `bash -ec 'd=$(mktemp -d "${TMPDIR:-/tmp}/codev.XXXXXX"); trap "rm -rf \"$d\"" EXIT; export CODEV_DIR="$d" CODEV_PROXY_GUARD=off; source codev/bin/codev-lib.sh; codev_proxy_check'` | `快速旁路零 stdout 输出且退出码为 0，验证函数加载与基本入口契约正常` |
| `T06` | `overall` | `regression` | `ALL, AC-4, AC-5` | `bash codev/tests/test-lib.sh && zsh codev/tests/test-lib.sh` | `Bash 与 Zsh 双 Shell 全量回归测试双边全绿（fail=0），无 local path 或环境泄漏` |
| `T07` | `overall` | `smoke` | `ALL, AC-3, AC-5` | `zsh -ec 'set -u; d=$(mktemp -d "${TMPDIR:-/tmp}/codev.XXXXXX"); trap "rm -rf \"$d\"" EXIT; export CODEV_DIR="$d" CODEV_PROXY_GUARD=off; source codev/bin/codev-lib.sh; codev_proxy_check'` | `Zsh set -u 严格模式下 source 与预检调用零未绑定变量错误且返回 0` |

## 4. 详细设计蓝图（精确实现与边缘防线）

### 4.1 `codev/bin/codev-lib.sh` 源码期与 Shell 封装设计

1. **源码期变量（L94 后）**：仅添加 `CODEV_PROXY_GUARD="${CODEV_PROXY_GUARD:-auto}"` 与 `CODEV_PROXY_API_URL="${CODEV_PROXY_API_URL:-http://127.0.0.1:9090}"`，严禁执行外部命令。
2. **`codev_proxy_check` 外层控制流**：
   - **Step 1（纯 shell 内建 `guard_mode`）**：读 `local guard_mode="${CODEV_PROXY_GUARD:-auto}"`。`case "$guard_mode"`：命中 `off` 立 `return 0`（零依赖 `PATH`/`python3`）；命中 `auto|clash_party` 继续；他值用纯 shell 循环（`next="${rest#?}"; ch="${rest%"$next"}"`，`case "$ch" in [[:cntrl:]]) ;; *) clean="${clean}${ch}"; n=$((n+1)) ;; esac` 跳过控制符/换行并截 `≤32` 字符，兼容 `PATH=/nonexistent` 与 `bash`/`zsh` `set -u`）打 `PROXY_GUARD_INVALID_CONFIG: 非法 CODEV_PROXY_GUARD=<sanitized>` 至 `stdout` 返 `1`。
   - **Step 2（仅捕获 `stdout` 的子 shell）**：`local py_out="" py_rc=0`；执行 `py_out=$( umask 077; codev_augment_subshell_path; ... )` 取 `py_rc=$?`（不加 `2>&1` 使横幅直通 `stderr`）。
     - 子 shell 内：`py_bin=$(command -v python3 2>/dev/null || true)`；仅当 `[ -z "$py_bin" ]` 或（`[ "$py_bin" = "/usr/bin/python3" ] && ! "$py_bin" -c 'import sys' >/dev/null 2>&1`）时依次测 `/opt/homebrew/bin/python3`、`/usr/local/bin/python3`（`-c 'import sys' >/dev/null 2>&1`），**命中首个可用解释器立即更新 `py_bin` 并 `break`**；仍空或 `"$py_bin" -c 'import sys' >/dev/null 2>&1` 失败打 `PROXY_PYTHON3_UNAVAILABLE: 未检测到可用 python3` 至 `stdout` 并 `exit 1`。
     - `export CODEV_PROXY_GUARD="$guard_mode" CODEV_PROXY_API_URL="${CODEV_PROXY_API_URL:-}" CODEV_ALLOW_DIRECT_ONCE="${CODEV_ALLOW_DIRECT_ONCE:-}" CODEV_PROXY_MOCK_DIR="${CODEV_PROXY_MOCK_DIR:-}"` 后执行 `"$py_bin" - <<'CODEV_PROXY_PY'`（禁插值与裸 `python3`）。
   - **Step 3（返回值收口）**：`[ "$py_rc" -eq 0 ]` 时静默 `return 0`（`stdout` 零输出）；否则若 `py_out` 非空则 `printf '%s\n' "$py_out"`，否则打印 `PROXY_INACTIVE_CONFIRM_REQUIRED: probe runtime error` 至 `stdout`，并返回 `1`。
3. **三处调用点精确集成**：
   - `codev_bg_sandboxed`（L2369 后）与 `codev_bg_native`（L2437 后）：均声明 `local proxy_why=""`；在 `codev_prepare_call "$agent" || return 1` 后立即执行 `if ! proxy_why=$(codev_proxy_check); then printf '⛔ %s 未启动：%s（请停止并向用户确认是否启动 Clash Party 非 direct 模式，或由调用方显式传入 CODEV_ALLOW_DIRECT_ONCE=1 单次放行）\n' "$agent" "${proxy_why:-PROXY_INACTIVE_CONFIRM_REQUIRED}"; return 1; fi`。
   - `codev_probe`（L2521 后）：声明 `local proxy_why=""`；在 `codev_sbox_gc` 后、CLI 探测循环前执行 `if ! proxy_why=$(codev_proxy_check); then printf '⛔ 外部评审代理预检未通过：%s → 请停止并向用户确认是否启动 Clash Party（非 direct 模式），或由调用方显式传入 CODEV_ALLOW_DIRECT_ONCE=1 单次放行\n' "${proxy_why:-PROXY_INACTIVE_CONFIRM_REQUIRED}"; return 1; fi`。
   - 全局卫生核对：严禁出现 `local path`，全部展开加双引号，兼容 `bash` 与 `zsh`（含 `set -u`）。

### 4.2 `CODEV_PROXY_PY` 模块化内部函数（零密钥与可注入架构）

嵌入式 Python 代码首行固定写入 `from __future__ import annotations`（兼容 Python 3.9 联合类型标注 `X | Y`），通过 `os.environ` 读参，拆分为纯标准库可注入函数：
- `_is_loopback_host(host: str | None) -> bool`：去空白/`[]` 小写后仅允 `localhost`/`127.0.0.1`/`::1` 或 `ipaddress.ip_address(norm).is_loopback == True`（拒 `0.0.0.0`/`::`/外网）。
- `_validate_api_url(raw_url: str | None) -> str`：空串/`None` 归一 `http://127.0.0.1:9090`。拒空白/`ord(c)<32 or ord(c)==127`/尾冒号空端口；`urlsplit` 与 `parsed.port` 包 `try/except ValueError`；校 `scheme.lower() in ("http","https")`、`username/password is None`、`query/fragment==""`、`path in ("","/")`、`1<=port<=65535`（若非 `None`）及 `_is_loopback_host(parsed.hostname)`；返回 `.rstrip("/")`（如 `http://127.0.0.1:9090/` → `http://127.0.0.1:9090`）。非法抛脱敏（剥 `userinfo@`/控制符）`ValueError("PROXY_INVALID_API_URL: ...")`。
- `_fetch_clash_configs(api_url: str, *, opener_factory: Callable[..., Any] | None = None, mock_dir: str | None = None)`:
  - 默认 `opener_factory` 建 `ProxyHandler({})` + `_NoRedirectHandler`，发无认证头 GET `{api_url}/configs`（`0.5s`，限读 `65_537B`，超 `65_536B` 丢弃）。
  - Mock 优先级：`api.live=="1"` 走同一 `opener_factory` → `api.eperm` → `api.error` → `api.status`（默认 `200`，非整数作连接错）+ `api.json`（非 live 全缺作连接错）。
  - `mode` 仅收 `isinstance(m,str)` 属 `rule|global|direct|script`；`tun_enable` 仅收 `type(v) is bool`；`200` 坏 JSON/空 `api_mode` 置 `api_http200_unverified_mode=True`；`401/403` 置 `api_auth_required=True`；`EPERM`/`EACCES` 置 `eperm_l2=True`。
- `_read_mihomo_yaml(ypath: Path, *, read_fn: Callable[[int, int], bytes] = os.read, eperm_paths: set[str] | None = None) -> tuple[str | None, bool | None, bool, bool, bool] | None`:
  - 命中 `eperm_paths` 返回 `(None, None, True, False, False)`。`os.open(..., O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_NOCTTY)` 仅 `EPERM`/`EACCES` 返 `(None, None, True, False, False)`；`ENOENT`/`ELOOP`/`ENXIO`/`EISDIR`/`ENOTDIR` 返中性跳过 `None`。
  - 打开 `fd` 后全程 `try: ... finally: os.close(fd)`；`!S_ISREG` 返 `None`；open/fstat/read 非权限 `OSError`（如 `EIO`）置 `y_truncated=True, y_read_err=True`，归 `y_mode = y_mode if y_mode in ("direct","rule","global","script") else "invalid"`，保留完整行 `y_tun` 返 `(y_mode, y_tun, False, True, True)`。
  - **8192B 分块状态机**：循环先检 `if total_bytes >= 262_144:`（绝不调 `read_fn(fd, 0)`：`st.st_size > 262_144` 丢弃残行置 `y_truncated=True` 退出，`total_bytes == st.st_size` 按 EOF 处理）再调 `read_fn(fd, min(8192, 262_144 - total_bytes))`；仅真实 EOF（`chunk==b"" and total_bytes==st.st_size<=262_144`）解析最后无 `\n` 行；单行超 `262_144B` 或 `500` 个 `\n` 行后仍有未读字节（`len(buf)>0 or total_bytes<st.st_size`）置 `y_truncated=True` 退出；正常返回 `(y_mode, y_tun, False, y_truncated, False)`。
  - **零密钥预处理**：剥 `\r`、跳空/`#` 行、数 `indent`，**仅在字节前缀匹配 `b"mode:"`/`b"tun:"`/`b"enable:"` 时解码**（`secret:` 等绝不解码/缓存）；`mode:` 区分 4 态（含 `"invalid"`）；支持 `tun:` 块头、`<128B` 引号/深度 `depth==1` 内联流及缩进 `enable: true|false`；仅完整行后 `y_mode=="direct"` 或 `(y_mode in ("rule","global","script") and y_tun is not None)` 早停（`y_truncated=False`）。
- `_scan_yaml_candidates(...)` & `_probe_l1(...)` & `_probe_l3(...)` & `_probe_clash_party(env_map, *, read_fn=os.read, opener_factory=None)` & `main()`:
  - **L1 前置校验顺序**：`(a)` 包入 `try: api_url = _validate_api_url(env_map.get("CODEV_PROXY_API_URL")) except ValueError as exc: sys.stdout.write(f"{exc}\n"); return 1`（纯 `stdout` 脱敏报错，零 `stderr` 堆栈/凭据）；`(b)` 非空 `CODEV_PROXY_MOCK_DIR` 非目录则向 `stdout` 打印 `PROXY_INACTIVE_CONFIRM_REQUIRED: mock dir missing` 返 `1`（早于 `CODEV_ALLOW_DIRECT_ONCE`）；`(c)` `CODEV_ALLOW_DIRECT_ONCE=="1"` 向 `stderr` 打 `⚠️ [codev] CODEV_ALLOW_DIRECT_ONCE=1 已启用：已跳过 Clash Party 代理预检（实际出站路径未验证）`，零字节 `stdout` 返 `0`；`(d)` L1→L2a→L2b/L2c→L3（Mock 严格依 Spec §3.2 优先级与默认：`pgrep` 无 `.rc` 时非空 `.out` 默认 `0` 否则 `1`、他令无 `.rc` 有 `.out` 默认 `0` 否则 `1`、`<cmd>.eperm` 非空/`1` 优先、`ports_open` 按空白/逗号拆 `1..65535` 忽略非法）。
  - **YAML 4 默认路径（`Path.home() / "Library/Application Support"` 下）**：`mihomo-party/work/config.yaml`、`mihomo-party/mihomo.yaml`、`clash-party/work/config.yaml`、`clash-party/mihomo.yaml`；Mock `yaml_paths`/`yaml_eperm_paths` 相对项按 `Path(mock_dir) / p` 解析。
  - **L2b 聚合与真值表**：每可读常规候选记 `cand_tun = False if y_tun is False else ("truncated" if y_truncated else y_tun)`，且**只要 `y_read_err or y_mode in (None, "invalid")`** 即置 `yaml_unverified_mode=True`（即使 `EIO` 前已读到 `y_mode=="rule"` 仍强制 `yaml_unverified_mode=True`）；`yaml_mode` 取 `"direct" > "invalid" > 首 ("rule"|"global"|"script") > None`，`yaml_tun` 对全可读候选取 `False > "truncated" > True > None`；跨来源合并、`(not l2_unverified_mode)` 门控与无密钥摘要严格对齐 Spec §4.1.4 & §4.2。

### 4.3 `codev/tests/test-lib.sh` §52 夹具与无重复测试方案

- 顶部 `export CODEV_PROXY_GUARD=off` 隔离 §1–§51；**§52 (`52a`–`52e`)** 显式设 `CODEV_PROXY_GUARD=auto`/`clash_party` 配临时 `CODEV_PROXY_MOCK_DIR`：
  - **生产源码零复制测试**：`§52c` 从 `"$LIB"` 抽取 `<<'CODEV_PROXY_PY'` 生产脚本 `exec` 至命名空间 `ns`：
    1. 向 `_probe_clash_party(..., read_fn=...)` 注入按 `os.fstat(fd).st_ino == target_cand_ino` 路由的 `read_fn`（仅目标候选在第二块抛 `EIO`，同组完整 `rule+tun=true` 兄弟候选走 `os.read(fd, n)`），覆盖**无前置 `mode:`** `tun:\n  enable: false\n` → `EIO` 及首块即 `EIO` 在 `401` 与 `api(rule,tun=missing)` 下的双排列拦截；
    2. 绑 `127.0.0.1:0` 取 `<port>` 测真实 `ProxyHandler({})` + 302 拒跳，Seatbelt `bind()` 遇 `EPERM`/`EACCES` 时回退注入校验 handler 到生产 `_fetch_clash_configs(..., opener_factory=...)`；
  - 其余开关/脱敏/凭据剥离/路由边界/`pgrep -x mihomo`/截断与排列/`mode: bogus`/内联流/跨来源 6 矩阵/零密钥检索/`52d` 洗白拦截与 `52e`（`codev_bg_*` 清陈旧 `PASS` 而 `codev_probe` 保留既有 `codev-out-*.txt`、零沙盒零账本、单次前缀连续调用不泄漏）均按 Spec §6 逐条断言。

## 5. 实施步骤、自检与提交验收标准

1. **Worktree 隔离**：严禁改动主仓 `/Users/zenyu/Project/MySkill`，全部编辑与测试在分配的 linked worktree `.claude/worktrees/wt-codev-proxy-guard`（分支 `feat/codev-clash-proxy-guard` 或分配分支）内完成。
2. **执行顺序**：完成 `S1`（`codev/bin/codev-lib.sh`）→ `S2`（`codev/tests/test-lib.sh`）→ `S3`（`codev/SKILL.md`、`codev/references/agents.md`、`codev/CHANGELOG.md`）。
3. **双 Shell 全量回归与硬门禁检查**：
   - `grep -n 'local .*path' codev/bin/codev-lib.sh codev/tests/test-lib.sh` 无任何 `local path` 命中；
   - `bash codev/tests/test-lib.sh && zsh codev/tests/test-lib.sh` 双边 `fail=0` 全绿；
   - 执行 `T05`、`T07` 验证快速旁路与 `zsh set -u` 严格模式零报错返回 `0`；
   - 确认所有修改仅限于 5 个允许路径，提交信息与 `codev/CHANGELOG.md` `[C097]` 条目记录实跑结果。
