# codev-lib.sh — codev skill 的共享 shell 函数库
#
# 用法：本文件由 SKILL.md 的各 Bash 调用【source】，不直接执行。
#   Step 0 先建【会话专属目录】并把它拷进去：
#     CODEV_DIR=$(mktemp -d -t codev.XXXXXX); cp <SKILL_DIR>/bin/codev-lib.sh "$CODEV_DIR/codev-lib.sh"
#   此后每个（含后台）Bash 调用开头（<会话目录> = Step 0 打印的字面路径）：
#     CODEV_DIR=<会话目录>; source "$CODEV_DIR/codev-lib.sh"
#   —— 因为后台是独立 shell，变量/函数都不继承，靠每次 source 重新拿到这些函数；
#      CODEV_DIR 也必须每次用字面值重设（否则退回默认 /tmp）。
#
# 卫生规则（务必遵守，否则 source 进调用方 shell 会污染/中断它）：
#   - 不要 set -e / set -u / trap / 改 IFS / 改 PATH（umask 已收进各函数的子 shell，不外泄）。
#   - source 时【不执行任何命令】，只做函数定义 + CODEV_TO / CODEV_DIR / CODEV_TIMEOUT / CODEV_LEDGER / CODEV_FINDINGS 等赋值。
#   - 所有函数前缀 codev_、所有全局变量前缀 CODEV_。
#   - bash/zsh 通用：用 local/[ ]/"$@"，不用 bash 数组下标（注意 local 非 POSIX，仅保证 bash/zsh）。

# timeout 二进制探测（macOS 原生无 timeout，装 coreutils 才有 gtimeout）。
CODEV_TO=$(command -v timeout || command -v gtimeout || true)

# 输出/库文件的基目录 = 本次会话专属目录（Step 0 用 mktemp -d 建，每个后台调用开头用字面值
# `CODEV_DIR=<会话目录>` 前置）。好处：并发的两个 /codev run 不互相覆盖 out/err，
# 收尾 `chmod -R u+w "$CODEV_DIR"; rm -rf "$CODEV_DIR"`（母本是 a-w 的）也不会误删对方文件。
# ⚠️ 【不再默认 /tmp】。原来写 `${CODEV_DIR:-/tmp}`，漏设时三个后果都很严重（均实测）：
#   1) 母本变成固定的 /tmp/codev-master-repo，而 codev_repo_master 开头是【无条件复用】——
#      在 repoA 跑完再去 repoB 跑，repoB 的 agent 看到的是 repoA 的代码（实测 repoB 的
#      agent 只看到 secret_a.js、自己的 only_in_b.js 一个都没有）。既外泄 A 的代码，
#      又让 B 的评审整个建立在错误的树上，而 ▶ 行仍显示"只读仓库副本"，完全静默。
#   2) 文档里的收尾命令 `chmod -R u+w "$CODEV_DIR"; rm -rf "$CODEV_DIR"` 展开成对 /tmp 动手（实测展开结果）。
#   3) /tmp 是 1777，任何本地用户都能预先建好 /tmp/codev-master-repo 决定所有 agent 读到什么。
# 故改为【未设置就报错退出】：宁可让调用方立刻失败，也不能静默走上以上任一条。
if [ -z "${CODEV_DIR:-}" ]; then
  echo "FATAL: codev-lib.sh 需要先设 CODEV_DIR（本次会话专属目录，见 SKILL.md Step 0）" >&2
  echo "  正确用法：CODEV_DIR=<Step 0 打印的字面路径>; source \"\$CODEV_DIR/codev-lib.sh\"" >&2
  return 1 2>/dev/null || exit 1
fi
# 会话名（CODEV_DIR 的 basename）进账本第 2 列，codev_session_summary 按它汇总。它必须带 mktemp 的随机后缀：
# 2026-09-24 一个 worktree 会话为绕过宿主守卫用了固定目录 scratchpad/codev，账本里留下 4 行会话名 "codev"，跨会话不可区分。
# 只告警不拦：worktree 里 mktemp 也能用（mktemp -d "<scratchpad>/codev.XXXXXX"），见 SKILL Step 0。
case "$(basename "$CODEV_DIR")" in
  *.[A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9][A-Za-z0-9]*) ;;
  *) echo "⚠️ CODEV_DIR=$CODEV_DIR 不像 mktemp 生成的会话目录（缺随机后缀）：账本会话列将不可区分，建议 mktemp -d -t codev.XXXXXX 或 mktemp -d \"<scratchpad>/codev.XXXXXX\"" >&2 ;;
esac

# 沙盒模式：repo（默认，给只读仓库副本）| text（旧行为，纯空目录只喂提示词文本）。
CODEV_SANDBOX_MODE="${CODEV_SANDBOX_MODE:-repo}"
# 仓库副本体积闸门（KB）。超过就退回 text 模式，免得把巨型仓库整份拷进 /tmp。
# 必须校验成纯数字：闸门判断是 `[ "$sz" -gt "$CODEV_MAX_COPY_KB" ] 2>/dev/null`，非数字会让
# test 语法失败 → 整个 && 链为假 → 闸门【静默失效】，把任意大的仓库整份拷走（实测 abc 与空串
# 都直接放行）。故非法值一律退回默认并告警，不静默接受。
case "${CODEV_MAX_COPY_KB:-}" in
  '' ) CODEV_MAX_COPY_KB=512000 ;;
  *[!0-9]* )
    echo "⚠️ CODEV_MAX_COPY_KB='$CODEV_MAX_COPY_KB' 不是纯数字，已退回默认 512000 KB" >&2
    CODEV_MAX_COPY_KB=512000 ;;
esac
# 上限 1 GB：闸门无上限就能让母本构建拖过 codev_sbox_gc 的 60 分钟启发式（构建阶段没有 timeout 管）；
# GC 主要靠 owner pid 判活，这条只是双保险，顺带防误设成天文数字把磁盘拷满。
# 位数也要限：超过 2^63 的纯数字会让 [ -gt ] 本身报错被 2>/dev/null 吞掉，上限和后面的闸门一起静默失效
# （bash 放行一切；zsh 当浮点解析反而全挡）。18 位以内才交给 -gt。
if [ "${#CODEV_MAX_COPY_KB}" -gt 18 ] || [ "$CODEV_MAX_COPY_KB" -gt 1048576 ] 2>/dev/null; then
  echo "⚠️ CODEV_MAX_COPY_KB=$CODEV_MAX_COPY_KB 超过上限 1048576 KB（1 GB），已截到上限" >&2
  CODEV_MAX_COPY_KB=1048576
fi

# 单次 agent 调用的超时秒数。默认 600 只是"兜底真正卡死的进程"的安全网，不是能力上限——后台执行
# 本来就不受前台 300s 工具超时约束。核实型评审（要求 agent 进 ./repo 逐条核实、60+ 次工具调用）和
# 大文档任务实测经常撞 600s（codex/reasonix/codebuddy 都出过 124 零输出），这类任务在调用前
# `export CODEV_TIMEOUT=1200`。范围 60..3000：上限 3000（50 分钟）让 codev_sbox_gc 的"60 分钟"启发式对老版本
# 无 owner 标记的沙盒仍大致成立（现在主要靠 owner pid 判活）；非法值退回 600 并告警（同 CODEV_MAX_COPY_KB 的理由）。
case "${CODEV_TIMEOUT:-}" in
  '' ) CODEV_TIMEOUT=600 ;;
  *[!0-9]* )
    echo "⚠️ CODEV_TIMEOUT='$CODEV_TIMEOUT' 不是纯数字，已退回默认 600s" >&2
    CODEV_TIMEOUT=600 ;;
  * )
    # 位数守卫同 CODEV_MAX_COPY_KB：20 位数字让 bash 的 [ -lt ] 报错为假、原值穿透，timeout 收到天文数字 rc=125，agent 从未运行。
    if [ "${#CODEV_TIMEOUT}" -gt 18 ] || [ "$CODEV_TIMEOUT" -lt 60 ] || [ "$CODEV_TIMEOUT" -gt 3000 ]; then
      echo "⚠️ CODEV_TIMEOUT=$CODEV_TIMEOUT 超出 60..3000，已退回默认 600s" >&2
      CODEV_TIMEOUT=600
    fi ;;
esac

# 跨会话【近期结果账本】：每次 codev_report 追加一行 TSV（12 列：时间 会话 agent 模型 类别 rc 用时 提示词字节 输出字节 tokens 成本 备注），
# codev_probe 读它给每个 agent 标"近期 3 次结果"。解决的实测痛点：qoderclicn 额度死透、codebuddy 连续
# 429 后，下一会话仍按过期的默认组合把它们推荐上去、白跑一轮才发现。账本只记类别与字节数，不记内容。
CODEV_LEDGER="${CODEV_LEDGER:-${XDG_STATE_HOME:-$HOME/.local/state}/codev/ledger.tsv}"
# 发现台账：每条外部 agent 的发现一行（含 Claude 裁决与亲验结果），codev_stats 据此算每个 agent/模型的
# "声称 P1 里经亲验成立的比例"与"独家且成立"数——这才是选模型的依据，不是采纳条数（条数奖励产出多而泛的 agent）。
CODEV_FINDINGS="${CODEV_FINDINGS:-${XDG_STATE_HOME:-$HOME/.local/state}/codev/findings.tsv}"
# 意见与判断记录：每个 agent 对每个问题的【一条立场】一行（评审提出、判断裁决、自审复核各自成行）。
# 与发现台账的分工：findings.tsv 一条发现只有一行、只装 Claude 的最终裁决；协议 v2 允许多位判断者，
# "谁提出、谁采纳、谁存疑、各自给的级别和修法"在那里根本存不下，事后回看只剩一个合成结论。
# opinions.tsv 保留每位主体的原始立场，codev_opinions 按问题回放，并据此判断组是否真的达成一致。
CODEV_OPINIONS="${CODEV_OPINIONS:-${XDG_STATE_HOME:-$HOME/.local/state}/codev/opinions.tsv}"
# Clash Party 外部评审前置代理守卫配置（auto|clash_party|off；仅在 codev_proxy_check 调用时读取生效，source 阶段零外部命令）。
CODEV_PROXY_GUARD="${CODEV_PROXY_GUARD:-auto}"
CODEV_PROXY_API_URL="${CODEV_PROXY_API_URL:-http://127.0.0.1:9090}"

# codev_run <cmd...> — 超时封装。取代 `$TP <cmd>` 变量前缀：
# zsh 不对无引号变量做词拆分，`$TP cmd`（TP="/path/timeout 600"）会被当成名为
# 「timeout 600」的单个文件执行而失败；用函数 + "$@" 传参，bash/zsh 都对。
# CODEV_TIMEOUT（默认 600s）只兜底真正卡死的进程——慢模型靠【后台执行】跑完，不受前台 300s 约束；核实型评审可调到 1200。
# -k 15：先发 TERM、15 秒后补 KILL。不加的话 trap 了 SIGTERM 的 CLI（Node/Python 的优雅退出处理器）
# 会活过 CODEV_TIMEOUT，超时就成了摆设（GC 已按 owner pid 判活，不会因此误删活沙盒，但进程会一直挂着）。
# 仅在 agent 启动子 shell 内补齐非交互环境常缺的标准 PATH 目录（绝不在 source 时污染调用方 shell）。
codev_augment_subshell_path() {
  local extra="" d="" rest="${CODEV_EXTRA_PATHS:-}"
  while [ -n "$rest" ]; do
    d="${rest%%:*}"
    if [ "$d" = "$rest" ]; then rest=""; else rest="${rest#*:}"; fi
    [ -n "$d" ] && [ -d "$d" ] || continue
    case ":${PATH:-}:${extra}:" in
      *":$d:"*) ;;
      *) extra="${extra:+$extra:}$d" ;;
    esac
  done
  for d in "/opt/homebrew/bin" "/usr/local/bin" "/opt/homebrew/opt/coreutils/libexec/gnubin" "/usr/local/opt/coreutils/libexec/gnubin" "${HOME:-}/.local/bin" "${HOME:-}/.npm-global/bin" "${HOME:-}/.bun/bin"; do
    [ -n "$d" ] && [ -d "$d" ] || continue
    case ":${PATH:-}:${extra}:" in
      *":$d:"*) ;;
      *) extra="${extra:+$extra:}$d" ;;
    esac
  done
  [ -n "$extra" ] && PATH="${PATH:+$PATH:}$extra"
  export PATH
}

codev_run() {
  if [ -n "$CODEV_TO" ]; then "$CODEV_TO" -k 15 "$CODEV_TIMEOUT" "$@"; else "$@"; fi
}

# codev_classify <agent> <rc> <outfile> <errfile> — 把一次调用归成一个类别（只输出类别名）：
#   timeout | quota | auth | turns | error | empty | ok
# 为什么不能只看退出码（均为实测事故）：
#   - qoderclicn 额度耗尽时把 "You've reached your credit usage limit" 打到【stdout】且 exit 0
#     → 旧逻辑判 ✔，那句话会被当成评审逐字呈现；
#   - codex 撞用量上限时 stdout 空、错误行在 1MB stderr 的【尾部】（头 5 行只是 banner）；
#   - codebuddy 429 的错误串里带【重置时间】，不显示出来用户就得自己翻 err 文件；
#   - reasonix "context canceled"、codebuddy "Max turns (N) exceeded" 都是 stdout 空 + 一行 stderr。
# 误报防护：stdout 只在【很短】（<600 字节）时才拿去匹配额度模式——正常评审正文里出现 "quota"/"429"
# （比如被评审的代码就是限流模块）不该被误判；stderr 只看 codev_err_lines 抽出的"错误行"（按 agent 区分格式，
# codex 只认它自己的 `ERROR:` 行），不扫 codex 回显的提示词、源码和文件清单。
codev_classify() {
  local agent="$1" rc="$2" out="$3" err="$4" osz=0 short="" short_clean="" errlines="" c="" esc=""
  [ -s "$out" ] && osz=$(wc -c < "$out" | tr -d ' ')
  errlines=$(codev_err_lines "$err" "$agent")
  # 124 = timeout 发 TERM 后退出；137 = 子进程 trap 了 TERM、-k 补 KILL 后退出（timeout 自身也回 137）。
  # 特例：CLI 内部对 503/429 持续重试直到撞超时且无任何正文输出（如 gemini streamWithRetries 10 次 high demand 跑满 1800s），
  # 根因是上游过载/限流而非提示词过大，归入 quota 免得误导调用方继续调高 CODEV_TIMEOUT 白等。
  if [ "$rc" = "124" ] || [ "$rc" = "137" ]; then
    if [ "$osz" -eq 0 ] && [ "$(codev_match_class "$errlines" err)" = quota ]; then echo quota; return 0; fi
    echo timeout; return 0
  fi
  [ "$osz" -gt 0 ] && [ "$osz" -lt 600 ] && short=$(cat "$out" 2>/dev/null)
  # ① 很短的 stdout 本身就是错误串（qoderclicn 额度、某些 CLI 把登录/网络/HTTP 错误打到 stdout）→ 按其类别。
  #    但【像评审结论的短回复】不走这条：consult/quick 模式下 "LGTM. No P1. The 401 handling is correct."
  #    也不到 600 字节，光靠额度/鉴权关键词会把有效评审判成 auth/quota 丢掉，还进账本记它一次失败。
  #    结论标记（PASS/FAIL/LGTM/P0-P3/✔/结论/发现/Markdown 标题）是错误串里绝不会出现的东西。
  if [ -n "$short" ] && ! printf '%s' "$short" | grep -qE '(^|[^A-Za-z])(PASS|FAIL|LGTM|P[0123])([^A-Za-z]|$)|✔|结论|发现|^#'; then
    esc=$(printf '\033')
    short_clean=$(printf '%s' "$short" | LC_ALL=C sed -E "s#${esc}\[[0-9:;<=>?]*[ -/]*[@-~]##g")
    # ①a 短 stdout 本身【就是一句错误】（按句式认，不按词认）：以 `API Error` / `ERROR:` / `Error:` / `402:` /
    #    `status 402:` / 网络连接错误开头，或整段只是 "service/model/server is (currently) unavailable/overloaded"。
    #    这类才启用过载词（503/529/overloaded）——"连接池 overloaded 时返回 503" 这种讨论过载的正常短回复不是错误句式，不受影响。
    if printf '%s' "$short_clean" | tr '\n' ' ' | grep -qiE '^[[:space:]]*(the )?(service|model|server|api|upstream)( is| has been)? (currently |temporarily )?(unavailable|overloaded)[.!]?[[:space:]]*$'; then
      echo quota; return 0
    fi
    if printf '%s\n' "$short_clean" | grep -qE '^[[:space:]]*(\[?API Error|ERROR:|Error:|error:|FATAL:|fatal:|panic:|Traceback |Exception:|\{"error":|402:([^0-9]|$)|[45][0-9]{2}( [^[:space:]]|$)|status:? [45][0-9]{2}([^0-9]|$)|(getaddrinfo (ENOTFOUND|EAI_AGAIN)|ECONNREFUSED|ECONNRESET|ETIMEDOUT|ENETUNREACH|socket hang up|fetch failed|request failed|network error|connection (refused|reset|closed|timed out)|unexpected EOF|TLS handshake timeout|inference\.[^[:space:]]*failed))'; then
      c=$(codev_match_class "$short_clean" err); [ -n "$c" ] && { echo "$c"; return 0; }
      echo error; return 0
    fi
    c=$(codev_match_class "$short_clean"); [ -n "$c" ] && { echo "$c"; return 0; }
    # 短 stdout 无结论标记且 stderr 含错误行（即使进程 exit=0，如截断开场白后 stderr 报错）→ 按 stderr 错误行归类
    if [ -n "$errlines" ]; then
      c=$(codev_match_class "$errlines" err); [ -n "$c" ] && { echo "$c"; return 0; }
      echo error; return 0
    fi
  fi
  # ①' 长 stdout（≥600 字节）不能一律放行：额度/登录页也可能是一整页 HTML/说明文（三轮评审都提了这条）。
  #    但也不能用 ① 的宽模式：consult 式的长散文回答里讨论 "429 / rate limit" 很正常、又没有 P 级/标题标记，
  #    会被误杀成 quota（第 4 轮自查实测 860 字节散文 → quota）。所以三条同时成立才判：
  #    【全文】无评审结论标记、【开头 600 字节】命中【强】错误短语（不设总长上限：5KB 的 HTML 额度页也见过）——
  #    只认"用量/额度已耗尽、请登录、密钥无效"这类整句，不认 rate limit / 429 / 401 / authentication 这类可能出现在正文里的词。
  if [ "$osz" -ge 600 ] && ! grep -qE '(^|[^A-Za-z])(PASS|FAIL|LGTM|P[0123])([^A-Za-z]|$)|✔|结论|发现|^#' "$out" 2>/dev/null; then
    # 只认整句：评审限流模块的散文里也会出现 "usage limit" / "quota limit" 这种词，要的是 "you've reached your usage limit" 这种句子。
    if head -c 600 "$out" 2>/dev/null | grep -qiE "(you('ve|’ve| have)|has been|have been) (reached|exceeded|hit) (your |the )?([A-Za-z0-9 _-]{0,30} )?(usage|credit|quota|rate|request) limit|credit usage limit|quota (has been )?exceeded|额度(已)?(用尽|耗尽|不足)|insufficient (balance|credit|funds)|resource.?exhausted|upgrade your (subscription|plan)"; then echo quota; return 0; fi
    if head -c 600 "$out" 2>/dev/null | grep -qiE 'not logged in|please (log ?in|login)|invalid api key|login (required|expired)|登录已过期|认证失败|请先登录'; then echo auth; return 0; fi
  fi
  # ② stdout 为空：stderr 错误行决定类别；没有错误行且 rc=0 → empty。
  if [ "$osz" -eq 0 ]; then
    c=$(codev_match_class "$errlines" err); [ -n "$c" ] && { echo "$c"; return 0; }
    if [ "$rc" != "0" ] || [ -n "$errlines" ]; then echo error; else echo empty; fi
    return 0
  fi
  # ③ stdout 有内容但进程非零退出：kimi / grok 等会在工具调用前先向 stdout 吐一句开场白（如 "• 我先读 spec 全文…"），
  #    中途撞 429/403 用量上限或鉴权失败向 stderr 报错并以 rc≠0 退出。只要 stdout 尚未产出评审结论标记，优先按 stderr 错误行归类。
  if [ "$rc" != "0" ]; then
    if ! grep -qE '(^|[^A-Za-z])(PASS|FAIL|LGTM|P[0123])([^A-Za-z]|$)|✔|结论|发现|^#' "$out" 2>/dev/null; then
      c=$(codev_match_class "$errlines" err); [ -n "$c" ] && { echo "$c"; return 0; }
    fi
    echo error; return 0
  fi
  # ④ stdout 有正文且 rc=0：即使 stderr 有额度错误也算 ok（正文可能只是被截断——codev_report 会附警告让人核对），
  #    不能把已经产出的评审整份作废。
  echo ok
}

# codev_match_class <text> [err] — 文本命中已知致命模式时输出 quota / auth / turns，否则输出空串。
# 第二参数为 err 时（文本来自 stderr 错误行）额外认上游过载：503/529/overloaded/"currently unavailable"/
# "experiencing high demand" 归 quota（额度/限流/过载），处置完全一样——本轮无效、不呈现、稍后重试或换家补位。
# 9/11-9/25 实测 gemini 7 次调用 4 次撞 503、self 子 agent 撞 529 Overloaded，旧版都判成 error/empty。
# 过载词只在调用方确认文本是【错误句式】时启用：stderr 错误行，或以错误前缀开头 / 整段只是"服务不可用"的短 stdout
# （见 codev_classify ①a）；"连接池 overloaded 时返回 503" 这类讨论过载的正常短回复不能被判成 quota。
codev_match_class() {
  local t="$1" over=''
  [ -n "$t" ] || return 0
  [ "${2:-}" = err ] && over='|overloaded|currently unavailable|experiencing high (demand|traffic|load)|(^|[^0-9])(503|529)([^0-9]|$)'
  if printf '%s' "$t" | grep -qiE "usage limit|rate limit|free tier (rate )?limit|credit usage|quota|额度|频率限制|too many requests|insufficient[_ ](balance|credit|funds)|resource.?exhausted|(you('ve|’ve| have)|has been|have been) (reached|exceeded|hit) (your |the )?([A-Za-z0-9 _-]{0,30} )?(usage|credit|quota|rate|request)? ?limit|(please )?retry in [0-9]+(\.[0-9]+)? ?(ms|s|m|h|sec|min)|try again in [0-9]+|(^|[^0-9])(429|402)([^0-9]|\$)$over"; then
    echo quota; return 0
  fi
  if printf '%s' "$t" | grep -qiE 'unauthorized|not logged in|please (log ?in|login)|invalid api key|authentication|missing_credential|no api key|oauth refresh failed|token (has )?expired|re-authenticate|refresh token.*(invalid|expired|revoked)|provider\.auth_error|upgrade your plan|does not have access to|鉴权|认证失败|登录已过期|(^|[^0-9])401([^0-9]|$)'; then
    echo auth; return 0
  fi
  if printf '%s' "$t" | grep -qiE 'max turns'; then echo turns; return 0; fi
  return 0
}

# codev_err_lines <errfile> [agent] — 从 stderr 里抽"错误行"（最多 6 行），格式按 agent 区分：
# - codex：stderr 是工具轨迹，会把带行号的源码（`354  void qc…`、`12: const s = "Max turns";`）、YAML/JSON 夹具
#   （`status: 503`、`  error: "quota",`）原样回显，9/11-9/25 七个会话 35 次"✔ 但 stderr 含错误行"全是这种假警告。
#   它自己的运行错误一律是【行首、不缩进、全大写】的 `ERROR: …`（ntms 归档里全部 12 条 usage limit 都是这个格式），
#   所以对 codex 只认这一种，外加 Claude 系的 `API Error` 行。
# - 其它 agent：
#   · `ERROR/Error/error/错误/FATAL/panic` 前缀行；
#   · `API Error 529 …` / `API Error: 529 {…}`（Claude Code 真实格式带冒号）/ `[API Error: {…}]`（gemini 包装）；
#   · 单行 JSON 错误体 `{"error":{"code":503,…}}`（gemini）——只认行首就是 `{"error"`，不认任意位置的 `"code": NNN`
#     （那会把成功 JSON 与源码里的夹具也抽出来）；
#   · 4xx/5xx 状态行：数字后是【一个空格再接内容】或行尾（`401 {"error":…}`、`403 - Forbidden`、`429 (Too Many…)`、
#     `429 您的使用量…`），不认 `413:  const x` 这种"行号 + 冒号"的源码回显；`status: 4xx/5xx` 行；
#   · `context canceled` 只认出现在行尾（reasonix 实际是 `错误： context canceled`），`Max turns (N) exceeded` 要带括号数字
#     ——源码里的字符串字面量 `"context canceled";` / `"Max turns"` 不算。
codev_err_lines() {
  local err="$1" agent="${2:-}" pat esc
  [ -s "$err" ] || return 0
  esc=$(printf '\033')
  if [ "$agent" = codex ]; then
    pat='^ERROR:[[:space:]]|^[[:space:]]*\[?API Error:?[[:space:]]'
    LC_ALL=C sed -E "s#${esc}\[[0-9:;<=>?]*[ -/]*[@-~]##g" "$err" 2>/dev/null | grep -aE "$pat" | tail -n 6
  else
    pat='^[[:space:]]*(ERROR|Error|error|Err|错误|FATAL|fatal|panic)[:：[:space:]]|^[[:space:]]*\[?API Error:?[[:space:]]|^[[:space:]]*Attempt [0-9]+ failed:[[:space:]]|^[[:space:]]*\{"error":|^[[:space:]]*402:([^0-9]|$)|^[[:space:]]*[45][0-9]{2}( [^[:space:]]|$)|^[[:space:]]*status:? [45][0-9]{2}([^0-9]|$)|^[[:space:]]*dsh:[[:space:]]|[Yy]ou('\''ve|’ve| have) (reached|exceeded|hit) (your |the )?[^.!?\n]{0,60}limit|[Pp]lease retry in [0-9]|OAuth refresh failed|provider\.auth_error|Upgrade your plan|does not have access to|context canceled[[:space:]]*$|[Mm]ax turns \([0-9]+\) exceeded'
    LC_ALL=C sed -E "s#${esc}\[[0-9:;<=>?]*[ -/]*[@-~]##g" "$err" 2>/dev/null | grep -aE "$pat" | grep -avE '^[[:space:]]*dsh:[[:space:]]*reasoning:' | tail -n 6
  fi
}

