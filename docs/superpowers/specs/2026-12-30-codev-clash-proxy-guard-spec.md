# Clash Party proxy guard preflight across codev external review invocations — 方案规范与红队防线（Spec）

- **Task ID**: `codev-clash-proxy-guard`
- **Version**: v1.8
- **Principles Checked**: P1, P2

## 1. 原则对齐与需求验收标准（Acceptance Criteria）

- 原则 `P1`（Fail-Closed）：外部评审/探测属外网出站。代理未活、`direct`、401/403 且配置缺失/截断/非法、参数非法或无可用 `python3` 时一律中止；`codev_bg_*` 先 `codev_prepare_call` 清旧输出再拦截，绝不沿用旧稿；仅人工批准后的单次前缀 `CODEV_ALLOW_DIRECT_ONCE=1` 放行并在 `stderr` 打横幅。
- 原则 `P2`（零密钥与隔离）：L2b 仅允许有界瞬态字节读（`≤262_144B/500 行`），字节前缀白名单匹配 `mode:`/`tun:`/`enable:`，禁解码/缓存/输出 `secret:` 等无关行与 API 未知键；API URL 强校验 loopback-only 并禁代理 env 与重定向；守 `AGENTS.md`（独立 worktree、`bash`/`zsh` 一致、禁 `local path`、`PATH`/`umask` 收进子 shell、不增 source 命令）。

- **AC-1**: `codev/bin/codev-lib.sh` 新增 `codev_proxy_check`：`CODEV_PROXY_GUARD=auto|clash_party|off`（默认 `auto`，等价 `clash_party`；`off` 仅用 shell 内建快速旁路；其他值报脱敏 `PROXY_GUARD_INVALID_CONFIG` 返回 `1`）；`CODEV_ALLOW_DIRECT_ONCE=1`（仅单次命令前缀 `"1"` 放行，禁 `export` 或塞入 CLI `env` 参数，`stderr` 打横幅、`stdout` 零输出返回 `0`）；`CODEV_PROXY_API_URL`（默认 `http://127.0.0.1:9090`，校验 loopback-only，非法报脱敏 `PROXY_INVALID_API_URL`）；`CODEV_PROXY_MOCK_DIR`（非空且为目录时全隔离宿主探针）。
- **AC-2**: `codev_proxy_check` 以本 Spec §3–§4 为权威契约（`steward/steward_lib/proxy_guard.py` 仅作基线，有意差异见 §4.3）：L1 无 `pgrep`、无条件 `scutil --proxy`、精确匹配 `tun_via_198_18` 与 `tun_via_default`；L2a 用 `ProxyHandler({})` + `_NoRedirectHandler` 零密钥 GET `/configs` 强校 `mode` 字符串与 `bool` `tun.enable`；L2a 完整时权威生效，缺失 `mode` 或 `tun.enable` 时回退 L2b（`8192B` 分块字节白名单多候选解析，区分 `y_truncated` 与真实 `EPERM`，`ELOOP` 不置 `eperm_l2`）；L2a 或回退期间任一活跃 L2b `direct` 压倒 TUN/sysproxy/EPERM 硬拒 `PROXY_DIRECT_MODE`；L2c/L3 `EPERM` 回退**仅认 `tun_via_198_18`**，L3 仅测 `127.0.0.1:7890`/`7897` 与 `pgrep -x mihomo`。
- **AC-3**: `codev_bg_sandboxed` / `codev_bg_native` 在 `codev_prepare_call "$agent" || return 1` **之后**（清空旧 `codev-out-$agent.txt`/`codev-err-$agent.txt`）且在 `CODEV_TO`/参数校验/`mktemp`/`▶`/`codev_run`/`codev_report` **之前**调 `codev_proxy_check`，被拒打 `⛔ $agent 未启动：...` 返回 `1`（无沙盒、无账本）；`codev_probe`（无 `$agent`、不清理 `codev-out-*.txt`）在 `codev_sbox_gc` 后、CLI 循环前调 `codev_proxy_check`，被拒打 `⛔ 外部评审代理预检未通过：...` 返回 `1`（零 CLI 输出/账本行）。
- **AC-4**: 严守 `AGENTS.md` §2：禁 `local path`；子 shell 内 `codev_augment_subshell_path`、`umask 077`、探测 `py_bin`（失败报 `PROXY_PYTHON3_UNAVAILABLE`）并显式 `export CODEV_PROXY_*` 给 `"$py_bin" - <<'CODEV_PROXY_PY'`；全引号，兼容 `bash`/`zsh`（含 `set -u`），不新增 source 阶段外部命令。
- **AC-5**: `test-lib.sh` 顶部 `export CODEV_PROXY_GUARD=off` 隔离 §1–§51；**§52** 覆盖开关、URL 脱敏、Mock 优先级、分块截断与多候选冲突、零密钥不泄露、回环服务（含 Seatbelt `bind` 回退）与三大入口（含单次前缀不泄漏），在独立 worktree 通过 `bash codev/tests/test-lib.sh && zsh codev/tests/test-lib.sh`（`fail=0`）；同步 `SKILL.md`、`references/agents.md`、`CHANGELOG.md`。