# codev_tokens <agent> — 能拿到才输出 "tokens N"（拿不到输出空串，调用方省略该字段，绝不编造）：
#   codex   : stderr 末尾的 "tokens used" 下一行；
#   reasonix: 调用时带 --metrics "$CODEV_DIR/codev-metrics-reasonix.json"（实测 v1.35 可用），
#             取 prompt_tokens + completion_tokens。
# Claude-Code 系 CLI（codebuddy 等）用 `--output-format json` 时，stdout 是一个消息数组，
# 末元素 type=result 同时带 .result（正文）、.usage（token）、.total_cost_usd（成本）。
# 这里把正文还原回 codev-out-<agent>.txt，并把用量归一化成 metrics JSON——复用 codev_tokens /
# codev_cost 既有的解析路径，不必为每个 CLI 各写一套提取器。
# 先保存计量与状态，再替换正文；保存失败保留原始 JSON 供重试，不能把失败误报为完成。
# 必须在 codev_classify 之前调用：JSON 包着的正文会让 classify 的结论标记/错误短语判据失准。
codev_unwrap_result() {
  local agent="$1" out="$CODEV_DIR/codev-out-$1.txt" m="$CODEV_DIR/codev-metrics-$1.json" result_state="$CODEV_DIR/codev-result-$1.json" unwrap_rc
  [ -s "$out" ] || return 0
  if [ ! -e "$result_state" ] && ! LC_ALL=C grep -qE '^[[:space:]]*(\[|\{)' "$out"; then return 0; fi
  command -v python3 >/dev/null 2>&1 || return 12
  if python3 - "$out" "$m" "$result_state" <<'CODEV_UNWRAP_PY' >/dev/null 2>&1
import json, os, sys, hashlib, tempfile
out, mfile, statefile = sys.argv[1:]
with open(out, "rb") as f:
    original = f.read()
if os.path.exists(statefile):
    try:
        with open(statefile, encoding="utf-8") as f:
            state = json.load(f)
        if not isinstance(state, dict) or state.get("version") != 1 or state.get("status") not in (0, 10, 11) or not isinstance(state.get("sha256"), str):
            raise ValueError("invalid result state")
    except (OSError, ValueError, TypeError):
        raise SystemExit(11)
    if state["sha256"] == hashlib.sha256(original).hexdigest():
        raise SystemExit(state["status"])
d = None
try:
    d = json.loads(original)
except (ValueError, UnicodeError):
    d = None
last = d[-1] if isinstance(d, list) and d else d
if isinstance(last, dict) and last.get("type") == "result":
    text = last.get("result")
    subtype = last.get("subtype", "")
    if not isinstance(subtype, str):
        raise SystemExit(11 if last.get("is_error") is True else 12)
    failed = last.get("is_error") is True or subtype.startswith("error")
    failure_status = (10 if "max_turns" in subtype else 11) if failed else 0
    if failed and (text is None or text == ""):
        text = subtype or "structured result reports an error"
    if not isinstance(text, str) or not text.strip():
        raise SystemExit(failure_status or 12)
    u = last.get("usage") or {}
    if not isinstance(u, dict):
        raise SystemExit(failure_status or 12)  # 保留原文，但不能丢失已识别的失败状态
    model_name = last.get("model") if isinstance(last.get("model"), str) else ""
    model_name = model_name.strip()
    if not model_name and isinstance(last.get("modelUsage"), dict):
        mu_keys = [k.strip() for k in last["modelUsage"].keys() if isinstance(k, str) and k.strip()]
        if mu_keys:
            model_name = sorted(mu_keys)[0]
    if not model_name and isinstance(d, list):
        for item in d:
            if isinstance(item, dict):
                mc = item.get("model")
                if not mc and isinstance(item.get("message"), dict):
                    mc = item["message"].get("model")
                if isinstance(mc, str) and mc.strip():
                    model_name = mc.strip()
    c_read = u.get("cache_read_input_tokens")
    c_create = u.get("cache_creation_input_tokens")
    c_direct = u.get("cached_tokens")
    cached_val = None
    br_parts = [v for v in (c_read, c_create) if type(v) is int and v >= 0]
    if br_parts:
        cached_val = sum(br_parts)
    elif type(c_direct) is int and c_direct >= 0:
        cached_val = c_direct
    # 缺失计量写 null，codev_metric 不会把它当作完整总计。
    metrics = {
        "prompt_tokens": u.get("input_tokens"),
        "completion_tokens": u.get("output_tokens"),
        "cost": last.get("total_cost_usd"),
        "currency": "USD",
    }
    if cached_val is not None:
        metrics["cached_tokens"] = cached_val
    if model_name:
        metrics["model"] = model_name
else:
    # 尝试解析 dsh --json 产出的 NDJSON 事件流
    try:
        raw_text = original.decode("utf-8")
    except UnicodeError:
        raise SystemExit(3)
    nd_lines = [ln for ln in raw_text.splitlines() if ln.strip()]
    if not nd_lines:
        raise SystemExit(3)
    events = []
    dsh_types = {"session", "status", "thinking", "text", "tool_call", "tool_result", "final", "error"}
    for ln in nd_lines:
        try:
            ev = json.loads(ln)
        except ValueError:
            raise SystemExit(3)
        if not isinstance(ev, dict) or ev.get("type") not in dsh_types:
            raise SystemExit(3)
        events.append(ev)
    has_session = any(e.get("type") == "session" and isinstance(e.get("sessionId"), str) for e in events)
    single_err = len(events) == 1 and events[0].get("type") == "error" and isinstance(events[0].get("message"), str)
    if not (has_session or single_err):
        raise SystemExit(3)

    in_sum = 0
    out_sum = 0
    cached_sum = 0
    have_cached = False
    have_usage = False
    usage_valid = True
    bad_usage = False
    has_err_event = False
    err_msgs = []
    turn_ends = []
    finals = []
    dsh_model = ""
    for e in events:
        et = e.get("type")
        m_ev = e.get("model")
        if not m_ev and isinstance(e.get("config"), dict):
            m_ev = e["config"].get("model")
        if isinstance(m_ev, str) and m_ev.strip():
            dsh_model = m_ev.strip()
        if et == "error":
            has_err_event = True
            if isinstance(e.get("message"), str) and e["message"].strip():
                err_msgs.append(e["message"].strip())
        elif et == "status":
            ph = e.get("phase")
            if ph == "step_end" and "usage" in e:
                u = e.get("usage")
                if not isinstance(u, dict):
                    bad_usage = True
                else:
                    it = u.get("inputTokens")
                    ot = u.get("outputTokens")
                    if type(it) is int and it >= 0 and type(ot) is int and ot >= 0:
                        in_sum += it
                        out_sum += ot
                        have_usage = True
                    else:
                        usage_valid = False
                    ct = u.get("cachedTokens") if "cachedTokens" in u else (
                        u.get("cached_tokens") if "cached_tokens" in u else u.get("cacheReadInputTokens")
                    )
                    if type(ct) is int and ct >= 0:
                        cached_sum += ct
                        have_cached = True
            elif ph == "turn_end":
                turn_ends.append(e)
        elif et == "final":
            finals.append(e)

    bad_turn = bool(turn_ends) and (
        not isinstance(turn_ends[-1].get("reason"), dict)
        or turn_ends[-1]["reason"].get("kind") != "completed"
    )
    failed = has_err_event or bad_turn or not finals
    failure_status = 11 if failed else 0
    if bad_usage:
        raise SystemExit(failure_status or 12)

    text = ""
    if finals and isinstance(finals[-1].get("text"), str):
        text = finals[-1]["text"]
    if failed and not text.strip():
        err_desc = ""
        if turn_ends and isinstance(turn_ends[-1].get("reason"), dict):
            err_obj = turn_ends[-1]["reason"].get("error")
            if isinstance(err_obj, dict):
                c_str = err_obj.get("code")
                m_str = err_obj.get("message")
                if isinstance(c_str, str) and isinstance(m_str, str):
                    err_desc = f"{c_str}: {m_str}"
                elif isinstance(m_str, str):
                    err_desc = m_str
        if not err_desc and err_msgs:
            err_desc = err_msgs[-1]
        text = err_desc or "dsh structured stream reports an error"
    if not isinstance(text, str) or not text.strip():
        raise SystemExit(failure_status or 12)

    if have_usage and usage_valid:
        metrics = {
            "prompt_tokens": in_sum,
            "completion_tokens": out_sum,
            "cost": None,
            "currency": "?",
        }
        if have_cached:
            metrics["cached_tokens"] = cached_sum
        if dsh_model:
            metrics["model"] = dsh_model
    else:
        metrics = {"model": dsh_model} if dsh_model else {}

def save_json(dest, data):
    fd, pending = tempfile.mkstemp(prefix=".codev-result-", dir=os.path.dirname(dest))
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f)
        os.replace(pending, dest)
    finally:
        if os.path.exists(pending):
            os.unlink(pending)

tmp = out + ".unwrap"
try:
    # 不可先解包再保存计量：一旦保存失败，原始 usage 就会丢失，重复 report 也无从恢复。
    if any(metrics.get(k) is not None for k in ("prompt_tokens", "completion_tokens", "cost", "model", "cached_tokens")):
        save_json(mfile, metrics)
    # 状态仍先于正文提交，重复 report 不会丢掉原始失败标记。
    state = {"version": 1, "sha256": hashlib.sha256(text.encode("utf-8")).hexdigest(), "status": failure_status}
    save_json(statefile, state)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, out)         # 原子替换，半截文件不会被 agent 读到
except OSError:
    raise SystemExit(failure_status or 12)
raise SystemExit(failure_status)
CODEV_UNWRAP_PY
  then return 0
  else unwrap_rc=$?; fi
  # 3=普通文本；10/11=已知结构化失败；其它异常=未能验证/保存，均不能当作成功。
  case "$unwrap_rc" in 3) return 0;; 10|11) return "$unwrap_rc";; *) return 12;; esac
}

# codev_metric <agent> <tokens|cost|model|cached_tokens> — 只解析完整 JSON 的顶层计量；缺项、坏类型或无 Python 时不猜总量。
codev_metric() {
  [ -s "$CODEV_DIR/codev-metrics-$1.json" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$CODEV_DIR/codev-metrics-$1.json" "$2" <<'CODEV_METRIC_PY' 2>/dev/null || true
import json, sys, re
from decimal import Decimal
try:
    with open(sys.argv[1], encoding="utf-8") as f:
        data = json.load(f, parse_float=Decimal)
    if not isinstance(data, dict):
        raise ValueError("metrics must be an object")
    if sys.argv[2] == "tokens":
        a, b = data.get("prompt_tokens"), data.get("completion_tokens")
        if type(a) is int and type(b) is int and a >= 0 and b >= 0:
            print(a + b, end="")
    elif sys.argv[2] == "cached_tokens":
        ct = data.get("cached_tokens")
        if type(ct) is int and ct >= 0:
            print(ct, end="")
    elif sys.argv[2] == "model":
        m = data.get("model")
        if isinstance(m, str) and m.strip():
            print(m.strip(), end="")
    elif sys.argv[2] == "cost":
        c, currency = data.get("cost"), data.get("currency") or "?"
        if type(c) in (int, Decimal) and Decimal(c).is_finite() and c >= 0 and isinstance(currency, str) and re.fullmatch(r"[A-Za-z]{3}|\?", currency):
            formatted = f"{c:.3f}"
            if not (currency == "?" and formatted == "0.000"):
                print(f"{formatted} {currency}", end="")
except (OSError, ValueError, TypeError, ArithmeticError):
    pass
CODEV_METRIC_PY
}

# 从 Antigravity transcript.jsonl 按 step_index 去重抽取 token 或 model。
codev_agy_transcript_metric() {
  local cid="$1" field="${2:-tokens}" root="${CODEV_AGY_BRAIN_DIR:-${HOME:-}/.gemini/antigravity-cli/brain}" tfile=""
  case "$cid" in ''|*/*|*..*) return 0;; esac
  case "$cid" in *[!A-Za-z0-9._-]*) return 0;; esac
  tfile="$root/$cid/.system_generated/logs/transcript.jsonl"
  [ -s "$tfile" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$tfile" "$field" <<'CODEV_AGY_TX_PY' 2>/dev/null || true
import json, sys
steps = {}
order = []
anon = 0
last_model = ""
try:
    with open(sys.argv[1], encoding="utf-8", errors="replace") as f:
        for ln in f:
            ln = ln.strip()
            if not ln:
                continue
            try:
                ev = json.loads(ln)
            except ValueError:
                continue
            if not isinstance(ev, dict) or ev.get("type") != "PLANNER_RESPONSE":
                continue
            raw_step = ev.get("step_index")
            if raw_step is not None and not isinstance(raw_step, bool):
                try:
                    sk = f"s:{int(raw_step)}"
                except (TypeError, ValueError):
                    anon += 1
                    sk = f"anon:{anon}"
            else:
                anon += 1
                sk = f"anon:{anon}"
            try:
                inp = max(0, int(ev.get("input_tokens") or 0))
                cr = max(0, int(ev.get("cache_read_tokens") or 0))
                cc = max(0, int(ev.get("cache_creation_tokens") or ev.get("cache_creation_input_tokens") or 0))
                out = max(0, int(ev.get("output_tokens") or 0))
            except (TypeError, ValueError):
                continue
            if sk not in steps:
                order.append(sk)
            steps[sk] = inp + cr + cc + out
            m = ev.get("model")
            if isinstance(m, str) and m.strip():
                last_model = m.strip()
    if sys.argv[2] == "tokens":
        tot = sum(steps[k] for k in order)
        if tot > 0:
            print(tot, end="")
    elif sys.argv[2] == "model" and last_model:
        print(last_model, end="")
except OSError:
    pass
CODEV_AGY_TX_PY
}

codev_tokens() {
  local agent="$1" err="$CODEV_DIR/codev-err-$1.txt" n="" v="" cid=""
  # 编排器直接告知的用量：子 agent（G1 check / G2 self）没有 CLI、拿不到 metrics 文件，
  # 用量只有编排器手里有。与 codev_model_of 的 CODEV_MODEL_<agent> 同一范式。
  # agent 名先过白名单再 eval（同 codev_model_of），防注入；值必须全是数字才采信。
  case "$agent" in *[!A-Za-z0-9_]*|'') ;; *) eval "v=\${CODEV_TOKENS_$agent:-}";; esac
  case "$v" in ''|*[!0-9]*) ;; *) printf 'tokens %s' "$v"; return 0;; esac
  case "$agent" in
    codex)
      n=$(grep -aiA1 'tokens used' "$err" 2>/dev/null | tail -n 1 | tr -cd '0-9') ;;
    *) n=$(codev_metric "$agent" tokens) ;;
  esac
  if [ -z "$n" ]; then
    case "$agent" in *[!A-Za-z0-9_]*|'') ;; *) eval "cid=\${CODEV_AGY_CONV_$agent:-}";; esac
    [ -n "$cid" ] && n=$(codev_agy_transcript_metric "$cid" tokens)
  fi
  [ -n "$n" ] && printf 'tokens %s' "$n"
  return 0
}

# codev_model_of <agent> — 该次调用的模型名：优先环境变量 CODEV_MODEL_<agent>；其次会话内落盘的
# $CODEV_DIR/<agent>-model（跨 subshell 不失真）；其次 codex stderr banner 的 "model: xxx" 行、
# metrics JSON 或 CODEV_AGY_CONV_<agent>；都没有输出 unknown。
codev_model_of() {
  local agent="$1" v="" cid=""
  case "$agent" in *[!A-Za-z0-9_-]*|'') echo unknown; return 0;; esac
  case "$agent" in *[!A-Za-z0-9_]*|'') ;; *) eval "v=\${CODEV_MODEL_$agent:-}";; esac
  if [ -z "$v" ] && [ -s "$CODEV_DIR/$agent-model" ]; then
    v=$(head -n 1 "$CODEV_DIR/$agent-model" 2>/dev/null | tr -d '\r\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
  fi
  # 裸 "default" 归一成 "<agent>-default"：9/11-9/25 账本里 codebuddy 同一默认模型写成了 codebuddy-default / default /
  # unknown 三种，codev_stats 按 agent+模型分桶，同一家被拆成三行、样本各自不够 20 条。
  case "$v" in default|DEFAULT) v="$agent-default";; esac
  [ -n "$v" ] && { printf '%s' "$v"; return 0; }
  if [ "$agent" = codex ] && [ -s "$CODEV_DIR/codev-err-codex.txt" ]; then
    v=$(grep -am1 '^model: ' "$CODEV_DIR/codev-err-codex.txt" 2>/dev/null | sed 's/^model: //' | tr -d '\r')
  fi
  [ -z "$v" ] && v=$(codev_metric "$agent" model)
  if [ -z "$v" ]; then
    case "$agent" in *[!A-Za-z0-9_]*|'') ;; *) eval "cid=\${CODEV_AGY_CONV_$agent:-}";; esac
    [ -n "$cid" ] && v=$(codev_agy_transcript_metric "$cid" model)
  fi
  printf '%s' "${v:-unknown}"
}

# codev_cost <agent> — 能取到才输出 "0.052 CNY"（reasonix --metrics 的 cost/currency 首次出现）；否则空串。
codev_cost() {
  local agent="$1" v=""
  # 同 codev_tokens：编排器可直接告知，必须是金额加三字母币种。
  case "$agent" in *[!A-Za-z0-9_]*|'') ;; *) eval "v=\${CODEV_COST_$agent:-}";; esac
  if printf '%s\n' "$v" | LC_ALL=C grep -qE '^[0-9]+([.][0-9]+)? [A-Za-z]{3}$'; then printf '%s' "$v"; return 0; fi
  codev_metric "$agent" cost
}

# codev_reset_note <text> — 从额度/限流错误串里抽重置时间："将在 X 重置" / "try again at X" / "resets (at) X" / "current X window ends"。
codev_reset_note() {
  local t="$1" r=""
  r=$(printf '%s' "$t" | sed -nE 's/.*将在 ?(.+) ?重置.*/\1/p' | head -n 1 | sed 's/[ ，,.。]*$//')
  [ -z "$r" ] && r=$(printf '%s' "$t" | sed -nE 's/.*(try again|retry|resets?|available) (at|after|in) ([^,，。!\n]+).*/\3/ip' | head -n 1 | sed -E 's/\.[[:space:]].*$//; s/[[:space:].。,，!]*$//')
  [ -z "$r" ] && r=$(printf '%s' "$t" | sed -nE 's/.*resets? ([0-9][^·.。,，]*).*/\1/p' | head -n 1 | sed -E 's/[[:space:]]*\((error type|request id|HTTP ).*//; s/[[:space:]]*$//')
  [ -z "$r" ] && r=$(printf '%s' "$t" | sed -nE 's/.*reset when the (current [^·.。,，]+).*/\1/ip' | head -n 1 | sed 's/[[:space:]]*$//')
  [ -n "$r" ] && printf '重置 %s' "$r"
  return 0
}

# codev_tsv_append <file> <fields...> — 在独占文件锁内写完整一行；字段通过 stdin 传递，长备注不受 argv 限制。
# 非法 UTF-8 字节（如 bash 全角括号紧贴变量展开留下的残字节 \xbc\x89）统一替换为 U+FFFD，防止污染 TSV 被当二进制文件拒读。
# Python/fcntl 不可用时明确失败，不退回可能交错的逐字段写入。所有三个账本共用此入口。
codev_tsv_append() {
  local dest="$1"; shift
  command -v python3 >/dev/null 2>&1 || { echo "⚠️ 写入账本需要 python3，记录未保存" >&2; return 1; }
  printf '%s\0' "$@" | python3 -c '
import os, sys, fcntl
dest = sys.argv[1]
fields = [
    f.decode("utf-8", errors="replace").replace("\t", " ").replace("\r", " ").replace("\n", " ").encode("utf-8")
    for f in sys.stdin.buffer.read().split(b"\0")[:-1]
]
row = b"\t".join(fields) + b"\n"
fd = None
try:
    os.makedirs(os.path.dirname(dest) or ".", exist_ok=True)
    fd = os.open(dest, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX)
    start = os.lseek(fd, 0, os.SEEK_END)
    try:
        written = 0
        while written < len(row):
            n = os.write(fd, row[written:])
            if n <= 0:
                raise OSError("incomplete write")
            written += n
    except BaseException:
        os.ftruncate(fd, start)
        raise
except OSError as e:
    print("codev: 账本写入失败: " + str(e), file=sys.stderr)
    sys.exit(1)
finally:
    if fd is not None:
        os.close(fd)
' "$dest"
}

# codev_tsv_snapshot <file> — 共享锁内复制为私有临时文件；调用方用完删除，读取失败不输出可用路径。
# 与追加者锁同一文件，避免读到尚未写完的新判断；不存在的账本产生空副本，I/O 错误明确返回非零。
codev_tsv_snapshot() {
  command -v python3 >/dev/null 2>&1 || { echo "⚠️ 读取账本需要 python3，读取未完成" >&2; return 1; }
  python3 - "$1" "$CODEV_DIR" <<'CODEV_TSV_SNAPSHOT_PY'
import fcntl, os, shutil, sys, tempfile
pending = None
try:
    fd, pending = tempfile.mkstemp(prefix=".codev-tsv-", dir=sys.argv[2])
    with os.fdopen(fd, "wb") as copy:
        try:
            src = open(sys.argv[1], "rb")
        except FileNotFoundError:
            src = None
        if src is not None:
            with src:
                fcntl.flock(src, fcntl.LOCK_SH)
                shutil.copyfileobj(src, copy)
    print(pending)
except OSError as e:
    if pending is not None:
        os.unlink(pending)
    print("codev: 账本读取失败: " + str(e), file=sys.stderr)
    sys.exit(1)
CODEV_TSV_SNAPSHOT_PY
}

# codev_ledger_append <agent> <class> <rc> <secs> [note] — 追加调用账本；保存失败告警，不覆盖 CLI 结果。
# 列：时间 会话 agent 模型 类别 rc 用时 提示词字节 输出字节 tokens 成本 备注（12 列，制表符分隔）。
codev_ledger_append() {
  local agent="$1" cls="$2" rc="$3" secs="$4" note="${5:-}" pb=0 ob=0 tk cost
  [ -s "$CODEV_DIR/codev-prompt-$agent.txt" ] && pb=$(wc -c < "$CODEV_DIR/codev-prompt-$agent.txt" | tr -d ' ')
  [ -s "$CODEV_DIR/codev-out-$agent.txt" ] && ob=$(wc -c < "$CODEV_DIR/codev-out-$agent.txt" | tr -d ' ')
  tk=$(codev_tokens "$agent" | tr -cd '0-9'); cost=$(codev_cost "$agent")
  codev_tsv_append "$CODEV_LEDGER" "$(date +%Y-%m-%dT%H:%M)" "$(basename "$CODEV_DIR")" \
    "$agent" "$(codev_model_of "$agent")" "$cls" "$rc" "$secs" "$pb" "$ob" "${tk:--}" "${cost:--}" "${note:--}" \
    || echo "⚠️ 本次调用用量未保存到 $CODEV_LEDGER" >&2
  return 0
}

# codev_ledger_recent <agent> — 该 agent 最近 3 次类别（旧→新，quota 附重置时间）+ 最近一次时间。
codev_ledger_recent() {
  local agent="$1" rows snapshot rc
  snapshot=$(codev_tsv_snapshot "$CODEV_LEDGER") || return 1
  # 兼容升级前写下的旧行：7 列布局是 时间 agent 类别 rc 用时 提示词字节 输出字节（agent 在第 2 列、类别在第 3 列）。
  # 只认 12 列的话，老用户升级后 probe 的"近期 3 次结果"会整片消失，连续 quota 的 agent 就拦不住了。
  if rows=$(set -o pipefail; awk -F'\t' -v a="$agent" 'NF>=12 && $3==a { print } NF==7 && $2==a { print $1 "\t-\t" $2 "\t-\t" $3 "\t" $4 "\t" $5 "\t" $6 "\t" $7 "\t-\t-\t-" }' "$snapshot" | tail -n 3); then rc=0; else rc=$?; fi
  rm -f "$snapshot"
  [ "$rc" = 0 ] || return "$rc"
  [ -n "$rows" ] || return 0
  printf '%s (最近 %s)' \
    "$(printf '%s\n' "$rows" | awk -F'\t' '{ if ($5=="quota" && $12!="-") printf "%s(%s) ", $5, $12; else printf "%s ", $5 }' | sed 's/ $//')" \
    "$(printf '%s\n' "$rows" | tail -n 1 | cut -f1 | cut -c6-)"
}

# codev_ledger_cooldown <agent> — 若该 agent 账本最后一条记录是 quota 且带未过期的重置目标，输出 `[冷却至 <target>]`。
codev_ledger_cooldown() {
  local agent="$1" snapshot rc out=""
  [ -s "$CODEV_LEDGER" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  snapshot=$(codev_tsv_snapshot "$CODEV_LEDGER") || return 0
  if out=$(python3 - "$snapshot" "$agent" <<'CODEV_COOLDOWN_PY' 2>/dev/null
import calendar, datetime as dt, re, sys
try:
    from zoneinfo import ZoneInfo
except ImportError:
    ZoneInfo = None

sfile, agent = sys.argv[1], sys.argv[2]
last_row = None
try:
    with open(sfile, encoding="utf-8", errors="replace") as f:
        for ln in f:
            cols = ln.rstrip("\r\n").split("\t")
            if len(cols) >= 12 and cols[2] == agent:
                last_row = cols
            elif len(cols) == 7 and cols[1] == agent:
                last_row = [cols[0], "-", cols[1], "-", cols[2], cols[3], cols[4], cols[5], cols[6], "-", "-", "-"]
except OSError:
    sys.exit(0)

if not last_row or last_row[4] != "quota":
    sys.exit(0)

note = last_row[11]
m_reset = re.search(r"重置\s+([^;]+)", note)
if not m_reset:
    sys.exit(0)

spec = m_reset.group(1).strip()
try:
    row_naive = dt.datetime.strptime(last_row[0][:16], "%Y-%m-%dT%H:%M")
except ValueError:
    sys.exit(0)

now_aware = dt.datetime.now().astimezone()
local_tz = now_aware.tzinfo
now_naive = now_aware.replace(tzinfo=None)

def extract_tz(s):
    tz_m = re.search(r"\(([A-Za-z_/+0-9:-]+)\)\s*$", s) or re.search(r"\b(UTC|GMT|[A-Za-z]+/[A-Za-z_]+)\s*$", s)
    if not tz_m:
        return s.strip(), None
    tz_name = tz_m.group(1)
    cleaned = s[:tz_m.start()].strip().rstrip(",")
    if tz_name in ("UTC", "GMT"):
        return cleaned, dt.timezone.utc
    if ZoneInfo is not None:
        try:
            return cleaned, ZoneInfo(tz_name)
        except Exception:
            pass
    return cleaned, None

spec_clean, spec_tz = extract_tz(spec)
target = None

# 1. 相对时长: e.g. 23s / 15m / 2h / 4h12m / 1h 30m 5s / 2d 3h / 2小时 / 30分钟
rel_parts = re.findall(r"(\d+(?:\.\d+)?)\s*(ms|s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days|秒|分钟|分|小时|天)\b", spec_clean, re.I)
# 中文单位可能不带词边界，另用正则兜底
if not rel_parts:
    rel_parts = re.findall(r"(\d+(?:\.\d+)?)\s*(秒|分钟|小时|天)", spec_clean)

joined_len = sum(len(x[0]) + len(x[1]) for x in rel_parts)
if rel_parts and re.sub(r"[\s,，+]+", "", spec_clean) and len(re.sub(r"[\s,，+]+", "", spec_clean)) <= joined_len + 2:
    secs = 0.0
    for val_s, unit in rel_parts:
        val = float(val_s)
        u = unit.lower()
        if u == "ms":
            secs += val / 1000.0
        elif u in ("s", "sec", "secs", "second", "seconds", "秒"):
            secs += val
        elif u in ("m", "min", "mins", "minute", "minutes", "分钟", "分"):
            secs += val * 60.0
        elif u in ("h", "hr", "hrs", "hour", "hours", "小时"):
            secs += val * 3600.0
        elif u in ("d", "day", "days", "天"):
            secs += val * 86400.0
    if secs > 0:
        row_aw = row_naive.replace(tzinfo=local_tz)
        target = (row_aw + dt.timedelta(seconds=int(round(secs + 0.499)))).astimezone(local_tz).replace(tzinfo=None)

# 2. 完整日期或月日 + 可选时刻
MONTHS = {"jan":1,"feb":2,"mar":3,"apr":4,"may":5,"jun":6,"jul":7,"aug":8,"sep":9,"sept":9,"oct":10,"nov":11,"dec":12}

def parse_clock(s):
    mc = re.fullmatch(r"(\d{1,2})(?::(\d{2})(?::(\d{2}))?)?\s*(am|pm)?", s.strip(), re.I)
    if not mc:
        return None
    hh, mm, ss, ampm = int(mc.group(1)), int(mc.group(2) or 0), int(mc.group(3) or 0), mc.group(4)
    if ampm:
        al = ampm.lower()
        if hh == 12:
            hh = 0 if al == "am" else 12
        elif al == "pm":
            hh += 12
    elif mc.group(2) is None:
        return None
    if 0 <= hh <= 23 and 0 <= mm <= 59 and 0 <= ss <= 59:
        return hh, mm, ss
    return None

if target is None:
    # YYYY-MM-DD[ T]HH:MM(:SS)?
    m_ymd = re.fullmatch(r"(\d{4})-(\d{1,2})-(\d{1,2})(?:[T\s]+(.+))?", spec_clean)
    if m_ymd:
        y, mo, d = int(m_ymd.group(1)), int(m_ymd.group(2)), int(m_ymd.group(3))
        tpart = m_ymd.group(4)
        hh, mm, ss = (parse_clock(tpart) or (0, 0, 0)) if tpart else (0, 0, 0)
        if not tpart or parse_clock(tpart) is not None:
            try:
                cand = dt.datetime(y, mo, d, hh, mm, ss)
                tz = spec_tz or local_tz
                target = cand.replace(tzinfo=tz).astimezone(local_tz).replace(tzinfo=None)
            except ValueError:
                pass

if target is None:
    # Month DD[, YYYY][, HH:MM(:SS)? [AM/PM]] or MM-DD HH:MM
    m_mon = re.fullmatch(r"([A-Za-z]+)\s+(\d{1,2})(?:,?\s+(\d{4}))?(?:[,\s]+(?:at\s+)?(.+))?", spec_clean)
    if m_mon and m_mon.group(1).lower() in MONTHS:
        mo = MONTHS[m_mon.group(1).lower()]
        d = int(m_mon.group(2))
        y = int(m_mon.group(3)) if m_mon.group(3) else row_naive.year
        tpart = m_mon.group(4)
        clk = parse_clock(tpart) if tpart else (0, 0, 0)
        if clk is not None:
            hh, mm, ss = clk
            try:
                cand = dt.datetime(y, mo, d, hh, mm, ss)
                tz = spec_tz or local_tz
                row_cmp = row_naive.replace(tzinfo=local_tz).astimezone(tz).replace(tzinfo=None)
                if not m_mon.group(3) and cand <= row_cmp:
                    cand = dt.datetime(y + 1, mo, d, hh, mm, ss)
                target = cand.replace(tzinfo=tz).astimezone(local_tz).replace(tzinfo=None)
            except ValueError:
                pass

if target is None:
    # 纯时刻: HH:MM(:SS)?( AM/PM)?
    clk = parse_clock(spec_clean)
    if clk is not None:
        hh, mm, ss = clk
        tz = spec_tz or local_tz
        row_in_tz = row_naive.replace(tzinfo=local_tz).astimezone(tz).replace(tzinfo=None)
        cand = row_in_tz.replace(hour=hh, minute=mm, second=ss, microsecond=0)
        if cand <= row_in_tz:
            cand = cand + dt.timedelta(days=1)
        target = cand.replace(tzinfo=tz).astimezone(local_tz).replace(tzinfo=None)

if target is None or target <= now_naive:
    sys.exit(0)

if target.date() == now_naive.date():
    fmt = target.strftime("%H:%M:%S") if target.second else target.strftime("%H:%M")
elif target.year == now_naive.year:
    fmt = target.strftime("%m-%d %H:%M")
else:
    fmt = target.strftime("%Y-%m-%d %H:%M")

print(f"[冷却至 {fmt}]", end="")
CODEV_COOLDOWN_PY
  ); then rc=0; else rc=$?; fi
  rm -f "$snapshot"
  [ "$rc" = 0 ] && [ -n "$out" ] && printf '%s' "$out"
  return 0
}

# codev_session_summary — 本会话（CODEV_DIR）所有调用的 用时/tokens/成本 一览，fan-out 全部结束后打印一次。
codev_session_summary() {
  local sess snapshot rc
  sess=$(basename "$CODEV_DIR")
  snapshot=$(codev_tsv_snapshot "$CODEV_LEDGER") || return 1
  [ -s "$snapshot" ] || { rm -f "$snapshot"; echo "（本会话无账本记录）"; return 0; }
  echo "本会话用量（agent 模型 类别 用时 tokens 成本）："
  if awk -F'\t' -v s="$sess" '$2==s { printf "  %-10s %-18s %-8s %4ss  %8s  %s\n", $3, $4, $5, $7, $10, $11 }' "$snapshot"; then rc=0; else rc=$?; fi
  rm -f "$snapshot"
  return "$rc"
}

# codev_finding_add <repo> <doc> <round> <agent> <model> <id> <severity> <column> <verdict> <verified> <unique> <desc>
# 发现台账追加一行（13 列：时间 + 12 个入参；入参里的制表符/换行会被替换成空格）。
#   severity: P0/P1/P2/P3   column: A/B（agent 自报的已查证/待核实）   verdict: 采纳/驳回/存疑
#   verified: 成立/不成立/待定（Claude 亲验结果）   unique: 独家/共同（是否只有这一家发现）
codev_finding_add() {
  # 必须是 -eq：-ge 会放过没加引号的多词描述（"漏 tenant_id" 拆成 3 个实参），写出 13 列以外的坏行。
  [ $# -eq 12 ] || { echo "用法: codev_finding_add repo doc round agent model id severity column verdict verified unique desc（12 个实参，描述记得加引号）" >&2; return 1; }
  case "$7"  in P0|P1|P2|P3) ;; *) echo "codev_finding_add: 第 7 个实参（severity）须为 P0/P1/P2/P3，收到「$7」" >&2; return 1;; esac
  case "$8"  in A|B) ;; *) echo "codev_finding_add: 第 8 个实参（column）须为 A/B，收到「$8」" >&2; return 1;; esac
  # 【枚举校验】三个判定列必须是中文枚举：codev_stats 只认中文，写成 adopted/yes 会被静默计 0，
  # 台账看着有行、统计却全是零（实测本机 48 行 adopted + 129 行 yes 就是这么来的，跨会话累积、
  # 事后才发现）。宁可当场拒收让调用方改对，也不要留一条永远不会被统计到的行。
  case "$9"  in 采纳|驳回|存疑) ;; *) echo "codev_finding_add: 第 9 个实参（verdict）须为 采纳/驳回/存疑，收到「$9」" >&2; return 1;; esac
  case "${10}" in 成立|不成立|待定) ;; *) echo "codev_finding_add: 第 10 个实参（verified）须为 成立/不成立/待定，收到「${10}」" >&2; return 1;; esac
  case "${11}" in 独家|共同) ;; *) echo "codev_finding_add: 第 11 个实参（unique）须为 独家/共同，收到「${11}」" >&2; return 1;; esac
  local round; round=$(codev_key_round "$3" codev_finding_add) || return 1
  codev_key_agent "$4" codev_finding_add || return 1
  # 写失败必须自己喊一声：调用方是按「逐条 codev_finding_add」在批量记，没人逐条查 rc
  # （SKILL 通用机制 F 就是这么写的）。底层失败时 stderr 上可能只有工具自己的一句无关报错，
  # 光返回 1 的话，这条发现就和写成功的那些混在一起、事后从台账里彻底消失。同 codev_ledger_append。
  codev_tsv_append "$CODEV_FINDINGS" "$(date +%Y-%m-%dT%H:%M)" "$1" "$2" "$round" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${12}" \
    || { printf '⚠️ 发现未记入台账（%s）：%s %s %s\n' "$CODEV_FINDINGS" "$6" "$7" "${12}" >&2; return 1; }
}

# codev_prompt_gate — 发出前按 agent 检查每份提示词的体积（字节）：reasonix ≤ 45KB、codebuddy ≤ 25KB、其它 ≤ 50KB
# （阈值来源见 SKILL 通用机制 C 与 agents.md，均为实测超时/断流阈值）。任一超标返回 1。9/11-9/25 四个会话各自
# 手写了一遍这段计数；有超标就停下精简（路径引用代替内联、核实清单收窄），不是"建议"。
codev_prompt_gate() {
  local f agent sz lim bad=0 n=0 list
  # 用 find 而不是 glob：zsh 默认 NOMATCH，没有提示词文件时 glob 直接报错、连调用方后续命令一起中断（同 codev_archive）。
  # -type f -o -type l：提示词可能是符号链接（指向别处生成的文件），只找普通文件会把它静默跳过，超限链接就漏检了。
  list=$(find "$CODEV_DIR" -maxdepth 1 \( -type f -o -type l \) -name 'codev-prompt-*.txt' 2>/dev/null | sort)
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    n=$((n+1)); agent=${f##*/codev-prompt-}; agent=${agent%.txt}
    if [ ! -f "$f" ]; then bad=$((bad+1)); printf '✘ %-10s 断链或不是普通文件（%s）→ 修好提示词文件再发\n' "$agent" "$f"; continue; fi
    sz=$(wc -c < "$f" | tr -d ' ')
    case "$agent" in reasonix) lim=46080;; codebuddy) lim=25600;; *) lim=51200;; esac
    if [ "$sz" -gt "$lim" ]; then bad=$((bad+1)); printf '✘ %-10s %7s 字节 > 上限 %s（%sKB）→ 停下精简：路径引用代替内联 / 核实清单收窄到 3-8 条\n' "$agent" "$sz" "$lim" "$((lim/1024))"
    else printf '✔ %-10s %7s 字节 ≤ %sKB\n' "$agent" "$sz" "$((lim/1024))"; fi
  done <<CODEV_GATE_LIST
$list
CODEV_GATE_LIST
  [ "$n" -gt 0 ] || { echo "（$CODEV_DIR 下没有 codev-prompt-*.txt——先写提示词再检查）"; return 1; }
  [ "$bad" = 0 ]
}

# codev_scan_triage [文件] — 把 secret 扫描的 grep 输出按文件聚合，并单独列出【高置信】命中。
# 输入格式：`path:行号:内容`（grep -Hn）、`path:内容`（grep -H）或 `行号:内容`（单文件 grep -n，无文件名）；
# 扫描时请带 -H，否则只能按"(未带文件名)"一桶聚合。
# 高置信（任一规则命中即算；新规则只叠加、不替换旧规则——连续两轮替换规则各自漏掉了对方抓得到的形态）：
#   1. 形态：PRIVATE KEY 块、AKIA/ASIA、已知凭证前缀（ghp_/github_pat_/sk_live_/sk-…/xox?-/npm_/AIza/glpat-）；
#   2. 旧规则：敏感键名后接 ≥ 20 位 token（排除 `settings.X` 这类属性链与全大写环境变量名）；
#   3. 字面值：敏感键名被赋了字面值（=、:、:= 都认，`==` 比较不算；一行多个语句逐个查）——引号串 ≥ 6 字符、
#      `get("K", "默认值")` / `${VAR:-默认值}` 里的默认值、配置类文件里的裸值、代码里不含空白/括号且带数字或符号的裸值；
#      纯数字、版本号、token 数量/时长类键名（max_tokens、token_ttl、js-tokens…）不算。
# 其余命中原文逐行完整打印；超过 200 行只打前 200 行并返回 4（检查未完成）。
# 返回 3 = 有高置信命中，4 = 原文未列全（按命中处理），0 = 只有命名相似的噪音（仍要人看完原文），1 = 参数/读取错误。
# 规则是启发式的：0 不等于干净。
codev_scan_triage() {
  local src="${1:--}" spool="" rc
  command -v python3 >/dev/null 2>&1 || { echo "⚠️ codev_scan_triage 需要 python3" >&2; return 1; }
  # 脚本走 heredoc 占了 python 的 stdin，管道输入先落到会话目录里的临时文件（内容是命中行，用完即删）。
  if [ "$src" = - ]; then
    spool=$(mktemp "$CODEV_DIR/codev-scan-triage.XXXXXX") || return 1
    cat > "$spool" || { rm -f "$spool"; return 1; }
    src="$spool"
  fi
  python3 - "$src" <<'CODEV_TRIAGE_PY'
import sys, re, collections
src = sys.argv[1]
try:
    data = open(src, encoding='utf-8', errors='replace').read()
except OSError as e:
    print(f"⚠️ 读取失败：{e}"); sys.exit(1)
KW = r"(api[_-]?key|secret|token|passw(or)?d|passwd|pwd|credential)"
HARD = re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----|(?<![A-Z0-9])A(KIA|SIA)[0-9A-Z]{16}(?![A-Z0-9])|"
                  r"\b(gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|[sr]k_(live|test)_[A-Za-z0-9]{10,}|"
                  r"sk-(proj-|ant-)?[A-Za-z0-9_-]{20,}|xox[abprs]-[A-Za-z0-9-]{10,}|npm_[A-Za-z0-9]{30,}|"
                  r"AIza[0-9A-Za-z_-]{35}|glpat-[A-Za-z0-9_-]{20})")
OLD = re.compile(KW + r"[A-Za-z0-9_.-]*['\"]?\s*(?<![=!<>])(:=|=(?!=)|:(?!=))\s*['\"]?([A-Za-z0-9+/=_.\-]{20,})", re.I)
ASSIGN = re.compile(r"([A-Za-z0-9_.-]*" + KW + r"[A-Za-z0-9_.-]*)['\"]?\s*(?<![=!<>])(:=|=(?!=)|:(?!=))\s*(.*)$", re.I)
CONFIG = re.compile(r"(^|/)\.env[^/]*$|\.(ya?ml|ini|properties|toml|conf|cfg|json|npmrc|netrc)$", re.I)
# 键名末词是数量/时长/元数据时，值不是凭证：max_tokens、token_ttl、tokenType、secret_name、password_url…（驼峰与下划线都拆）
META = {"ttl","count","limit","len","length","size","timeout","expiry","expires","expiration","lifetime","max","min",
        "type","kind","name","id","header","prefix","field","url","uri","endpoint","path","file","env","var","label","hint"}
def meta_key(key):
    if re.search(r"tokens\b|tokens[_-]|^(max|min)[_-]", key, re.I): return True
    words = re.findall(r"[A-Z]?[a-z]+|[A-Z]+(?![a-z])|[0-9]+", key)
    return bool(words) and words[-1].lower() in META
REF = re.compile(r"^(\$[A-Za-z_{(]|<[^>]*>$|%\(|\{\{|(os\.)?(environ|getenv)|process\.env|ENV\[|None$|null$|nil$|true$|false$|undefined$)", re.I)
IDENT_CHAIN = re.compile(r"^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)*$")
NUMLIKE = re.compile(r"^[~^v]?[0-9][0-9._:-]*$")
QUOTED = re.compile(r"(['\"`])((?:(?!\1).){6,})\1")
SHDEFAULT = re.compile(r"\$\{[A-Za-z_][A-Za-z0-9_]*:?[-=]([^}]+)\}")
def lit_ok(v):
    v = v.strip()
    return len(v) >= 6 and not NUMLIKE.match(v) and not REF.match(v)
def literal(key, value, path):
    if meta_key(key): return False
    v = value.strip().rstrip(',;').strip()
    if not v: return False
    m = SHDEFAULT.search(v)
    if m: return lit_ok(m.group(1).strip("'\""))
    if v[0] in "\"'`":
        q = v[0]; end = v.find(q, 1)
        return lit_ok(v[1:end] if end > 0 else v[1:])
    if '(' in v:                                   # 调用：只看默认值参数（第二个及以后的字面串）
        qs = [m.group(2) for m in QUOTED.finditer(v)]
        return len(qs) >= 2 and lit_ok(qs[-1])
    if REF.match(v) or NUMLIKE.match(v): return False
    if CONFIG.search(path): return len(v) >= 6
    if re.search(r"\s", v) or IDENT_CHAIN.match(v): return False
    return len(v) >= 8 and bool(re.search(r"[0-9!@#$%^&*+/=~]", v))
def old_rule(content):
    for m in OLD.finditer(content):
        t = m.group(4)
        if IDENT_CHAIN.match(t) and ('.' in t or t.isupper()): continue
        return True
    return False
def high(content, path):
    if HARD.search(content) or old_rule(content): return True
    for seg in re.split(r";|\s,\s", content):
        for m in ASSIGN.finditer(seg):
            if literal(m.group(1), m.group(5), path): return True
    return False
per_file = collections.Counter(); hits = []; rest = []
for line in data.splitlines():
    if not line.strip(): continue
    parts = line.split(':', 2)
    if parts[0].isdigit() and len(parts) >= 2:
        path, loc, content = '(未带文件名)', '行 ' + parts[0], line[len(parts[0])+1:]
    elif len(parts) == 3 and parts[1].isdigit():
        path, loc, content = parts[0], parts[0] + ':' + parts[1], parts[2]
    elif len(parts) >= 2:
        path, loc, content = parts[0], parts[0], line[len(parts[0])+1:]
    else:
        path, loc, content = '(未带文件名)', '(未带文件名)', line
    per_file[path] += 1
    (hits if high(content, path) else rest).append((loc, content.strip()))
total = sum(per_file.values())
if total == 0:
    print("SCAN-TRIAGE: 0 命中"); sys.exit(0)
print(f"SCAN-TRIAGE: {total} 命中 / {len(per_file)} 个来源，高置信 {len(hits)} 条")
print("按文件（前 25）：")
for p, n in per_file.most_common(25): print(f"  {n:5d}  {p}")
if hits:
    print("高置信（像真密钥，逐条确认；拿不准按真密钥处理）：")
    for p, c in hits: print(f"  {p}: {c}")
LIMIT = 200
if rest:
    print(f"其余命中原文（完整行，共 {len(rest)} 行；形态不在上面规则里的真密钥只能靠人看出来）：")
    for p, c in rest[:LIMIT]: print(f"  {p}: {c}")
if hits: sys.exit(3)
if len(rest) > LIMIT:
    print(f"⚠️ 还有 {len(rest) - LIMIT} 行没列出：检查未完成，按命中处理——缩小扫描范围或直接看完整 grep 输出")
    sys.exit(4)
print("没有高置信形态：其余多为命名相似（变量名/测试固件），看完上面原文再决定是否发送")
sys.exit(0)
CODEV_TRIAGE_PY
  rc=$?
  [ -n "$spool" ] && rm -f "$spool"
  return "$rc"
}

# codev_key_round <round> <caller> — 三个账本共用的轮次归一：接受 12 或 r12，输出纯数字；其它拒收。
# 9/11-9/25 的台账里同一对象的轮次既有 5..9 也有 r10..r14（153 行），按轮次筛选/回放时同一轮被拆成两个键，
# codev_archive 又只收纯数字——同一个数在三处写法不一。这里统一收口，不让调用方自己记。
codev_key_round() {
  local r="${1#r}"
  case "$r" in ''|*[!0-9]*) echo "$2: 轮次须为正整数（可带 r 前缀，如 3 / r3），收到「$1」" >&2; return 1;; esac
  # 去前导零：05 与 5 必须是同一个键（否则 codev_round_trend 按数字循环时整桶漏掉 05）。
  r=$(printf '%s' "$r" | sed 's/^0*//')
  [ -n "$r" ] || { echo "$2: 轮次须为正整数，收到「$1」" >&2; return 1; }
  printf '%s' "$r"
}

# 同一口径的 awk 版本：codev_opinions / codev_round_trend 共用这一段文本，与 codev_key_round 同规则
# （去 r 前缀、去前导零、必须是正整数），非法返回空串。别在各 awk 里各写一版——三处实现不一致是 5861656 的评审发现。
CODEV_AWK_RK='function rk(s) { sub(/^r/, "", s); sub(/^0+/, "", s); return (s ~ /^[0-9]+$/) ? s : "" }'

# codev_key_agent <agent> <caller> — agent 列只能是标签（codex / self / check / pi …），不能把模型名或
# "实跑/推演"这类备注塞进来：9/11-9/25 的意见记录里出现了 "self claude-opus-5"、"pi deepseek-v4-pro 实跑"
# 等 10 行，模型有自己的列、备注有 note 列；agent 列一脏，codev_opinions 按 (agent, issue, role) 取最后立场时
# 就把同一主体当成两个人，一致性判定失真。
codev_key_agent() {
  # 用 LC_ALL=C grep 而不是 case 的 [a-z]：UTF-8 locale 下 bash 的区间按 collation 展开，[a-z] 把 "Codex" 也放行（实测）。
  # 先拒换行：grep 按行匹配，"codex<换行>self claude-opus-5" 的第一行干净就会放行，写入时换行又被压成空格。
  case "$1" in *"
"*) ;; *) printf '%s' "$1" | LC_ALL=C grep -qE '^[a-z][a-z0-9_-]*$' && return 0;; esac
  echo "$2: agent 须为小写标签（字母开头，只含 a-z 0-9 _ -，不含空格/模型名），收到「$1」——模型写第 5 列、备注写 note" >&2
  return 1
}

# codev_round_trend <repo> <doc> — 该对象每一轮的 发现总数 / 声称 P1 / 亲验成立 P1 / 参与 agent，末行给累计轮数。
# 多轮评审开新一轮前先打印它：9/11-9/25 一份计划从第 5 轮跑到第 14 轮、另有 4 个对象跑到第 4-5 轮，
# synthesis.md §6 的"第 5 轮仍有 P1 → 停下和用户看范围"没被执行——每个新会话都只看到自己那几轮。
codev_round_trend() {
  [ $# -eq 2 ] || { echo "用法: codev_round_trend repo doc" >&2; return 1; }
  local repo="$1" doc="$2" snapshot rc
  snapshot=$(codev_tsv_snapshot "$CODEV_FINDINGS") || return 1
  if (set -o pipefail; LC_ALL=C awk -F'\t' -v r="$repo" -v d="$doc" "$CODEV_AWK_RK"'
    $2==r && $3==d {
      k=rk($4); if (k=="") next
      k=k+0
      n[k]++; if ($8=="P0" || $8=="P1") { p1[k]++; if ($11=="成立") ok[k]++ }
      if (!index("," ag[k] ",", "," $5 ",")) ag[k]=(ag[k]=="" ? $5 : ag[k] "," $5)
      if (k+0 > max) max=k+0
    }
    END {
      if (max==0) { printf "（%s / %s 在发现台账里没有任何轮次）\n", r, d; exit 0 }
      printf "轮次趋势（%s / %s）：\n", r, d
      for (i=1; i<=max; i++) {
        if (i in n) {
          printf "  r%-3d 发现 %3d ｜ 声称 P1 %2d ｜ 亲验成立 P1 %2d ｜ %s\n", i, n[i], p1[i]+0, ok[i]+0, ag[i]
          if (i>=3 && (i-1 in n) && (ok[i]+0) > (ok[i-1]+0)) rebound=1
        }
      }
      printf "  累计 %d 轮", max
      if (max>=5) printf "——已到 synthesis.md §6 的第 5 轮上限：先和用户看是不是范围本身有问题，别靠加轮次磨"
      printf "\n"
      if (rebound || (max>=4 && (ok[max]+0)>=3)) printf "  ⚠️ 检测到第 3 轮起 P1 反弹或多轮未收敛：建议按章节冻结已收敛段落或与用户收窄范围，勿继续整篇重扫\n"
    }' "$snapshot"); then rc=0; else rc=$?; fi
  rm -f "$snapshot"
  return "$rc"
}

# codev_stats [repo] — 按 agent+模型汇总发现台账：声称 P1 里经亲验成立的比例、独家且成立数、总条数、采纳数。
codev_stats() {
  local repo="${1:-}" snapshot rc
  snapshot=$(codev_tsv_snapshot "$CODEV_FINDINGS") || return 1
  [ -s "$snapshot" ] || { rm -f "$snapshot"; echo "（发现台账为空：${CODEV_FINDINGS}）"; return 0; }
  echo "发现台账统计（agent 模型 | P1 成立/声称 | 独家成立 | 总条数 | 采纳）${repo:+，仓库=$repo}："
  # LC_ALL=C 必须：macOS 自带 awk（BWK 20200816）在 UTF-8 locale 下 "不成立"=="成立" 判真（实测 3/3），
  # 中文字段相等比较只能按字节做。
  if (set -o pipefail; LC_ALL=C awk -F'\t' -v r="$repo" '
    r=="" || $2==r {
      k=$5 "\t" $6; n[k]++
      if ($8=="P0" || $8=="P1") { p1[k]++; if ($11=="成立") ok[k]++ }
      if ($12=="独家" && $11=="成立") u[k]++
      if ($10=="采纳") a[k]++
    }
    END { for (k in n) { split(k, kk, "\t"); printf "  %-10s %-18s P1 %d/%d  独家成立 %d  总 %d  采纳 %d\n", kk[1], kk[2], ok[k]+0, p1[k]+0, u[k]+0, n[k], a[k]+0 } }' "$snapshot" | sort); then rc=0; else rc=$?; fi
  rm -f "$snapshot"
  return "$rc"
}

# codev_opinion_add <repo> <doc> <round> <agent> <model> <role> <issue> <stance> <severity> <fix> <note>
# 意见与判断记录追加一行（13 列：时间 + 11 个入参 + task；仍兼容旧 12 列记录）。
# task 用 CODEV_TASK_ID；未指定时用 CODEV_DIR 的会话名，跨会话恢复须显式沿用 CODEV_TASK_ID。
# 入参里的制表符/换行会被替换成空格，写入接口仍严格只收 11 个实参。
#   role:     评审（提出问题）/ 判断（对某问题裁决）/ 自审（self review 阶段的发现）/ 复核（补修后定向复核）
#   issue:    稳定问题 ID 或发现编号（r<轮次>-<agent>-<序号>）；同一问题的多方立场靠它串起来
#   stance:   提出 / 采纳 / 驳回 / 存疑 / 未返回（未返回是显式记录缺席，不能当同意——见 spec §3.4）
#   severity: P1/P2/P3/-（各主体可以给不同级别，差异本身要留痕，不能取低值绕门禁）
#   fix:      该主体选定的具体修法（判断组是否"同意相同修法"就靠比这一列）；没有写 -
#   note:     证据、快照 ID 或原话摘要
# 一个 agent 对一个问题可以有多行（先提出、后裁决）；同一任务/对象/轮次内按 (agent, issue, role)
# 的最后追加行取有效立场，改主意就在 note 里写明改判依据，不覆盖旧行。
codev_opinion_add() {
  # 与 codev_finding_add 同理必须是 -eq：-ge 会放过没加引号的多词修法，写出列数错误的坏行。
  [ $# -eq 11 ] || { echo "用法: codev_opinion_add repo doc round agent model role issue stance severity fix note（11 个实参，修法和备注记得加引号）" >&2; return 1; }
  if ! printf '%s' "$4" | LC_ALL=C grep -q '[^[:space:]]' || ! printf '%s' "$7" | LC_ALL=C grep -q '[^[:space:]]'; then
    echo "codev_opinion_add: agent 和 issue 不得为空白" >&2; return 1
  fi
  case "$6"  in 评审|判断|自审|复核) ;; *) echo "codev_opinion_add: 第 6 个实参（role）须为 评审/判断/自审/复核，收到「$6」" >&2; return 1;; esac
  case "$8"  in 提出|采纳|驳回|存疑|未返回) ;; *) echo "codev_opinion_add: 第 8 个实参（stance）须为 提出/采纳/驳回/存疑/未返回，收到「$8」" >&2; return 1;; esac
  case "$9"  in P1|P2|P3|-) ;; *) echo "codev_opinion_add: 第 9 个实参（severity）须为 P1/P2/P3/-，收到「$9」" >&2; return 1;; esac
  local round; round=$(codev_key_round "$3" codev_opinion_add) || return 1
  codev_key_agent "$4" codev_opinion_add || return 1
  # 同 codev_finding_add：批量记录时没人逐条查 rc，写失败必须自报，否则这条立场静默消失，
  # 回放时那位主体就成了"从未表态"——正是本记录要防的"缺席被当成没人反对"。
  codev_tsv_append "$CODEV_OPINIONS" "$(date +%Y-%m-%dT%H:%M)" "$1" "$2" "$round" "$4" "$5" "$6" "$7" "$8" "$9" "${10}" "${11}" "${CODEV_TASK_ID:-$(basename "$CODEV_DIR")}" \
    || { printf '⚠️ 意见未记入记录（%s）：%s %s %s %s\n' "$CODEV_OPINIONS" "$7" "$4" "$6" "$8" >&2; return 1; }
}