## 2. 架构不变量与红队防线（Challenge Matrix）

- **并发/状态**：`codev_proxy_check` 为无锁只读探测，对本地文件/账本/持久化状态**零副作用**；多路并行互不阻塞。`codev_bg_*` 先 `codev_prepare_call` 清旧输出再预检，拦截后无沙盒/无进程/不写 `ledger.tsv`。`CODEV_ALLOW_DIRECT_ONCE=1` 仅限单次命令前缀，禁持久化。
- **失败回滚与幂等**：非法开关、缺/坏 `python3`、非回环 URL、缺失 Mock 均早于 `ALLOW_DIRECT_ONCE=1` 返回 `1`；YAML 遇 FIFO/软链（`ELOOP`）安全跳过；`codev_proxy_check` 可重入幂等。

| # | 红队面 / 故障注入 | 预期防线与不变式 |
|---|---|---|
| 1 | 旧 `codev-out-codex.txt=PASS`，代理关调 `codev_bg_*` | `codev_prepare_call` 先清旧输出再拦截返回 `1`：`out` 空、无沙盒、账本无新行 |
| 2 | `CODEV_PROXY_API_URL` 含 `user:pw@`、非回环/`0.0.0.0`/`::`、控制符/尾冒号 | 早于 Mock/`ALLOW_DIRECT_ONCE=1` 拒绝；错误剥凭据/控制符，报 `PROXY_INVALID_API_URL` |
| 3 | 设 `http_proxy` 或 API 返回 302 | `ProxyHandler({})` 旁路代理环境，`_NoRedirectHandler` 拒 3xx |
| 4 | 401/403 且 YAML 缺失/FIFO/`ELOOP` 软链/缺 `mode:` | `ELOOP` 等非 `EPERM/EACCES` 不置 `eperm_l2`；`mode is None` 报 `PROXY_INACTIVE_CONFIRM_REQUIRED` |
| 5 | `yaml_paths` 含 `EPERM->direct`/`rule->direct`/`direct->rule` 或双应用 `direct` | 扫全活跃候选：任意 `mode=="direct"` 压倒 TUN/sysproxy/EPERM 硬拒 `PROXY_DIRECT_MODE` |
| 6 | 第 501 行 `tun.enable: false` 或单行 >256KB 无换行 YAML（含 `secret:`） | 固定 `8192B` 分块至 `262_144B`/`500` 行置 `y_truncated=True` 关 `fd`（零 OOM）；`y_tun is None and y_truncated` 作 `"truncated"` 禁 `clash_tun_active`，无 `sysproxy` 拦截；字节级匹配零密钥泄露 |
| 7 | VPN `utun3` 走 `default`（或 `198.180.0.0/16`/`128.0/10`），Clash 关或 `tun.enable=false` 且无 `sysproxy` | 精确前缀拒 `198.180.`/`128.0/10`；`clash_tun_active=False` 且 L2c/L3 `EPERM` **仅认 `tun_via_198_18`**；有 `sysproxy_active`+`mode=rule`+L3 活则放行 |
| 8 | Seatbelt 阻 `pgrep`(`rc=3`)、`route`、`API`、`YAML`、`ports` 均 `EPERM`，仅 `ifconfig`+`netstat` 见 `198.18.` | `tun_via_198_18=True` 联动 `eperm_l2`/`eperm_l3` 放行；仅 `tun_via_default` 或孤立 `if_nameindex` `utun0` 不放行 |
| 9 | `CODEV_PROXY_GUARD=false\nSECRET`（含带 `ALLOW_DIRECT_ONCE=1`）或前设单次前缀后接无前缀调用 | 首步报脱敏 `PROXY_GUARD_INVALID_CONFIG`（去控制符截 `≤32` 字符）；单次前缀不污染同 shell 后续调用 |