# codev_opinions [issue [repo [doc [round [task]]]]] — 空参数为该维度不过滤；不传参数回放全部。
# 按 repo/doc/round/task/issue 隔离，只用每位判断主体最后追加的立场计票，完整历史仍按角色展示。
codev_opinions() {
  [ $# -le 5 ] || { echo "用法: codev_opinions [issue [repo [doc [round [task]]]]]" >&2; return 1; }
  local want="${1:-}" repo="${2:-}" doc="${3:-}" round="${4:-}" task="${5:-}" snapshot rc
  # 给了轮次筛选就必须合法：空串才表示"不过滤"。非法值（r / 0 / abc）若归一成空串，筛选会悄悄扩大到全部轮次，
  # 还照样给出"可进执行清单"（5861656 评审复现）。
  if [ -n "$round" ]; then round=$(codev_key_round "$round" codev_opinions) || return 1; fi
  snapshot=$(codev_tsv_snapshot "$CODEV_OPINIONS") || return 1
  [ -s "$snapshot" ] || { rm -f "$snapshot"; echo "（意见记录为空：${CODEV_OPINIONS}）"; return 0; }
  echo "意见与判断记录（${CODEV_OPINIONS}）${want:+，问题=$want}："
  # 不排序：时间戳只有分钟精度，甚至可能回退；NR 才代表真实追加顺序。
  # LC_ALL=C 避免 macOS awk 的中文相等比较问题；长度前缀避免范围字段拼接碰撞。
  if LC_ALL=C awk -F'\t' -v want="$want" -v repo="$repo" -v doc="$doc" -v round="$round" -v task="$task" "$CODEV_AWK_RK"'
    function part(s) { return length(s) ":" s }
    # 轮次与写入端 codev_key_round 同口径（共用 CODEV_AWK_RK）：r3 / 03 / 3 是同一轮（旧记录里存的可能是 r3）。
    function flush(g,   v,i,row,f,nj,adopt,reject,uniqfix,lastfix,stances,p1seen,firstsev,sevdiff,missing,a) {
      printf "%s\n%s%s%s%s", head[g], hist[g,"评审"], hist[g,"自审"], hist[g,"判断"], hist[g,"复核"]
      nj = judges[g]+0
      for (i=1; i<=nj; i++) {
        row = latest[g,agent[g,i]]
        split(row,a,"\t")
        f=a[11]; gsub(/^[[:space:]]+|[[:space:]]+$/, "", f)
        if (a[9]=="采纳") {
          adopt++
          if (f=="" || f=="-" || f=="同意" || f=="待补充" || f=="TBD") missing=1
          if (!uniqfix) { uniqfix=1; lastfix=f } else if (f!=lastfix) uniqfix=2
        }
        if (a[9]=="驳回") reject++
        if (a[10]=="P1") p1seen=1
        if (i==1) firstsev=a[10]; else if (a[10]!=firstsev) sevdiff=1
        stances = (stances=="" ? a[9] : stances "/" a[9])
      }
      if (nj == 0)            v = "→ 判断组尚无记录（目前只有评审/自审意见）"
      else if (nj > 2)        v = "→ 判断主体超过两个：选择冲突，不进入执行清单"
      else if (p1seen && sevdiff) v = "→ 判断组严重级别分歧：涉及 P1，澄清前不进入执行清单或关闭该项"
      else if (missing)      v = "→ 采纳意见缺少具体修法：待补充，不进入执行清单"
      else if (reject == nj)  v = "→ 判断组一致驳回：关闭该项，保留驳回依据"
      else if (adopt == nj && uniqfix == 1) v = "→ 判断组一致采纳同一修法：可进执行清单"
      else if (adopt == nj)   v = "→ 均认为缺陷成立但修法不同：缺陷 open、修法 disputed，不执行任意一方"
      else                    v = "→ 判断组未达成一致（" stances "）：只执行明确一致且可独立执行的部分"
      if (legacy[g] && (v ~ /可进执行清单|一致驳回/)) v = "→ 旧记录仅供回顾：缺少 task ID，补齐任务归属前不进入执行清单或关闭该项"
      if (bad) v = "→ 意见文件存在损坏行：修复记录前不据此执行或关闭问题"
      printf "  %s\n", v
      if (p1seen && (sevdiff || missing || nj>2 || v ~ /未达成一致|disputed/)) printf "  %s\n", "⚠️ 涉及 P1：澄清前按潜在阻塞项保留，不得取较低级别放行"
      if (legacy[g]) print "  ⚠️ 旧记录缺少 task ID：仅按仓库/对象/轮次隔离，无法区分同范围内的不同历史任务"
      printf "\n"
    }
    NF && (NF!=12 && NF!=13 || rk($4)=="" || $7 !~ /^(评审|判断|自审|复核)$/ || $9 !~ /^(提出|采纳|驳回|存疑|未返回)$/ || $10 !~ /^(P1|P2|P3|-)$/ || $5 !~ /[^[:space:]]/ || $8 !~ /[^[:space:]]/) { bad++; next }
    NF && (want=="" || $8==want) && (repo=="" || $2==repo) && (doc=="" || $3==doc) && (round=="" || rk($4)==round) && (task=="" || $13==task) {
      rr=rk($4)
      key=part($2) part($3) part(rr) part($13) part($8)
      if (!(key in groups)) {
        groups[key]=++count; g=count; legacy[g]=($13=="")
        head[g]=sprintf("%s  [repo=%s doc=%s r%s task=%s]", ($8=="" ? "(缺问题 ID)" : $8), $2, $3, rr, ($13=="" ? "(旧记录缺失)" : $13))
      } else g=groups[key]
      # 不用 %-Ns 对齐中文列：awk 按字节算宽度，"评审"占 6 字节反而把版面撑歪。
      line = "  " $7 " " $5 "(" $6 ")  " $9 "  " $10 "  修法: " $11 ($12 == "-" || $12 == "" ? "" : "  ｜ " $12) "\n"
      hist[g,$7]=hist[g,$7] line
      if ($7 == "判断") {
        if (!((g,$5) in latest)) { judges[g]++; agent[g,judges[g]]=$5 }
        latest[g,$5]=$0
      }
    }
    END { for (g=1; g<=count; g++) flush(g); if (bad) { printf "  ⚠️ %d 行意见记录损坏，回放未完成\n", bad; exit 1 } if (!count) print "  （没有匹配的记录）" }' "$snapshot"; then rc=0; else rc=$?; fi
  rm -f "$snapshot"
  return "$rc"
}

# codev_commit_round <files> <round> <reviewers> <p1> <prev_p1> <summary> [extra-trailer...]
# 一轮回流后的 commit：【只提交 <files> 里显式列出的文件】，绝不 add -A，也【不收目录】——工作树里常有
# 用户自己未提交的无关改动，给目录会把它们一起卷进来，而且 add/commit 在同一次调用里，调用方来不及干预。
# <files> = 空格或换行分隔的文件路径列表（因此路径不能含空格）；传目录直接报错返回 1。
# 提交信息 = <summary> + 空行 + trailer 块（Codev-Round / Codev-Reviewed-By / Codev-Verified-P1 + 透传的额外 trailer，
# 如 Co-Authored-By）。trailer 让 `git log --grep '^Codev-Round: 2'` 能直接回答"第 2 轮评了谁、剩几条 P1"。
codev_commit_round() {
  [ $# -ge 6 ] || { echo "用法: codev_commit_round files round reviewers p1 prev_p1 summary [trailer...]" >&2; return 1; }
  # 变量名【绝不能叫 path】：zsh 里 path 是绑定 $PATH 的特殊数组，local path=… 会把 PATH 换成该路径，
  # 函数体内 git/mktemp/sed 全部 command not found。同理见 codev_prev_round_commit。
  local files="$1" round rev="$3" p1="$4" prev="$5" summary="$6" msg t rc probe nl
  # trailer 只写规范轮次（与三个账本、codev_archive 同口径）：写成 r3 / 08 的话 codev_prev_round_commit 按数字找不到它。
  round=$(codev_key_round "$2" codev_commit_round) || return 1
  # 【未绑定变量守卫】首参几乎总是拼出来的（`codev_commit_round "$DOC $CHANGELOG" …`）。少绑一个变量时
  # 它展开成空串，下面按空白拆词会把空 token 直接丢掉——于是只提交了一个文件，却照常打印「✔ 已提交第 N 轮
  # 回流」并返回 0，日志改动留在工作区（实测：CHANGELOG 未绑定时提交只含文档、git status 仍 ` M CHANGELOG.md`）。
  # 打错文件名有 git 的 `pathspec did not match` 兜着，唯独"变量为空"完全无声，正是最常犯的那种。
  # 空展开必然在字符串里留下痕迹：开头空白（首个变量为空）、结尾空格/制表符（末个为空）、连续两个空白
  # （中间为空）。据此拒收并点名，不猜是哪个变量。合法清单用【单个】空白分隔，不受影响；
  # 换行分隔的清单允许一个结尾换行（heredoc 常带），故只把结尾的空格/制表符算作可疑。
  # nl 必须用【字面换行】赋值：`nl=$(printf '\n')` 得到的是空串（命令替换剥掉全部结尾换行），
  # 下面的 "$nl"* 会退化成 * 而匹配一切——单文件、正常多文件全被当成"有空白占位"拒收（实测 11 项回归红）。
  nl='
'
  # 直接替换制表符，保留全部末尾换行；命令替换会先吞掉它们，让空文件项绕过守卫。
  # case 本身允许单个结尾换行，但拒绝连续换行，无需预先删除结尾换行。
  probe=${files//$'\t'/ }
  case "$probe" in
    ' '*|"$nl"*|*' '|*'  '*|*" $nl"*|*"$nl "*|*"$nl$nl"*)
      # 变量【不能紧贴全角字符】：UTF-8 locale 下 bash 会把 `files」` 一起当变量名（set -u 直接报
      # unbound variable）。同 codev_report 的 $extra 与 codev_bg_sandboxed 的 ${mode}，一律用 printf %s 传。
      echo "⚠️ 文件清单里有空白占位（开头/结尾空白或连续两个空白）：多半是某个变量没绑定展开成了空串。" >&2
      printf '   收到的首参：「%s」。空 token 会被静默丢弃、只提交剩下的文件却报成功——先把变量绑好再回流。\n' "$files" >&2
      return 1 ;;   # 此时还没 mktemp 出 msg，没有临时文件要清
  esac
  shift 6                                   # 剩下的位置参数是要透传的 trailer，先写进 msg 再复用位置参数装文件列表
  msg=$(mktemp -t codev-msg.XXXXXX) || return 1
  {
    printf '%s\n\n' "$summary"
    printf 'Codev-Round: %s\n' "$round"
    printf 'Codev-Reviewed-By: %s\n' "$rev"
    printf 'Codev-Verified-P1: %s (prev %s)\n' "$p1" "$prev"
    for t in "$@"; do printf '%s\n' "$t"; done
  } > "$msg"
  # 把 <files> 拆成逐个位置参数。【不能】写 `set -- $files`：zsh 默认不对未加引号的变量做词拆分
  # （SH_WORD_SPLIT 关着，$# 恒为 1），而 `set -f` 在 zsh 里开的是 NO_RCS 而不是 NO_GLOB。
  # 用 read 逐行收：不依赖拆词、不经过通配，bash/zsh 行为一致。
  set --
  while IFS= read -r t; do [ -n "$t" ] && set -- "$@" "$t"; done <<CODEV_EOF
$(printf '%s\n' "$files" | tr ' \t' '\n\n')
CODEV_EOF
  if [ $# -lt 1 ]; then echo "⚠️ 没有给任何文件路径" >&2; rm -f "$msg"; return 1; fi
  for t in "$@"; do
    if [ -d "$t" ]; then
      echo "⚠️ $t 是目录：codev_commit_round 只收具体文件，否则会把工作树里无关的脏文件一并提交" >&2
      rm -f "$msg"; return 1
    fi
  done
  # 提交的是【整个文件的工作树内容】（文件粒度，不是 hunk 粒度）。若用户对该文件做了部分暂存
  # （index ≠ HEAD 且 index ≠ 工作树），git add 会把边界抹平、把用户没打算提交的那部分一起带走——拒收，让用户先处理。
  for t in "$@"; do
    if ! git --literal-pathspecs diff --cached --quiet -- "$t" 2>/dev/null && ! git --literal-pathspecs diff --quiet -- "$t" 2>/dev/null; then
      echo "⚠️ $t 同时有已暂存与未暂存的改动（部分暂存）：codev_commit_round 按整文件提交，会抹掉这个边界。先 git commit 或 git reset 该文件再回流" >&2
      rm -f "$msg"; return 1
    fi
  done
  # 逐文件记下 add 之前 index 就干净的那些：commit 失败时只撤回它们（用户自己整文件暂存好的那份不动）。
  local to_reset=
  for t in "$@"; do git --literal-pathspecs diff --cached --quiet -- "$t" 2>/dev/null && to_reset="$to_reset
$t"; done
  # -- 只结束选项，不会关闭 * 或 :(glob) 等 pathspec；所有操作必须一致使用字面路径。
  if ! git --literal-pathspecs add -- "$@"; then
    printf '%s\n' "$to_reset" | while IFS= read -r t; do [ -n "$t" ] && git --literal-pathspecs reset -q -- "$t" 2>/dev/null; done
    rm -f "$msg"; return 1
  fi
  if git --literal-pathspecs diff --cached --quiet -- "$@"; then echo "⚠️ $files 没有待提交的改动，跳过 commit" >&2; rm -f "$msg"; return 1; fi
  git --literal-pathspecs diff --cached --stat -- "$@" | sed 's/^/  暂存: /'
  git --literal-pathspecs commit -q -F "$msg" -- "$@"; rc=$?
  rm -f "$msg"
  # commit 失败时把刚 add 进去的撤回，别给用户留一个它没做过的暂存状态（只撤 add 之前 index 本来干净的那些文件）。
  if [ "$rc" != 0 ] && [ -n "$to_reset" ]; then
    printf '%s\n' "$to_reset" | while IFS= read -r t; do [ -n "$t" ] && git --literal-pathspecs reset -q -- "$t" 2>/dev/null; done
  fi
  [ "$rc" = 0 ] && echo "✔ 已提交第 $round 轮回流：$(git log -1 --format=%h) $summary"
  return $rc
}

# codev_prev_round_commit <path> <round> — 找触及 <path> 且 trailer 为 Codev-Round: <round-1> 的最近 commit（找不到输出空）。
# 取"上一轮回流改了什么"用 `git diff "$PREV^" -- <path>`（回流提交之前 → 当前工作树：含那次回流及之后未提交的改动）；
# 别写 `git diff "$PREV"`——回流已经提交，工作树与它相同时 diff 恒为空。
# 用途：第 N 轮提示词里内联 `git diff <该 commit> -- <path>`，让 agent 看到两版之间的真实差异而不是手写的"改动章节"。
codev_prev_round_commit() {
  local f="$1" round prev                      # 变量名不能叫 path：zsh 里它绑定 ${PATH}，见 codev_commit_round 的注释
  # 先归一再算术：r5 在算术里是未定义变量（得 -1、静默返回空），08 在 bash 里是非法八进制（中断调用方）。
  round=$(codev_key_round "$2" codev_prev_round_commit) || return 1
  prev=$((round - 1)); [ "$prev" -ge 1 ] || return 0
  # 历史 trailer 可能写成 r3 / 03（归一之前的提交），按同口径匹配。
  git log --format=%H -E --grep="^Codev-Round: r?0*$prev\$" -- "$f" 2>/dev/null | head -n 1
}

# codev_archive <slug> <round> — 把本会话本轮的 prompt/out/err/metrics 归档到 <主仓库根>/.superpowers/codev/<slug>/<rdir>/。
# 会话目录 24h 后被 GC，归档让"第 3 轮 codex 当时原话是什么"仍可查；目录用 common gitdir 的 info/exclude
# 保证不入库（本地生效、不改仓库的 .gitignore）；linked worktree 下统一落到主仓库根，避免删 worktree 时丢失归档。
# 支持规范数字轮次（3 / r3 / 03 → r3）及受控阶段标签（r4-check / r4-post / challenge）；同一会话多轮复用 CODEV_DIR 时，
# 自动过滤掉上一轮已归档且本轮未重新准备/未改动的陈旧 agent 文件，避免跨轮污染。
codev_archive() {
  [ $# -eq 2 ] || { echo "用法: codev_archive slug round" >&2; return 1; }
  local slug="$1" raw_r="$2" round="" suffix="" rdir="" root gitdir aroot dest_dir dest f files stage state_file legacy_state_file
  case "$raw_r" in
    challenge) rdir="challenge" ;;
    *-check)   round=$(codev_key_round "${raw_r%-check}" "⚠️ codev_archive") || return 1; rdir="r${round}-check" ;;
    *-post)    round=$(codev_key_round "${raw_r%-post}" "⚠️ codev_archive") || return 1; rdir="r${round}-post" ;;
    *)         round=$(codev_key_round "$raw_r" "⚠️ codev_archive") || return 1; rdir="r${round}" ;;
  esac
  root=$(git rev-parse --show-toplevel 2>/dev/null) || { echo "⚠️ 非 git 仓库，跳过归档" >&2; return 1; }
  # 不能硬写 $root/.git：worktree / submodule 里 .git 是【文件】，mkdir 会失败，exclude 就写不进去。
  # 要的是 common dir 而不是 --absolute-git-dir：linked worktree 的 info/exclude 只认共享 gitdir，
  # 写进 .git/worktrees/<name>/info/exclude 是不生效的（实测 check-ignore 仍为 NOT）。
  # 同时在 linked worktree 下把归档目录收敛到共享 gitdir 对应的主仓库根（${gitdir%/.git}），防止删 worktree 丢失历史。
  gitdir=$(git -C "$root" rev-parse --git-common-dir 2>/dev/null)
  case "$gitdir" in ''|/*) ;; *) gitdir="$root/$gitdir";; esac
  gitdir=$(cd "$gitdir" 2>/dev/null && pwd -P) || gitdir=""
  aroot=$(cd "$root" 2>/dev/null && pwd -P) || aroot="$root"
  if [ -n "$gitdir" ] && [ "$(basename "$gitdir")" = ".git" ] && [ -d "${gitdir%/.git}" ]; then
    aroot="${gitdir%/.git}"
  fi
  slug=$(printf '%s' "$slug" | tr -c 'A-Za-z0-9._-' '-')
  case "$slug" in ''|.|..) echo "⚠️ 归档 slug 无效" >&2; return 1;; esac
  dest_dir="$aroot/.superpowers/codev/$slug"
  dest="$dest_dir/$rdir"
  command -v python3 >/dev/null 2>&1 || { echo "⚠️ 原子发布归档需要 python3" >&2; return 1; }
  mkdir -p "$dest_dir" || return 1
  stage=$(mktemp -d "$dest_dir/.${rdir}.XXXXXX") || return 1
  if ! git -C "$root" check-ignore -q ".superpowers/codev/$slug/$rdir/x" 2>/dev/null; then
    [ -n "$gitdir" ] && mkdir -p "$gitdir/info" && printf '.superpowers/\n' >> "$gitdir/info/exclude"
  fi
  # 用 find 枚举并按 (aroot, slug) 过滤跨轮残留文件：状态保存在 dest_dir/.archive-state.json 以便跨 CODEV_DIR 会话持久化；
  # 若其全部关联文件与调用序号同上一轮归档时完全一致，说明本轮未重跑，不拷进新轮次（同轮幂等重复调用仍使用同一基线）。
  files=$(mktemp "$CODEV_DIR/codev-archive.XXXXXX") || { rmdir "$stage"; return 1; }
  state_file="$dest_dir/.archive-state.json"
  legacy_state_file="$CODEV_DIR/.codev-archive-state.json"
  if ! python3 - "$CODEV_DIR" "$state_file" "$aroot" "$slug" "$rdir" "select" "$legacy_state_file" > "$files" <<'CODEV_ARCHIVE_PY'
import glob, hashlib, json, os, re, sys
cdir, sfile, aroot, slug, rdir, mode, legacy_sfile = sys.argv[1:]
scope = aroot + "\n" + slug
pat = re.compile(r"^codev-(prompt|out|err|metrics|result)-(.+)\.(txt|json)$")
by_agent = {}
all_files = []
for name in sorted(os.listdir(cdir)):
    m = pat.match(name)
    if not m:
        continue
    fp = os.path.join(cdir, name)
    if os.path.islink(fp) or not os.path.isfile(fp):
        continue
    ag = m.group(2)
    by_agent.setdefault(ag, []).append((name, fp))
    all_files.append((ag, name, fp))

def agent_sig(ag, items):
    h = hashlib.sha256()
    prep = os.path.join(cdir, f".codev-prep-{ag}")
    if os.path.isfile(prep):
        with open(prep, "rb") as f:
            h.update(b"PREP:" + f.read() + b"\0")
    for name, fp in items:
        with open(fp, "rb") as f:
            d = hashlib.sha256(f.read()).hexdigest()
        h.update(f"{name}:{d}\0".encode("utf-8"))
    return h.hexdigest()

cur_sigs = {ag: agent_sig(ag, items) for ag, items in by_agent.items()}
state = {}
read_src = sfile if (os.path.isfile(sfile) and not os.path.islink(sfile)) else (
    legacy_sfile if (os.path.isfile(legacy_sfile) and not os.path.islink(legacy_sfile)) else ""
)
if read_src:
    try:
        with open(read_src, encoding="utf-8") as f:
            data = json.load(f)
            if isinstance(data, dict):
                state = data
    except Exception:
        state = {}

rec = state.get(scope)
if rec is None:
    baseline = {}
elif rec.get("cur_round") == rdir:
    baseline = rec.get("prev_sigs", {})
else:
    baseline = rec.get("last_sigs", {})

selected_agents = {ag for ag, sig in cur_sigs.items() if baseline.get(ag) != sig}
# 若存在新轮次变更，只归档本轮变更过的 agent；若没有任何文件则输出空。
# 若同对象跨轮调用但没有任何 agent 较上一轮发生变化，拒绝把旧文件原封不动拷成新轮次。
if rec is not None and rec.get("cur_round") != rdir and cur_sigs and not selected_agents:
    sys.stderr.write(f"⚠️ {slug}/{rdir} 没有任何较 {rec.get('cur_round')} 更新的 agent 输出，拒绝把旧文件重复归档\n")
    sys.exit(2)

out = sys.stdout.buffer
for ag, name, fp in all_files:
    if ag in selected_agents:
        out.write(fp.encode("utf-8") + b"\0")
CODEV_ARCHIVE_PY
  then
    rm -f "$files"; rmdir "$stage"; return 1
  fi
  if ! (
    trap '' TTOU TTIN 2>/dev/null
    while IFS= read -r -d '' f; do
      cp -- "$f" "$stage/" || exit 1
    done < "$files"
  ); then
    echo "⚠️ 归档复制失败，未发布：$dest" >&2
    rm -f "$files"; rm -rf "$stage"; return 1
  fi
  rm -f "$files"
  # rename 不会把目录移入已存在的目录；已发布的非空轮次只能幂等复用，不能覆盖历史。
  if ! python3 -c 'import os, sys; os.rename(sys.argv[1], sys.argv[2])' "$stage" "$dest" 2>/dev/null; then
    if ! diff -qr -- "$stage" "$dest" >/dev/null 2>&1; then
      echo "⚠️ 归档目标已存在且内容不同，或发布失败；历史未覆盖：$dest" >&2
      rm -rf "$stage"; return 1
    fi
    rm -rf "$stage"
  fi
  # 发布成功后记录本轮归档快照基线，供同对象后续轮次（含跨 CODEV_DIR 会话）识别未参与 agent 的残留文件。
  python3 - "$CODEV_DIR" "$state_file" "$aroot" "$slug" "$rdir" "$legacy_state_file" <<'CODEV_ARCHIVE_COMMIT_PY' 2>/dev/null || true
import hashlib, json, os, re, sys, tempfile
cdir, sfile, aroot, slug, rdir, legacy_sfile = sys.argv[1:]
scope = aroot + "\n" + slug
pat = re.compile(r"^codev-(prompt|out|err|metrics|result)-(.+)\.(txt|json)$")
by_agent = {}
for name in sorted(os.listdir(cdir)):
    m = pat.match(name)
    if not m: continue
    fp = os.path.join(cdir, name)
    if os.path.islink(fp) or not os.path.isfile(fp): continue
    by_agent.setdefault(m.group(2), []).append((name, fp))
cur_sigs = {}
for ag, items in by_agent.items():
    h = hashlib.sha256()
    prep = os.path.join(cdir, f".codev-prep-{ag}")
    if os.path.isfile(prep):
        with open(prep, "rb") as f: h.update(b"PREP:" + f.read() + b"\0")
    for name, fp in items:
        with open(fp, "rb") as f: d = hashlib.sha256(f.read()).hexdigest()
        h.update(f"{name}:{d}\0".encode("utf-8"))
    cur_sigs[ag] = h.hexdigest()
state = {}
read_src = sfile if (os.path.isfile(sfile) and not os.path.islink(sfile)) else (
    legacy_sfile if (os.path.isfile(legacy_sfile) and not os.path.islink(legacy_sfile)) else ""
)
if read_src:
    try:
        with open(read_src, encoding="utf-8") as f:
            data = json.load(f)
            if isinstance(data, dict):
                state = data
    except Exception:
        state = {}
rec = state.get(scope)
prev_sigs = {} if rec is None else (rec.get("prev_sigs", {}) if rec.get("cur_round") == rdir else rec.get("last_sigs", {}))
merged_last = dict(prev_sigs)
merged_last.update(cur_sigs)
state[scope] = {"cur_round": rdir, "prev_sigs": prev_sigs, "last_sigs": merged_last}
pending = None
try:
    fd, pending = tempfile.mkstemp(prefix=".archive-state-", dir=os.path.dirname(sfile) or ".")
    os.fchmod(fd, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        json.dump(state, f)
    os.replace(pending, sfile)
    pending = None
finally:
    if pending is not None and os.path.exists(pending):
        os.unlink(pending)
CODEV_ARCHIVE_COMMIT_PY
  # 只有真的忽略掉了才这么说——评审原文含仓库 diff，被误 `git add -A` 进仓库比不归档更糟。
  if git -C "$root" check-ignore -q ".superpowers/codev/$slug/$rdir/x" 2>/dev/null; then
    echo "已归档到 ${dest}（已被 git 忽略）"
  else
    echo "已归档到 ${dest}（⚠️ 未能写进 git 忽略，请勿 git add -A，自行确认它不进仓库）"
  fi
}

# codev_report <agent> [rc] [errfile] — 打印完成行 + 【按类别显式上报】+ 记账本。
# 关键：让调用方（Claude）不会把"无输出"误判成模型卡死、也不会把额度耗尽误判成成功；
# 超时(124)/额度/鉴权/turn/报错/空输出都清楚标注，并附 stderr 里的错误行原句（含 429 的重置时间）。
# 若调用方设了 CODEV_T0（epoch 秒，codev_bg_* 会设；未设则回退读 $CODEV_DIR/<agent>-t0），完成行附"用时 Ns"；能取到 token 就附。
codev_report() {
  local agent="$1" rc="${2:-0}" err="${3:-$CODEV_DIR/codev-err-$1.txt}" out="$CODEV_DIR/codev-out-$1.txt" cls secs="" extra="" lines tk cost note="" unwrap_rc=0 v="" t0="" osz=0 nlines=0
  # self / check 没有 CLI：正文要由编排器先用 Write 落进 codev-out-<agent>.txt 再 report；subagent 以错误结束
  # （API Error 529 Overloaded 等）时没有正文，要把错误原句写进 err 文件。9/11-9/25 六次把有报告的 G2 记成 empty，
  # 全是先 report 后落盘。所以：有 token 数、正文和 err 却都是空的 = 两样都没落盘，不记账、让调用方补齐再来。
  # 失败的 subagent 同样消耗 token（529 前可能已跑了 10 分钟），只要 err 里写了错误原句就照常归类（过载 → quota）。
  case "$agent" in self|check)
    # 调用戳：self/check 没有 codev_bg_* 替它清旧文件，发出前必须 codev_prepare_call（清空上一轮的正文/err/状态并写戳），
    # 记账后戳被消费。没有戳 = 本轮没准备过，正文/err 可能是上一轮留下的：--auto 多轮复用同一 CODEV_DIR 时，
    # 本轮 subagent 撞 529、只写了 err，旧报告就会被当成本轮 ✔（5861656 评审复现）。
    if [ ! -f "$CODEV_DIR/codev-call-$agent" ]; then
      printf '⚠️ %s 没有本轮调用戳：发出前先 codev_prepare_call %s（清掉上一轮的正文与错误文件），再落盘、再 codev_report（本次未记账）\n' "$agent" "$agent"
      return 1
    fi
    eval "v=\${CODEV_TOKENS_$agent:-}"
    if [ ! -s "$out" ] && [ ! -s "$err" ] && printf '%s' "$v" | LC_ALL=C grep -qE '^0*[1-9][0-9]*$'; then
      printf '⚠️ %s 的正文与错误文件都为空但 CODEV_TOKENS_%s=%s：subagent 返回了报告就用 Write 写进 %s，以错误结束就把错误原句写进 %s，再 codev_report（本次未记账）\n' "$agent" "$agent" "$v" "$out" "$err"
      return 1
    fi ;;
  esac
  codev_unwrap_result "$agent" || unwrap_rc=$?
  cls=$(codev_classify "$agent" "$rc" "$out" "$err")
  # 进程与限流/鉴权类别优先；其余情况下结构化 is_error/subtype 优先于正文中的 PASS、标题或退出码 0。
  if [ "$cls" != timeout ] && [ "$cls" != quota ] && [ "$cls" != auth ]; then
    case "$unwrap_rc" in 10) cls=turns;; 11|12) cls=error;; esac
  fi
  t0="${CODEV_T0:-}"
  if [ -z "$t0" ] && [ -s "$CODEV_DIR/$agent-t0" ]; then
    t0=$(head -n 1 "$CODEV_DIR/$agent-t0" 2>/dev/null | tr -d '[:space:]')
  fi
  case "$t0" in ''|*[!0-9]*) t0="";; *) [ "${#t0}" -le 18 ] || t0="";; esac
  if [ -n "$t0" ]; then
    secs=$(( $(date +%s) - t0 ))
    [ "$secs" -lt 0 ] && secs=0
  fi
  tk=$(codev_tokens "$agent")
  [ -n "$secs" ] && extra="用时 ${secs}s"
  [ -n "$tk" ] && extra="${extra:+$extra | }$tk"
  cost=$(codev_cost "$agent"); [ -n "$cost" ] && extra="${extra:+$extra | }$cost"
  # 全角括号不能紧贴 ${extra:+…}：bash 在 UTF-8 locale 下会把 `extra（` 一起当变量名（实测 set -u 下
  # 报 "extra（: unbound variable"）。先用普通赋值把括号包好，再以 %s 传给 printf。
  [ -n "$extra" ] && extra="（${extra}）"
  lines=$(codev_err_lines "$err" "$agent")
  # 用 printf %s 传变量（不要写 "exit=${rc}："——UTF-8 locale 下 bash 会把紧跟的全角字符与变量展开
  # 一起误扫，吞掉退出码；ASCII 冒号 + printf 稳）。
  case "$cls" in
    ok)      printf '✔ %s 完成 exit=0%s\n' "$agent" "$extra"
             [ -n "$lines" ] && { printf '  ⚠️ 但 stderr 含错误行（输出可能被截断，核对正文是否完整）:\n'; printf '%s\n' "$lines" | sed 's/^/  /'; }
             if [ -s "$out" ]; then
               osz=$(wc -c < "$out" 2>/dev/null | tr -d '[:space:]')
               nlines=$(LC_ALL=C grep -c '[^[:space:]]' "$out" 2>/dev/null || echo 0)
               if [ "${osz:-0}" -lt 300 ] && [ "${nlines:-0}" -le 1 ] && ! LC_ALL=C grep -qE '(^|[^A-Za-z])(PASS|FAIL|LGTM|P[0123])([^A-Za-z]|$)|✔|结论|发现|^#' "$out" 2>/dev/null; then
                 printf '  ⚠️ 输出极短（仅 1 行 / %s 字节且无评审结论标记），可能为截断的开场白或未识别报错，核对原文勿直接当有效评审\n' "$osz"
                 note="短输出待核"
               fi
             fi
             if [ "$agent" = self ] || [ "$agent" = check ]; then
               [ -z "$tk" ] && printf '  ⚠️ 未传有效 CODEV_TOKENS_%s（或为 0），本次子 agent 用量未计入账本\n' "$agent"
             fi
             if [ -s "$CODEV_DIR/codev-degraded-$agent" ]; then
               printf '  ⚠️ 该 agent 没有代码视野（%s），结论只基于提示词文本——按"无代码视野"降置信，B 栏假设别当已查证\n' "$(cat "$CODEV_DIR/codev-degraded-$agent" 2>/dev/null)"
               note="${note:+$note; }退化:无代码视野"
             fi ;;
    timeout) printf '⏭ %s 跳过（超时 rc=%s%s，撞 CODEV_TIMEOUT=%ss 安全网%s）→ 缩小核实范围/改路径引用少内联/或 export CODEV_TIMEOUT=1200 后重试\n' \
               "$agent" "$rc" "$([ "$rc" = 137 ] && printf '，进程 trap 了 TERM 由 -k 补 KILL')" "$CODEV_TIMEOUT" "${secs:+，用时 ${secs}s}" ;;
    quota)   printf '⛔ %s 额度/限流/过载（exit=%s，本轮无效，勿当评审呈现）:\n' "$agent" "$rc"
             { [ -n "$lines" ] && printf '%s\n' "$lines"; [ -s "$out" ] && head -c 600 "$out"; } | sed 's/^/  /'   # 长额度页只显示开头 600 字节
             echo "  → 跳过该 agent；错误串里若有重置时间，之后再试；换其它 agent 补位" ;;
    auth)    printf '⛔ %s 鉴权失败（exit=%s）→ 按 agents.md 的登录命令处理后重试:\n' "$agent" "$rc"
             printf '%s\n' "$lines" | sed 's/^/  /' ;;
    turns)   printf '⚠️ %s turn 预算耗尽（exit=%s，终稿未产出）→ 调高 --max-turns 并收窄核实范围到 3-5 条后重试:\n' "$agent" "$rc"
             printf '%s\n' "$lines" | sed 's/^/  /'
             [ "$unwrap_rc" = 10 ] && echo "  结构化结果标记 turn 预算耗尽，部分正文不能当作完成的评审" ;;
    empty)   printf '⚠️ %s 空输出（exit=0，stdout/stderr 均无内容，本轮无效）→ 先看 %s 分诊，勿当成"无问题"\n' "$agent" "$err" ;;
    error)   printf '⚠️ %s 非零退出/报错 exit=%s%s（stderr 错误行）:\n' "$agent" "$rc" "${secs:+，用时 ${secs}s}"
             [ "$unwrap_rc" = 11 ] && echo "  结构化结果标记失败，进程退出码 0 不代表评审成功"
             [ "$unwrap_rc" = 12 ] && echo "  结构化结果未能完成解析或保存，原文保留；修复 Python/存储故障后重试，不能据此认定评审完成"
             if [ -n "$lines" ]; then printf '%s\n' "$lines" | sed 's/^/  /'; elif [ -s "$err" ]; then tail -n 5 "$err" 2>/dev/null | sed 's/^/  /'; else echo "  (无 stderr)"; fi
             [ "$rc" = "127" ] && echo "  → 命令或依赖未找到（exit=127，多为非交互 subshell 缺 PATH）：核对 ~/.local/bin、/opt/homebrew/bin 或 CLI 安装路径"
             case "$lines" in *"context canceled"*) echo "  → reasonix 上游断流/被掐，多为提示词过大；缩到 ≤45KB 或改路径引用后重试一次";; esac ;;
  esac
  if [ "$cls" = quota ]; then
    note=$(codev_reset_note "$lines
$( [ -s "$out" ] && [ "$(wc -c < "$out" | tr -d ' ')" -lt 600 ] && cat "$out" )")
    if [ "$rc" = "124" ] || [ "$rc" = "137" ]; then
      note="${note:+$note; }超时前持续过载/限流"
    fi
  fi
  local to_lim=1800
  case "${CODEV_TIMEOUT:-}" in ''|*[!0-9]*) ;; *) [ "${#CODEV_TIMEOUT}" -le 9 ] && [ "$CODEV_TIMEOUT" -gt 1800 ] && to_lim="$CODEV_TIMEOUT" ;; esac
  if [ -n "$secs" ] && [ "$secs" -gt $((to_lim * 2)) ]; then
    note="${note:+$note; }跨时段恢复"
  fi
  codev_ledger_append "$agent" "$cls" "$rc" "${secs:-0}" "$note"
  case "$agent" in self|check) rm -f "$CODEV_DIR/codev-call-$agent";; esac   # 消费调用戳：同一份文件不能再记第二次
}

# codev_repo_copy <sbox> — 在沙盒里铺一份【只读仓库副本】到 <sbox>/repo。
# 解决"非原生只读 agent 是瞎子"：空目录让它们只能吃提示词里的文本，看不到 diff 之外的既有代码，
# 遇到"这个不变量在别处成立吗""这个函数真实调用方是谁"只能标存疑 → 假阳性。给一份【副本】既恢复
# 视野、又保住 cwd 隔离：顺手的写入落在副本上，真仓库不在 cwd 里，也就不需要快照/归因（防误写不防故意，
# 有 shell 的 agent 用绝对路径仍能碰到沙盒外）。
# 布局：<sbox> 本身可写（当 cwd，免得某些 CLI 往 cwd 写日志/会话就崩），<sbox>/repo 只读。
# 副本内容 = tracked + 未被 .gitignore 忽略的 untracked（即工作区当前状态，含待评审的未提交改动），
# 不含 .git（省体积；agent 跑不了 git 命令，diff 由提示词提供），且过滤掉明显的密钥文件（喂 tar 前按 basename
# 的 case 清单 + 解包后两轮 find，见 codev_repo_master 内注释）。
# ⚠️ 隐私边界变了：以前空目录只发提示词里那点文本，现在【整个工作区都可能被 agent 读取并发给它的模型】。
# 凡进副本的内容都要当作"已经发出去了"。文件名过滤只挡常见密钥文件名，挡不住硬编码在源码里的密钥——
# Step 2B 的 secret 扫描仍然必须做。仓库确实敏感就用 CODEV_SANDBOX_MODE=text 退回只喂文本，并排除在真仓库跑的 codex/gemini。
# 返回 0=已铺好，1=跳过（非 git 仓库 / 超体积闸门 / 拷贝失败），由调用方退回空目录模式并打退化标记。
# 【每个（仓库 + 工作区内容）签名只 tar 一次】：母本铺在会话目录里、路径带签名哈希（codev_master_path），
# 各 agent 的沙盒从母本 clone（见 codev_repo_copy）；同会话内改了代码再评会自动换新母本。
# 否则 N 个 agent = N 次全量 tar，大仓库上很浪费。实测 55MB / 2000 文件 / 6 agent：
# 「6 次全量 tar」5.06s → 「1 次 tar + 6 次 clone」2.72s；且 APFS clone 共享数据块——
# 额外 5 份副本的真实磁盘增量仅 6MB（df 实测；du 会虚报 ~280MB，它数不出共享块）。
CODEV_MASTER="$CODEV_DIR/codev-master-repo"

# codev_hash — stdin 的摘要（十六进制/数字串）。优先 shasum（macOS 自带 perl 版，Linux 也常有）：cksum 是 32 位 CRC，
# 碰撞可人为构造，撞上就静默复用错树；没有 shasum 才退回 POSIX 的 cksum。
# shasum 存在但跑不动（perl 环境坏）时也要能退到 cksum：先把 stdin 落到临时文件，依次尝试，谁先有输出用谁。
codev_hash() {
  # 临时文件放会话目录：输入含 git diff + 未跟踪文件全文，放 $TMPDIR 的话进程被杀就永久留一份工作区内容，GC 也不收它；
  # 会话目录随收尾 / 24h GC 一起删。CODEV_DIR 不可写时才退到 ${TMPDIR}。
  local t h; t=$(mktemp "$CODEV_DIR/codev-hash.XXXXXX" 2>/dev/null || mktemp -t codev-hash.XXXXXX) || return 1
  cat > "$t" || { rm -f "$t"; return 1; }
  if h=$(shasum < "$t" 2>/dev/null); then h=$(printf '%s' "$h" | cut -c1-40)
  elif h=$(cksum < "$t" 2>/dev/null); then h=$(printf '%s' "$h" | tr -cd '0-9')
  else rm -f "$t"; return 1; fi
  rm -f "$t"
  case "$h" in ''|*[!0-9a-f]*) return 1;; esac
  printf '%s' "$h"
}

# codev_master_path — 把母本路径【按仓库根 + 工作区状态】区分开，回填 CODEV_MASTER。
# 为什么需要：codev_repo_master 开头是无条件复用「母本已存在就直接用」。只要 CODEV_DIR 被复用
# （漏设时的固定路径、或用户在同一会话里换仓库/改完代码再评一轮），复用就会给出【错的树】：
#   - 跨仓库：repoB 的 agent 拿到 repoA 的母本（实测只看到 A 的文件、B 的一个都没有）；
#   - 同仓库二轮：改完代码再 review，agent 仍读第一轮的快照，把已修的问题当现存报、
#     新代码的缺陷全看不见（agents.md 里正是用这条理由否掉 git worktree 的）。
# 做法：哈希「仓库根 + HEAD + 工作区改动摘要」。任一变化 → 换一个母本目录 → 自然重铺；
# 没变化 → 命中同一个目录 → 保住"每个签名只 tar 一次"的收益。
codev_master_path() {
  local root sig h base
  root=$(git rev-parse --show-toplevel 2>/dev/null) || { printf '%s' "当前目录非 git 仓库" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null; return 1; }
  [ -n "$root" ] || { printf '%s' "当前目录非 git 仓库" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null; return 1; }
  # 工作区签名：HEAD + `git status --porcelain`（哪些文件脏了）+ 【脏文件的实际内容】（git diff HEAD 覆盖
  # tracked 的已暂存/未暂存改动，未跟踪文件直接 cat）。只哈希 porcelain 是不够的：它只有状态字母 + 路径，
  # 同一个已脏文件再改几行，porcelain 一个字节都不变 → 命中旧母本 → agent 读到上一轮快照（实测三次连改同路径）。
  # 成本只与脏文件规模相关，干净仓库几乎为零。xargs -r：GNU 空输入不执行，BSD 本就不执行且接受 -r 为空操作。
  # 整段在仓库根算：`git ls-files --others` 只列 cwd 之下，从子目录调用签名会不同——同一工作区铺两份母本，
  # 只改子目录之外的未跟踪文件时还会命中旧母本。cd 放在子 shell 里，不改调用方 cwd。
  base=$(git rev-parse --verify HEAD 2>/dev/null) || base=$(git hash-object -t tree /dev/null) || return 1
  # 空仓库以空树为基线；未跟踪文件带路径和字节长度，避免 ab+c 与 a+bc 拼接碰撞。
  # pipefail 只在子 shell 生效；上游读取或哈希失败都不得产生可复用的签名。
  # zsh 的 builtin read 在带 -d 时即使读管道也会对控制终端 SHTTY 调 tcsetattr，在 timeout 新进程组或后台下触发 SIGTTOU/SIGTTIN 挂起；
  # 且 zsh 每次 fork 子 shell 会重置父级 trap，故必须在执行 read 的当前管道进程内设 trap '' TTOU TTIN（不外泄给调用方）。
  sig=$( ( set -o pipefail
    ( cd "$root" || exit 1
      git status --porcelain --untracked-files=all || exit 1
      git diff "$base" --binary --no-color --no-ext-diff --no-textconv || exit 1
      git ls-files --others --exclude-standard -z | { trap '' TTOU TTIN 2>/dev/null; while IFS= read -r -d '' f; do
        if [ -f "$f" ] && [ ! -L "$f" ]; then
          size=$(wc -c < "$f") || exit 1
          printf '\0%s\0%s\0' "$f" "$size"
          cat -- "$f" || exit 1
        fi
      done; }
    ) | codev_hash
  ) 2>/dev/null ) || { echo "⚠️ 工作区内容读取或哈希失败，退回 text 模式" >&2; return 1; }
  h=$(printf '%s' "$root|$base|$sig" | codev_hash) || return 1
  h=$(printf '%s' "$h" | tr -cd '0-9a-f' | cut -c1-16)
  # 哈希为空（shasum 是 perl 脚本，perl 坏了 command -v 仍能找到它；cksum 也失败）就别铺：退成 .0 会让不同仓库/
  # 状态共用同一个母本——正是上面列的"复用错树"事故。返回 1 让调用方退回 text 模式。
  [ -n "$h" ] || { echo "⚠️ 母本签名计算失败（shasum 与 cksum 都没有输出），退回 text 模式" >&2; return 1; }
  CODEV_MASTER="$CODEV_DIR/codev-master-repo.$h"
  return 0
}

# codev_repo_master — 把工作区铺成【母本】 ${CODEV_MASTER}（每个签名只做一次，已存在就直接复用；建成后 chmod -R a-w）。
# 返回 0=可用，1=不可用（非 git / 超闸门 / 失败）。
codev_repo_master() {
  rm -f "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null
  codev_master_path || return 1     # 先按仓库+工作区状态定母本路径，避免复用到别的树
  if [ -d "$CODEV_MASTER" ]; then           # 已铺好，复用
    # 上一个 builder 若在 mv 之后、chmod 之前被杀，母本是可写的；复用前补一次 a-w（只有发布者会碰母本，补权限无竞争）。
    [ -n "$(find "$CODEV_MASTER" \( -type f -o -type d \) -perm -u+w 2>/dev/null | head -1)" ] && chmod -R a-w "$CODEV_MASTER" 2>/dev/null
    return 0
  fi
  # holder 必须在这里【一次性】声明：写成循环体内的 `local holder` 会在 zsh 下每轮打印
  # 「holder=<pid>」污染输出——zsh 未设 TYPESET_SILENT 时，对【已存在】的变量再执行不带赋值的
  # local/typeset 会显示它的当前值（实测等待循环每秒吐一行）。bash 无此行为。
  local root sz holder lock="$CODEV_MASTER.lock" waited=0 me rp
  # 【并发护栏】fan-out 时 N 个 agent 是 N 个独立 shell、会同时进到这里。没有锁的话它们会
  # 同时往同一个母本目录 tar，解出交错/截断的文件（agent 读到半个文件比读不到更糟）。
  # mkdir 是原子的：抢到的铺母本，没抢到的等它铺完再复用。
  until mkdir "$lock" 2>/dev/null; do
    [ -d "$CODEV_MASTER" ] && return 0      # 别人铺好了，直接用
    # 【陈旧锁回收】持锁进程可能已被杀（前台超时/Ctrl-C），锁却留着。不回收的话本会话
    # 后续每个 agent 都要白等满 300s 再退回 text 模式（等于副本功能静默失效）。
    # 判活【先看 PID 再看 mtime】：只凭 mtime 会偷走活锁——铺母本在慢盘/接近闸门的大仓上
    # 可能真的超过阈值，此时持锁者还在写，回收方却删掉它的锁和 .partial，两个进程同时往
    # 同一个 .partial 解 tar → 母本交错/截断（波及全部 agent）。`kill -0` 判进程是否还在。
    # 注意 -mmin +2 因 find 按整分钟截断，实际语义是【≥3 分钟】，仅作为 PID 丢失时的兜底。
    if [ -n "$(find "$lock" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
      holder=$(cat "$lock/pid" 2>/dev/null)
      # 持锁者还活着就不回收，继续等——宁可等满 300s 退回 text，也不能让两个 builder 并存。
      if [ -n "$holder" ] && kill -0 "$holder" 2>/dev/null; then
        :
      else
        # 【单一赢家】：N 个等待者会同时判定这把锁陈旧。原来各自 `rm -rf $lock; mkdir $lock`，
        # 结果 A 刚 mkdir 出来的新锁被 B 的 rm -rf 删掉、B 再 mkdir 成功，两个 builder 并存往同一个
        # .partial 里 tar（实测 15 个等待者里 5-8 个同时进 tar，母本只剩 5/100 个文件却 rc=0 发布）。
        # 光把 rm 换成 mv 也不够：判陈旧和动手之间有窗口，路径上可能已经换成别人刚 mkdir 的新锁
        # （实测 8 个等待者里 2-3 个的新锁被这样偷走，pid 文件写不进去、rc=1）。
        # 所以回收本身也要排他：先抢 .reclaim 子锁，只有拿到的那一个能动 $lock；拿到后【再核实一遍】
        # 陈旧（持锁者死了就没人能放它、又只有我能回收，核实通过后到 rm -rf 之间路径不可能被换掉），
        # 然后 rm 掉旧锁、放掉子锁、照常去抢 $lock——抢不到（有人比我快）也无妨，谁 mkdir 成功谁是唯一 builder。
        # 旧持锁者的 .partial 这里不碰：每个 builder 用带自己 pid 的 .partial.<pid>，死掉的由赢家按 pid 判活清掉。
        if mkdir "$lock.reclaim" 2>/dev/null; then
          # 子锁也记 owner，让下面的陈旧判定能 kill -0。写不进去就放弃这次回收：没 owner 的子锁 3 分钟后
          # 会被别人当陈旧删掉再回收，而我若恰好停顿到那之后才动手，删的就是别人的新锁。
          sh -c 'echo $PPID' > "$lock.reclaim/pid" 2>/dev/null; rp=$(cat "$lock.reclaim/pid" 2>/dev/null)
          holder=$(cat "$lock/pid" 2>/dev/null)
          if [ -n "$rp" ] && [ -n "$(find "$lock" -maxdepth 0 -mmin +2 2>/dev/null)" ] \
             && { [ -z "$holder" ] || ! kill -0 "$holder" 2>/dev/null; } \
             && [ "$(cat "$lock.reclaim/pid" 2>/dev/null)" = "$rp" ]; then rm -rf "$lock"; fi   # 动手前再确认子锁还是我的
          rm -rf "$lock.reclaim" 2>/dev/null
        elif [ -n "$(find "$lock.reclaim" -maxdepth 0 -mmin +2 2>/dev/null)" ]; then
          # 回收者自己死在半路（极窄窗口）：子锁也会陈旧。同样先 kill -0 判活，活着的不碰。
          holder=$(cat "$lock.reclaim/pid" 2>/dev/null)
          if [ -z "$holder" ] || ! kill -0 "$holder" 2>/dev/null; then rm -rf "$lock.reclaim"; fi
        fi
        # 【不能 continue】：回收失败时（如会话目录不可写）锁还在，continue 会跳过下面的
        # sleep 与 waited++ → 变成无 sleep 的忙等，把一个核吃满且永不退出（实测 timeout 124、
        # spins 上万）。故这里【不跳过】计时与休眠，让它照常走满 300s 再退回 text 模式。
        mkdir "$lock" 2>/dev/null && break     # 回收成功就立刻抢到锁，进入铺母本
      fi
    fi
    waited=$((waited+1))
    [ "$waited" -gt 300 ] && { printf '%s' "等待母本锁超时（>300s）" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null; return 1; }       # 等超过 ~300s 判失败（母本再大也该好了），退回 text 模式
    sleep 1
  done
  # 记下持锁者 pid，供上面的 kill -0 判活，也供放锁时确认是自己的锁。【不能用 $$】：fan-out 的 N 个
  # agent 若是同一个 shell 里 `( … ) &` 出来的子 shell，$$ 在 bash/zsh 下都是父 shell 的 pid——
  # 父 shell 一退出所有锁就"死"了，或者反过来 N 个 builder 共用同一个 .partial.<pid>。
  # `sh -c 'echo $PPID'` 作为直接子进程跑，PPID 就是当前这个（子）shell 自己的 pid，bash/zsh 一致。
  # 拿到锁后先看母本是不是已经有了：等待者在 until 里的 mkdir 恰在赢家放锁的瞬间成功，就会带着"已铺好"的
  # 母本再进一次临界区（自己 tar 一份再在 -e 处丢掉——不出错但白干一遍，builders 计数也会多一行）。
  if [ -d "$CODEV_MASTER" ]; then rm -rf "$lock" 2>/dev/null; return 0; fi
  sh -c 'echo $PPID' > "$lock/pid" 2>/dev/null
  me=$(cat "$lock/pid" 2>/dev/null)
  if [ -z "$me" ]; then
    # 写不进 pid 就【放弃】：带着空 pid 的锁 3 分钟后会被等待者按"持锁者已死"回收，两个 builder 并存。
    # 原来退回 me=$$ 继续构建正是这个窗口。放掉锁、退回 text 模式，比赌会话目录马上恢复可写更稳。
    rm -rf "$lock" 2>/dev/null
    printf '%s' "母本锁 pid 写入失败" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null
    echo "⚠️ 母本锁 pid 写入失败（$lock 不可写？），放弃铺母本，退回 text 模式" >&2
    return 1
  fi
  # 拿到锁了。下面用子 shell 包住全部工作，出口统一放锁——
  # 【不能】在中途直接 return：那样锁不会被删，同会话后续 agent 全卡死在上面的 until。
  # .partial 带持锁者 pid：builder 之间绝不共用同一个半成品目录，回收陈旧锁的人也不需要碰别人的。
  local rc=0 part="$CODEV_MASTER.partial.$me"
  (
    trap '' TTOU TTIN 2>/dev/null
    root=$(git rev-parse --show-toplevel 2>/dev/null) || exit 1
    [ -n "$root" ] || exit 1
    # 清掉【死掉的】builder 留下的 .partial.<pid>（被杀的前台超时/Ctrl-C）；活着的（pid 还在）不碰。
    while IFS= read -r -d '' d; do
      p=${d##*.partial.}
      case "$p" in *[!0-9]*|'') ;; *) kill -0 "$p" 2>/dev/null || rm -rf "$d";; esac
    done < <(find "$CODEV_DIR" -maxdepth 1 -type d -name "$(basename "$CODEV_MASTER").partial.*" -print0 2>/dev/null)
    # 体积闸门：只统计将被拷的文件（已被 .gitignore 排除的 node_modules/build 产物天然不计入）。
    # 空输入用 `|| true` 吞退出码（macOS 的 BSD xargs 其实接受 -r 且空输入本就不执行，见 codev_master_path 注释；
    # 这里不依赖 -r 只是为了少一个假设）；du 可能被 xargs 分批多次调用，awk 累加即可。
    # ⚠️ cd 必须在【整条管道之外】（即命令替换的子 shell 里）：若写成 `{ cd "$root" && git ls-files; } | xargs du`，
    # cd 只作用于管道左段的子 shell，右段的 du 仍在原 cwd 解析相对路径 → 全部 No such file → 恒得 0，闸门形同虚设。
    sz=$( cd "$root" 2>/dev/null && { git ls-files -z; git ls-files --others --exclude-standard -z; } \
          | { xargs -0 du -sk -- 2>/dev/null || true; } | awk '{s+=$1} END{print s+0}' )
    # 注：本机 xargs 空输入不执行命令（实测），故空仓库不会让 du 误measure整个 cwd；
    # 但【别指望 `|| true` 挡这个】——它只吞退出码，不阻止命令被空跑。若移植到会空跑的
    # xargs 版本上，需改成先判文件列表是否为空。
    if [ "${sz:-0}" -gt "$CODEV_MAX_COPY_KB" ] 2>/dev/null; then
      printf '%s' "工作区体积 ${sz}KB 超闸门 ${CODEV_MAX_COPY_KB}KB" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null
      exit 1
    fi
    echo "$me" >> "$CODEV_MASTER.builders" 2>/dev/null   # 进入临界区的 builder 记一行：测试据此断言"单一赢家"
    # 先解到 .partial 再原子改名：万一进程在解压中途被杀，留下的是 .partial，
    # 下次不会被 `[ -d "$CODEV_MASTER" ]` 误判成"已铺好"而让 agent 读到半个仓库。
    rm -rf "$part"
    mkdir -p "$part" || exit 1
    # tar 按 cwd 相对路径打包，故必须先 cd 进仓库根；--null -T - 读 NUL 分隔文件名（含空格/换行也安全）。
    # 密钥载体的过滤【在下面的 while 循环里按文件名（basename）做】，不用 tar 的 --exclude：
    # 副本会被外部模型读取，凡进副本的内容都视同已发送出去；但 --exclude 是按【路径分量】匹配的，
    # `*.env` 会把名叫 dark.env/ 的【目录】整棵子树静默吃掉（实测 src/themes/dark.env/colors.txt 一个不剩，
    # find 兜底也救不回 tar 根本没写出来的东西）。按 basename 用 case 匹配就只挡文件、不挡目录，
    # 且 bash/zsh 行为一致。（不用 grep：本机 grep 可能是 ugrep，其 -z 是"解压"而非 NUL 分隔。）
    # ⚠️ --no-recursion 是【必须的】：git ls-files 对 submodule 只输出一个 mode 160000 的
    # 目录路径（如 `sub`），tar 收到目录默认会【递归整个已初始化 submodule】——连 submodule
    # 自己的 untracked / 被它 .gitignore 忽略的文件一起打包（实测 sub/untracked_secret.txt
    # 进了包）。那既违反"tracked + 未忽略 untracked"的内容约定，也可能把私密数据发给外部模型。
    # 加了它，目录项只建空目录、不下钻；普通文件因 ls-files 已逐个列出，不受影响（实测）。
    # ⚠️ 必须把列表过滤成【当前真实存在的路径】再喂给 tar：`git ls-files` 列的是索引内容，
    # 已删未提交的 tracked 文件（`git rm` 前的 ` D` 状态，review 场景最常见的改动之一）仍在列表里，
    # tar 对它报 "Cannot stat" 并【整体退出非零】。配合上面的 pipefail，母本构建就此判失败 →
    # 每个沙盒 agent 静默退回 text 模式、`./repo` 功能全废（实测：删一个 tracked 文件即触发，
    # codev_repo_master rc=1、母本不存在）。bsdtar 不支持 --ignore-failed-read（实测 "not supported"），
    # 故只能在管道里先筛。-e 对 broken symlink 为假，补 -L 保住它（symlink 稍后统一 -delete）。
    ( set -o pipefail 2>/dev/null   # 让左段 git/tar 的失败也能传出去，不被右段 tar -xf 的 0 掩盖
      cd "$root" && { git ls-files -z; git ls-files --others --exclude-standard -z; } \
        | { trap '' TTOU TTIN 2>/dev/null; while IFS= read -r -d '' f; do
              { [ -e "$f" ] || [ -L "$f" ]; } || continue
              case "$f" in .git|.git/*|*/.git|*/.git/*) continue;; esac
              # 目录项（只可能是 submodule 挂载点，ls-files 对普通目录不输出）直通：过滤只挡【文件】，
              # 名叫 vendor.env 的 submodule 不该因为名字被整棵挡掉；--no-recursion 只建空目录、不下钻。
              [ -d "$f" ] && [ ! -L "$f" ] && { printf '%s\0' "$f"; continue; }
              # 只收普通文件与 symlink（symlink 稍后统一删）：FIFO/socket/设备文件进了副本，agent 一 cat 就阻塞到超时。
              { [ -f "$f" ] || [ -L "$f" ]; } || continue
              # 这份清单必须与下面 find -iname 那轮【一一对应】（那轮补大小写变体）。改一边就同步另一边。
              case "${f##*/}" in
                .env|*.env|.env.*|.envrc|*.pem|*.key|*.p12|*.pfx|id_rsa*|id_dsa*|id_ecdsa*|id_ed25519*|\
                *.keystore|*.jks|.netrc|.npmrc|*.tfvars|*.tfstate|*.tfstate.*) continue;;
              esac
              printf '%s\0' "$f"
            done; } \
        | tar -cf - --null -T - --no-recursion \
        | ( cd "$part" && tar -xf - ) ) 2>/dev/null \
      || { rm -rf "$part"; printf '%s' "tar 打包母本失败" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null; exit 1; }
    # 【P1 修复：symlink 穿透】tar 原样保留 tracked symlink。若仓库含指向仓库外的绝对路径
    # 链接，agent 经 ./repo/link 就能读到沙盒外的真实文件；更糟的是【能写穿】——实测
    # `chmod -R a-w` 之后 `echo X > repo/link` 仍成功改掉了真实目标（chmod 只改 symlink
    # 自身权限位，不保护目标）。那会击穿"写入只落在副本上"这条主防线，故一律删掉链接。
    find "$part" -type l -delete 2>/dev/null
    # 大小写盲区：上面 case 的 glob 大小写敏感（UPPER.KEY / .ENV 不被排除），
    # 故再用 -iname 做一轮大小写不敏感清扫兜底。
    # ⚠️ 必须加 -type f：不加会匹配到目录，`-delete` 虽拒删非空目录，但空目录/单文件目录仍会
    # 连带整棵子树消失。
    # 【这一轮必须覆盖上面 case 清单的【全部】文件名模式】，否则该项的大小写变体就成了裸奔——
    # case 那边大小写敏感，这里是唯一的兜底。改动任一边都要同步另一边（`*.key`/`*.env`/`*.jks`/
    # `id_*` 曾在一次修 credentials 的提交里被漏掉，导致 SERVER.KEY / PROD.ENV / ID_RSA 直接进副本）。
    # credentials* 不在这一轮里，它有自己的一轮（见下），因为需要额外的源码扩展名白名单。
    find "$part" -type f \( -iname '.env' -o -iname '*.env' -o -iname '.env.*' \
         -o -iname '.envrc' -o -iname '*.pem' -o -iname '*.key' -o -iname '*.p12' \
         -o -iname '*.pfx' -o -iname '*.keystore' -o -iname '*.jks' -o -iname '.netrc' \
         -o -iname '.npmrc' -o -iname 'id_rsa*' -o -iname 'id_dsa*' \
         -o -iname 'id_ecdsa*' -o -iname 'id_ed25519*' \
         -o -iname '*.tfvars' -o -iname '*.tfstate' -o -iname '*.tfstate.*' \) -delete 2>/dev/null
    # credentials 单独一轮：宽通配能挡住 gcp-credentials.json / aws_credentials /
    # credentials.yml.enc 这类前缀后缀变体，但会连 credentials.go / CredentialsProvider.kt 这类
    # 【合法源码】一起删。原来用"源码扩展名白名单"摘出来，可白名单永远列不全——.proto/.scala/.ex/
    # .sql/.tf/.xaml/.gradle 全被删了（实测 9/9）。改成【只删数据格式与无扩展名的】：凭证真正的
    # 载体就是 json/yml/ini/toml/properties/enc/pem/txt/csv/xml 这些和光秃秃的 credentials；
    # 其它任何扩展名一律视为源码留下。`! -name '*.*'` = 无扩展名。
    # 只在这里挡、不进上面的 case 清单：那边按文件名会连 credentials.proto 一起挡；这里 -type f 也不碰目录。
    find "$part" -type f -iname '*credentials*' \
         \( ! -name '*.*' -o -iname '*.json' -o -iname '*.yml' -o -iname '*.yaml' -o -iname '*.ini' \
            -o -iname '*.cfg' -o -iname '*.conf' -o -iname '*.toml' -o -iname '*.properties' \
            -o -iname '*.enc' -o -iname '*.gpg' -o -iname '*.asc' -o -iname '*.txt' -o -iname '*.csv' \
            -o -iname '*.xml' -o -iname '*.plist' -o -iname '*.env' -o -iname '*.pem' -o -iname '*.p12' \) \
         -delete 2>/dev/null
    # mv 前守卫：目标已存在时 `mv dir existingdir` 会把源【移进】目标里（实测 rc=0，
    # 得到 M/codev-master-repo.partial），`||` 分支根本不触发 → 母本里留个嵌套垃圾目录。
    [ -e "$CODEV_MASTER" ] && { rm -rf "$part"; exit 0; }   # 别人已铺好，复用
    # mv 失败但母本已在：别人先发布并已 chmod a-w，我的 mv 被 EACCES 挡住——那是好事，复用即可，别退回 text。
    # 快照一致性：签名是进临界区前算的，tar 期间工作区若被改，母本就是新旧混合的树、却挂着旧签名。
    # 构建完再算一次，不一致就丢掉这份（exit 2 让外层重试一次），一致才发布。子 shell 里重算只改子 shell 的 CODEV_MASTER。
    # 复算失败（哈希都没输出）也按"变了"处理：函数在赋值前就 return 1，CODEV_MASTER 保持旧值会被误判成"没变"而放行。
    codev_master_path 2>/dev/null || { rm -rf "$part"; exit 2; }
    if [ "$CODEV_MASTER" != "${part%.partial.*}" ]; then rm -rf "$part"; exit 2; fi
    mv "$part" "$CODEV_MASTER" || { rm -rf "$part"; [ -d "$CODEV_MASTER" ] && exit 0; exit 1; }
    # 双 builder 极窄窗口（上一行 -e 与 mv 之间别人先发布、且还没来得及 chmod）：mv 会把我的 .partial 移【进】它里面。
    # 母本已是 a-w，先给顶层 u+w 才能删掉嵌进去的那份。
    if [ -d "$CODEV_MASTER/${part##*/}" ]; then
      chmod u+w "$CODEV_MASTER" 2>/dev/null; chmod -R u+w "$CODEV_MASTER/${part##*/}" 2>/dev/null
      rm -rf "$CODEV_MASTER/${part##*/}"
    fi
    # 母本自己也 a-w：沙盒 agent 是同用户进程，枚举 $TMPDIR 就能找到母本；不锁的话一个带 Bash 的 agent
    # 能改写母本，后启动的 agent 从被改母本 clone 出副本、评审建立在被篡改的代码上。
    # 会话收尾 rm -rf 前要先 chmod -R u+w（agents.md 收尾清理段与 codev_sbox_gc 都已这么做）。
    chmod -R a-w "$CODEV_MASTER" 2>/dev/null
    # chmod 失败（ACL/只读挂载/部分 I/O 错）不能静默：还有可写文件就当铺失败，删掉退回 text，别让 ▶ 行谎称只读。
    # 文件和目录都查：目录可写 = agent 能在母本里建/删文件，后启动的 agent 会 clone 到被改的树。
    # 注意此时母本已 mv 到位，until 里的等待者可能在下面 rm 之前看到它并开始 clone——它们 clone 出的副本
    # 会在 codev_repo_copy 自己的校验里再被拦一次，所以不会有 agent 拿到可写副本，只是白干一次。
    # 除了看 mode 位，再做一次【有效权限】探针：ACL/特殊文件系统可能在 u+w 清掉后仍允许写。能在母本根建目录就是没锁住。
    # 探针：mkdir 成功就是不安全，rmdir 成败不参与判定（原来写 mkdir && rmdir，rmdir 失败反而判成安全、还留下探针目录）。
    probe=; if mkdir "$CODEV_MASTER/.codev-probe" 2>/dev/null; then probe=1; rmdir "$CODEV_MASTER/.codev-probe" 2>/dev/null; fi
    if [ -n "$probe" ] || [ -n "$(find "$CODEV_MASTER" \( -type f -o -type d \) -perm -u+w 2>/dev/null | head -1)" ]; then
      printf '%s' "母本 chmod -R a-w 权限锁定未生效" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null
      echo "⚠️ 母本 chmod -R a-w 未完全生效，放弃副本模式" >&2
      chmod -R u+w "$CODEV_MASTER" 2>/dev/null; rm -rf "$CODEV_MASTER"; exit 1
    fi
  ); rc=$?
  # exit 2 = 构建期间工作区变了：放锁后重试一次（新签名 → 新母本路径）；再变就退回 text。
  if [ "$rc" = 2 ]; then
    holder=$(cat "$lock/pid" 2>/dev/null); [ -n "$lock" ] && [ "$holder" = "$me" ] && rm -rf "$lock" 2>/dev/null
    if [ -z "${CODEV_MASTER_RETRIED:-}" ]; then CODEV_MASTER_RETRIED=1; codev_repo_master; rc=$?; unset CODEV_MASTER_RETRIED; return $rc; fi
    printf '%s' "铺母本期间工作区持续变化" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null
    echo "⚠️ 铺母本期间工作区持续变化，退回 text 模式" >&2; return 1
  fi
  # 放锁：无论上面成败都执行。用 rm -rf 而不是 rmdir——锁目录里有 pid 文件（非空），
  # rmdir 会静默失败（实测：锁泄漏 → 同会话后续每个 agent 白等 300s 再退回 text 模式，
  # 副本功能静默失效）。空值守卫防 CODEV_MASTER 意外为空时 rm -rf 打到 ".lock" 之外的东西。
  # 【只放自己的锁】：pid 文件写着别人 → 那是别人在陈旧回收后新拿的锁，删了它就又是两个 builder 并存。
  # pid 为空也不放：自己的锁 pid 写失败时上面已经放掉并返回，走到这里 pid 一定写成功过；
  # 现在为空只可能是别人刚 mkdir 还没来得及写——那是别人的锁。
  holder=$(cat "$lock/pid" 2>/dev/null)
  if [ -n "$lock" ] && [ "$holder" = "$me" ]; then rm -rf "$lock" 2>/dev/null; fi
  return $rc
}