## 3. 环境变量、输入校验与 Mock 契约

### 3.1 环境变量规范

1. **`CODEV_PROXY_GUARD`**：`off` 首步纯内建（`case`+`return 0`，兼容 `PATH=/nonexistent`）返 `0`；`""`/未设/`auto`/`clash_party` 启用；他值去控制符/换行截 `≤32` 字符报 `PROXY_GUARD_INVALID_CONFIG: 非法 CODEV_PROXY_GUARD=<sanitized>` 返 `1`。
2. **`CODEV_PROXY_API_URL`**：未设/`""` 默认 `http://127.0.0.1:9090`。拒空白/`ord<32 or ord==127`/尾冒号空端口；`urlsplit` 与 `parsed.port` 包 `try/except ValueError`；须 `scheme.lower() in ("http","https")`、`username/password is None`、`query/fragment==""`、`path in ("","/")`、`1<=port<=65535`（若非 `None`）；`hostname` 剥 `[]` 小写共用 `_is_loopback_host`（仅 `localhost`/`127.0.0.1`/`::1` 或 `ipaddress.ip_address(host).is_loopback==True`，拒 `0.0.0.0`/`::`/外网）。报 **`PROXY_INVALID_API_URL`** 禁回显凭据或控制符。
3. **`CODEV_ALLOW_DIRECT_ONCE`**：仅作单次前缀（禁 `export`/CLI `env`）；(1)–(4) 过后再严判 `"1"`，向 `stderr` 打 `⚠️ [codev] CODEV_ALLOW_DIRECT_ONCE=1 已启用：已跳过 Clash Party 代理预检（实际出站路径未验证）`，`stdout` 零字节返 `0`。
4. **`CODEV_PROXY_MOCK_DIR`**：非空须 `os.path.isdir(mock_dir)`（早于 `ALLOW_DIRECT_ONCE=1`，缺失报 `PROXY_INACTIVE_CONFIRM_REQUIRED` 返 `1`）。

### 3.2 `CODEV_PROXY_MOCK_DIR` 夹具优先级

| 夹具 | 优先级与默认行为 |
|---|---|
| `{ifconfig,netstat,route,scutil,pgrep}.{eperm,rc,out,err}` | `<cmd>.eperm` 非空或 `"1"` > `<cmd>.rc`（非整数回退 `1`；`pgrep` 未设 `.rc` 时非空 `.out` 默认 `0` 否则 `1`，其余未设 `.rc` 有 `.out` 默认 `0` 否则 `1`）+ `<cmd>.out`/`.err`；全缺省返回 `rc=1` |
| `if_nameindex` | 每行一个网卡名，用于 L1 `EPERM` 遥测 |
| `api.{live,eperm,error,status,json}` | `api.live == "1"`（真调回环 URL）> `api.eperm` > `api.error` > `api.status`（默认 `200`，非整数按连接错误）+ `api.json`（非 live 且全缺时按连接错误） |
| `yaml_paths` / `yaml_eperm_paths` | 每行一路径；相对路径相对 `mock_dir` 解析 |
| `ports_open` / `ports.eperm` | `ports.eperm` 优先；`ports_open` 按空白/逗号拆分，`1..65535` 有效，空/非法 token 忽略 |