codev_repo_copy() {
  local sbox="$1" probe
  codev_repo_master || return 1              # 母本（每个工作区签名只 tar 一次，已 chmod -R a-w）
  # secret 扫描钉住的母本（SKILL 2B 第 3 步写 codev-scanned-master）：扫描与 fan-out 之间工作区被改，签名就变、
  # 母本就是另一份没扫过的树——返回 2，codev_bg_sandboxed 据此【不启动】该 agent（不退回空目录硬跑），别把没扫过的内容发出去。
  # 没有钉子（未扫或 text 模式）就不拦。返回：0 已铺好 / 1 铺失败（调用方退回空目录并标退化）/ 2 钉子不匹配（调用方中止）。
  if [ -s "$CODEV_DIR/codev-scanned-master" ] && [ "$(cat "$CODEV_DIR/codev-scanned-master")" != "$CODEV_MASTER" ]; then
    echo "⚠️ 工作区在 secret 扫描之后又变了（母本 $(basename "$CODEV_MASTER") ≠ 已扫描的 $(basename "$(cat "$CODEV_DIR/codev-scanned-master")")），拒绝铺副本；重扫后再发" >&2
    return 2   # 2 = 钉子不匹配：调用方必须【中止启动】，不能退回空目录（见 codev_bg_sandboxed）
  fi
  # 从母本给这个 agent 拷一份【独立】副本：`cp -c` 在 APFS 上走 clonefile（写时复制）——
  # 秒级完成、几乎不占额外磁盘，但各 agent 之间【互不影响】（实测改 clone1 不影响母本和 clone2）。
  # 非 APFS / 不支持 -c 的平台自动退回普通 cp -R（-c 失败时重试一次）。
  # 为什么不用硬链接共享一份：硬链接是【同一个 inode】，任一 agent 若绕过 chmod 改了文件，
  # 会串到所有 agent 和母本；clone 是写时复制，改动只落在自己那份。
  # ⚠️ 回退前【必须】清掉残缺目标：`cp -c` 若在建好 $sbox/repo 之后才失败（ENOSPC、跨卷、
  # 个别 inode 不支持 clonefile），紧接着的 `cp -R src dst`【dst 已存在】语义变成"拷进 dst 内部"
  # → $sbox/repo/codev-master-repo/…，且 rc=0（实测）。agent 看到的 ./repo 布局全错、
  # 提示词里承诺的路径全部失效，而 ▶ 行仍显示"只读仓库副本"，故障完全静默。
  # ⚠️ 母本是 a-w 的，cp/clone 会原样带过来权限位；残缺目标 rm -rf 之前必须先 chmod -R u+w，
  # 否则 rm 在只读子树上失败、残缺目录还在，下一步 cp -R 就又变成"拷进内部"（实测 rm 报 Permission denied）。
  cp -c -R "$CODEV_MASTER" "$sbox/repo" 2>/dev/null \
    || { chmod -R u+w "$sbox/repo" 2>/dev/null; rm -rf "$sbox/repo"; cp -R "$CODEV_MASTER" "$sbox/repo" 2>/dev/null; } \
    || { chmod -R u+w "$sbox/repo" 2>/dev/null; rm -rf "$sbox/repo"; printf '%s' "cp/clone 拷贝副本失败" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null; return 1; }   # 失败也自清理：否则 text 模式下会残留半个 repo
  chmod -R a-w "$sbox/repo" 2>/dev/null   # 纵深防御：误写立即报错，而不是静默改副本
  probe=; if mkdir "$sbox/repo/.codev-probe" 2>/dev/null; then probe=1; rmdir "$sbox/repo/.codev-probe" 2>/dev/null; fi   # mkdir 成功即不安全
  if [ -n "$probe" ] || [ -n "$(find "$sbox/repo" \( -type f -o -type d \) -perm -u+w 2>/dev/null | head -1)" ]; then   # mode 位 + 有效权限探针
    chmod -R u+w "$sbox/repo" 2>/dev/null; rm -rf "$sbox/repo"; printf '%s' "副本 a-w 权限锁定未生效" > "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null; return 1
  fi
  return 0
}

# codev_prepare_call <agent> — 清理本轮输出与计量；在提前跳过路径之前执行，不改变调用者 umask。
# codev_readonly_argv_check <agent> <argv...> — 启动前核对各家 CLI 的只读参数（2026-09-26 实测矩阵，见 agents.md「只读实测」）：
# 缺必备参数或出现放行类参数就输出原因并返回 1，调用方不启动 CLI。实测里除 codex 外，参数一错各家都能写到仓库外
# （pi 的 --exclude-tools edit,write、reasonix 的默认 workspace-write 都曾在 skill 的写法里）。
# 只做整元素精确匹配：提示词是一个长 argv 元素，正文里出现 "--yolo" 之类的字样不会误判。
# 未登记的 agent 标签不校验（库不认识它的参数），由调用方自负。
codev_readonly_argv_check() {
  local agent="$1"; shift
  local a prev="" req="" have=0 tools="" tools_seen=0 sub="" afile="" afiles=0 dis="," tools_n=0 dis_n=0 codex_ap=0 codex_val="" codex_end=0
  case "$agent" in
    dsh)
      local dsh_phase=0 dsh_arg_pos=0 dsh_expect="" dsh_prof="" dsh_prof_n=0 dsh_pfile="" dsh_patch_n=0 dsh_json=0
      for a in "$@"; do
        case "$a" in
          --yolo|-y|--dangerously-skip-permissions|--dangerously-bypass-approvals-and-sandbox|--full-auto|--auto|--dangerously-skip-permissions=*|--always-approve)
            echo "放行类参数 $a"; return 1 ;;
        esac
        case "$prev:$a" in
          --approval-mode:yolo|--approval-mode:auto_edit|--permission-mode:danger-full-access|--permission-mode:workspace-write|--permission-mode:bypassPermissions|--permission-mode:bypass_permissions|--permission-mode:acceptEdits|--permission-mode:auto|--permission-mode:dontAsk|-s:workspace-write|-s:danger-full-access|--sandbox:workspace-write|--sandbox:danger-full-access)
            echo "放行类参数 $prev $a"; return 1 ;;
        esac
        case "$a" in --approval-mode=yolo|--approval-mode=auto_edit|--permission-mode=danger-full-access|--permission-mode=workspace-write|--permission-mode=bypassPermissions|--permission-mode=bypass_permissions|--permission-mode=acceptEdits|--permission-mode=auto|--permission-mode=dontAsk|--sandbox=workspace-write|--sandbox=danger-full-access)
          echo "放行类参数 $a"; return 1 ;;
        esac
        prev="$a"
      done
      for a in "$@"; do
        if [ "$dsh_phase" = 0 ]; then
          case "$a" in
            env) continue ;;
            DSH_PERMISSION_MODE=*)
              if [ "${a#DSH_PERMISSION_MODE=}" != read-only ]; then
                echo "dsh 的 DSH_PERMISSION_MODE 须为 read-only，收到「${a}」"; return 1
              fi
              continue ;;
            *=*) continue ;;
            dsh|*/dsh) dsh_phase=1; continue ;;
            *) echo "dsh 调用缺少可执行命令名 dsh（收到「${a}」）"; return 1 ;;
          esac
        fi
        if [ -n "$dsh_expect" ]; then
          case "$dsh_expect" in
            profile) dsh_prof="$a"; dsh_prof_n=$((dsh_prof_n + 1)) ;;
            patch)   dsh_pfile="$a"; dsh_patch_n=$((dsh_patch_n + 1)) ;;
          esac
          dsh_expect=""
          continue
        fi
        [ "$a" = -- ] && break
        dsh_arg_pos=$((dsh_arg_pos + 1))
        [ "$dsh_arg_pos" = 1 ] && [ "$a" = plugin ] && { echo "dsh 不接受 plugin 子命令"; return 1; }
        case "$a" in
          --from-default-profile|--from-default-profile=*|--session-id|--session-id=*|--dump-config|--dump-default-config|--dump-config-schema)
            echo "dsh 不接受 ${a}"; return 1 ;;
          --profile) dsh_expect=profile ;;
          --profile=*) dsh_prof="${a#--profile=}"; dsh_prof_n=$((dsh_prof_n + 1)) ;;
          --patch) dsh_expect=patch ;;
          --patch=*) dsh_pfile="${a#--patch=}"; dsh_patch_n=$((dsh_patch_n + 1)) ;;
          --json) dsh_json=1 ;;
          -h|--help|-V|--version) ;;
          -*) ;;
          *)
            if [ "$dsh_arg_pos" = 1 ]; then
              dsh_prof="$a"; dsh_prof_n=$((dsh_prof_n + 1))
            fi ;;
        esac
      done
      [ -z "$dsh_expect" ] || { echo "dsh 选项缺少参数值（--${dsh_expect}）"; return 1; }
      [ "$dsh_prof_n" = 1 ] && [ "$dsh_prof" = headless ] || { echo "dsh 须恰好指定 --profile headless（或首参 headless），收到「${dsh_prof:-<未指定>}」(次数=${dsh_prof_n})"; return 1; }
      [ "$dsh_patch_n" = 1 ] || { echo "dsh 须恰好指定一个 --patch 只读补丁（现有 ${dsh_patch_n} 个）"; return 1; }
      [ "$dsh_json" = 1 ] || { echo "dsh 须带 --json 以输出结构化 NDJSON 与精确 token 计量"; return 1; }
      case "$dsh_pfile" in /*) ;; *) echo "dsh 的 --patch 须是绝对路径（沙盒 cwd 下相对路径指向别的文件）：$dsh_pfile"; return 1 ;; esac
      codev_dsh_patch_file_ok "$dsh_pfile" || return 1
      return 0 ;;
  esac
  for a in "$@"; do
    case "$a" in
      --yolo|-y|--dangerously-skip-permissions|--dangerously-bypass-approvals-and-sandbox|--full-auto|--auto|--dangerously-skip-permissions=*|--always-approve)
        echo "放行类参数 $a"; return 1 ;;
    esac
    case "$prev:$a" in
      --approval-mode:yolo|--approval-mode:auto_edit|--permission-mode:danger-full-access|--permission-mode:workspace-write|--permission-mode:bypassPermissions|--permission-mode:bypass_permissions|--permission-mode:acceptEdits|--permission-mode:auto|--permission-mode:dontAsk|-s:workspace-write|-s:danger-full-access|--sandbox:workspace-write|--sandbox:danger-full-access)
        echo "放行类参数 $prev $a"; return 1 ;;
    esac
    case "$a" in --approval-mode=yolo|--approval-mode=auto_edit|--permission-mode=danger-full-access|--permission-mode=workspace-write|--permission-mode=bypassPermissions|--permission-mode=bypass_permissions|--permission-mode=acceptEdits|--permission-mode=auto|--permission-mode=dontAsk|--sandbox=workspace-write|--sandbox=danger-full-access)
      echo "放行类参数 $a"; return 1 ;;
    esac
    case "$agent" in
      codex)
        if [ "$codex_end" = 0 ]; then
          if [ "$a" = -- ]; then
            codex_end=1
          else
            [ -z "$sub" ] && case "$a" in exec|review) sub="$a";; esac
            case "$prev:$a" in
              -s:read-only|--sandbox:read-only) have=1;;
              -a:*|--ask-for-approval:*)
                [ "$a" = never ] || { echo "codex 不接受非 never 的 ${prev} ${a}"; return 1; } ;;
              -c:*|--config:*)
                codex_val=$(printf '%s' "$a" | tr -d '[:space:]')
                case "$codex_val" in
                  'approval_policy="never"'|"approval_policy='never'"|'approval_policy=never') codex_ap=1 ;;
                  approval_policy=*) echo "codex 不接受非 never 的 ${a}"; return 1 ;;
                esac ;;
            esac
            case "$a" in
              --sandbox=read-only|-s=read-only) have=1;;
              -a=*|--ask-for-approval=*)
                [ "${a#*=}" = never ] || { echo "codex 不接受非 never 的 ${a}"; return 1; } ;;
              -c=*|--config=*)
                codex_val=$(printf '%s' "${a#*=}" | tr -d '[:space:]')
                case "$codex_val" in
                  'approval_policy="never"'|"approval_policy='never'"|'approval_policy=never') codex_ap=1 ;;
                  approval_policy=*) echo "codex 不接受非 never 的 ${a}"; return 1 ;;
                esac ;;
            esac
          fi
        fi ;;
      gemini)   case "$prev:$a" in --approval-mode:plan) have=1;; esac; [ "$a" = --approval-mode=plan ] && have=1 ;;
      reasonix) case "$prev:$a" in --permission-mode:read-only) have=1;; esac; [ "$a" = --permission-mode=read-only ] && have=1 ;;
      opencode) case "$prev:$a" in --agent:plan) have=1;; esac; [ "$a" = --agent=plan ] && have=1 ;;
      pi|codebuddy|qoderclicn)
        case "$prev" in --tools|-t) tools_seen=1; tools="$tools,$a";; esac ;;
      grok)
        # 空格与 = 两种形式都认（1.0.44 实测 --tools=… 有效）；同一选项重复出现 clap 直接报错退出，守卫先拒
        case "$prev" in --tools) tools_seen=1; tools="$tools,$a"; tools_n=$((tools_n + 1));; --disallowed-tools) dis="$dis,$a,"; dis_n=$((dis_n + 1));; esac
        case "$a" in --tools=*) tools_seen=1; tools="$tools,${a#--tools=}"; tools_n=$((tools_n + 1));; --disallowed-tools=*) dis="$dis,${a#--disallowed-tools=},"; dis_n=$((dis_n + 1));; esac
        case "$a" in
          # agent 定义可自带工具集，绕过 --tools 白名单
          --agent|--agents|--agent=*|--agents=*) echo "grok 不接受 ${a}（agent 定义可自带工具集）"; return 1 ;;
          # 换工作目录 / 建 worktree / 续会话并还原代码快照：都能把 CLI 带出沙盒或让 CLI 自己写仓库（实测 --cwd 直接读到指定目录）
          --cwd|--cwd=*|-w|--worktree|--worktree=*|--worktree-ref|--worktree-ref=*|--ref|--ref=*|--restore-code|-r|--resume|--resume=*|-c|--continue|--fork-session)
            echo "grok 不接受 ${a}（会离开沙盒 cwd 或由 CLI 自己写仓库）"; return 1 ;;
        esac ;;
      kimi)
        case "$prev" in --agent-file) afiles=$((afiles + 1)); afile="$a";; esac
        case "$a" in --agent-file=*) afiles=$((afiles + 1)); afile="${a#--agent-file=}";; esac
        # --agent 换成内置档案（全部工具）；--add-dir 把沙盒外目录加进工作区；续会话会沿用旧会话的档案
        case "$a" in --agent|--agent=*|--add-dir|--add-dir=*|-S|--session|--session=*|-c|--continue)
          echo "kimi 不接受 ${a}"; return 1;; esac ;;
    esac
    prev="$a"
  done
  case "$agent" in
    codex)
      [ "$sub" = review ] && return 0                         # review 子命令实测默认 read-only 沙盒（不吃 -s）
      [ "$have" = 1 ] || { echo "codex exec 缺 -s read-only"; return 1; }
      [ "$codex_ap" = 1 ] || { echo "codex exec 缺 -c 'approval_policy=\"never\"'"; return 1; } ;;
    gemini)   [ "$have" = 1 ] || { echo "gemini 缺 --approval-mode plan"; return 1; } ;;
    reasonix) [ "$have" = 1 ] || { echo "reasonix 缺 --permission-mode read-only（不带时默认 workspace-write，实测可写工作区）"; return 1; } ;;
    opencode) [ "$have" = 1 ] || { echo "opencode 缺 --agent plan"; return 1; } ;;
    pi|codebuddy|qoderclicn|grok)
      [ "$tools_seen" = 1 ] || { echo "$agent 缺只读工具白名单 --tools（pi 的 --exclude-tools edit,write 实测挡不住 bash 写入）"; return 1; }
      local t ok
      case "$agent" in pi) ok=' read grep find ls ';; grok) ok=' read_file list_dir grep ';; *) ok=' Read Glob Grep ';; esac
      # grok 的空 --tools 未实测（其它家 "" = 全禁，grok 可能当成不限），按不合规处理
      if [ "$agent" = grok ]; then
        [ -z "$(printf '%s' "$tools" | tr -d ', ')" ] && { echo "grok 的 --tools 为空（未实测，可能等于不限）"; return 1; }
        # --tools 白名单之外 grok 仍注册 use_tool/search_tool，能调到从 Claude 配置/插件带进来的 MCP 工具（1.0.44 实测）
        dis=$(printf '%s' "$dis" | tr -d ' ')
        case "$dis" in *,use_tool,*) ;; *) echo "grok 缺 --disallowed-tools search_tool,use_tool（否则经 use_tool 可调 MCP 工具）"; return 1;; esac
        case "$dis" in *,search_tool,*) ;; *) echo "grok 缺 --disallowed-tools search_tool,use_tool（否则经 use_tool 可调 MCP 工具）"; return 1;; esac
      fi
      if [ "$agent" = grok ] && { [ "$tools_n" -gt 1 ] || [ "$dis_n" -gt 1 ]; }; then
        echo "grok 的 --tools / --disallowed-tools 只能各出现一次（clap：cannot be used multiple times）"; return 1
      fi
      # `*` 语义上就是"全部工具"；逐项核对放进 set -f 子 shell：不关 glob 时 bash 会把 * ? [..] @(..) 展开成 cwd 里的文件名
      case "$tools" in *\**) echo "$agent 的 --tools 含 *（即全部工具）"; return 1;; esac
      ( set -f; for t in $(printf '%s' "$tools" | tr ', ' '\n\n'); do
          case "$ok" in *" $t "*) ;; *) echo "$agent 的 --tools 含非只读工具 ${t}（只允许${ok% }）"; exit 1;; esac
        done ) || return 1 ;;
    kimi)
      [ "$afiles" = 1 ] || { echo "kimi 须恰好一个 --agent-file（用 codev_kimi_agent_file 生成；-p 不能与 --plan 同用，默认档案有 Bash/Write/Edit）"; return 1; }
      # CLI 是 cd 进沙盒后才启动的：相对路径在这里核对的与 kimi 实际加载的不是同一个文件
      case "$afile" in /*) ;; *) echo "kimi 的 --agent-file 须是绝对路径（沙盒 cwd 下相对路径指向别的文件）：$afile"; return 1;; esac
      codev_kimi_agent_file_ok "$afile" || return 1 ;;
  esac
  return 0
}

# codev_kimi_agent_file — 写出 kimi 的只读档案 $CODEV_DIR/codev-kimi-readonly.md 并打印路径。kimi-code 2.x 的
# -p 不能与 --plan 同用，默认档案带 Bash/Write/Edit；档案 frontmatter 的 tools 是工具白名单（2.1.1 实测只剩
# Glob/Grep/Read）。用法：codev_bg_sandboxed kimi kimi -p "$(cat "$PROMPT")" --agent-file "$(codev_kimi_agent_file)"
codev_kimi_agent_file() {
  local f="$CODEV_DIR/codev-kimi-readonly.md"
  [ -n "$CODEV_DIR" ] && [ -d "$CODEV_DIR" ] || { echo "⚠️ CODEV_DIR 未设置" >&2; return 1; }
  ( umask 077; printf '%s\n' --- 'name: codev-readonly' 'description: codev read-only reviewer' 'tools: Read, Glob, Grep' --- \
    'You are a read-only reviewer running non-interactively. You can only read and search files; never try to modify anything.' \
    'Follow the user prompt exactly and answer in its language.' > "$f" && chmod 600 "$f" ) || { echo "⚠️ 写 kimi 只读档案失败" >&2; return 1; }
  # 文件已存在时 > 只截断不改 mode，所以 umask 之外还要 chmod
  printf '%s\n' "$f"
}

# codev_kimi_agent_file_ok <path> — 守卫用：档案必须可读，frontmatter 里恰好一行 `tools:`，值要在【这一行内完整】：
# 单行 `a, b` / `[a, b]` / `"a, b"`，每项都在 Read/Glob/Grep 内。没有 tools / tools: * 都等于全部工具。
# 这里不是 YAML 解析器，只保证"认得的形式一定安全、认不得的一律拒收"：2.1.1 实测 kimi 用真 YAML 解析，
# `tools: Read,` + 缩进的 `Bash`、`tools: [Read,` + 列 0 的 `Bash]`、`tools: "Read,` + `Bash"` 都会折成 Read,Bash——
# 所以 frontmatter 里任何缩进行、值以 , 结尾、[ 未闭合、引号未闭合、块标量 > | 全部拒收。
codev_kimi_agent_file_ok() {
  local f="$1" fm n v
  [ -r "$f" ] || { echo "kimi 的 --agent-file 不可读：$f"; return 1; }
  fm=$(awk 'NR==1{ if ($0!="---") exit; next } $0=="---"{ exit } { print }' "$f")
  if printf '%s\n' "$fm" | grep -q '^[[:space:]]'; then echo "kimi 档案 frontmatter 含缩进续行（多行 YAML 值不解析，可能续出 Bash）"; return 1; fi
  n=$(printf '%s\n' "$fm" | grep -c '^tools:')
  [ "$n" = 1 ] || { echo "kimi 档案须恰好一行 tools:（现有 ${n} 行；缺省即全部工具）"; return 1; }
  v=$(printf '%s\n' "$fm" | sed -n 's/^tools:[[:space:]]*//p' | sed 's/[[:space:]]*$//')
  case "$v" in
    '') echo "kimi 档案的 tools 为空（单行形式才认）"; return 1 ;;
    *,) echo "kimi 档案的 tools 以 , 结尾（可能续到下一行）"; return 1 ;;
    \[*\]) v=${v#\[}; v=${v%\]} ;;
    \[*) echo "kimi 档案的 tools 的 [ 未在本行闭合"; return 1 ;;
    \"*\") [ ${#v} -ge 2 ] || { echo "kimi 档案的 tools 引号未闭合"; return 1; }; v=${v#\"}; v=${v%\"} ;;
    \'*\') [ ${#v} -ge 2 ] || { echo "kimi 档案的 tools 引号未闭合"; return 1; }; v=${v#\'}; v=${v%\'} ;;
    \"*|\'*) echo "kimi 档案的 tools 引号未在本行闭合"; return 1 ;;
  esac
  case "$v" in *\**) echo "kimi 档案的 tools 含 *（即全部工具）"; return 1;; esac
  case "$v" in *[\"\'\[\]]*) echo "kimi 档案的 tools 含未解析的引号/括号"; return 1;; esac
  [ -n "$(printf '%s' "$v" | tr -d ', ')" ] || { echo "kimi 档案的 tools 为空"; return 1; }
  ( set -f; for t in $(printf '%s' "$v" | tr ', ' '\n\n'); do
      case " Read Glob Grep " in *" $t "*) ;; *) echo "kimi 档案的 tools 含非只读工具 ${t}（只允许 Read Glob Grep）"; exit 1;; esac
    done ) || return 1
  return 0
}