## 4. L1 / L2a / L2b / L2c / L3 探测规则与真值表

### 4.1 分层探测规则

1. **L1（流量接管，无 `pgrep`）**：每个系统命令各自包在 `try/except (subprocess.TimeoutExpired, OSError)`（超时 `2.0s`，命令查 `PATH` + `/sbin:/usr/sbin:/usr/bin:/bin`）。
   - `ifconfig` 匹配 `^(utun[0-9]+):.*<([^>]*)>` 同含 `UP` 与 `RUNNING` → `active_utuns`。
   - `netstat -rn -f inet`：`tun_via_198_18` 仅匹配 `dest == "198.18" or dest.startswith("198.18.") or dest.startswith("198.18/")` 且 `cols[1:]` 含任一 `active_utuns`；`tun_via_default` 仅匹配 `dest in ("default", "0/1", "128.0/1", "0.0.0.0/0")` 且 `cols[1:]` 含任一 `active_utuns`，**或** `route -n get default` 返回 `interface: <if>` 且 `<if>` 严格属于 `active_utuns`。遥测 `tun_active = bool(tun_via_198_18 or tun_via_default)`。
   - **无条件运行 `scutil --proxy`**：`HTTPEnable`/`HTTPSEnable`/`SOCKSEnable` 为 `1` 且 Proxy 满足 `_is_loopback_host` → `sysproxy_active`。
   - 触发 `PermissionError`/`EPERM`/`EACCES` 或 stderr 含 `Operation not permitted`/`Permission denied` 置 `eperm_l1=True`，采样 `socket.if_nameindex()` 得 `kernel_utun_present`（仅遥测）。