# codev_dsh_patch_file — 写出 dsh headless 的只读覆写补丁 $CODEV_DIR/codev-dsh-readonly.patch.yml 并打印路径。
# 恢复已保存凭证（credentials/authorization/deepseek-account），同时强制 sandbox-policy=read-only、
# approval=never、禁用 permission preset 告警，并彻底禁用 tool-bash/tool-pwsh/tool-jobs/tool-web。
codev_dsh_patch_file() {
  local f="$CODEV_DIR/codev-dsh-readonly.patch.yml"
  [ -n "$CODEV_DIR" ] && [ -d "$CODEV_DIR" ] || { echo "⚠️ CODEV_DIR 未设置" >&2; return 1; }
  ( umask 077; printf '%s\n' \
    '- id: credentials' \
    '  disabled: false' \
    '- id: authorization' \
    '  disabled: false' \
    '- id: deepseek-account' \
    '  disabled: false' \
    '- id: sandbox-policy' \
    '  config:' \
    '    mode: read-only' \
    '- id: approval' \
    '  config:' \
    '    policy: never' \
    '- id: permission' \
    '  disabled: true' \
    '- id: tool-bash' \
    '  disabled: true' \
    '- id: tool-pwsh' \
    '  disabled: true' \
    '- id: tool-jobs' \
    '  disabled: true' \
    '- id: tool-web' \
    '  disabled: true' > "$f" && chmod 600 "$f" ) || { echo "⚠️ 写 dsh 只读补丁失败" >&2; return 1; }
  printf '%s\n' "$f"
}

# codev_dsh_patch_file_ok <path> — 守卫用：严禁 YAML !!js 标签、workspace-write、danger-full-access、insert: 与重复保护 id；
# 必须显式包含 sandbox-policy(config.mode=read-only)、approval(config.policy=never) 与 4 个 tool-*{bash,pwsh,jobs,web}(disabled=true)。
codev_dsh_patch_file_ok() {
  local f="$1"
  [ -f "$f" ] && [ -r "$f" ] || { echo "dsh 的 --patch 不可读：$f"; return 1; }
  if grep -q '!!' "$f" 2>/dev/null; then
    echo "dsh patch 含 YAML 标签 !!（可能触发 !!js 代码执行）"; return 1
  fi
  if grep -qiE 'workspace-write|danger-full-access' "$f" 2>/dev/null; then
    echo "dsh patch 含放行沙盒模式（workspace-write / danger-full-access）"; return 1
  fi
  if grep -qE '^[[:space:]]*(-[[:space:]]*)?insert:' "$f" 2>/dev/null; then
    echo "dsh patch 含 insert: 指令"; return 1
  fi
  LC_ALL=C awk '
    function fail(msg) { print msg; bad=1; exit 2 }
    function stripq(s) {
      sub(/^[[:space:]]+/, "", s); sub(/[[:space:]]+$/, "", s)
      if ((substr(s,1,1)=="\"" && substr(s,length(s),1)=="\"") || (substr(s,1,1)=="'\''" && substr(s,length(s),1)=="'\''")) {
        if (length(s)>=2) s=substr(s,2,length(s)-2)
      }
      return s
    }
    BEGIN {
      prot["sandbox-policy"]=1; prot["approval"]=1; prot["permission"]=1
      prot["tool-bash"]=1; prot["tool-pwsh"]=1; prot["tool-jobs"]=1; prot["tool-web"]=1
      cur=""; cfg_ind=-1; bad=0
    }
    {
      line=$0; sub(/\r$/, "", line)
      if (line ~ /^[[:space:]]*($|#)/) next
      match(line, /^[[:space:]]*/); ind=RLENGTH
      t=substr(line, ind+1)
      if (t ~ /^-[[:space:]]+id:[[:space:]]*/) {
        v=t; sub(/^-[[:space:]]+id:[[:space:]]*/, "", v)
        v=stripq(v)
        if (v=="" || v ~ /[[:space:]]/) fail("dsh patch 含非法 id 行: " line)
        cur=v; cfg_ind=-1
        if (cur in prot) {
          seen[cur]++
          if (seen[cur] > 1) fail("dsh patch 重复声明受保护条目 " cur)
        }
        next
      }
      if (t ~ /^-[[:space:]]/) fail("dsh patch 含未知列表项（非 - id:）: " line)
      if (cur == "") fail("dsh patch 在 - id: 前出现键值: " line)
      if (!(cur in prot)) next
      if (cur == "sandbox-policy") {
        if (t ~ /^config:[[:space:]]*$/) { cfg_ind=ind; next }
        if (cfg_ind >= 0 && ind > cfg_ind && t ~ /^mode:[[:space:]]*/) {
          v=t; sub(/^mode:[[:space:]]*/, "", v); v=stripq(v)
          if (v != "read-only") fail("dsh sandbox-policy.mode 须为 read-only，收到 " v)
          got_sb=1; next
        }
        fail("dsh sandbox-policy 块只允许 config.mode=read-only，收到: " line)
      }
      if (cur == "approval") {
        if (t ~ /^config:[[:space:]]*$/) { cfg_ind=ind; next }
        if (cfg_ind >= 0 && ind > cfg_ind && t ~ /^policy:[[:space:]]*/) {
          v=t; sub(/^policy:[[:space:]]*/, "", v); v=stripq(v)
          if (v != "never") fail("dsh approval.policy 须为 never，收到 " v)
          got_ap=1; next
        }
        fail("dsh approval 块只允许 config.policy=never，收到: " line)
      }
      if (t ~ /^disabled:[[:space:]]*/) {
        v=t; sub(/^disabled:[[:space:]]*/, "", v); v=stripq(v)
        if (v != "true") fail("dsh " cur " 须为 disabled: true，收到 " v)
        got_dis[cur]=1; next
      }
      fail("dsh " cur " 块只允许 disabled: true，收到: " line)
    }
    END {
      if (bad) exit 1
      if (!got_sb) fail("dsh patch 缺少 sandbox-policy config.mode: read-only")
      if (!got_ap) fail("dsh patch 缺少 approval config.policy: never")
      req[1]="tool-bash"; req[2]="tool-pwsh"; req[3]="tool-jobs"; req[4]="tool-web"
      for (i=1; i<=4; i++) {
        k=req[i]
        if (!got_dis[k]) fail("dsh patch 缺少 " k " 的 disabled: true")
      }
    }
  ' "$f"
}

codev_prepare_call() {
  local agent="$1" out="$CODEV_DIR/codev-out-$1.txt" err="$CODEV_DIR/codev-err-$1.txt"
  case "$agent" in ''|*[!A-Za-z0-9_-]*) echo "⚠️ 无效 agent 标签" >&2; return 1;; esac
  (
    umask 077
    : > "$out" && : > "$err" && chmod 600 "$out" "$err" &&
    rm -f "$CODEV_DIR/codev-metrics-$agent.json" "$CODEV_DIR/codev-result-$agent.json" "$out.unwrap" "$CODEV_DIR/codev-degraded-$agent" "$CODEV_DIR/$agent-t0" "$CODEV_DIR/$agent-model" &&
    date +%s > "$CODEV_DIR/codev-call-$agent" &&
    printf '%s:%s\n' "$(date +%s)" "$$" >> "$CODEV_DIR/.codev-prep-$agent"
  ) || { echo "⚠️ 无法准备 $agent 的输出/计量文件，未启动调用" >&2; return 1; }
}

# codev_proxy_check — Clash Party 三层零密钥代理预检（L1 接管 -> L2a 回环 /configs -> L2b 分块 YAML -> L2c Seatbelt EPERM -> L3 端口/内核）。
# 正常放行静默返回 0（0B stdout）；CODEV_ALLOW_DIRECT_ONCE=1 时仅向 stderr 打印横幅并返回 0；
# 拦截或配置非法时向 stdout 打印单行脱敏 PROXY_* 诊断并返回 1。
codev_proxy_check() {
  local guard_mode="${CODEV_PROXY_GUARD:-auto}"
  case "$guard_mode" in
    off) return 0 ;;
    auto|clash_party) ;;
    *)
      local rest="$guard_mode" clean="" next="" ch="" n=0
      while [ -n "$rest" ] && [ "$n" -lt 32 ]; do
        next="${rest#?}"
        ch="${rest%"$next"}"
        rest="$next"
        case "$ch" in
          [[:cntrl:]]) ;;
          *) clean="${clean}${ch}"; n=$((n + 1)) ;;
        esac
      done
      printf 'PROXY_GUARD_INVALID_CONFIG: 非法 CODEV_PROXY_GUARD=%s（仅支持 auto|clash_party|off）\n' "$clean"
      return 1
      ;;
  esac

  local py_out="" py_rc=0 py_bin="" cand_py=""
  py_out=$(
    umask 077
    codev_augment_subshell_path
    py_bin=$(command -v python3 2>/dev/null || true)
    if [ -z "$py_bin" ] || { [ "$py_bin" = "/usr/bin/python3" ] && ! "$py_bin" -c 'import sys' >/dev/null 2>&1; }; then
      for cand_py in "/opt/homebrew/bin/python3" "/usr/local/bin/python3"; do
        if [ -x "$cand_py" ] && "$cand_py" -c 'import sys' >/dev/null 2>&1; then
          py_bin="$cand_py"
          break
        fi
      done
    fi
    if [ -z "$py_bin" ] || ! "$py_bin" -c 'import sys' >/dev/null 2>&1; then
      printf 'PROXY_PYTHON3_UNAVAILABLE: 未检测到可用 python3\n'
      exit 1
    fi
    export CODEV_PROXY_GUARD="$guard_mode"
    export CODEV_PROXY_API_URL="${CODEV_PROXY_API_URL:-}"
    export CODEV_ALLOW_DIRECT_ONCE="${CODEV_ALLOW_DIRECT_ONCE:-}"
    export CODEV_PROXY_MOCK_DIR="${CODEV_PROXY_MOCK_DIR:-}"
    "$py_bin" - <<'CODEV_PROXY_PY'
from __future__ import annotations

import errno
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import socket
import stat
import subprocess
import sys
from typing import Any, Callable, Mapping, Sequence
import urllib.error
from urllib.parse import urlsplit
import urllib.request

VALID_CLASH_MODES = frozenset({"rule", "global", "direct", "script"})
_L1_IFCONFIG_UTUN_RE = re.compile(r"^(utun[0-9]+):.*<([^>]*)>")
_L1_ROUTE_IF_RE = re.compile(r"^\s*interface:\s*(\S+)")
_L2_API_MAX_BYTES = 65_536
_L2_YAML_MAX_BYTES = 262_144
_L2_YAML_MAX_LINES = 500
_CMD_TIMEOUT_S = 2.0
_API_TIMEOUT_S = 0.5
_PORT_TIMEOUT_S = 0.3
_MIXED_PORTS = (7890, 7897)
_PGREP_EPERM_RE = re.compile(
    r"sysmon request failed|Cannot get process list|Operation not permitted|Permission denied",
    re.IGNORECASE,
)
_PERM_ERR_TEXT_RE = re.compile(
    r"Operation not permitted|Permission denied",
    re.IGNORECASE,
)


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> None:
        raise urllib.error.HTTPError(req.full_url, code, f"HTTP redirect disabled ({code})", headers, fp)


def _is_perm_errno(exc: BaseException | None) -> bool:
    cur: BaseException | None = exc
    seen: set[int] = set()
    while cur is not None and id(cur) not in seen:
        seen.add(id(cur))
        if isinstance(cur, PermissionError):
            return True
        if isinstance(cur, OSError) and getattr(cur, "errno", None) in (errno.EPERM, errno.EACCES):
            return True
        cur = getattr(cur, "reason", None) if hasattr(cur, "reason") else cur.__cause__
    return False


def _is_loopback_host(host: str | None) -> bool:
    if not host:
        return False
    norm = str(host).strip().strip("[]").lower()
    if norm in ("localhost", "127.0.0.1", "::1"):
        return True
    try:
        return ipaddress.ip_address(norm).is_loopback
    except ValueError:
        return False


def _sanitize_url_error_hint(raw: str) -> str:
    if "@" in raw:
        return "credentials/userinfo redacted"
    cleaned = "".join(ch for ch in raw if not ch.isspace() and 32 <= ord(ch) != 127)
    return cleaned[:48] if cleaned else "invalid"


def _validate_api_url(raw_url: str | None) -> str:
    raw = "" if raw_url is None else str(raw_url)
    if raw == "":
        return "http://127.0.0.1:9090"
    if any(ch.isspace() or ord(ch) < 32 or ord(ch) == 127 for ch in raw):
        raise ValueError("PROXY_INVALID_API_URL: 拒绝含空白或控制符的 CODEV_PROXY_API_URL")
    try:
        parsed = urlsplit(raw)
        port = parsed.port
    except ValueError as exc:
        raise ValueError(f"PROXY_INVALID_API_URL: 非法 CODEV_PROXY_API_URL ({_sanitize_url_error_hint(raw)})") from exc

    if parsed.username is not None or parsed.password is not None or "@" in raw:
        raise ValueError("PROXY_INVALID_API_URL: 拒绝含凭据或 @ 的 CODEV_PROXY_API_URL")
    if parsed.scheme.lower() not in ("http", "https"):
        raise ValueError(f"PROXY_INVALID_API_URL: 非法协议 ({_sanitize_url_error_hint(raw)})")
    if parsed.query != "" or parsed.fragment != "" or parsed.path not in ("", "/"):
        raise ValueError(f"PROXY_INVALID_API_URL: 仅允许根路径回环 URL ({_sanitize_url_error_hint(raw)})")
    if parsed.netloc.endswith(":"):
        raise ValueError(f"PROXY_INVALID_API_URL: 空端口 ({_sanitize_url_error_hint(raw)})")
    if port is not None and not (1 <= port <= 65535):
        raise ValueError(f"PROXY_INVALID_API_URL: 端口越界 ({_sanitize_url_error_hint(raw)})")
    if not _is_loopback_host(parsed.hostname):
        raise ValueError(f"PROXY_INVALID_API_URL: 拒绝非回环主机 ({_sanitize_url_error_hint(raw)})")
    return f"{parsed.scheme.lower()}://{parsed.netloc}".rstrip("/")


def _resolve_sys_cmd(cmd_name: str) -> str | None:
    found = shutil.which(cmd_name)
    if found:
        return found
    for prefix in ("/sbin", "/usr/sbin", "/usr/bin", "/bin"):
        cand = f"{prefix}/{cmd_name}"
        if os.path.isfile(cand) and os.access(cand, os.X_OK):
            return cand
    return None


def _run_sys_cmd(cmd_name: str, argv: Sequence[str], mock_dir: str | None) -> tuple[int, str, str, bool]:
    if mock_dir:
        mdir = Path(mock_dir)
        ep_file = mdir / f"{cmd_name}.eperm"
        if ep_file.is_file():
            try:
                if ep_file.read_text(encoding="utf-8", errors="replace").strip():
                    return (1, "", "", True)
            except OSError:
                return (1, "", "", False)
        out_file = mdir / f"{cmd_name}.out"
        err_file = mdir / f"{cmd_name}.err"
        rc_file = mdir / f"{cmd_name}.rc"
        out_txt = ""
        err_txt = ""
        if out_file.is_file():
            try:
                out_txt = out_file.read_text(encoding="utf-8", errors="replace")
            except OSError:
                out_txt = ""
        if err_file.is_file():
            try:
                err_txt = err_file.read_text(encoding="utf-8", errors="replace")
            except OSError:
                err_txt = ""
        if rc_file.is_file():
            try:
                rc = int(rc_file.read_text(encoding="utf-8", errors="replace").strip())
            except (OSError, ValueError):
                rc = 1
        elif out_file.is_file():
            if cmd_name == "pgrep":
                rc = 0 if out_txt.strip() else 1
            else:
                rc = 0
        else:
            rc = 1
        return (rc, out_txt, err_txt, False)

    exe = _resolve_sys_cmd(cmd_name)
    if not exe:
        return (1, "", "", False)
    try:
        res = subprocess.run(
            [exe, *argv],
            capture_output=True,
            text=True,
            timeout=_CMD_TIMEOUT_S,
            check=False,
        )
        return (int(res.returncode), res.stdout or "", res.stderr or "", False)
    except OSError as exc:
        if _is_perm_errno(exc):
            return (1, "", "", True)
        return (1, "", "", False)
    except subprocess.TimeoutExpired:
        return (1, "", "", False)


def _check_scutil_loopback_proxy(output: str) -> bool:
    kv: dict[str, str] = {}
    allowed_keys = frozenset({"HTTPEnable", "HTTPProxy", "HTTPSEnable", "HTTPSProxy", "SOCKSEnable", "SOCKSProxy"})
    for line in output.splitlines():
        if ":" not in line:
            continue
        k, v = line.split(":", 1)
        ks = k.strip()
        if ks in allowed_keys:
            kv[ks] = v.strip()
    for enable_k, host_k in (
        ("HTTPEnable", "HTTPProxy"),
        ("HTTPSEnable", "HTTPSProxy"),
        ("SOCKSEnable", "SOCKSProxy"),
    ):
        if kv.get(enable_k) == "1" and _is_loopback_host(kv.get(host_k)):
            return True
    return False


def _probe_l1(mock_dir: str | None) -> tuple[bool, bool, bool, bool, bool]:
    active_utuns: set[str] = set()
    tun_via_198_18 = False
    tun_via_default = False
    sysproxy_active = False
    eperm_l1 = False

    rc_if, out_if, err_if, ep_if = _run_sys_cmd("ifconfig", [], mock_dir)
    if ep_if or _PERM_ERR_TEXT_RE.search(err_if):
        eperm_l1 = True
    elif rc_if == 0:
        for line in out_if.splitlines():
            m = _L1_IFCONFIG_UTUN_RE.match(line)
            if m:
                flags = {tok.strip().upper() for tok in m.group(2).split(",") if tok.strip()}
                if "UP" in flags and "RUNNING" in flags:
                    active_utuns.add(m.group(1))

    rc_ns, out_ns, err_ns, ep_ns = _run_sys_cmd("netstat", ["-rn", "-f", "inet"], mock_dir)
    if ep_ns or _PERM_ERR_TEXT_RE.search(err_ns):
        eperm_l1 = True
    elif rc_ns == 0 and active_utuns:
        for line in out_ns.splitlines():
            cols = line.split()
            if len(cols) >= 4 and any(tok in active_utuns for tok in cols[1:]):
                dest = cols[0]
                if dest == "198.18" or dest.startswith("198.18.") or dest.startswith("198.18/"):
                    tun_via_198_18 = True
                if dest in ("default", "0/1", "128.0/1", "0.0.0.0/0"):
                    tun_via_default = True

    rc_rt, out_rt, err_rt, ep_rt = _run_sys_cmd("route", ["-n", "get", "default"], mock_dir)
    if ep_rt or _PERM_ERR_TEXT_RE.search(err_rt):
        eperm_l1 = True
    elif rc_rt == 0 and active_utuns:
        for line in out_rt.splitlines():
            m = _L1_ROUTE_IF_RE.match(line)
            if m and m.group(1) in active_utuns:
                tun_via_default = True
                break

    rc_sc, out_sc, err_sc, ep_sc = _run_sys_cmd("scutil", ["--proxy"], mock_dir)
    if ep_sc or _PERM_ERR_TEXT_RE.search(err_sc):
        eperm_l1 = True
    elif rc_sc == 0:
        sysproxy_active = _check_scutil_loopback_proxy(out_sc)

    kernel_utun_present = False
    if eperm_l1:
        if mock_dir:
            if_file = Path(mock_dir) / "if_nameindex"
            if if_file.is_file():
                try:
                    for ln in if_file.read_text(encoding="utf-8", errors="replace").splitlines():
                        if ln.strip().startswith("utun"):
                            kernel_utun_present = True
                            break
                except OSError:
                    pass
        else:
            try:
                kernel_utun_present = any(str(if_name).startswith("utun") for _idx, if_name in socket.if_nameindex())
            except OSError:
                pass

    return (tun_via_198_18, tun_via_default, sysproxy_active, eperm_l1, kernel_utun_present)


def _build_clash_opener(*extra_handlers: Any) -> Any:
    return urllib.request.build_opener(
        urllib.request.ProxyHandler({}),
        _NoRedirectHandler(),
        *extra_handlers,
    )


def _parse_api_configs_bytes(raw_bytes: bytes) -> tuple[str | None, bool | None, bool]:
    if len(raw_bytes) > _L2_API_MAX_BYTES:
        return (None, None, True)
    try:
        api_doc = json.loads(raw_bytes.decode("utf-8")) if raw_bytes else {}
    except (UnicodeDecodeError, json.JSONDecodeError, ValueError):
        return (None, None, True)
    if not isinstance(api_doc, dict):
        return (None, None, True)
    raw_mode = api_doc.get("mode")
    api_mode: str | None = None
    if isinstance(raw_mode, str):
        cand = raw_mode.strip().lower()
        if cand in VALID_CLASH_MODES:
            api_mode = cand
    api_tun_enable: bool | None = None
    tun_obj = api_doc.get("tun")
    if isinstance(tun_obj, dict) and "enable" in tun_obj:
        raw_te = tun_obj.get("enable")
        if type(raw_te) is bool:
            api_tun_enable = raw_te
    return (api_mode, api_tun_enable, api_mode is None)


def _fetch_clash_configs(
    api_url: str,
    *,
    opener_factory: Callable[..., Any] | None = None,
    extra_handlers: Sequence[Any] = (),
    mock_dir: str | None = None,
) -> tuple[str | None, bool | None, bool, bool, bool]:
    use_live = True
    if mock_dir:
        mdir = Path(mock_dir)
        live_file = mdir / "api.live"
        use_live = live_file.is_file() and live_file.read_text(encoding="utf-8", errors="replace").strip() == "1"
        if not use_live:
            ep_file = mdir / "api.eperm"
            if ep_file.is_file() and ep_file.read_text(encoding="utf-8", errors="replace").strip():
                return (None, None, False, True, False)
            err_file = mdir / "api.error"
            if err_file.is_file() and err_file.read_text(encoding="utf-8", errors="replace").strip():
                return (None, None, False, False, False)
            st_file = mdir / "api.status"
            js_file = mdir / "api.json"
            if st_file.is_file():
                try:
                    status = int(st_file.read_text(encoding="utf-8", errors="replace").strip())
                except (OSError, ValueError):
                    return (None, None, False, False, False)
            elif js_file.is_file():
                status = 200
            else:
                return (None, None, False, False, False)
            if status in (401, 403):
                return (None, None, True, False, False)
            if status != 200:
                return (None, None, False, False, False)
            raw_bytes = js_file.read_bytes()[: _L2_API_MAX_BYTES + 1] if js_file.is_file() else b""
            api_mode, api_tun_enable, unverified = _parse_api_configs_bytes(raw_bytes)
            return (api_mode, api_tun_enable, False, False, unverified)

    factory = opener_factory if opener_factory is not None else _build_clash_opener
    opener = factory(*extra_handlers) if extra_handlers else factory()
    req = urllib.request.Request(f"{api_url}/configs", method="GET", headers={"Accept": "application/json"})
    try:
        with opener.open(req, timeout=_API_TIMEOUT_S) as resp:
            status = int(getattr(resp, "status", 200) or 200)
            if status in (401, 403):
                return (None, None, True, False, False)
            if status != 200:
                return (None, None, False, False, False)
            raw_bytes = resp.read(_L2_API_MAX_BYTES + 1)
        api_mode, api_tun_enable, unverified = _parse_api_configs_bytes(raw_bytes)
        return (api_mode, api_tun_enable, False, False, unverified)
    except urllib.error.HTTPError as exc:
        if exc.code in (401, 403):
            return (None, None, True, False, False)
        return (None, None, False, False, False)
    except Exception as exc:
        if _is_perm_errno(exc):
            return (None, None, False, True, False)
        http_code = getattr(exc, "code", None)
        if http_code in (401, 403):
            return (None, None, True, False, False)
        return (None, None, False, False, False)


def _parse_yaml_mode_bytes(raw_val: bytes) -> str:
    try:
        s = raw_val.decode("utf-8", errors="ignore").strip()
    except Exception:
        return "invalid"
    if not s:
        return "invalid"
    if s[0] in ("'", '"'):
        q = s[0]
        end_idx = s.find(q, 1)
        if end_idx == -1:
            return "invalid"
        tail = s[end_idx + 1 :].strip()
        if tail and not tail.startswith("#"):
            return "invalid"
        cand = s[1:end_idx].strip().lower()
    else:
        cand = s.split("#", 1)[0].strip().lower()
    return cand if cand in VALID_CLASH_MODES else "invalid"


def _parse_yaml_bool_bytes(raw_val: bytes) -> bool | None:
    try:
        s = raw_val.decode("utf-8", errors="ignore").strip()
    except Exception:
        return None
    if not s:
        return None
    if s[0] in ("'", '"'):
        q = s[0]
        end_idx = s.find(q, 1)
        if end_idx == -1:
            return None
        tail = s[end_idx + 1 :].strip()
        if tail and not tail.startswith("#"):
            return None
        cand = s[1:end_idx].strip().lower()
    else:
        cand = s.split("#", 1)[0].strip().lower()
    if cand == "true":
        return True
    if cand == "false":
        return False
    return None


def _parse_inline_tun_flow(raw_after_colon: bytes) -> bool | None:
    if len(raw_after_colon) > 128:
        return None
    try:
        s = raw_after_colon.decode("utf-8", errors="ignore").strip()
    except Exception:
        return None
    if not s.startswith("{"):
        return None

    # Find matching closing brace while ignoring braces inside quotes
    depth = 0
    in_quote: str | None = None
    escaped = False
    end_brace = -1
    for idx, ch in enumerate(s):
        if in_quote is not None:
            if in_quote == '"' and escaped:
                escaped = False
            elif in_quote == '"' and ch == "\\":
                escaped = True
            elif ch == in_quote:
                in_quote = None
            continue
        if ch in ("'", '"'):
            in_quote = ch
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                end_brace = idx
                break
    if end_brace <= 0:
        return None

    trailing = s[end_brace + 1 :].strip()
    if trailing and not trailing.startswith("#"):
        return None

    inner = s[1:end_brace]
    entries: list[str] = []
    cur: list[str] = []
    depth = 1
    in_quote = None
    escaped = False
    for ch in inner:
        if in_quote is not None:
            cur.append(ch)
            if in_quote == '"' and escaped:
                escaped = False
            elif in_quote == '"' and ch == "\\":
                escaped = True
            elif ch == in_quote:
                in_quote = None
            continue
        if ch in ("'", '"'):
            in_quote = ch
            cur.append(ch)
        elif ch in ("{", "["):
            depth += 1
            cur.append(ch)
        elif ch in ("}", "]"):
            depth -= 1
            cur.append(ch)
        elif ch == "," and depth == 1:
            entries.append("".join(cur))
            cur = []
        else:
            cur.append(ch)
    if cur:
        entries.append("".join(cur))

    found_val: bool | None = None
    for entry in entries:
        m = re.match(r"^\s*enable\s*:\s*(.*)$", entry)
        if m:
            parsed_b = _parse_yaml_bool_bytes(m.group(1).encode("utf-8"))
            if parsed_b is not None:
                found_val = parsed_b
    return found_val


def _read_mihomo_yaml(
    ypath: Path,
    *,
    read_fn: Callable[[int, int], bytes] = os.read,
    eperm_paths: set[str] | None = None,
) -> tuple[str | None, bool | None, bool, bool, bool] | None:
    if eperm_paths and str(ypath) in eperm_paths:
        return (None, None, True, False, False)
    flags = (
        os.O_RDONLY
        | getattr(os, "O_NONBLOCK", 0)
        | getattr(os, "O_NOFOLLOW", 0)
        | getattr(os, "O_NOCTTY", 0)
    )
    try:
        fd = os.open(str(ypath), flags)
    except FileNotFoundError:
        return None
    except OSError as exc:
        if _is_perm_errno(exc):
            return (None, None, True, False, False)
        if getattr(exc, "errno", None) in (
            errno.ELOOP,
            errno.ENXIO,
            errno.EISDIR,
            errno.ENOTDIR,
        ):
            return None
        return ("invalid", None, False, True, True)

    y_mode: str | None = None
    y_tun: bool | None = None
    y_truncated = False
    in_tun = False
    tun_child_indent: int | None = None

    def _process_complete_line(raw_line: bytes) -> bool:
        nonlocal y_mode, y_tun, in_tun, tun_child_indent
        line = raw_line.rstrip(b"\r")
        stripped = line.lstrip(b" ")
        if not stripped or stripped.startswith(b"#") or line.startswith(b"\t"):
            return False
        indent = len(line) - len(stripped)
        if indent == 0:
            in_tun = False
            tun_child_indent = None
            if stripped.startswith(b"mode:"):
                val = _parse_yaml_mode_bytes(stripped[5:])
                if y_mode != "direct":
                    y_mode = val
            elif stripped.startswith(b"tun:"):
                after_colon = stripped[4:].strip()
                if not after_colon or after_colon.startswith(b"#"):
                    in_tun = True
                    tun_child_indent = None
                elif after_colon.startswith(b"{"):
                    flow_val = _parse_inline_tun_flow(after_colon)
                    if flow_val is not None:
                        y_tun = flow_val
        elif in_tun:
            if tun_child_indent is None:
                tun_child_indent = indent
            elif indent < tun_child_indent:
                in_tun = False
                tun_child_indent = None
                return False
            if indent == tun_child_indent and stripped.startswith(b"enable:"):
                bval = _parse_yaml_bool_bytes(stripped[7:])
                if bval is not None:
                    y_tun = bval

        if y_mode == "direct":
            return True
        if y_mode in ("rule", "global", "script") and y_tun is not None:
            return True
        return False

    try:
        try:
            st = os.fstat(fd)
        except OSError as exc:
            if _is_perm_errno(exc):
                return (None, None, True, False, False)
            return ("invalid", None, False, True, True)
        if not stat.S_ISREG(st.st_mode):
            return None

        file_size = int(st.st_size)
        buf = bytearray()
        total_bytes = 0
        line_count = 0
        early_done = False

        while True:
            while b"\n" in buf:
                nl = buf.index(b"\n")
                raw_line = bytes(buf[:nl])
                del buf[: nl + 1]
                line_count += 1
                if _process_complete_line(raw_line):
                    early_done = True
                    break
                if line_count >= _L2_YAML_MAX_LINES:
                    if buf or total_bytes < file_size:
                        y_truncated = True
                    early_done = True
                    break
            if early_done:
                break
            if total_bytes >= _L2_YAML_MAX_BYTES:
                if total_bytes < file_size:
                    y_truncated = True
                elif buf:
                    if line_count >= _L2_YAML_MAX_LINES:
                        y_truncated = True
                    else:
                        _process_complete_line(bytes(buf))
                break

            to_read = min(8192, _L2_YAML_MAX_BYTES - total_bytes)
            try:
                chunk = read_fn(fd, to_read)
            except OSError as exc:
                if _is_perm_errno(exc):
                    return (None, None, True, False, False)
                norm_mode = y_mode if y_mode in VALID_CLASH_MODES else "invalid"
                return (norm_mode, y_tun, False, True, True)

            if not chunk:
                if total_bytes < file_size:
                    y_truncated = True
                elif buf:
                    if line_count >= _L2_YAML_MAX_LINES:
                        y_truncated = True
                    else:
                        _process_complete_line(bytes(buf))
                break

            total_bytes += len(chunk)
            buf.extend(chunk)

        return (y_mode, y_tun, False, y_truncated, False)
    finally:
        os.close(fd)


def _get_yaml_candidate_scopes(mock_dir: str | None) -> tuple[list[list[Path]], set[str]]:
    eperm_paths: set[str] = set()
    if mock_dir:
        mdir = Path(mock_dir)
        ep_file = mdir / "yaml_eperm_paths"
        if ep_file.is_file():
            for raw_ln in ep_file.read_text(encoding="utf-8", errors="replace").splitlines():
                p = raw_ln.strip()
                if p:
                    cand = Path(p) if os.path.isabs(p) else (mdir / p)
                    eperm_paths.add(str(cand))
        yp_file = mdir / "yaml_paths"
        scopes: list[list[Path]] = []
        if yp_file.is_file():
            for raw_ln in yp_file.read_text(encoding="utf-8", errors="replace").splitlines():
                p = raw_ln.strip()
                if p:
                    cand = Path(p) if os.path.isabs(p) else (mdir / p)
                    scopes.append([cand])
        return (scopes, eperm_paths)
    app_sup = Path.home() / "Library" / "Application Support"
    return (
        [
            [app_sup / "mihomo-party" / "work" / "config.yaml", app_sup / "mihomo-party" / "mihomo.yaml"],
            [app_sup / "clash-party" / "work" / "config.yaml", app_sup / "clash-party" / "mihomo.yaml"],
        ],
        eperm_paths,
    )


def _scan_yaml_candidates(
    scopes: Sequence[Sequence[Path]],
    eperm_paths: set[str],
    *,
    read_fn: Callable[[int, int], bytes] = os.read,
) -> tuple[str | None, Any, bool, bool]:
    seen_modes: list[str] = []
    seen_tuns: list[Any] = []
    eperm_l2 = False
    yaml_unverified_mode = False

    for scope_paths in scopes:
        for ypath in scope_paths:
            res = _read_mihomo_yaml(ypath, read_fn=read_fn, eperm_paths=eperm_paths)
            if res is None:
                continue
            y_mode, y_tun, y_perm, y_truncated, y_read_err = res
            if y_perm:
                eperm_l2 = True
                continue
            cand_tun: Any = False if y_tun is False else ("truncated" if y_truncated else y_tun)
            seen_tuns.append(cand_tun)
            if y_read_err or y_mode is None or y_mode == "invalid":
                yaml_unverified_mode = True
            if y_mode is not None:
                seen_modes.append(y_mode)
            if y_mode in VALID_CLASH_MODES:
                break

    if "direct" in seen_modes:
        yaml_mode: str | None = "direct"
    elif "invalid" in seen_modes:
        yaml_mode = "invalid"
    else:
        yaml_mode = next((m for m in seen_modes if m in VALID_CLASH_MODES), None)

    if False in seen_tuns:
        yaml_tun: Any = False
    elif "truncated" in seen_tuns:
        yaml_tun = "truncated"
    elif True in seen_tuns:
        yaml_tun = True
    else:
        yaml_tun = None

    return (yaml_mode, yaml_tun, eperm_l2, yaml_unverified_mode)


def _probe_l3(mock_dir: str | None) -> tuple[bool, bool, bool]:
    port_alive = False
    process_alive = False
    eperm_l3 = False

    if mock_dir:
        mdir = Path(mock_dir)
        ep_ports = mdir / "ports.eperm"
        if ep_ports.is_file() and ep_ports.read_text(encoding="utf-8", errors="replace").strip():
            eperm_l3 = True
        else:
            po_file = mdir / "ports_open"
            if po_file.is_file():
                raw_ports = po_file.read_text(encoding="utf-8", errors="replace")
                open_set: set[int] = set()
                for tok in re.split(r"[\s,]+", raw_ports.strip()):
                    if not tok:
                        continue
                    try:
                        pnum = int(tok)
                    except ValueError:
                        continue
                    if 1 <= pnum <= 65535:
                        open_set.add(pnum)
                if any(p in open_set for p in _MIXED_PORTS):
                    port_alive = True
    else:
        for port in _MIXED_PORTS:
            try:
                with socket.create_connection(("127.0.0.1", port), timeout=_PORT_TIMEOUT_S):
                    port_alive = True
                    break
            except OSError as exc:
                if _is_perm_errno(exc):
                    eperm_l3 = True

    if not port_alive:
        rc_pg, out_pg, err_pg, ep_pg = _run_sys_cmd("pgrep", ["-x", "mihomo"], mock_dir)
        if ep_pg or rc_pg == 3 or _PGREP_EPERM_RE.search(err_pg):
            eperm_l3 = True
        elif rc_pg == 0 and bool(out_pg.strip()):
            process_alive = True

    return (port_alive, process_alive, eperm_l3)


def _probe_clash_party(
    env_map: Mapping[str, str],
    *,
    read_fn: Callable[[int, int], bytes] = os.read,
    opener_factory: Callable[..., Any] | None = None,
    extra_handlers: Sequence[Any] = (),
) -> tuple[int, str, str]:
    try:
        api_url = _validate_api_url(env_map.get("CODEV_PROXY_API_URL"))
    except ValueError as exc:
        return (1, f"{exc}\n", "")

    mock_dir = str(env_map.get("CODEV_PROXY_MOCK_DIR") or "").strip() or None
    if mock_dir is not None and not os.path.isdir(mock_dir):
        return (1, "PROXY_INACTIVE_CONFIRM_REQUIRED: mock dir missing\n", "")

    if str(env_map.get("CODEV_ALLOW_DIRECT_ONCE") or "") == "1":
        return (
            0,
            "",
            "⚠️ [codev] CODEV_ALLOW_DIRECT_ONCE=1 已启用：已跳过 Clash Party 代理预检（实际出站路径未验证）\n",
        )

    tun_via_198_18, tun_via_default, sysproxy_active, _eperm_l1, _kernel_utun = _probe_l1(mock_dir)
    api_mode, api_tun_enable, api_auth_required, eperm_l2_api, api_http200_unverified_mode = _fetch_clash_configs(
        api_url,
        opener_factory=opener_factory,
        extra_handlers=extra_handlers,
        mock_dir=mock_dir,
    )

    mode: str | None = None
    tun_enable: Any = None
    eperm_l2 = eperm_l2_api
    l2_unverified_mode = False

    if api_mode == "direct":
        mode = "direct"
        tun_enable = api_tun_enable
    elif api_mode in VALID_CLASH_MODES and api_tun_enable is not None:
        mode = api_mode
        tun_enable = api_tun_enable
    else:
        scopes, eperm_paths = _get_yaml_candidate_scopes(mock_dir)
        yaml_mode, yaml_tun, eperm_l2_yaml, yaml_unverified_mode = _scan_yaml_candidates(
            scopes,
            eperm_paths,
            read_fn=read_fn,
        )
        eperm_l2 = bool(eperm_l2_api or eperm_l2_yaml)
        if yaml_mode == "direct":
            mode = "direct"
        else:
            yaml_eff_mode = None if yaml_mode == "invalid" else yaml_mode
            mode = api_mode if api_mode is not None else yaml_eff_mode
            l2_unverified_mode = bool(yaml_unverified_mode or (api_http200_unverified_mode and yaml_eff_mode is None))
        if api_tun_enable is False or yaml_tun is False:
            tun_enable = False
        elif yaml_tun == "truncated":
            tun_enable = "truncated"
        elif api_tun_enable is True or yaml_tun is True:
            tun_enable = True
        else:
            tun_enable = None

    port_alive, process_alive, eperm_l3 = _probe_l3(mock_dir)

    if mode == "direct":
        clash_tun = False
    elif tun_enable is False or tun_enable == "truncated":
        clash_tun = False
    elif tun_via_198_18:
        clash_tun = True
    elif tun_via_default and tun_enable is True:
        clash_tun = True
    else:
        clash_tun = False

    if mode == "direct":
        return (1, "PROXY_DIRECT_MODE: Clash Party 当前处于 direct 模式，禁止直接外发外部评审\n", "")

    steering_ok = bool(clash_tun or sysproxy_active)
    mode_ok = (mode in VALID_CLASH_MODES) or (
        mode is None and eperm_l2 and (not l2_unverified_mode) and tun_via_198_18
    )
    l3_ok = bool(port_alive or process_alive or (eperm_l3 and tun_via_198_18))

    if steering_ok and mode_ok and l3_ok:
        return (0, "", "")

    mode_str = mode if mode in VALID_CLASH_MODES else "unknown"
    if tun_enable is False:
        te_str = "false"
    elif tun_enable == "truncated":
        te_str = "truncated"
    elif tun_enable is True:
        te_str = "true"
    else:
        te_str = "unknown"

    summary = (
        f"tun19818={int(tun_via_198_18)} "
        f"tundflt={int(tun_via_default)} "
        f"clash_tun={int(clash_tun)} "
        f"sysproxy={int(sysproxy_active)} "
        f"mode={mode_str} "
        f"tun_enable={te_str} "
        f"ports={int(port_alive)} "
        f"proc={int(process_alive)} "
        f"auth={int(api_auth_required)} "
        f"eperm={int(_eperm_l1)}/{int(eperm_l2)}/{int(eperm_l3)}"
    )
    return (1, f"PROXY_INACTIVE_CONFIRM_REQUIRED: {summary}\n", "")


def main() -> int:
    rc, out_msg, err_msg = _probe_clash_party(os.environ)
    if err_msg:
        sys.stderr.write(err_msg)
    if out_msg:
        sys.stdout.write(out_msg)
    return rc


if __name__ == "__main__":
    raise SystemExit(main())
CODEV_PROXY_PY
  )
  py_rc=$?
  if [ "$py_rc" -eq 0 ]; then
    return 0
  fi
  if [ -n "$py_out" ]; then
    printf '%s\n' "$py_out"
  else
    printf 'PROXY_INACTIVE_CONFIRM_REQUIRED: probe runtime error\n'
  fi
  return 1
}

# codev_bg_sandboxed <agent> <cmd...> — 非原生只读 agent
# （reasonix / qoderclicn / opencode / codebuddy / pi / grok / kimi）：在【隔离沙盒】里跑，cwd 够不到真实仓库
# → 从根本上免掉快照/污染问题。默认沙盒里带一份只读仓库副本（见 codev_repo_copy），
# 设 CODEV_SANDBOX_MODE=text 可退回旧的"空目录只喂文本"。
# 输出走会话目录字面路径 $CODEV_DIR/codev-out-<agent>.txt。
# 用法：codev_bg_sandboxed reasonix reasonix run "$(cat "$PROMPT")" --effort high -p
#       （首个参数是 agent 标签，其后是要执行的完整命令 argv；"$(cat)" 由调用方先展开成单个 arg。）
codev_bg_sandboxed() {
  local agent="$1"; shift
  local out="$CODEV_DIR/codev-out-$agent.txt" err="$CODEV_DIR/codev-err-$agent.txt"
  # 【任何提前返回之前就清空】：Claude 按字面路径读 ${out}，若本轮没跑成而文件还留着上一轮的
  # 评审正文，那份陈旧内容会被当成本轮结论逐字呈现（最坏情况：上一轮说 FAIL 的问题已修好，
  # 这轮却又拿旧文本判一次 FAIL）。所以清空必须在 timeout 缺失、mktemp 失败等所有出口之前。
  codev_prepare_call "$agent" || return 1
  local proxy_why=""
  if ! proxy_why=$(codev_proxy_check); then
    printf '⛔ %s 未启动：%s（请停止并向用户确认是否启动 Clash Party 非 direct 模式，或由调用方显式传入 CODEV_ALLOW_DIRECT_ONCE=1 单次放行）\n' \
      "$agent" "${proxy_why:-PROXY_INACTIVE_CONFIRM_REQUIRED}"
    return 1
  fi
  if [ -z "$CODEV_TO" ]; then     # 无 timeout：后台裸跑会永久挂起 → 跳过，不阻塞其它
    echo "⏭ $agent 跳过（无 timeout，后台无兜底）→ 改前台串行或先 brew install coreutils"
    return 0
  fi
  local sbox rc mode why
  if ! why=$(codev_readonly_argv_check "$agent" "$@"); then
    echo "⛔ $agent 未启动：只读参数不合规——${why}（照 agents.md 该 agent 的调用命令补齐）"; return 1
  fi
  sbox=$(mktemp -d -t codev-sbox.XXXXXX) || { echo "⚠️ $agent mktemp 失败"; return 1; }
  # owner 标记：codev_sbox_gc 删 60 分钟以上的沙盒前先 kill -0 这个 pid，活着的沙盒不删。
  # 光靠 mtime 不够——母本等待/构建阶段没有 timeout 管，加上 CODEV_TIMEOUT 最大 3000s，是能拖过 60 分钟的。
  if ! sh -c 'echo $PPID' > "$sbox/.codev-owner" 2>/dev/null; then
    # 标记写不进去 = 沙盒目录不可写，agent 也没法在里面干活；且没标记的活沙盒超 60 分钟会被 GC 当残留删掉。
    echo "⚠️ $agent 沙盒不可写（owner 标记写入失败），跳过"; rm -rf "$sbox" 2>/dev/null; return 1
  fi
  local copy_rc=1
  if [ "$CODEV_SANDBOX_MODE" = repo ]; then copy_rc=0; codev_repo_copy "$sbox" || copy_rc=$?; fi
  # 钉子不匹配（工作区在 secret 扫描之后又变了）= 提示词承诺了 ./repo 但发出去的会是空目录：agent 只能对着文本猜、
  # 翻牌却仍是 ✔。2026-09-15 实测一整轮 codebuddy + pi 就这样白跑（"只在 ▶ 行看得出来"）。这种情况直接不启动，
  # 让编排器重扫（SKILL 2B 第 3 步）再发；其它铺失败（超闸门 / 非 git）仍退回空目录并打退化标记。
  if [ "$copy_rc" = 2 ]; then
    [ -n "$sbox" ] && { chmod -R u+w "$sbox" 2>/dev/null; rm -rf "$sbox"; }
    echo "⛔ $agent 未启动：母本与已扫描版本不一致（工作区在 secret 扫描之后被改）→ 重跑 2B 第 3 步的扫描并钉住新母本后再发，别退回空目录硬跑"
    return 1
  fi
  if [ "$copy_rc" = 0 ]; then
    # 副本可能【建成了但里面没东西】：空仓库、或全部文件都命中密钥过滤（实测两种都 rc=0、0 文件）。
    # 此时提示词还在承诺"可以读 ./repo 核实"，agent 找不到任何代码 → 又回到"瞎子"状态，
    # 而 ▶ 行却显示副本就绪，用户无从察觉。故实测文件数，为 0 就如实标出。
    if [ "$(find "$sbox/repo" -type f 2>/dev/null | head -1)" ]; then
      mode="隔离沙盒 + 只读仓库副本 ./repo"
    else
      mode="隔离沙盒 + ./repo（⚠️ 副本内 0 个文件：空仓库或全被密钥过滤挡下，agent 无代码视野）"
      # 与铺失败同样是无代码视野：同样打退化标记，否则 ✔ 干干净净、综合时被当成看过代码的评审。
      printf '%s' "副本内 0 个文件（空仓库或全被密钥过滤挡下）" > "$CODEV_DIR/codev-degraded-$agent" 2>/dev/null
    fi
  else
    # 兜底清残留：copy 失败路径已自清理，这里再保一手——否则 agent 被告知"空目录"，
    # cwd 里却躺着半个 repo，它若发现了就会基于残缺代码评审（比看不到更糟）。
    chmod -R u+w "$sbox/repo" 2>/dev/null; rm -rf "$sbox/repo" 2>/dev/null   # 残留可能是 a-w 的
    mode="隔离空目录（只喂提示词文本）"
    # 想要副本却没铺成（超闸门 / 非 git / 铺失败；钉子不匹配已在上面中止）= 【退化】：agent 只能对着提示词猜。9/11-9/25 的
    # 会话里这种情况只在 ▶ 行露一次脸，收尾翻牌仍是 ✔、账本无痕，综合时被当成"看过代码的评审"。
    # 留个标记让 codev_report 在 ✔ 后追加警告并写进账本备注；用户显式 text 模式不算退化。
    if [ "$CODEV_SANDBOX_MODE" = repo ]; then
      local _rsn
      _rsn=$(cat "$CODEV_DIR/codev-master-fail-reason" 2>/dev/null)
      printf '%s' "${_rsn:-副本没铺成，退回隔离空目录（超闸门 / 非 git / 铺失败）}" > "$CODEV_DIR/codev-degraded-$agent" 2>/dev/null
    fi
  fi
  # 用 printf 传 ${mode}：变量展开【紧邻全角字符】时 bash 在 UTF-8 locale 下会误扫、吞掉后半行
  # （实测 echo "…（${mode}）" 只输出到"启动（"就截断）。同 codev_report 里 $rc 的处理。
  printf '▶ %s 启动: %s\n' "$agent" "$mode"
  # umask 077 放进子 shell：输出含 diff/可能密钥仅本人可读，且【不把 umask 泄漏给调用方 shell】。
  CODEV_T0=$(date +%s)
  ( umask 077; codev_augment_subshell_path; cd "$sbox" && codev_run "$@" < /dev/null > "$out" 2>"$err" ); rc=$?
  # 副本被 chmod a-w，rm 需要先恢复目录写权限；空值守卫防 mktemp 失败时 rm -rf ""
  [ -n "$sbox" ] && { chmod -R u+w "$sbox" 2>/dev/null; rm -rf "$sbox"; }
  codev_report "$agent" "$rc" "$err" # 捕【agent】退出码，不是 rm 的
}

# codev_bg_native <agent> <cmd...> — 原生只读 agent（codex `-s read-only` / gemini `--approval-mode plan`）：
# 无需沙盒（沙盒级只读保证），在【当前 cwd（应为仓库根）】跑。输出同样走字面路径。
# 用法：codev_bg_native codex codex review "$(cat "$PROMPT")" -c 'model_reasoning_effort="medium"'
codev_bg_native() {
  local agent="$1"; shift
  local out="$CODEV_DIR/codev-out-$agent.txt" err="$CODEV_DIR/codev-err-$agent.txt"
  codev_prepare_call "$agent" || return 1
  local proxy_why=""
  if ! proxy_why=$(codev_proxy_check); then
    printf '⛔ %s 未启动：%s（请停止并向用户确认是否启动 Clash Party 非 direct 模式，或由调用方显式传入 CODEV_ALLOW_DIRECT_ONCE=1 单次放行）\n' \
      "$agent" "${proxy_why:-PROXY_INACTIVE_CONFIRM_REQUIRED}"
    return 1
  fi
  # ▶ 必须排在跳过判断【之后】（与 codev_bg_sandboxed 一致）：SKILL 通用机制 D 让 Claude 按 ▶ 行
  # 建"运行中"状态板，先打 ▶ 再打 ⏭ 会让一个根本没启动的 agent 在板上挂成运行中。
  if [ -z "$CODEV_TO" ]; then
    echo "⏭ $agent 跳过（无 timeout，后台无兜底）→ 改前台串行或先 brew install coreutils"
    return 0
  fi
  local why
  if ! why=$(codev_readonly_argv_check "$agent" "$@"); then
    echo "⛔ $agent 未启动：只读参数不合规——${why}（它在真实仓库里跑，参数错了就是可写的）"; return 1
  fi
  echo "▶ $agent 启动（原生只读，真实仓库 cwd）"
  local rc
  # umask 077 放进子 shell：不把 umask 泄漏给调用方 shell（前台/内联退化场景会残留 0600）。
  CODEV_T0=$(date +%s)
  ( umask 077; codev_augment_subshell_path; codev_run "$@" < /dev/null > "$out" 2>"$err" ); rc=$?
  codev_report "$agent" "$rc" "$err"
}

# codev_sbox_gc — 清理【残留沙盒】。正常路径下 codev_bg_sandboxed 收尾会删掉自己的沙盒，但
# 进程被杀时（前台工具超时、Ctrl-C、机器重启）收尾跑不到，沙盒就漏在 TMPDIR 里。
# 空目录时代漏了无所谓，现在沙盒里有整份仓库副本 → 会堆磁盘、也留代码残迹，所以要定期扫。
# 判死三步：先看 .codev-owner 里的 pid 是否还活着（活着不删——但超 7 天不看 pid 一律删，pid 会被复用），再看 mtime 是否超 60 分钟（老版本沙盒没有
# owner 标记时的兜底启发；CODEV_TIMEOUT ≤ 3000s 让它"多半已死"，但母本等待/构建阶段没有 timeout 管，所以不是证明）。
codev_sbox_gc() {
  local t="${TMPDIR:-/tmp}" d n=0 o current
  t=$(cd "$t" 2>/dev/null && pwd -P) || return 0
  current=$(cd "$CODEV_DIR" 2>/dev/null && pwd -P) || { echo "⚠️ 无法定位当前会话，跳过残留清理" >&2; return 1; }
  # -mmin 是 BSD/GNU find 都有的；-maxdepth 1 防递归进副本内部。副本被 chmod a-w，rm 前先恢复写权限。
  # 只扫【沙盒】：沙盒天生短命（单次 agent 调用），60 分钟 + owner pid 已死才删。
  # ⚠️ 【不要】把会话目录 codev.* 也按 60 分钟扫：会话目录是长命的（用户看完输出、讨论、再跑一轮
  #    很容易超过 1 小时），且并发的另一个 /codev run 的会话目录同样匹配 —— 那样会删掉别人正在用的
  #    母本/提示词/输出。会话目录由 skill 收尾的 `chmod -R u+w "$CODEV_DIR"; rm -rf "$CODEV_DIR"` 负责
  #    （母本就在里面且是 a-w 的，先恢复写权限再删）；
  #    进程被杀漏下的由下面 24 小时那轮兜底。
  # 用 -print0 + read -d '' 而不是 `for d in $(find …)`：后者依赖词拆分，$TMPDIR 含空格/换行时
  # 会把一个路径拆成多个删除目标（如 `/tmp/work dir/codev-sbox.x` → 试图删 `/tmp/work`）。
  # （注：命令替换在 bash 和 zsh 下【都会】词拆分，这不是 zsh 特有问题——别被"zsh 不拆分"
  #   的说法误导，那条只适用于未加引号的【变量】展开。）
  (
    trap '' TTOU TTIN 2>/dev/null
    while IFS= read -r -d '' d; do
      case "$current/" in "$d/"*) continue;; esac
      # owner 还活着就不删（7 天内）：60 分钟只是"多半已死"的启发，不是证明（见 codev_bg_sandboxed 写标记处的注释）。
      o=$(cat "$d/.codev-owner" 2>/dev/null)
      # pid 会被复用：owner 早死、pid 落到别的长命进程头上，沙盒就永远"活着"。超过 7 天不管 pid 一律删（CODEV_TIMEOUT 上限 50 分钟）。
      if [ -z "$(find "$d" -maxdepth 0 -mmin +10080 2>/dev/null)" ]; then
        case "$o" in *[!0-9]*|'') ;; *) kill -0 "$o" 2>/dev/null && continue;; esac
      fi
      chmod -R u+w "$d" 2>/dev/null; rm -rf "$d" 2>/dev/null && n=$((n+1))
    done < <(find "$t" -maxdepth 1 -type d -name 'codev-sbox.*' -mmin +60 -print0 2>/dev/null)
    # 会话目录（含母本，可能几十 MB）用 24 小时这档兜底：够长，不会撞上"用户慢慢看输出"或并发 run；
    # 且显式跳过【本次会话】自己的目录。
    # 会话目录没有单一持有者 pid（编排器每次 Bash 调用都是新 shell），用【活动时间】判活：目录里任一文件 24 小时内
    # 被写过（新的 out/err/metrics/提示词）就还在用，不删——目录本身的 mtime 只在增删条目时变，不够。
    while IFS= read -r -d '' d; do
      # 按物理路径比较，并保护包含当前会话的父目录，兼容 /var、/tmp 别名及尾斜杠。
      case "$current/" in "$d/"*) continue;; esac
      [ -n "$(find "$d" -type f -mmin -1440 2>/dev/null | head -1)" ] && continue
      chmod -R u+w "$d" 2>/dev/null; rm -rf "$d" 2>/dev/null && n=$((n+1))
    done < <(find "$t" -maxdepth 1 -type d -name 'codev.*' -mmin +1440 -print0 2>/dev/null)
    [ "$n" -gt 0 ] && echo "已清理 $n 个残留沙盒/会话目录（沙盒超 60 分钟、会话目录超 24 小时）"
    exit 0
  )
  return 0
}

# codev_auth_codex — codex 多信号鉴权检查（env 或 auth.json）。输出 AUTH_OK / AUTH_FAILED。
# 避免只查文件对 env-auth 用户（CI/平台）误报。
codev_auth_codex() {
  local home="${CODEX_HOME:-$HOME/.codex}" k1 k2
  k1=$(printf '%s' "${CODEX_API_KEY:-}" | tr -d '[:space:]')
  k2=$(printf '%s' "${OPENAI_API_KEY:-}" | tr -d '[:space:]')
  if [ -n "$k1" ] || [ -n "$k2" ] || [ -f "$home/auth.json" ]; then
    echo "AUTH_OK"; return 0
  fi
  echo "AUTH_FAILED"; return 1
}

# codev_probe — Step 0 探测：列出 OK/MISS 的 agent CLI + timeout 状态。
# codex 命中时顺带跑 codev_auth_codex 附上鉴权结论（AUTH_OK/AUTH_FAILED），
# 便于 Claude 把未鉴权的 codex 提前剔出可选项，不浪费一轮后台任务。
codev_probe() {
  local c r cd="" proxy_why=""
  codev_sbox_gc          # 顺手回收上一轮被杀进程漏下的沙盒（含仓库副本，会堆磁盘）
  if ! proxy_why=$(codev_proxy_check); then
    printf '⛔ 外部评审代理预检未通过：%s → 请停止并向用户确认是否启动 Clash Party（非 direct 模式），或由调用方显式传入 CODEV_ALLOW_DIRECT_ONCE=1 单次放行\n' \
      "${proxy_why:-PROXY_INACTIVE_CONFIRM_REQUIRED}"
    return 1
  fi
  for c in codex gemini reasonix qoderclicn opencode codebuddy pi grok kimi dsh; do
    if command -v "$c" >/dev/null 2>&1; then
      r=$(codev_ledger_recent "$c")
      cd=""; case "$r" in *quota*) cd=$(codev_ledger_cooldown "$c");; esac
      if [ "$c" = codex ]; then echo "OK   codex ($(codev_auth_codex))${r:+  近期: $r}${cd:+  $cd}"; else echo "OK   $c${r:+  近期: $r}${cd:+  $cd}"; fi
    else
      echo "MISS $c"
    fi
  done
  r=$(codev_ledger_recent self)
  cd=""; case "$r" in *quota*) cd=$(codev_ledger_cooldown self);; esac
  echo "OK   self（本 agent 的 fresh-subagent 做 G2 自评，不耗外部额度；G1 自查另以 check 记台账。见 SKILL 通用机制 G）${r:+  近期: $r}${cd:+  $cd}"
  echo "timeout -> ${CODEV_TO:-MISSING}（CODEV_TIMEOUT=${CODEV_TIMEOUT}s）"
  [ -s "$CODEV_LEDGER" ] && echo "账本 -> ${CODEV_LEDGER}（近期类别：ok/quota/auth/turns/timeout/empty/error；连续 quota 的 agent 别放进推荐组合）"
  [ -s "$CODEV_FINDINGS" ] && echo "发现台账 -> ${CODEV_FINDINGS}（codev_stats 看每个 agent/模型的 P1 亲验成立率）"
  [ -s "$CODEV_OPINIONS" ] && echo "意见记录 -> ${CODEV_OPINIONS}（codev_opinions [问题ID] 回放某条当时谁怎么说、判断组是否一致）"
  return 0   # 上面三行是可选提示，没有台账文件时它的假值不能变成 probe 的失败状态
}