2. **L2a（回环 `/configs`）**：`ProxyHandler({})` + `_NoRedirectHandler` 零认证头 GET（`0.5s`/`65_536B`）。`mode` 仅接收 `isinstance(m, str)` 且 `.strip().lower()` 属于 `rule|global|direct|script`（否则 `None`）；`tun.enable` 仅接收 `type(v) is bool`（`"false"`/`0`/`1` 均作 `None`）；401/403 置 `api_auth_required=True`；`EPERM`/`EACCES` 置 `eperm_l2=True`。
3. **L2b（分块流式 YAML 与多候选冲突）**：
   - **单文件**：`os.open(..., O_RDONLY|O_NONBLOCK|O_NOFOLLOW|O_NOCTTY)` + `S_ISREG`。**仅** `PermissionError`/`OSError` 且 `errno in (EPERM, EACCES)`（或命中 `yaml_eperm_paths`）置 `eperm_l2=True`；`FileNotFoundError`/`ELOOP`/`ENXIO`/`EISDIR`/`ENOTDIR`/`!S_ISREG` 为中性缺失跳过，不置 `eperm_l2` 亦不置 `yaml_unverified_mode`；若常规文件在 open/fstat/read 遇非权限且非上述中性缺失的 `OSError`（如 `EIO`，`errno` 非 `EPERM`/`EACCES`），关 `fd`（若已开）、丢弃未见 `\n` 残行，保留此前完整行已解析的 `y_tun`，强制置 `y_truncated=True`、`yaml_unverified_mode=True`（不置 `eperm_l2`）并将 `y_mode` 归一为 `y_mode if y_mode in ("direct","rule","global","script") else "invalid"`，仍作为候选返回 `(y_mode, y_tun, False, True)` 纳入多候选与跨来源聚合（使已读 `y_tun=False` 保住 `cand_tun=False`，未读到 `False` 得 `cand_tun="truncated"`，绝不因读错消失或放行）。以固定 `8192B` 分块 `os.read(fd, min(8192, 262_144 - total_bytes))` 读入（绝不用 `readline()` 或无界 `read()`），结合 `st.st_size`（`os.fstat(fd)`）判定：仅在真实 EOF（`chunk==b""` 且 `total_bytes==st.st_size<=262_144`）解析无 `\n` 尾字节；若未达 EOF 已满 `262_144B`（`st.st_size>262_144`，丢弃第 `262_144B` 处截断残行不按完整行解析；或单行未见 `\n` 即达 `262_144B`），**或** 已解析 `500` 个 `\n` 结束行且仍有未读字节（`len(rem)>0` 或 `total_bytes<st.st_size`），立置 `y_truncated=True` 关 `fd`。全路径（含 EOF 无 `\n` 尾行与异常处理器）用字节前缀白名单（剥 `\r`、跳空行/`#`、查 `indent` 与 `b"mode:"`/`b"tun:"`/`b"enable:"`），严禁解码、缓存或输出 `secret:`、`authentication:`、`proxies:`、`proxy-providers:` 等无关行。明确区分 4 类顶层 `mode:` 结果：`"direct"`、有效 `("rule"|"global"|"script")`、`"invalid"`（解析到显式顶层 `mode:` 行但去引号小写值非四者之一，如 `mode: bogus` 或空 `mode:`）与 `None`（未出现顶层 `mode:` 行）。状态机：`indent==0` 重置 `in_tun=False, tun_child_indent=None`；`b"tun:"` 块头须冒号后仅可选空白/`#`（排除 `tun: null`）置 `in_tun=True`；`<128B` 内联流 `tun: { ... }` 剥 `{...}` 外尾注 `#` 后提取配对 `{...}`，并在花括号 `depth == 1` 且处于引号串之外逐项扫描顶层键值（忽略引号内 `"enable: true"` 及嵌套 `{ enable: true }`），仅匹配直接子键 `enable: true|false`（小写去引号）；`in_tun` 遇 `0 < indent < tun_child_indent` 重置，`indent == tun_child_indent` 剥配对引号与 `#` 尾注按小写 `true`/`false` 设 `y_tun`。仅在完整行解析后命中 `y_mode=="direct"` 或 `(y_mode in ("rule","global","script") and y_tun is not None)` 提前关 `fd`（`y_truncated=False`）。返回 `(y_mode, y_tun, y_perm, y_truncated)`。
   - **多候选（分离模式与 TUN 聚合）**：对每个**可读常规候选** `(y_mode,y_tun,False,y_truncated)`：① 按 **`False` > `"truncated"` > `True` > `None`** 立算单文件 TUN：`cand_tun = False if y_tun is False else ("truncated" if y_truncated else y_tun)`（故 `(y_mode=None,y_tun=True,y_truncated=True)` 得 `cand_tun="truncated"`）；② 若 `y_mode is None` 或 `y_mode=="invalid"`（覆盖缺 `mode:`、显式非法 `mode:` 或在 `mode:` 前截断），置 `yaml_unverified_mode=True`。双作用域（`mihomo-party`/`clash-party`）均先查 `work/config.yaml`：**仅当** `y_mode in ("direct","rule","global","script")` 跳同域 `mihomo.yaml`；否则（`y_mode in (None,"invalid")` 或 `EPERM`/缺失）保留已录 `cand_tun`/`yaml_unverified_mode`/`eperm_l2` 并续查同域 `mihomo.yaml`，**两域全扫**；Mock `yaml_paths` 非空时全项均作活跃候选扫描。跨**全可读候选**分离聚合：① `yaml_mode` 按 **`"direct"` > `"invalid"` > 首个 `("rule"|"global"|"script")` > `None`**；② `yaml_tun` 对全可读候选 `cand_tun`（不按 `y_mode` 过滤）按 **`False` > `"truncated"` > `True` > `None`** 聚合。返回 `(yaml_mode, yaml_tun, eperm_l2, yaml_unverified_mode)`。
4. **L3（端口与内核进程）**：TCP 探测 `127.0.0.1:7890`/`7897`（`0.3s`）得 `port_alive`；未通时执行 **`pgrep -x mihomo`**（独立 `try/except`，`2.0s`），`rc == 0 and bool(stdout.strip())` 得 `process_alive`；TCP `EPERM`/`EACCES` 或 `pgrep` `rc == 3` / stderr 含 `sysmon request failed|Cannot get process list|Operation not permitted|Permission denied` 置 `eperm_l3=True`。

### 4.1.4 跨来源合并规则（L2a 优先 + L2b 回退）

- **Case 1（`api_mode=="direct"`）**：立即跳过 L2b，`mode="direct"`，硬拒 `PROXY_DIRECT_MODE`。
- **Case 2（`api_mode in ("rule","global","script")` 且 `api_tun_enable is not None`）**：L2a 完整权威，**跳过 L2b**，`mode=api_mode`、`tun_enable=api_tun_enable`（旧盘 YAML 不覆写实时 UI）。
- **Case 3（`api_mode is None` 或 `api_mode in ("rule","global","script")` 且 `api_tun_enable is None`）**：当 L2a 收到 HTTP `200` 且其正文 JSON 对象解析失败或给出 `api_mode is None` 时记 `api_http200_unverified_mode=True`（`401`/`403`/非 `200`/网络错/`EPERM` 不置位）。跑 L2b 得 `(yaml_mode,yaml_tun,eperm_l2,yaml_unverified_mode)`：
  - `yaml_mode=="direct"` 无视 `api_mode` 硬拒 `PROXY_DIRECT_MODE`；
  - `yaml_eff_mode = None if yaml_mode=="invalid" else yaml_mode`；`mode = api_mode if api_mode is not None else yaml_eff_mode`；
  - `l2_unverified_mode = bool(yaml_unverified_mode or (api_http200_unverified_mode and yaml_eff_mode is None))`；
  - `tun_enable` 合 `api_tun_enable` 与 `yaml_tun` 按 **`False` > `"truncated"` > `True` > `None`**（注：`api(rule,tun=missing)` + 在 `mode:` 前截断的 `tun=true` YAML 得 `mode="rule",tun_enable="truncated"`，置 `clash_tun_active=False`）；
  - 特例：`api_mode` 有效、`api_tun_enable is None` 且 L2b 全遇 `EPERM` 或无截断下 `yaml_tun is None`，留 `mode=api_mode, tun_enable=None`。

### 4.2 真值表与无密钥摘要

1. 若 `mode == "direct"` → 硬拒绝 **`PROXY_DIRECT_MODE`**（返回 `1`）。
2. 计算有效 Clash TUN 接管 `clash_tun_active`：`False` 若 `tun_enable is False` 或 `tun_enable == "truncated"`；`True` 若 `tun_via_198_18`；`True` 若 `tun_via_default and tun_enable is True`；否则 `False`。
3. 门控合取：`steering_ok = bool(clash_tun_active or sysproxy_active)`；`mode_ok = (mode in ("rule", "global", "script")) or (mode is None and eperm_l2 and (not l2_unverified_mode) and tun_via_198_18)`（L2c 权限回退须满足 `not l2_unverified_mode`，防另一候选或 L2a/L2b 的 `EPERM` 洗白可读的缺失/非法/截断配置）；`l3_ok = bool(port_alive or process_alive or (eperm_l3 and tun_via_198_18))`。全真返回 `0`（`stdout` 零输出）；否则输出 `PROXY_INACTIVE_CONFIRM_REQUIRED: <无密钥摘要>` 返回 `1`。
4. **`<无密钥摘要>` 固定白名单格式**（禁输出任何原始 YAML/JSON/异常文本）：`tun19818=<0|1> tundflt=<0|1> clash_tun=<0|1> sysproxy=<0|1> mode=<rule|global|script|direct|unknown> tun_enable=<true|false|unknown|truncated> ports=<0|1> proc=<0|1> auth=<0|1> eperm=<0|1>/<0|1>/<0|1>`。

### 4.3 与 `steward/steward_lib/proxy_guard.py` 的有意演进差异

`steward/` 保持不动，本库相对 `proxy_guard.py` 的增强设计：错误码 `PROXY_DIRECT_MODE`（对应 `PROXY_MODE_DIRECT`）及 401/403 缺配置归 `PROXY_INACTIVE_CONFIRM_REQUIRED`（对应 `PROXY_MODE_UNVERIFIED`）；L2a 强制 `ProxyHandler({})` 并记录 `eperm_l2`；L1 无条件 `scutil --proxy` 且区分 `tun_via_198_18` / `tun_via_default` + `tun.enable`（含 `truncated` 保护）；L2b 覆盖 `mihomo-party` + `clash-party` 4 路径及分块截断检测；L3 识别 `pgrep -x mihomo` `rc=3`/stderr `EPERM`。

## 5. `codev-lib.sh` 集成与双 Shell 卫生

- **`codev_proxy_check` 顺序**：(1) `guard_mode="${CODEV_PROXY_GUARD:-auto}"`（`off` 纯内建 `return 0`；非法报脱敏 `PROXY_GUARD_INVALID_CONFIG` 返回 `1`）；(2) 仅捕获子 shell `stdout`（`local py_out="" py_rc=0; py_out=$( umask 077; codev_augment_subshell_path; ... ); py_rc=$?`，`stderr` 不捕获以便 `CODEV_ALLOW_DIRECT_ONCE=1` 横幅直通 `stderr`）。子 shell 内先 `py_bin=$(command -v python3 2>/dev/null || true)`；**仅当** `[ -z "$py_bin" ]` 或（`[ "$py_bin" = "/usr/bin/python3" ] && ! "$py_bin" -c 'import sys' >/dev/null 2>&1`）时用 `-c 'import sys' >/dev/null 2>&1` 依次试 `/opt/homebrew/bin/python3`、`/usr/local/bin/python3` 更新 `py_bin`；仍空或 `"$py_bin" -c 'import sys' >/dev/null 2>&1` 失败（含非 `/usr/bin/python3` 坏桩）即向 `stdout` 打印 `PROXY_PYTHON3_UNAVAILABLE: 未检测到可用 python3` 并退出 `1`。再 `export CODEV_PROXY_GUARD="$guard_mode" CODEV_PROXY_API_URL="${CODEV_PROXY_API_URL:-}" CODEV_ALLOW_DIRECT_ONCE="${CODEV_ALLOW_DIRECT_ONCE:-}" CODEV_PROXY_MOCK_DIR="${CODEV_PROXY_MOCK_DIR:-}"` 并执行 **`"$py_bin" - <<'CODEV_PROXY_PY'`**（禁用裸 `python3`）。`py_rc==0` 空 `stdout` 返回 `0`；`py_rc!=0` 若 `py_out` 非空（`PROXY_*`）则原样打至 `stdout`，否则兜底 `PROXY_INACTIVE_CONFIRM_REQUIRED: probe runtime error` 返回 `1`；(3) 校验 `CODEV_PROXY_API_URL`；(4) 校验 `CODEV_PROXY_MOCK_DIR`；(5) `CODEV_ALLOW_DIRECT_ONCE=="1"` 打 `stderr` 横幅退出 `0`；(6) L1–L3。
- **三处入口**：均设 `local proxy_why=""` 与 `${proxy_why:-PROXY_INACTIVE_CONFIRM_REQUIRED}` 兜底。`codev_bg_sandboxed`/`codev_bg_native` 在 `codev_prepare_call "$agent" || return 1` 后、先于 `CODEV_TO`/参数校验/`mktemp`/`▶`/`codev_run`/`codev_report` 拦截打 `⛔ $agent 未启动：...` 返回 `1`；`codev_probe` 在 `codev_sbox_gc` 后、CLI 循环前拦截打 `⛔ 外部评审代理预检未通过：...` 返回 `1`。

## 6. 文档同步与 `test-lib.sh` §52 测试矩阵

- **文档**：`codev/SKILL.md`（Step 0 遇阻停下 `AskUserQuestion`，禁编排器私设/持久化 `CODEV_ALLOW_DIRECT_ONCE=1`；L299 注明预检先于 `CODEV_TO` 跳过；L310 机制 C `⛔ 未启动` 遇代理预检拒止同样停下用 `AskUserQuestion` 请用户确认，绝不自行传 `CODEV_ALLOW_DIRECT_ONCE=1`）；`codev/references/agents.md`（表增 `codev_proxy_check`、更新三入口；L63 明确代理开关作 shell 前缀禁入 CLI `env`）；`codev/CHANGELOG.md` 追加。
- **`test-lib.sh`**：顶部 `export CODEV_PROXY_GUARD=off` 隔离 §1–§51；**§52**（显式设 `auto`/`clash_party`）：**52a** 开关、脱敏/截断、URL（`0.0.0.0`/控制符/尾冒号/剥 `user:pw@`）、`ALLOW_DIRECT_ONCE=1` 零 `stdout`+`stderr` 横幅、坏桩 `PROXY_PYTHON3_UNAVAILABLE`、非导出传递；**52b** `tun_via_198_18`/`sysproxy`/`direct`、负例 `198.180.0.0/16` 与 `128.0/10`、`tun_via_default`+`tun.enable`、`pgrep -x mihomo`；**52c** 401/403+缺失/FIFO/`ELOOP`、501 行 `tun.enable: false` 与单行 >256KB、向同一生产 YAML 读取函数注入 `EIO`（先读到 `tun.enable: false` 后抛 `EIO`，以及未读到 `tun` 即抛 `EIO`）搭完整 `rule+tun=true` 候选双排列在 `401` 与 `api(rule,tun=missing)`（固定无 `sysproxy`、`tun_via_198_18=1`、L3 活）下均拒、`tun.enable: true` 在前而 `mode: rule`/`mode: direct` 置于 **500 行上限后**及 **262,144B 字节上限后（`<500` 行）** 分别搭 `api(rule,tun=missing)` 与 `401` 无 `sysproxy` -> 拒、`[truncated(tun=true,mode越限),rule+tun=true]` 与 `[rule+tun=true,truncated(tun=true,mode越限)]` 在行上限与字节上限两种截断下无 `sysproxy` 均拒、`yaml_paths` `rule->direct`/`direct->rule`/`EPERM->direct`/冲突 `tun.enable` 及 `401` 下 `[mode: bogus,rule+tun=true]` 两排列均拒、JSON `bool`、`tun: { note: "enable: true", nested: { enable: true } }` -> `None` 与 `tun: { nested: { enable: true }, enable: false }` -> `False`、跨来源（`api(rule,tun=false)+yaml(rule,tun=true)->False`; `api(rule,tun=true)+yaml(direct)->pass`; `api(rule,tun=missing)+yaml(rule,tun=false)->False`; `api(rule,tun=missing)+yaml(direct)->PROXY_DIRECT_MODE`; `api(rule,tun=missing)+yaml(truncated)->"truncated"`; `api(mode=None,tun=false)+yaml(rule,tun=true)->False`）、无 `mode`（`api(rule,tun=missing)`+单无 `mode` 截断/`tun.enable: false` 无 `sysproxy` 拒；`yaml_paths` `[no-mode truncated,rule+tun=true]`、`[rule+tun=true,no-mode truncated]`、`[rule+tun=true,no-mode tun=false]` 三排列均拒）、`secret:`/尾行/JSON 未知键/URL 凭据零泄露；绑 `127.0.0.1:0` 取 `<port>` 测 `ProxyHandler({})` 与 302 拒跳，Seatbelt `bind` `EPERM`/`EACCES` 回退**同一生产 URL-opener** 对接注入 handler 验证；**52d** L2/L3 `EPERM` 仅认 `tun_via_198_18`，且在 `tun_via_198_18=1` 与 L3 活跃下：`401/403` + `[readable missing mode,EPERM]` 与 `[EPERM,readable missing mode]` 均拒、`401/403` + `[readable mode: bogus,EPERM]` 与 `[EPERM,readable mode: bogus]` 均拒、`L2a EPERM + readable missing/invalid YAML` 拒、`L2a HTTP 200 missing/invalid mode + L2b EPERM` 拒（对比纯 `401/EPERM + L2b EPERM + tun_via_198_18` 放行）；**52e** `codev_bg_*` 清陈旧 `PASS`、无沙盒无账本、`codev_probe` 不清 `out`、同 shell 连续两调验证单次前缀不泄漏。
