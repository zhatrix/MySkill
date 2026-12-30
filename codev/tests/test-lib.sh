#!/usr/bin/env bash
# codev-lib.sh 的回归测试：用假的 stdout/stderr 夹具驱动 codev_report / codev_classify / 账本，
# 断言"额度耗尽被判成功"等历史事故不再发生。运行：bash tests/test-lib.sh
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
# 当前是哪个 shell 在跑测试：子测试要用同一个 shell 起子进程，zsh 跑的时候才真的验到 zsh 路径
if [ -n "${ZSH_VERSION:-}" ]; then TEST_SH=zsh; setopt NO_BG_NICE 2>/dev/null || true; else TEST_SH=bash; fi
LIB="$HERE/../bin/codev-lib.sh"
export LIB0="$LIB"
export CODEV_DIR=$(mktemp -d -t codevtest.XXXXXX)
export CODEV_LEDGER="$CODEV_DIR/ledger.tsv"      # 测试不碰真账本
export CODEV_TIMEOUT=600
export CODEV_PROXY_GUARD=off
source "$LIB" || { echo "FATAL: source 失败"; exit 1; }
pass=0; fail=0
ok()   { pass=$((pass+1)); echo "  ✔ $1"; }
# 末尾的 return 0 不能省：函数体最后是 `[ -n "${2:-}" ] && …`，只传一个实参时它为假，bad 就返回 1，
# 于是遍布本文件的 `cmd && bad X || ok Y` 会【继续执行 ok】——同一条断言既记失败又记通过，
# 输出里紧挨着一对矛盾的 ✘/✔，pass 数还被虚增（实测在修复前的库上跑，每条 ✘ 都配一个假 ✔）。
bad()  { fail=$((fail+1)); echo "  ✘ $1"; [ -n "${2:-}" ] && printf '%s\n' "$2" | sed 's/^/      /'; return 0; }
mk() { printf '%s' "$2" > "$CODEV_DIR/codev-out-$1.txt"; printf '%s' "$3" > "$CODEV_DIR/codev-err-$1.txt"; }
report() { codev_report "$1" "$2" "$CODEV_DIR/codev-err-$1.txt" 2>&1; }

echo "1. qoderclicn 额度耗尽写在 stdout 且 exit 0 → 不得判 ✔，须标额度"
mk qoderclicn "You've reached your credit usage limit. Please upgrade your subscription plan to get more resources. Report Issue (input /feedback)" ""
r=$(report qoderclicn 0)
case "$r" in *"✔"*) bad "判成了 ✔" "$r";; *"⛔"*额度*) ok "标为额度";; *) bad "未标额度" "$r";; esac

echo "2. codex：stderr 1 万行 banner，额度错误在尾部，exit 0、stdout 空 → 须标额度且显示错误行"
{ for i in $(seq 1 10000); do echo "src/file$i.py"; done; echo "ERROR: You've hit your usage limit. Upgrade to Pro or try again at 3:51 PM."; echo "tokens used"; echo "17,241"; } > "$CODEV_DIR/codev-err-codex.txt"; : > "$CODEV_DIR/codev-out-codex.txt"
r=$(report codex 0)
case "$r" in *"⛔"*额度*"usage limit"*) ok "标额度并带原句";; *) bad "未标额度/未带原句" "$(printf '%s' "$r" | head -3)";; esac

echo "3. codebuddy 429 频率限制（含重置时间）exit 1 → 标额度/限流并带重置时间"
mk codebuddy "" "429 您的使用量已超出频率限制，将在 2026-09-04 15:51:10 UTC+8 重置，您也可以切换其他模型继续使用。 (abc/def)"
r=$(report codebuddy 1)
case "$r" in *"⛔"*"15:51:10"*) ok "带重置时间";; *) bad "缺重置时间" "$r";; esac

echo "4. codebuddy Max turns exceeded → 标 turn 预算"
mk codebuddy "" "Max turns (12) exceeded"
r=$(report codebuddy 1)
case "$r" in *turn*) ok "标 turn";; *) bad "未标 turn" "$r";; esac

echo "5. reasonix context canceled、stdout 空 → 标为断流/空输出，不得 ✔"
mk reasonix "" "错误： context canceled"
r=$(report reasonix 1)
case "$r" in *"✔"*) bad "判成 ✔" "$r";; *"context canceled"*) ok "带原句";; *) bad "未带原句" "$r";; esac

echo "6. 超时 124 → ⏭ 且提到 CODEV_TIMEOUT"
mk reasonix "" ""
r=$(report reasonix 124)
case "$r" in *"⏭"*CODEV_TIMEOUT*) ok "超时提示可调";; *) bad "缺 CODEV_TIMEOUT 提示" "$r";; esac

echo "7. 正常输出 exit 0 → ✔"
mk codex "## A. 已查证
- P1 service.py:12 ..." "tokens used
1,234"
r=$(report codex 0)
case "$r" in *"✔"*) ok "✔";; *) bad "正常输出未判 ✔" "$r";; esac

echo "8. exit 0 但 stdout 为空 → 不得 ✔，标空输出"
mk gemini "" ""
r=$(report gemini 0)
case "$r" in *"✔"*) bad "空输出判 ✔" "$r";; *空输出*) ok "标空输出";; *) bad "未标空输出" "$r";; esac

echo "9. 账本：以上每次 report 追加一行，字段=时间 agent 类别 rc"
[ -f "$CODEV_LEDGER" ] || bad "账本文件不存在"
n=$(wc -l < "$CODEV_LEDGER" | tr -d ' ')
[ "$n" = 8 ] && ok "8 行" || bad "行数 $n ≠ 8" "$(cat "$CODEV_LEDGER")"
grep -q "	qoderclicn	[^	]*	quota	" "$CODEV_LEDGER" && ok "qoderclicn quota" || bad "qoderclicn 未记 quota" "$(cat "$CODEV_LEDGER")"
grep -q "	codex	[^	]*	ok	" "$CODEV_LEDGER" && ok "codex ok" || bad "codex 未记 ok"
grep -q "	reasonix	[^	]*	timeout	" "$CODEV_LEDGER" && ok "reasonix timeout" || bad "reasonix 未记 timeout"

echo "10. codev_probe 展示每个 agent 最近结果（近期账本摘要）"
r=$(codev_probe 2>&1)
case "$r" in *qoderclicn*quota*) ok "probe 显示 qoderclicn 近期 quota";; *) bad "probe 未显示账本" "$r";; esac

echo "11. codev_run 用 CODEV_TIMEOUT 而非硬编码 600"
CODEV_TIMEOUT=1 ; r=$(codev_run sleep 3; echo "rc=$?")
case "$r" in *"rc=124"*) ok "1s 超时生效";; *) bad "CODEV_TIMEOUT 未生效" "$r";; esac
CODEV_TIMEOUT=abc; r=$(source "$LIB" 2>&1 >/dev/null; echo "to=$CODEV_TIMEOUT")
case "$r" in *"to=600"*) ok "非法值退回 600";; *) bad "非法值未退回" "$r";; esac

echo "12. codev_elapsed_note：report 行含用时（秒）"
mk codex "ok body" ""
CODEV_T0=$(( $(date +%s) - 42 ))
r=$(CODEV_T0=$CODEV_T0 report codex 0)
case "$r" in *"用时 4"[0-9]"s"*) ok "含用时";; *) bad "缺用时" "$r";; esac

echo "13. reasonix --metrics JSON 同名键重复出现 → tokens 只取首次出现之和"
mk reasonix "OK" ""
cat > "$CODEV_DIR/codev-metrics-reasonix.json" <<'JSON'
{
  "prompt_tokens": 5826,
  "completion_tokens": 22,
  "providers": { "deepseek": { "prompt_tokens": 5848, "completion_tokens": 22 } }
}
JSON
r=$(report reasonix 0)
case "$r" in *"tokens 5848"*) ok "5826+22";; *) bad "tokens 解析错" "$r";; esac
rm -f "$CODEV_DIR/codev-metrics-reasonix.json"

echo "14. codex stdout 有正文但 stderr 尾部有额度错误 → ✔ 但附截断警告"
mk codex "## 结论
- P1 ..." "banner
ERROR: You've hit your usage limit.
tokens used
9,999"
r=$(report codex 0)
case "$r" in *"✔"*截断*"usage limit"*) ok "✔+警告";; *) bad "缺截断警告" "$r";; esac

echo "15. 模型识别：codex 从 stderr banner 取 model；其它 agent 取 CODEV_MODEL_<agent>；都没有则 unknown"
mk codex "body" "OpenAI Codex v0.152.0
--------
model: gpt-5.6-sol
provider: openai"
[ "$(codev_model_of codex)" = "gpt-5.6-sol" ] && ok "codex banner" || bad "codex model=$(codev_model_of codex)"
CODEV_MODEL_reasonix=deepseek-v4; [ "$(codev_model_of reasonix)" = "deepseek-v4" ] && ok "env override" || bad "env override=$(codev_model_of reasonix)"
unset CODEV_MODEL_reasonix; [ "$(codev_model_of gemini)" = "unknown" ] && ok "unknown" || bad "unknown=$(codev_model_of gemini)"

echo "16. 账本行含 会话 与 模型 两列；429 行把重置时间写进 note 列"
: > "$CODEV_LEDGER"
mk codex "body" "model: gpt-5.6-sol"
report codex 0 >/dev/null
mk codebuddy "" "429 您的使用量已超出频率限制，将在 2026-09-04 15:51:10 UTC+8 重置，您也可以切换其他模型继续使用。"
report codebuddy 1 >/dev/null
sess=$(basename "$CODEV_DIR")
grep -q "^[^	]*	$sess	codex	gpt-5.6-sol	ok	" "$CODEV_LEDGER" && ok "session+model 列" || bad "列不对" "$(cat "$CODEV_LEDGER")"
grep -q "	codebuddy	[^	]*	quota	.*重置 2026-09-04 15:51:10" "$CODEV_LEDGER" && ok "重置时间进 note" || bad "缺重置时间" "$(cat "$CODEV_LEDGER")"
r=$(codev_probe 2>&1); case "$r" in *codebuddy*quota*15:51*) ok "probe 显示重置时间";; *) bad "probe 未显示重置时间" "$(printf '%s' "$r" | grep codebuddy)";; esac

echo "17. 成本：reasonix metrics 取 cost+currency；本会话汇总行按 agent 列 用时/tokens/成本"
mk reasonix "OK" ""
cat > "$CODEV_DIR/codev-metrics-reasonix.json" <<'JSON'
{ "prompt_tokens": 100, "completion_tokens": 5, "cost": 0.052425, "currency": "CNY", "x": { "cost": 9.9 } }
JSON
r=$(CODEV_T0=$(( $(date +%s) - 3 )) report reasonix 0)
case "$r" in *"tokens 105"*"0.052 CNY"*) ok "tokens+cost";; *) bad "缺 cost" "$r";; esac
r=$(codev_session_summary)
case "$r" in *reasonix*105*0.052*CNY*) ok "汇总含 reasonix";; *) bad "汇总缺" "$r";; esac
case "$r" in *codex*gpt-5.6-sol*) ok "汇总含模型";; *) bad "汇总缺模型" "$r";; esac
rm -f "$CODEV_DIR/codev-metrics-reasonix.json"

echo "18. 发现台账：codev_finding_add 追加结构化行；codev_stats 按 agent+模型算 P1 精确率与独家命中"
export CODEV_FINDINGS="$CODEV_DIR/findings.tsv"
codev_finding_add ntms spec-a 1 codex gpt-5.6-sol r1-codex-01 P1 A 采纳 成立 独家 "register_payment 漏 tenant_id"
codev_finding_add ntms spec-a 1 codex gpt-5.6-sol r1-codex-02 P1 A 驳回 不成立 独家 "说 advisory 锁不存在"
codev_finding_add ntms spec-a 1 reasonix deepseek-v4 r1-reasonix-01 P2 B 采纳 成立 共同 "seq 唯一约束措辞"
codev_finding_add ntms spec-a 2 codex gpt-5.6-sol r2-codex-01 P1 A 采纳 成立 共同 "含	制表符	的描述"
n=$(wc -l < "$CODEV_FINDINGS" | tr -d ' '); [ "$n" = 4 ] && ok "4 行" || bad "行数 $n" "$(cat "$CODEV_FINDINGS")"
awk -F'\t' 'NF!=13{bad=1} END{exit bad}' "$CODEV_FINDINGS" && ok "每行 13 列（制表符已转义）" || bad "列数不齐" "$(awk -F'\t' '{print NF}' "$CODEV_FINDINGS")"
r=$(codev_stats)
case "$r" in *"codex"*"gpt-5.6-sol"*) ok "stats 含 codex";; *) bad "stats 缺 codex" "$r";; esac
# codex: 声称 P1 3 条(r1-01 成立, r1-02 不成立, r2-01 成立) → 成立 2/3；独家且成立 1
case "$r" in *"2/3"*) ok "P1 精确率 2/3";; *) bad "精确率错" "$r";; esac
case "$r" in *"reasonix"*"0/0"*) ok "reasonix 无 P1 显示 0/0";; *) bad "reasonix 行错" "$r";; esac

# 清母本：zsh 默认 NOMATCH，`rm -rf … codev-master-repo.*` 在没铺母本的用例里会让【整条清理命令】中止
# （2>/dev/null 挡不住 shell 级错误），$REPO 跟着泄漏（实测每跑一次留一个 300KB 仓库）。用 find 不走 glob；
# 母本是 a-w 的，先恢复写权限。
rm_masters() { find "$CODEV_DIR" -maxdepth 1 -name 'codev-master-repo.*' -exec chmod -R u+w {} + 2>/dev/null; find "$CODEV_DIR" -maxdepth 1 -name 'codev-master-repo.*' -exec rm -rf {} + 2>/dev/null; }
# 中间产物一律放 $CODEV_DIR（每次运行独立的临时目录），不要用固定的 /tmp 路径：
# 固定路径会让两次并发运行互相污染，也会让子 shell 失败时的断言读到上一轮的残留文件而误报通过。
T="$CODEV_DIR"

echo "19. 回流 commit：只提交显式列出的文件，trailer 带轮次/评审方/P1 数；无关脏文件不入库；能按 trailer 找回上一轮 commit"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t \
  && mkdir -p docs src && echo v1 > docs/spec.md && echo a > src/a.py && git add -A && git commit -qm init \
  && echo v1.1 > docs/spec.md && echo dirty > src/a.py \
  && codev_commit_round docs/spec.md 1 "codex(gpt-5.6-sol), reasonix(deepseek-v4)" 2 - "spec v1.0→v1.1：回流 2 条 P1" "Co-Authored-By: X <x@y>" >/dev/null \
  && git status --porcelain > "$T/codev-st.txt" && git log -1 --format=%B > "$T/codev-msg.txt" \
  && echo v1.2 > docs/spec.md \
  && codev_commit_round docs/spec.md 2 "codex(gpt-5.6-sol)" 0 2 "spec v1.1→v1.2" >/dev/null \
  && codev_prev_round_commit docs/spec.md 2 > "$T/codev-prev.txt" \
  && git log --format=%H -2 > "$T/codev-hashes.txt" ) && ok "回流 commit 流程整体成功" || bad "回流 commit 子流程失败（下面的断言不可信）"
grep -q '^ M src/a.py' "$T/codev-st.txt" && ok "无关脏文件未入库" || bad "脏文件被提交" "$(cat "$T/codev-st.txt" 2>&1)"
grep -q '^Codev-Round: 1$' "$T/codev-msg.txt" && ok "Codev-Round trailer" || bad "缺 Codev-Round" "$(cat "$T/codev-msg.txt" 2>&1)"
grep -q '^Codev-Reviewed-By: codex(gpt-5.6-sol), reasonix(deepseek-v4)$' "$T/codev-msg.txt" && ok "Reviewed-By" || bad "缺 Reviewed-By" "$(cat "$T/codev-msg.txt" 2>&1)"
grep -q '^Codev-Verified-P1: 2 (prev -)$' "$T/codev-msg.txt" && ok "Verified-P1" || bad "缺 Verified-P1" "$(cat "$T/codev-msg.txt" 2>&1)"
grep -q '^Co-Authored-By: X <x@y>$' "$T/codev-msg.txt" && ok "额外 trailer 透传" || bad "缺额外 trailer" "$(cat "$T/codev-msg.txt" 2>&1)"
[ -s "$T/codev-prev.txt" ] && [ "$(cat "$T/codev-prev.txt")" = "$(sed -n 2p "$T/codev-hashes.txt")" ] && ok "找回第 1 轮 commit" || bad "prev commit 错" "$(cat "$T/codev-prev.txt" 2>&1) vs $(cat "$T/codev-hashes.txt" 2>&1)"
rm -rf "$REPO" "$T/codev-st.txt" "$T/codev-msg.txt" "$T/codev-prev.txt" "$T/codev-hashes.txt"

echo "19b. 回流 commit 拒收目录：给目录会把同目录下用户未提交的无关改动一起卷进来"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t \
  && mkdir -p docs && echo v1 > docs/spec.md && echo w1 > docs/wip.md && git add -A && git commit -qm init \
  && echo v1.1 > docs/spec.md && echo w2 > docs/wip.md \
  && codev_commit_round docs 1 codex 1 - "给目录" > "$T/codev-dir.txt" 2>&1; echo "rc=$?" >> "$T/codev-dir.txt"
  git -C "$REPO" status --porcelain >> "$T/codev-dir.txt" )
grep -q '^rc=1$' "$T/codev-dir.txt" && ok "目录 pathspec 被拒" || bad "目录未被拒" "$(cat "$T/codev-dir.txt" 2>&1)"
grep -q '^ M docs/wip.md' "$T/codev-dir.txt" && ok "无关文件仍未提交" || bad "无关文件被提交" "$(cat "$T/codev-dir.txt" 2>&1)"
rm -rf "$REPO" "$T/codev-dir.txt"

echo "20. 归档：codev_archive 把本会话 prompt/out/err/metrics 复制到 <repo>/.superpowers/codev/<slug>/r<N>/，并保证被 git 忽略"
REPO=$(mktemp -d -t codevrepo.XXXXXX); mk codex "body" "err"; printf 'p' > "$CODEV_DIR/codev-prompt-codex.txt"
( cd "$REPO" && git init -q && codev_archive spec-a 2 > "$T/codev-ar.txt" && ls .superpowers/codev/spec-a/r2/ >> "$T/codev-ar.txt" \
  && git check-ignore -q .superpowers/codev/spec-a/r2/codev-out-codex.txt && echo ignored >> "$T/codev-ar.txt" ) \
  && ok "归档流程整体成功" || bad "归档子流程失败（下面的断言不可信）" "$(cat "$T/codev-ar.txt" 2>&1)"
grep -q 'codev-out-codex.txt' "$T/codev-ar.txt" && ok "已归档" || bad "未归档" "$(cat "$T/codev-ar.txt" 2>&1)"
grep -q '^ignored$' "$T/codev-ar.txt" && ok "被 git 忽略（.git/info/exclude）" || bad "未忽略" "$(cat "$T/codev-ar.txt" 2>&1)"
grep -q '已被 git 忽略' "$T/codev-ar.txt" && ok "归档提示与实际一致" || bad "归档提示不对" "$(cat "$T/codev-ar.txt" 2>&1)"
rm -rf "$REPO" "$T/codev-ar.txt"

echo "20b. 归档在 worktree 里（.git 是文件）：exclude 要写进真正的 gitdir，且提示不许谎称已忽略"
REPO=$(mktemp -d -t codevrepo.XXXXXX); WT=$(mktemp -d -t codevwt.XXXXXX); rm -rf "$WT"
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t \
  && echo a > a.txt && git add -A && git commit -qm init && git worktree add -q "$WT" -b wt2 >/dev/null 2>&1 )
( cd "$WT" && codev_archive spec-a 3 > "$T/codev-wt.txt" 2>&1; echo "rc=$?" >> "$T/codev-wt.txt"
  git -C "$WT" check-ignore -q .superpowers/codev/spec-a/r3/codev-out-codex.txt && echo ignored >> "$T/codev-wt.txt" )
grep -q '^rc=0$' "$T/codev-wt.txt" && ok "worktree 归档成功" || bad "worktree 归档失败" "$(cat "$T/codev-wt.txt" 2>&1)"
grep -q '^ignored$' "$T/codev-wt.txt" && ok "worktree 里也真的被忽略" || bad "worktree 未忽略" "$(cat "$T/codev-wt.txt" 2>&1)"
grep -q '已被 git 忽略' "$T/codev-wt.txt" && ok "worktree 提示与实际一致" || bad "提示不对" "$(cat "$T/codev-wt.txt" 2>&1)"
git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1; rm -rf "$REPO" "$WT" "$T/codev-wt.txt"

echo "21. 回归：probe 在没有发现台账时返回 0；cost/tokens 遇到 null 值不串到下一个数字；账本兼容旧 7 列"
( CODEV_FINDINGS="$CODEV_DIR/no-such-findings.tsv"; codev_probe >/dev/null 2>&1 ) && ok "probe 无台账时 rc=0" || bad "probe 无台账时 rc≠0"
printf '{"model":"x","cost": null, "currency": null, "prompt_tokens": 4210, "completion_tokens": 7}\n' > "$CODEV_DIR/codev-metrics-nul.json"
c=$(codev_cost nul); [ -z "$c" ] && ok "cost=null 不报假成本" || bad "cost=null 被当成数字" "$c"
t=$(codev_tokens nul); case "$t" in "tokens 4217") ok "tokens 仍按锚定后的键取";; *) bad "tokens 解析错" "$t";; esac
LEG="$CODEV_DIR/legacy-ledger.tsv"
printf '2026-09-01T10:00\tcodex\tquota\t1\t3\t10\t0\n2026-09-01T10:05\tcodex\tok\t0\t9\t10\t20\n' > "$LEG"
r=$(CODEV_LEDGER="$LEG" codev_ledger_recent codex)
case "$r" in *"quota ok"*"最近 09-01T10:05"*) ok "旧 7 列账本仍可读";; *) bad "旧账本行被丢弃" "$r";; esac
codev_finding_add ntms spec-a 1 codex m id P1 A 采纳 成立 独家 未加引号的 描述 2>/dev/null && bad "多余实参未被拒" || ok "finding_add 拒收未加引号的描述"
# 枚举校验：写成英文会被 codev_stats 静默计 0（本机曾累积 48 行 adopted + 129 行 yes 才被发现）
FCK="$CODEV_DIR/fchk.tsv"
codev_finding_add ntms spec-a 1 codex m id P1 A adopted 成立 独家 "英文 verdict" 2>/dev/null && bad "英文 verdict 未被拒" || ok "finding_add 拒收英文 verdict"
codev_finding_add ntms spec-a 1 codex m id P1 A 采纳 yes 独家 "英文 verified" 2>/dev/null && bad "英文 verified 未被拒" || ok "finding_add 拒收英文 verified"
codev_finding_add ntms spec-a 1 codex m id P1 A 采纳 成立 yes "英文 unique" 2>/dev/null && bad "英文 unique 未被拒" || ok "finding_add 拒收英文 unique"
( CODEV_FINDINGS="$FCK"; codev_finding_add ntms spec-a 1 codex m id P1 A 驳回 不成立 共同 "合法枚举" ) 2>/dev/null \
  && [ "$(wc -l < "$FCK" | tr -d ' ')" = 1 ] && ok "合法枚举照常写入" || bad "合法枚举被误拒"
rm -f "$FCK"

echo "22. 回流 commit 多文件：首参空格分隔的多个文件在 bash/zsh 下都要拆开（zsh 不对未加引号变量拆词）"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t \
  && mkdir -p docs && echo a > docs/a.md && echo b > docs/b.md && echo c > docs/c.md && git add -A && git commit -qm init \
  && echo a2 > docs/a.md && echo b2 > docs/b.md && echo c2 > docs/c.md \
  && codev_commit_round "docs/a.md docs/b.md" 1 codex 0 - "两个文件" >/dev/null \
  && git show --stat --format= HEAD > "$T/codev-mf.txt" && git status --porcelain >> "$T/codev-mf.txt" ) \
  && ok "多文件 commit 成功" || bad "多文件 commit 失败" "$(cat "$T/codev-mf.txt" 2>&1)"
grep -q 'docs/a.md' "$T/codev-mf.txt" && grep -q 'docs/b.md' "$T/codev-mf.txt" && ok "a.md b.md 都进了 commit" || bad "文件没都进" "$(cat "$T/codev-mf.txt" 2>&1)"
grep -q '^ M docs/c.md' "$T/codev-mf.txt" && ok "没列的 c.md 仍未提交" || bad "c.md 被顺手提交" "$(cat "$T/codev-mf.txt" 2>&1)"
rm -rf "$REPO" "$T/codev-mf.txt"

echo "23. 短 stdout 像评审结论（含 401 / rate limit 字样）→ ok，不得判成 auth/quota；真错误串仍按类别"
mk x "LGTM. No P1. The 401 handling in auth.py is correct." ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = ok ] && ok "LGTM+401 → ok" || bad "LGTM+401 判成 $r"
mk x "PASS — the rate limit retry path is fine" ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = ok ] && ok "PASS+rate limit → ok" || bad "PASS+rate limit 判成 $r"
mk x "Error: 401 Unauthorized. Please login first." ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = auth ] && ok "真鉴权错误串仍 → auth" || bad "真鉴权串判成 $r"
r=$(codev_classify x 137 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = timeout ] && ok "rc=137（-k KILL）→ timeout" || bad "137 判成 $r"

echo "24. 母本签名：同一个已脏文件再改内容 → 签名必须变；未跟踪文件改内容也要变"
REPO=$(mktemp -d -t codevrepo.XXXXXX)
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && echo v1 > a.py && git add -A && git commit -qm init \
  && echo v2 > a.py && codev_master_path && printf '%s\n' "$CODEV_MASTER" \
  && echo v3 > a.py && codev_master_path && printf '%s\n' "$CODEV_MASTER" \
  && echo u1 > new.txt && codev_master_path && printf '%s\n' "$CODEV_MASTER" \
  && echo u2 > new.txt && codev_master_path && printf '%s\n' "$CODEV_MASTER" ) > "$T/codev-sig.txt"
n=$(sort -u "$T/codev-sig.txt" | wc -l | tr -d ' '); [ "$n" = 4 ] && ok "4 次改动得到 4 个不同母本路径" || bad "签名没随内容变（去重后 $n 个）" "$(cat "$T/codev-sig.txt")"
rm -rf "$REPO" "$T/codev-sig.txt"

echo "25. 母本过滤：只挡文件不挡目录；credentials 只删数据格式/无扩展名，源码保留；大小写变体也挡"
REPO=$(mktemp -d -t codevrepo.XXXXXX)
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t \
  && mkdir -p src/themes/dark.env certs.pem src/credentials proto \
  && echo c > src/themes/dark.env/colors.txt && echo r > certs.pem/readme.md && echo g > src/credentials/a.go \
  && echo p > proto/credentials.proto && echo s > Credentials.scala && echo q > credentials.sql \
  && echo j > credentials.json && echo b > credentials && echo y > gcp-credentials.yml && echo e > credentials.yml.enc \
  && echo k > server.key && echo K > UPPER.KEY && echo E > .ENV && echo ok > main.go \
  && git add -A && git commit -qm init >/dev/null \
  && codev_repo_master && ( cd "$CODEV_MASTER" && find . -type f | sed 's|^\./||' | sort ) ) > "$T/codev-mst.txt" 2>&1
for keep in src/themes/dark.env/colors.txt certs.pem/readme.md src/credentials/a.go proto/credentials.proto Credentials.scala credentials.sql main.go; do
  grep -qx "$keep" "$T/codev-mst.txt" && ok "保留 $keep" || bad "误删 $keep" "$(cat "$T/codev-mst.txt")"
done
for drop in credentials.json credentials gcp-credentials.yml credentials.yml.enc server.key UPPER.KEY .ENV; do
  grep -qx "$drop" "$T/codev-mst.txt" && bad "漏挡 $drop" "$(cat "$T/codev-mst.txt")" || ok "挡住 $drop"
done
rm -rf "$REPO" "$T/codev-mst.txt"; rm_masters

# 一个【保证已死】的 pid：起个后台进程等它结束再用它的 pid。不用 999999：Linux 的 pid_max 可到 4194304，可能真活着。
sleep 0 & DEAD=$!; wait "$DEAD" 2>/dev/null
echo "26. 母本锁：陈旧锁（持锁 pid 已死）被多个等待者同时发现时只能有一个赢家；放锁只放自己的"
REPO=$(mktemp -d -t codevrepo.XXXXXX)
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && for i in $(seq 1 60); do echo "f$i" > "f$i.txt"; done && git add -A && git commit -qm init >/dev/null )
( cd "$REPO" && codev_master_path && mkdir -p "$CODEV_MASTER.lock" && echo "$DEAD" > "$CODEV_MASTER.lock/pid" \
  && touch -t 202001010000 "$CODEV_MASTER.lock" \
  && for i in 1 2 3 4 5 6 7 8; do ( codev_repo_master; echo "rc=$?" >> "$T/codev-lock.txt" ) & done; wait
  n=$(cd "$CODEV_MASTER" && find . -type f | wc -l | tr -d ' '); echo "files=$n" >> "$T/codev-lock.txt"
  find "$CODEV_DIR" -maxdepth 1 -type d -name "$(basename "$CODEV_MASTER").partial.*" | wc -l | tr -d ' ' | sed 's/^/partials=/' >> "$T/codev-lock.txt"   # 不用 ls glob：zsh 无匹配会报错
  [ -d "$CODEV_MASTER.lock" ] && echo lock-leaked >> "$T/codev-lock.txt" )
[ "$(grep -c '^rc=0$' "$T/codev-lock.txt")" = 8 ] && ok "8 个等待者全部 rc=0" || bad "有等待者失败" "$(cat "$T/codev-lock.txt")"
grep -q '^files=60$' "$T/codev-lock.txt" && ok "母本完整（60 个文件）" || bad "母本不完整" "$(cat "$T/codev-lock.txt")"
grep -q '^partials=0$' "$T/codev-lock.txt" && ok "没有残留 .partial" || bad "残留 .partial" "$(cat "$T/codev-lock.txt")"
grep -q 'lock-leaked' "$T/codev-lock.txt" && bad "锁泄漏" || ok "锁已释放"
nb=$(cat "$CODEV_DIR"/codev-master-repo.*.builders 2>/dev/null | wc -l | tr -d ' '); [ "$nb" = 1 ] && ok "只有 1 个 builder 进过临界区（直接计数）" || bad "进入临界区的 builder 数=$nb" "$(cat "$T/codev-lock.txt")"
m=$(find "$CODEV_DIR" -maxdepth 1 -type d -name 'codev-master-repo.*' ! -name '*.lock' ! -name '*.partial.*' | head -1)
[ -f "$m/f1.txt" ] && [ ! -w "$m/f1.txt" ] && ok "母本已 chmod a-w" || bad "母本不存在或仍可写" "m=$m"

echo "26b. codev_repo_copy：从 a-w 母本 clone 出 ./repo，文件齐全且只读；沙盒清理能删干净"
SB=$(mktemp -d -t codev-sbox.XXXXXX)
( cd "$REPO" && codev_repo_copy "$SB" ) && ok "repo_copy rc=0" || bad "repo_copy 失败"
[ "$(find "$SB/repo" -type f 2>/dev/null | wc -l | tr -d ' ')" = 60 ] && ok "副本 60 个文件" || bad "副本文件数不对"
[ -f "$SB/repo/f1.txt" ] && [ ! -w "$SB/repo/f1.txt" ] && ok "副本只读" || bad "副本可写"
chmod -R u+w "$SB" 2>/dev/null; rm -rf "$SB"; [ -e "$SB" ] && bad "沙盒删不掉" || ok "沙盒已清理"
rm -rf "$REPO" "$T/codev-lock.txt"; rm_masters

echo "27. 体积闸门：CODEV_MAX_COPY_KB 非法值退回默认、超 1GB 截到上限；超闸门时 codev_repo_master 返回 1 且不铺母本"
r=$(CODEV_MAX_COPY_KB=abc; source "$LIB" 2>/dev/null; echo "$CODEV_MAX_COPY_KB"); [ "$r" = 512000 ] && ok "非法值 → 512000" || bad "非法值未退回" "$r"
r=$(CODEV_MAX_COPY_KB=9999999999; source "$LIB" 2>/dev/null; echo "$CODEV_MAX_COPY_KB"); [ "$r" = 1048576 ] && ok "超上限 → 1048576" || bad "未截到上限" "$r"
REPO=$(mktemp -d -t codevrepo.XXXXXX)
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && head -c 300000 /dev/zero | tr '\0' 'x' > big.txt && git add -A && git commit -qm i >/dev/null \
  && CODEV_MAX_COPY_KB=100 codev_repo_master; echo "rc=$?" > "$T/codev-gate.txt"
  # 不用 ls 通配：zsh 无匹配时报 "no matches found" 而非 "No such file"，用 find 计数两边一致
  echo "masters=$(find "$CODEV_DIR" -maxdepth 1 -type d -name 'codev-master-repo.*' ! -name '*.lock' | wc -l | tr -d ' ')" >> "$T/codev-gate.txt" )
grep -q '^rc=1$' "$T/codev-gate.txt" && ok "超闸门 rc=1" || bad "超闸门未拒绝" "$(cat "$T/codev-gate.txt")"
grep -q '^masters=0$' "$T/codev-gate.txt" && ok "未铺母本" || bad "超闸门仍铺了母本" "$(cat "$T/codev-gate.txt")"
rm -rf "$REPO" "$T/codev-gate.txt"; rm_masters
r=$(CODEV_MAX_COPY_KB=99999999999999999999; source "$LIB" 2>/dev/null; echo "$CODEV_MAX_COPY_KB"); [ "$r" = 1048576 ] && ok "20 位数字（超 2^63）也截到上限" || bad "超长数字逃过上限" "$r"

echo "28. 沙盒 GC：超 60 分钟但 owner 进程还活着的沙盒不删；owner 已死的删"
GCD="$CODEV_DIR/gc"; mkdir -p "$GCD/codev-sbox.alive" "$GCD/codev-sbox.dead" "$GCD/codev-sbox.nomark"
echo $$ > "$GCD/codev-sbox.alive/.codev-owner"; echo "$DEAD" > "$GCD/codev-sbox.dead/.codev-owner"
# alive 用"2 小时前"（超 60 分钟但远不到 7 天上限——7 天以上不看 pid 一律删，见测试 34）；dead/nomark 用 2020 即可
touch -t "$(date -v-2H +%Y%m%d%H%M 2>/dev/null || date -d '2 hours ago' +%Y%m%d%H%M)" "$GCD/codev-sbox.alive"
touch -t 202001010000 "$GCD/codev-sbox.dead" "$GCD/codev-sbox.nomark"
( TMPDIR="$GCD"; codev_sbox_gc >/dev/null )
[ -d "$GCD/codev-sbox.alive" ] && ok "owner 活着 → 保留" || bad "活沙盒被 GC 删了"
[ -d "$GCD/codev-sbox.dead" ] && bad "owner 已死仍未删" || ok "owner 已死 → 删"
[ -d "$GCD/codev-sbox.nomark" ] && bad "无标记的旧沙盒未删" || ok "无标记旧沙盒 → 删（兼容旧版）"
rm -rf "$GCD"

echo "29. 回流 commit 拒收部分暂存：目标文件同时有已暂存与未暂存改动时 rc=1 且 index 不动"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t \
  && echo v1 > a.md && git add -A && git commit -qm i && echo v2 > a.md && git add a.md && echo v3 > a.md \
  && codev_commit_round a.md 1 codex 0 - msg >/dev/null 2>&1; echo "rc=$?" > "$T/codev-ps.txt"; git diff --cached -- a.md | grep -c '^+v2' >> "$T/codev-ps.txt"; git log --oneline | wc -l | tr -d ' ' >> "$T/codev-ps.txt" )
[ "$(sed -n 1p "$T/codev-ps.txt")" = "rc=1" ] && ok "部分暂存被拒" || bad "部分暂存未被拒" "$(cat "$T/codev-ps.txt")"
[ "$(sed -n 2p "$T/codev-ps.txt")" = 1 ] && ok "index 仍是用户暂存的 v2" || bad "index 被动了" "$(cat "$T/codev-ps.txt")"
[ "$(sed -n 3p "$T/codev-ps.txt")" = 1 ] && ok "没有产生 commit" || bad "产生了 commit" "$(cat "$T/codev-ps.txt")"
rm -rf "$REPO" "$T/codev-ps.txt"

echo "29b. 回流 commit 失败时只撤回本次 add 的文件：用户自己整文件暂存的 a.md 留在 index，b.md 被撤回"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t \
  && echo a1 > a.md && echo b1 > b.md && git add -A && git commit -qm i && echo a2 > a.md && git add a.md && echo b2 > b.md \
  && printf '#!/bin/sh\nexit 1\n' > .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit \
  && codev_commit_round "a.md b.md" 1 codex 0 - msg >/dev/null 2>&1; echo "rc=$?" > "$T/codev-rb.txt"; git diff --cached --name-only >> "$T/codev-rb.txt" )
grep -q '^rc=1$' "$T/codev-rb.txt" && ok "hook 失败 rc=1" || bad "rc 不对" "$(cat "$T/codev-rb.txt")"
grep -qx 'a.md' "$T/codev-rb.txt" && ok "用户暂存的 a.md 仍在 index" || bad "a.md 被撤回了" "$(cat "$T/codev-rb.txt")"
grep -qx 'b.md' "$T/codev-rb.txt" && bad "本次 add 的 b.md 未撤回" "$(cat "$T/codev-rb.txt")" || ok "本次 add 的 b.md 已撤回"
rm -rf "$REPO" "$T/codev-rb.txt"

echo "30. 翻牌行：rc=137 的超时写明 rc=137 而不是写死 124"
mk x "" ""; r=$(report x 137); case "$r" in *"rc=137"*) ok "137 如实显示";; *) bad "仍写死 124" "$r";; esac

echo "31. 第 2 轮回流：CODEV_TIMEOUT 位数守卫；会话目录 GC 按活动时间判活；母本签名与调用 cwd 无关"
r=$(CODEV_TIMEOUT=99999999999999999999; source "$LIB" 2>/dev/null; echo "$CODEV_TIMEOUT"); [ "$r" = 600 ] && ok "20 位 CODEV_TIMEOUT → 600" || bad "超长 CODEV_TIMEOUT 穿透" "$r"
GCD="$CODEV_DIR/gc2"; mkdir -p "$GCD/codev.active/sub" "$GCD/codev.stale"
echo x > "$GCD/codev.active/sub/codev-out-x.txt"; echo y > "$GCD/codev.stale/old.txt"
touch -t 202001010000 "$GCD/codev.active" "$GCD/codev.stale" "$GCD/codev.stale/old.txt"   # 目录 mtime 都很旧；active 里有个新文件
( TMPDIR="$GCD"; codev_sbox_gc >/dev/null )
[ -d "$GCD/codev.active" ] && ok "24h 内有文件活动的会话目录保留" || bad "活会话目录被 GC 删了"
[ -d "$GCD/codev.stale" ] && bad "24h 无活动的会话目录未删" || ok "无活动会话目录 → 删"
rm -rf "$GCD"
REPO=$(mktemp -d -t codevrepo.XXXXXX)
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && mkdir -p a/b && echo 1 > top.txt && echo 2 > a/b/deep.txt && git add -A && git commit -qm i \
  && echo u > untracked-top.txt && codev_master_path && printf '%s\n' "$CODEV_MASTER" && cd a/b && codev_master_path && printf '%s\n' "$CODEV_MASTER" ) > "$T/codev-cwd.txt"
[ "$(sort -u "$T/codev-cwd.txt" | wc -l | tr -d ' ')" = 1 ] && ok "根目录与子目录算出同一母本路径" || bad "签名随 cwd 变" "$(cat "$T/codev-cwd.txt")"
rm -rf "$REPO" "$T/codev-cwd.txt"

echo "33. 长 stdout（≥600 字节）的额度页 → quota；同样长但带标题/P 级的真评审即使提到 429 也 → ok；shasum 坏了退 cksum"
mk x "$(printf 'You have reached your credit usage limit for today. %s' "$(head -c 700 /dev/zero | tr '\0' 'x')")" ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = quota ] && ok "长额度页 → quota" || bad "长额度页判成 $r"
mk x "$(printf '## Review\nThe 429 rate limit retry path is fine. P2: minor. %s' "$(head -c 700 /dev/zero | tr '\0' 'y')")" ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = ok ] && ok "长评审含 429 仍 → ok" || bad "长评审判成 $r"
mk x "$(printf 'The retry path uses a token bucket; when the upstream returns 429 or a rate limit header we back off exponentially and the authentication cache is refreshed. %s' "$(head -c 700 /dev/zero | tr '\0' 'z')")" ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = ok ] && ok "无标记的长散文含 429/rate limit → 仍 ok（只认强错误短语）" || bad "长散文被误杀成 $r"
h=$(printf 'abc' | { shasum() { return 1; }; codev_hash; }); case "$h" in [0-9]*) ok "shasum 坏 → cksum 兜底（${h}）";; *) bad "cksum 兜底失效" "[$h]";; esac

echo "34. 未跟踪的 FIFO 不会让签名计算挂死；沙盒超 7 天即使 owner pid 活着也删"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && echo a > a.txt && git add -A && git commit -qm i && mkfifo pipe.fifo \
  && "$CODEV_TO" 20 "$TEST_SH" -c '. "'"$LIB"'"; codev_master_path' >/dev/null 2>&1; echo "rc=$?" > "$T/codev-fifo.txt"
  "$CODEV_TO" 60 "$TEST_SH" -c 'CODEV_DIR="'"$CODEV_DIR"'"; . "'"$LIB"'"; codev_repo_master >/dev/null 2>&1 && find "$CODEV_MASTER" -type p | wc -l | tr -d " "' >> "$T/codev-fifo.txt" 2>/dev/null )
grep -q '^rc=0$' "$T/codev-fifo.txt" && ok "有 FIFO 时 codev_master_path 秒回 rc=0" || bad "FIFO 让签名挂死/失败" "$(cat "$T/codev-fifo.txt")"
[ "$(sed -n 2p "$T/codev-fifo.txt")" = 0 ] && ok "FIFO 不进母本" || bad "FIFO 进了母本" "$(cat "$T/codev-fifo.txt")"; rm_masters
rm -rf "$REPO" "$T/codev-fifo.txt"
GCD="$CODEV_DIR/gc3"; mkdir -p "$GCD/codev-sbox.ancient"; echo $$ > "$GCD/codev-sbox.ancient/.codev-owner"; touch -t 202001010000 "$GCD/codev-sbox.ancient"
( TMPDIR="$GCD"; codev_sbox_gc >/dev/null ); [ -d "$GCD/codev-sbox.ancient" ] && bad "7 天以上的沙盒因 pid 活着未删" || ok "超 7 天沙盒不看 pid 直接删"; rm -rf "$GCD"

echo "35. self（本 agent 的 fresh-subagent）走同一套翻牌与账本：codev_report self 记 ✔、模型取 CODEV_MODEL_self、probe 列出 self"
codev_prepare_call self >/dev/null || bad "prepare self 失败"; mk self "## A. 已查证的结论
P2 r1-self-01 …" ""; export CODEV_MODEL_self=claude-test-model
r=$(report self 0); case "$r" in *"✔ self 完成"*) ok "self 翻牌 ✔";; *) bad "self 翻牌不对" "$r";; esac
grep -q "	self	claude-test-model	ok	" "$CODEV_LEDGER" && ok "账本 agent=self 模型=CODEV_MODEL_self" || bad "self 未进账本" "$(tail -1 "$CODEV_LEDGER")"
unset CODEV_MODEL_self
codev_probe 2>/dev/null | grep -q '^OK   self' && ok "probe 列出 self" || bad "probe 未列 self"

echo "37. 复用母本时若发现可写（上个 builder 在 mv 后、chmod 前被杀）→ 补 a-w；长额度页翻牌行显示开头"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && echo v > f.txt && git add -A && git commit -qm i >/dev/null \
  && codev_repo_master >/dev/null 2>&1 && chmod -R u+w "$CODEV_MASTER" && codev_repo_master >/dev/null 2>&1; echo "w=$([ -w "$CODEV_MASTER/f.txt" ] && echo yes || echo no)" > "$T/codev-reuse.txt" )
grep -q '^w=no$' "$T/codev-reuse.txt" && ok "复用时补回 a-w" || bad "复用的母本仍可写" "$(cat "$T/codev-reuse.txt")"; rm -rf "$REPO" "$T/codev-reuse.txt"; rm_masters
mk x "$(printf "You've reached your usage limit for today, upgrade your plan. %s" "$(head -c 700 /dev/zero | tr '\0' 'q')")" ""
r=$(report x 0); case "$r" in *"⛔ x 额度"*"reached your usage limit"*) ok "长额度页翻牌带开头原句";; *) bad "长额度页翻牌没显示原因" "$r";; esac
mk x "$(printf 'When the quota limit of the upstream API is hit we degrade gracefully and the usage limit counter resets at midnight. %s' "$(head -c 700 /dev/zero | tr '\0' 'w')")" ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = ok ] && ok "散文里的 quota limit/usage limit 词不误杀" || bad "散文被判成 $r"

echo "36. 扫描钉住的母本与当前母本不一致（扫完工作区又被改）→ codev_repo_copy 拒发 rc=2（调用方据此不启动）；一致或无钉子 → 正常"
REPO=$(mktemp -d -t codevrepo.XXXXXX); SB=$(mktemp -d -t codev-sbox.XXXXXX)
( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && echo v > f.txt && git add -A && git commit -qm i >/dev/null \
  && codev_master_path && printf '%s' "$CODEV_MASTER" > "$CODEV_DIR/codev-scanned-master" && codev_repo_copy "$SB" >/dev/null 2>&1; echo "match rc=$?" > "$T/codev-pin.txt"
  chmod -R u+w "$SB" 2>/dev/null; rm -rf "$SB/repo"; echo changed >> f.txt && codev_repo_copy "$SB" >/dev/null 2>&1; echo "mismatch rc=$?" >> "$T/codev-pin.txt"
  rm -f "$CODEV_DIR/codev-scanned-master"; chmod -R u+w "$SB" 2>/dev/null; rm -rf "$SB/repo"; codev_repo_copy "$SB" >/dev/null 2>&1; echo "nopin rc=$?" >> "$T/codev-pin.txt" )
grep -q '^match rc=0$' "$T/codev-pin.txt" && ok "钉子一致 → 铺副本" || bad "一致时被拒" "$(cat "$T/codev-pin.txt")"
grep -q '^mismatch rc=2$' "$T/codev-pin.txt" && ok "扫后工作区变了 → 拒发 rc=2" || bad "不一致未拒" "$(cat "$T/codev-pin.txt")"
grep -q '^nopin rc=0$' "$T/codev-pin.txt" && ok "无钉子 → 不拦" || bad "无钉子被拒" "$(cat "$T/codev-pin.txt")"
chmod -R u+w "$SB" 2>/dev/null; rm -rf "$REPO" "$SB" "$T/codev-pin.txt"; rm_masters

echo "32b. 探针 mkdir 成功但 rmdir 失败（ACL 允许建不允许删）→ 仍判不安全、不铺母本"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && echo v > f.txt && git add -A && git commit -qm i >/dev/null \
  && chmod() { case "$*" in *a-w*) return 0;; *) command chmod "$@";; esac; } && rmdir() { return 1; } && codev_repo_master >/dev/null 2>&1; echo "rc=$?" > "$T/codev-pr.txt"
  echo "masters=$(find "$CODEV_DIR" -maxdepth 1 -type d -name 'codev-master-repo.*' ! -name '*.lock' | wc -l | tr -d ' ')" >> "$T/codev-pr.txt" )
grep -q '^rc=1$' "$T/codev-pr.txt" && ok "rmdir 失败仍 rc=1" || bad "rmdir 失败被判安全" "$(cat "$T/codev-pr.txt")"
grep -q '^masters=0$' "$T/codev-pr.txt" && ok "未留下母本" || bad "留下了母本" "$(cat "$T/codev-pr.txt")"
rm -rf "$REPO" "$T/codev-pr.txt"; rm_masters

echo "32. 母本 chmod -R a-w 未生效（用替身 chmod 模拟 ACL/只读挂载失败）→ 不铺母本、退回 text；签名哈希皆空 → 不铺母本"
REPO=$(mktemp -d -t codevrepo.XXXXXX); ( cd "$REPO" && git init -q && git config user.email t@t && git config user.name t && echo v > f.txt && git add -A && git commit -qm i >/dev/null \
  && chmod() { case "$*" in *a-w*) return 0;; *) command chmod "$@";; esac; } && codev_repo_master >/dev/null 2>&1; echo "rc=$?" > "$T/codev-chm.txt"
  echo "masters=$(find "$CODEV_DIR" -maxdepth 1 -type d -name 'codev-master-repo.*' ! -name '*.lock' | wc -l | tr -d ' ')" >> "$T/codev-chm.txt" )
grep -q '^rc=1$' "$T/codev-chm.txt" && ok "chmod 无效时 rc=1" || bad "chmod 无效仍成功" "$(cat "$T/codev-chm.txt")"
grep -q '^masters=0$' "$T/codev-chm.txt" && ok "未留下可写母本" || bad "留下了可写母本" "$(cat "$T/codev-chm.txt")"
( cd "$REPO" && shasum() { return 1; } && cksum() { return 1; } && codev_master_path 2>/dev/null; echo "rc=$?" > "$T/codev-hash.txt" )
grep -q '^rc=1$' "$T/codev-hash.txt" && ok "哈希皆空 → codev_master_path rc=1" || bad "哈希皆空仍 rc=0" "$(cat "$T/codev-hash.txt")"
rm -rf "$REPO" "$T/codev-chm.txt" "$T/codev-hash.txt"; rm_masters

echo "22. 计量盲区：CODEV_TOKENS_/CODEV_COST_ 覆盖 + JSON 输出解包（codebuddy/self 曾恒记 0）"
# 22a 编排器直接告知用量（子 agent 没有 CLI、拿不到 metrics 文件）
t=$(CODEV_TOKENS_self=204321 codev_tokens self)
case "$t" in "tokens 204321") ok "CODEV_TOKENS_<agent> 生效";; *) bad "env 用量未生效" "$t";; esac
c=$(CODEV_COST_self='1.29 CNY' codev_cost self)
case "$c" in "1.29 CNY") ok "CODEV_COST_<agent> 生效";; *) bad "env 成本未生效" "$c";; esac
# 22b 变异证明：脏值必须被丢弃，不能拼进账本、更不能被 eval
for v in '123; rm -rf /' 'abc' '1e9' '$(id)' ''; do
  t=$(CODEV_TOKENS_self="$v" codev_tokens self)
  [ -z "$t" ] || { bad "脏 token 值被采信: [$v] → [$t]"; break; }
done
[ -z "${t:-}" ] && ok "非数字/注入型 token 值一律丢弃"
# 22c JSON 解包：正常路径给出正文 + 用量 + 成本
printf '%s' '[{"type":"result","result":"正文 OK","usage":{"input_tokens":7,"output_tokens":3},"total_cost_usd":0.5}]' > "$CODEV_DIR/codev-out-uw.txt"
rm -f "$CODEV_DIR/codev-metrics-uw.json"; codev_unwrap_result uw
[ "$(cat "$CODEV_DIR/codev-out-uw.txt")" = "正文 OK" ] && ok "解包还原正文" || bad "正文未还原" "$(cat "$CODEV_DIR/codev-out-uw.txt")"
t=$(codev_tokens uw); case "$t" in "tokens 10") ok "解包后 tokens 可读";; *) bad "解包后 tokens 错" "$t";; esac
c=$(codev_cost uw); case "$c" in "0.500 USD") ok "解包后 cost 可读";; *) bad "解包后 cost 错" "$c";; esac
# 22d fail-safe 变异：六种坏输入都必须【原样不动】，否则会毁掉要逐字呈现的正文
uwbad=0
for fx in '# 评审结论 无 P1' \
          '[{"type":"message","text":"hi"}]' \
          '[{"type":"result","result":"   "}]' \
          '[{"type":"result","usage":{"input_tokens":5}}]' \
          '[{"type":"result","result":"x"' \
          '{"type":"message","text":"x"}'; do
  printf '%s' "$fx" > "$CODEV_DIR/codev-out-uw.txt"; rm -f "$CODEV_DIR/codev-metrics-uw.json"
  codev_unwrap_result uw
  [ "$(cat "$CODEV_DIR/codev-out-uw.txt")" = "$fx" ] || { bad "坏输入被改写: $fx"; uwbad=1; break; }
  [ -f "$CODEV_DIR/codev-metrics-uw.json" ] && { bad "坏输入仍写了 metrics: $fx"; uwbad=1; break; }
done
[ "$uwbad" = 0 ] && ok "六种坏输入均原样不动、不写 metrics"
# 22e 解包必须排在 classify 之前：JSON 包着正文时 classify 会看错
printf '%s' '[{"type":"result","result":"# 结论\nPASS 无 P1","usage":{"input_tokens":9,"output_tokens":1}}]' > "$CODEV_DIR/codev-out-uw2.txt"
: > "$CODEV_DIR/codev-err-uw2.txt"
r=$(codev_report uw2 0 "$CODEV_DIR/codev-err-uw2.txt" 2>&1)
case "$r" in *"✔"*"tokens 10"*) ok "codev_report 内解包→分类→计量链路通";; *) bad "report 链路未拿到用量" "$r";; esac

echo "23. 意见与判断记录：codev_opinion_add 逐条留痕，codev_opinions 按问题回放并判定判断组是否一致"
export CODEV_OPINIONS="$CODEV_DIR/opinions.tsv"
unset CODEV_TASK_ID  # 不继承调用者的任务身份
codev_opinion_add ntms spec-a 2 codex gpt-5.6-sol 评审 r2-codex-01 提出 P1 "绑定 CHANGELOG" "SKILL.md:537"
codev_opinion_add ntms spec-a 2 claude opus-5 判断 r2-codex-01 采纳 P1 "绑定 CHANGELOG" "已复现空变量被丢弃"
codev_opinion_add ntms spec-a 2 codex gpt-5.6-sol 判断 r2-codex-01 采纳 P1 "绑定 CHANGELOG" -
codev_opinion_add ntms spec-a 2 gemini g3 评审 r2-gem-01 提出 P2 "含	制表符	的修法" -
codev_opinion_add ntms spec-a 2 claude opus-5 判断 r2-gem-01 采纳 P2 "方案甲" -
codev_opinion_add ntms spec-a 2 codex gpt-5.6-sol 判断 r2-gem-01 采纳 P2 "方案乙" -
codev_opinion_add ntms spec-a 2 claude opus-5 判断 r2-drop-01 驳回 - "无需修改" "证据不成立"
codev_opinion_add ntms spec-a 2 codex gpt-5.6-sol 判断 r2-drop-01 驳回 - "无需修改" -
codev_opinion_add ntms spec-a 2 codex gpt-5.6-sol 判断 r2-miss-01 未返回 P1 - "超时"
n=$(wc -l < "$CODEV_OPINIONS" | tr -d ' '); [ "$n" = 9 ] && ok "9 行" || bad "行数 $n" "$(cat "$CODEV_OPINIONS")"
awk -F'\t' 'NF!=13 || $13==""{bad=1} END{exit bad}' "$CODEV_OPINIONS" && ok "每行 13 列（含 task，制表符已转义）" || bad "列数不齐" "$(awk -F'\t' '{print NF}' "$CODEV_OPINIONS")"
r=$(codev_opinions)
# 一致/分歧的四种结论必须分得开——只执行一致意见（spec §3.4）全靠这一判断，判错就会执行没达成一致的修法
case "$r" in *"r2-codex-01"*"一致采纳同一修法"*) ok "同修法同采纳 → 可进执行清单";; *) bad "一致采纳未判出" "$r";; esac
case "$r" in *"修法不同"*disputed*) ok "均采纳但修法不同 → disputed";; *) bad "修法分歧未判出" "$r";; esac
case "$r" in *"r2-drop-01"*"一致驳回"*) ok "一致驳回 → 关闭";; *) bad "一致驳回未判出" "$r";; esac
# 缺席不等于同意：codev_ledger 那边"超时被当成功"的老账已经付过学费，判断票这里更不能重演
case "$r" in *"未返回"*"未达成一致"*) ok "未返回不算同意";; *) bad "未返回被当成一致" "$r";; esac
case "$r" in *"⚠️ 涉及 P1"*) ok "P1 分歧带阻塞提醒";; *) bad "P1 分歧无提醒" "$r";; esac
# 组内顺序：时间戳只到分钟，同轮记录全并列，靠 sort 会把裁决排到提出前面，回放读起来是倒的
case "$r" in *"评审 codex"*"判断 claude"*) ok "组内按 评审→判断 排";; *) bad "组内顺序倒了" "$r";; esac
r=$(codev_opinions r2-codex-01)
case "$r" in *r2-gem-01*) bad "按问题过滤失效" "$r";; *r2-codex-01*) ok "按问题过滤";; *) bad "过滤后没内容" "$r";; esac
case "$(codev_opinions nosuch)" in *"没有匹配的记录"*) ok "无匹配有明确提示";; *) bad "无匹配未提示";; esac
case "$(CODEV_OPINIONS="$CODEV_DIR/none.tsv" codev_opinions)" in *"意见记录为空"*) ok "空记录不报错";; *) bad "空记录处理错";; esac
OCK="$CODEV_DIR/ochk.tsv"
codev_opinion_add a b 1 c d 巡视 i 提出 P1 f n 2>/dev/null && bad "非法 role 未被拒" || ok "opinion_add 拒收非法 role"
codev_opinion_add a b 1 c d 判断 i adopted P1 f n 2>/dev/null && bad "英文 stance 未被拒" || ok "opinion_add 拒收英文 stance"
codev_opinion_add a b 1 c d 判断 i 采纳 P0 f n 2>/dev/null && bad "非法 severity 未被拒" || ok "opinion_add 拒收非法 severity"
codev_opinion_add a b 1 c d 判断 i 采纳 P1 未加引号的 修法 n 2>/dev/null && bad "多余实参未被拒" || ok "opinion_add 拒收未加引号的修法"
( CODEV_OPINIONS="$OCK"; codev_opinion_add a b 1 c d 判断 i 采纳 P1 "合法" - ) 2>/dev/null \
  && [ "$(wc -l < "$OCK" | tr -d ' ')" = 1 ] && ok "合法枚举照常写入" || bad "合法枚举被误拒"
rm -f "$OCK"

echo "24. 回放回归：追加改判、范围隔离、P1 级别分歧与缺失修法"
# 固定同一分钟，并让最后改判的时间更早，确保计票既不按字典序也不按时间排序。
export CODEV_OPINIONS="$CODEV_DIR/opinion-regression.tsv"
printf '%s\n' \
  '2026-09-11T12:01|repo-a|spec-a|1|claude|old|判断|changed|未返回|P1|-|首次缺席|task-a' \
  '2026-09-11T12:01|repo-a|spec-a|1|codex|m|判断|changed|采纳|P2|修法甲|-|task-a' \
  '2026-09-11T12:00|repo-a|spec-a|1|claude|new|判断|changed|采纳|P2|修法甲|补证后改判|task-a' \
  '2026-09-11T12:00|repo-a|spec-a|1|claude|new|评审|changed|提出|P1|修法乙|不同角色不覆盖判断|task-a' \
  | tr '|' '\t' > "$CODEV_OPINIONS"
r=$(codev_opinions changed)
case "$r" in *"可进执行清单"*) ok "最后追加立场覆盖旧票，模型变化不增加判断主体";; *) bad "改判仍未一致" "$r";; esac
case "$r" in *"首次缺席"*"补证后改判"*) ok "同角色完整历史保留追加顺序";; *) bad "历史丢失或排序错误" "$r";; esac
case "$r" in *"⚠️ 涉及 P1"*) bad "旧判断或其它角色的 P1 污染当前判断" "$r";; *) ok "P1 级别只取有效判断";; esac
CODEV_TASK_ID=task-a codev_opinion_add repo-a spec-a 1 claude m 判断 changed 驳回 P2 无需修改 再次改判
r=$(codev_opinions changed)
case "$r" in *"可进执行清单"*) bad "最后改为驳回仍可执行" "$r";; *"未达成一致"*) ok "采纳改为驳回后恢复分歧";; *) bad "改判丢失" "$r";; esac

# 交错写入相同编号，逐一改变仓库、对象、轮次、任务；每组应独立形成结论。
CODEV_TASK_ID=task-a codev_opinion_add repo-a spec-a 1 claude m 判断 shared 采纳 P2 修法甲 base
CODEV_TASK_ID=task-a codev_opinion_add repo-b spec-a 1 claude m 判断 shared 驳回 P2 无需修改 repo
CODEV_TASK_ID=task-a codev_opinion_add repo-a spec-b 1 claude m 判断 shared 驳回 P2 无需修改 doc
CODEV_TASK_ID=task-a codev_opinion_add repo-a spec-a 2 claude m 判断 shared 驳回 P2 无需修改 round
CODEV_TASK_ID=task-b codev_opinion_add repo-a spec-a 1 claude m 判断 shared 驳回 P2 无需修改 task
CODEV_TASK_ID=task-a codev_opinion_add repo-a spec-a 1 codex m 判断 shared 采纳 P2 修法甲 base-again
r=$(codev_opinions shared)
n=$(printf '%s\n' "$r" | awk '/^shared  /{n++} END{print n+0}')
[ "$n" = 5 ] && ok "同名编号按仓库/对象/轮次/任务分为五组" || bad "范围混组: $n" "$r"
n=$(printf '%s\n' "$r" | awk '/一致驳回/{n++} END{print n+0}')
case "$r" in *"未达成一致"*) bad "无关任务污染一致判断" "$r";; *"可进执行清单"*) [ "$n" = 4 ] && ok "交错记录分别采纳一组、驳回四组" || bad "分组结论错误" "$r";; *) bad "采纳组丢失" "$r";; esac
r=$(codev_opinions shared repo-a spec-a 1 task-a)
case "$r" in *"一致驳回"*) bad "范围过滤漏入其它组" "$r";; *"可进执行清单"*) ok "五维筛选仅回放指定任务问题";; *) bad "范围筛选错误" "$r";; esac
case "$(codev_opinions '' repo-b)" in *"repo=repo-a"*) bad "空 issue 的仓库过滤失效";; *"repo=repo-b"*) ok "空参数支持仅按仓库筛选";; *) bad "仓库筛选丢记录";; esac

# 旧 12 列记录保留可读，并与新 task 隔离；缺失身份不能伪装成已知任务。
printf '%s\n' '2026-09-11T12:00|repo-a|spec-a|1|claude|m|判断|shared|驳回|P2|无需修改|legacy' | tr '|' '\t' >> "$CODEV_OPINIONS"
r=$(codev_opinions shared repo-a spec-a 1)
case "$r" in *"旧记录缺少 task ID"*) ok "旧 12 列记录可读并提示身份限制";; *) bad "旧记录消失或无提示" "$r";; esac
awk -F'\t' 'NF==12' "$CODEV_OPINIONS" > "$CODEV_DIR/legacy-only.tsv"
r=$(CODEV_OPINIONS="$CODEV_DIR/legacy-only.tsv" codev_opinions shared)
case "$r" in *"→ 判断组一致驳回：关闭该项"*) bad "旧记录身份不明仍声明关闭" "$r";; *"旧记录仅供回顾"*) ok "旧记录未确认任务归属不声明执行或关闭";; *) bad "旧记录缺少保守结论" "$r";; esac
case "$(codev_opinions shared repo-a spec-a 1 task-a)" in *legacy*) bad "旧记录污染已知任务";; *"可进执行清单"*) ok "旧记录不混入已知任务";; *) bad "已知任务丢失";; esac

codev_opinion_add repo-a spec-a 1 claude m 判断 level 采纳 P1 修法甲 -
codev_opinion_add repo-a spec-a 1 codex m 判断 level 采纳 P2 修法甲 -
r=$(codev_opinions level)
case "$r" in *"可进执行清单"*) bad "P1/P2 同修法被放行" "$r";; *"严重级别分歧"*"⚠️ 涉及 P1"*) ok "同修法的 P1/P2 分歧仍阻塞";; *) bad "级别分歧无阻塞提示" "$r";; esac
codev_opinion_add repo-a spec-a 1 codex m 判断 level 采纳 P1 修法甲 澄清
r=$(codev_opinions level)
case "$r" in *"严重级别分歧"*) bad "旧级别分歧未解除" "$r";; *"可进执行清单"*) ok "级别澄清后使用最新判断";; *) bad "级别澄清未生效" "$r";; esac
codev_opinion_add repo-a spec-a 1 codex m 判断 level 采纳 - 修法甲 级别待定
r=$(codev_opinions level)
case "$r" in *"可进执行清单"*) bad "未知级别绕过 P1 分歧" "$r";; *"⚠️ 涉及 P1"*) ok "P1 与未知级别也保留阻塞";; *) bad "未知级别无阻塞提示" "$r";; esac

for fix in '-' '' '   ' '同意' '待补充' 'TBD'; do
  codev_opinion_add repo-a spec-a 1 claude m 判断 missing 采纳 P1 "$fix" -
  r=$(codev_opinions missing)
  case "$r" in *"可进执行清单"*) bad "单主体占位修法被放行: [$fix]" "$r";; *"缺少具体修法"*) ok "单主体修法待补充: [$fix]";; *) bad "缺失修法未提示: [$fix]" "$r";; esac
done
codev_opinion_add repo-a spec-a 1 claude m 判断 missing 采纳 P1 - -
codev_opinion_add repo-a spec-a 1 codex m 判断 missing 采纳 P1 - -
r=$(codev_opinions missing)
case "$r" in *"可进执行清单"*) bad "双主体占位修法被放行" "$r";; *"缺少具体修法"*) ok "双主体同占位符仍待补充";; *) bad "双主体缺修法未提示" "$r";; esac
codev_opinion_add repo-a spec-a 1 claude m 判断 missing 采纳 P1 修法甲 -
codev_opinion_add repo-a spec-a 1 codex m 判断 missing 采纳 P1 修法甲 -
case "$(codev_opinions missing)" in *"可进执行清单"*) ok "双方补齐同修法后可执行";; *) bad "补齐修法仍不可执行";; esac
codev_opinion_add repo-a spec-a 1 third m 判断 missing 采纳 P1 修法甲 -
r=$(codev_opinions missing)
case "$r" in *"可进执行清单"*) bad "三位判断者被放行" "$r";; *"判断主体超过两个"*) ok "计票仍遵守两位判断主体上限";; *) bad "未提示判断人数冲突" "$r";; esac

echo "38. 全库自审：内容签名、提交边界、归档失败与重复调用"
REPO=$(mktemp -d -t codevreview.XXXXXX)
(
  cd "$REPO" && git init -q && git config user.email t@t && git config user.name t &&
  printf init > tracked && git add tracked && git commit -qm init &&
  printf ab > a && printf c > b && codev_master_path && printf '%s\n' "$CODEV_MASTER" &&
  printf a > a && printf bc > b && codev_master_path && printf '%s\n' "$CODEV_MASTER"
) > "$CODEV_DIR/review-boundary.txt"
n=$(sort -u "$CODEV_DIR/review-boundary.txt" | wc -l | tr -d ' ')
[ "$n" = 2 ] && ok "未跟踪文件内容边界变化使签名改变" || bad "两个文件内容拼接碰撞" "$(cat "$CODEV_DIR/review-boundary.txt")"
(
  cd "$REPO" && printf 'tracked diff=audit\n' > .gitattributes && git add .gitattributes && git commit -qm attributes &&
  git config diff.audit.textconv true && printf changed > tracked && codev_master_path && printf '%s\n' "$CODEV_MASTER" &&
  printf again > tracked && codev_master_path && printf '%s\n' "$CODEV_MASTER"
) > "$CODEV_DIR/review-textconv.txt"
n=$(sort -u "$CODEV_DIR/review-textconv.txt" | wc -l | tr -d ' ')
[ "$n" = 2 ] && ok "textconv 不会隐藏真实文件内容变化" || bad "签名受 textconv 归一化影响"
(
  cd "$REPO" &&
  printf one > a.md && printf two > b.md && git add a.md b.md && git commit -qm files &&
  printf changed > a.md && printf changed > b.md
  before=$(git rev-parse HEAD)
  codev_commit_round '*.md' 1 codex 0 0 test > "$CODEV_DIR/review-glob.txt" 2>&1
  [ $? -ne 0 ] && [ "$(git rev-parse HEAD)" = "$before" ] && [ -z "$(git diff --cached --name-only)" ]
) && ok "通配 pathspec 不卷入多个未指定文件" || bad "通配符扩大提交范围"
(
  cd "$REPO" && printf literal > '*.md' && codev_commit_round '*.md' 1 codex 0 0 literal >/dev/null 2>&1 &&
  [ "$(git show --pretty= --name-only HEAD)" = '*.md' ] && [ -n "$(git diff -- a.md b.md)" ]
) && ok "含通配符的真实文件名可单独提交" || bad "字面通配文件提交不正确"
(
  cd "$REPO"
  cp() { return 1; }
  codev_archive failed-copy 1 > "$CODEV_DIR/review-archive.txt" 2>&1
  [ $? -ne 0 ] && ! grep -q '已归档到' "$CODEV_DIR/review-archive.txt"
) && ok "归档复制失败返回非零且不宣称成功" || bad "归档复制失败被隐藏"
(
  cd "$REPO"
  codev_archive .. 1 >/dev/null 2>&1; r1=$?
  codev_archive scope '1/../../escape' >/dev/null 2>&1; r2=$?
  [ "$r1" -ne 0 ] && [ "$r2" -ne 0 ]
) && ok "归档拒绝越界 slug 或轮次" || bad "归档参数可逃出目标目录"
rm -rf "$REPO"
REPO=$(mktemp -d -t codevreview.XXXXXX)
(
  cd "$REPO" && git init -q && printf one > initial && git add initial &&
  codev_master_path && printf '%s\n' "$CODEV_MASTER" &&
  printf two > initial && codev_master_path && printf '%s\n' "$CODEV_MASTER"
) > "$CODEV_DIR/review-unborn.txt"
n=$(sort -u "$CODEV_DIR/review-unborn.txt" | wc -l | tr -d ' ')
[ "$n" = 2 ] && ok "尚无 HEAD 的已暂存文件修改也改变签名" || bad "初始仓库内容变化未被哈希"
if (
  cd "$REPO"
  codev_hash() { printf abc; return 1; }
  codev_master_path >/dev/null 2>&1
); then bad "签名管道失败仍复用母本"; else ok "签名管道失败不伪造可用快照"; fi
rm -rf "$REPO"

CODEV_TIMEOUT=600  # 前面的非法参数测试故意留下 abc；实际调用必须恢复有效值
for launch in codev_bg_native codev_bg_sandboxed; do
  (
    export CODEV_SANDBOX_MODE=text
    unset CODEV_TOKENS_review CODEV_COST_review
    printf '{"prompt_tokens":900,"completion_tokens":10,"cost":2,"currency":"USD"}' > "$CODEV_DIR/codev-metrics-review.json"
    umask 022
    "$launch" review printf 'PASS' > "$CODEV_DIR/review-launch.txt" 2>&1
    [ "$(cat "$CODEV_DIR/codev-out-review.txt")" = PASS ] && [ ! -e "$CODEV_DIR/codev-metrics-review.json" ] &&
    ! grep -q 'tokens 910' "$CODEV_DIR/review-launch.txt" &&
    [ "$(tail -1 "$CODEV_LEDGER" | cut -f10,11)" = "$(printf '%s\t%s' - -)" ]
  ) && ok "$launch 不复用上一轮 metrics" || bad "$launch 沿用陈旧计量"
  [ -z "$(find "$CODEV_DIR" -maxdepth 1 \( -name codev-out-review.txt -o -name codev-err-review.txt \) \( -perm -004 -o -perm -040 \))" ] &&
    ok "$launch 输出不继承 0644 权限" || bad "$launch 输出其它用户可读"
done
(
  printf old > "$CODEV_DIR/codev-metrics-review.json"
  CODEV_TO=''
  codev_bg_native review printf PASS >/dev/null
  [ ! -e "$CODEV_DIR/codev-metrics-review.json" ]
) && ok "提前跳过调用也清理旧计量" || bad "跳过调用仍留旧计量"

echo "39. 结构化错误输出不能被 PASS 字样变成成功"
for subtype in error_max_turns error_during_execution; do
  printf '[{"type":"result","is_error":true,"subtype":"%s","result":"# Partial\\nPASS","usage":{"input_tokens":1,"output_tokens":2}}]' "$subtype" > "$CODEV_DIR/codev-out-jsonerr.txt"
  : > "$CODEV_DIR/codev-err-jsonerr.txt"
  r=$(codev_report jsonerr 0 "$CODEV_DIR/codev-err-jsonerr.txt")
  case "$r" in *'✔'*) bad "结构化错误被当成功: $subtype" "$r";; *'终稿未产出'*|*'非零退出/报错'*) ok "结构化错误覆盖文本判断: $subtype";; *) bad "错误未分类: $subtype" "$r";; esac
done
printf '%s' '[{"type":"result","is_error":true,"subtype":"error_max_turns","result":""}]' > "$CODEV_DIR/codev-out-jsonerr.txt"
r=$(codev_report jsonerr 0 "$CODEV_DIR/codev-err-jsonerr.txt")
case "$r" in *'✔'*) bad "空结果的结构化错误被当成功" "$r";; *'终稿未产出'*) ok "空结构化错误也识别 turn 耗尽";; *) bad "空错误未分类" "$r";; esac
printf '%s' '[{"type":"result","result":"PASS","usage":"invalid"}]' > "$CODEV_DIR/codev-out-jsonbad.txt"
before=$(cat "$CODEV_DIR/codev-out-jsonbad.txt")
codev_unwrap_result jsonbad
[ "$(cat "$CODEV_DIR/codev-out-jsonbad.txt")" = "$before" ] && ok "坏 usage 不会先覆盖原始正文" || bad "解包失败仍破坏原始输出"
(
  umask 022
  codev_bg_native jsonmode printf '%s' '[{"type":"result","result":"PASS"}]' >/dev/null 2>&1
  [ "$(cat "$CODEV_DIR/codev-out-jsonmode.txt")" = PASS ] &&
  [ -z "$(find "$CODEV_DIR/codev-out-jsonmode.txt" \( -perm -004 -o -perm -040 \))" ]
) && ok "JSON 解包后仍保持输出仅本人可读" || bad "JSON 解包扩大输出权限"
mkdir "$CODEV_DIR/codev-metrics-jsonio.json"
printf '%s' '[{"type":"result","is_error":true,"subtype":"error_max_turns","result":"PASS","usage":{"input_tokens":1}}]' > "$CODEV_DIR/codev-out-jsonio.txt"
: > "$CODEV_DIR/codev-err-jsonio.txt"
r=$(codev_report jsonio 0 "$CODEV_DIR/codev-err-jsonio.txt")
case "$r" in *'✔'*) bad "metrics 写入失败掩盖结构化错误" "$r";; *'终稿未产出'*) ok "metrics 写入失败仍保留结构化错误";; *) bad "metrics 失败后丢失错误状态" "$r";; esac
printf '%s' '[{"type":"result","is_error":true,"result":"PASS","usage":"invalid"}]' > "$CODEV_DIR/codev-out-jsonio.txt"
r=$(codev_report jsonio 0 "$CODEV_DIR/codev-err-jsonio.txt")
case "$r" in *'✔'*) bad "坏 usage 掩盖明确的 is_error" "$r";; *'非零退出/报错'*) ok "坏 usage 不会把明确错误变为成功";; *) bad "坏 usage 后错误状态丢失" "$r";; esac
mkdir "$CODEV_DIR/codev-out-jsonio.txt.unwrap"
printf '%s' '[{"type":"result","is_error":true,"result":"PASS"}]' > "$CODEV_DIR/codev-out-jsonio.txt"
r=$(codev_report jsonio 0 "$CODEV_DIR/codev-err-jsonio.txt")
case "$r" in *'✔'*) bad "正文替换失败掩盖 is_error" "$r";; *'非零退出/报错'*) ok "正文替换失败仍保留结构化错误";; *) bad "替换失败后错误状态丢失" "$r";; esac

echo "40. 第二轮全库自审：结构化状态重放、精确计量与并发持久化"
printf '%s' '[{"type":"result","is_error":true,"result":"PASS"}]' > "$CODEV_DIR/codev-out-repeat.txt"
: > "$CODEV_DIR/codev-err-repeat.txt"
r=$(codev_report repeat 0 "$CODEV_DIR/codev-err-repeat.txt")
r=$(codev_report repeat 0 "$CODEV_DIR/codev-err-repeat.txt")
case "$r" in *'✔'*) bad "二次 report 把失败变为成功" "$r";; *'非零退出/报错'*) ok "二次 report 保留结构化失败";; *) bad "二次 report 丢失状态" "$r";; esac
for fx in '  [{"type":"result","is_error":true,"result":"PASS"}]' '{"type":"result","is_error":true,"result":"PASS"}'; do
  printf '\n%s' "$fx" > "$CODEV_DIR/codev-out-repeat.txt"
  r=$(codev_report repeat 0 "$CODEV_DIR/codev-err-repeat.txt")
  case "$r" in *'✔'*) bad "合法 JSON 形状绕过错误状态" "$r";; *'非零退出/报错'*) ok "识别空白前缀/对象形式的错误 JSON";; *) bad "JSON 状态未识别" "$r";; esac
done
printf '%s' '{"type":"result","result":"PASS","usage":{"input_tokens":2,"output_tokens":3}}' > "$CODEV_DIR/codev-out-repeat.txt"
r=$(codev_report repeat 0 "$CODEV_DIR/codev-err-repeat.txt")
case "$r" in *'✔'*'tokens 5'*) ok "对象形式的成功结果也可解包和计量";; *) bad "成功对象解包失败" "$r";; esac
printf 'PASS changed' > "$CODEV_DIR/codev-out-repeat.txt"
r=$(codev_report repeat 0 "$CODEV_DIR/codev-err-repeat.txt")
case "$r" in *'✔'*) ok "旧状态不污染内容不同的新输出";; *) bad "旧状态污染新输出" "$r";; esac
printf '%s' '[{"type":"result","is_error":true,"result":"PASS"}]' > "$CODEV_DIR/codev-out-repeat.txt"
codev_report repeat 0 "$CODEV_DIR/codev-err-repeat.txt" >/dev/null
r=$(codev_bg_native repeat printf PASS)
case "$r" in *'✔'*) ok "新调用即使正文相同也不沿用旧状态";; *) bad "新调用误用旧状态" "$r";; esac

printf '%s' '{"cost":1e-5,"currency":"USD","prompt_tokens":9223372036854775807,"completion_tokens":2}' > "$CODEV_DIR/codev-metrics-exact.json"
[ "$(codev_tokens exact)" = 'tokens 9223372036854775809' ] && ok "大 token 数不经 shell 溢出" || bad "token 溢出或丢失"
[ "$(codev_cost exact)" = '0.000 USD' ] && ok "科学计数法按真实金额舍入" || bad "科学计数法被截成整数"
printf '%s' '{"provider":{"prompt_tokens":100,"completion_tokens":20,"cost":50},"prompt_tokens":2,"completion_tokens":3,"cost":0.5,"currency":"USD"}' > "$CODEV_DIR/codev-metrics-exact.json"
[ "$(codev_tokens exact)" = 'tokens 5' ] && [ "$(codev_cost exact)" = '0.500 USD' ] && ok "只读取顶层 metrics" || bad "嵌套 provider 冒充总计"
for fx in '{"prompt_tokens":2}' '{"prompt_tokens":2,"completion_tokens":null}' '{"prompt_tokens":2.5,"completion_tokens":3}' '{"prompt_tokens":2,"completion_tokens":3'; do
  printf '%s' "$fx" > "$CODEV_DIR/codev-metrics-exact.json"
  [ -z "$(codev_tokens exact)" ] && ok "缺失/无效 token 不伪报完整总计" || bad "缺失或损坏用量仍计数: $fx"
done
[ -z "$(CODEV_COST_exact=free codev_cost exact)" ] && ok "无效成本覆盖值不被采信" || bad "任意文字被当成本"

(
  export CODEV_FINDINGS="$CODEV_DIR/concurrent-findings.tsv" CODEV_OPINIONS="$CODEV_DIR/concurrent-opinions.tsv"
  for i in $(seq 1 20); do
    codev_finding_add repo doc 1 agent model "i$i" P1 A 采纳 成立 共同 "desc$i" &
    codev_opinion_add repo doc 1 agent model 判断 "i$i" 采纳 P1 fix "note$i" &
  done
  wait
  awk -F'\t' 'NF!=13 || $7 !~ /^i[0-9]+$/ || $13 != "desc" substr($7,2){bad=1} END{exit bad || NR!=20}' "$CODEV_FINDINGS" &&
  awk -F'\t' 'NF!=13 || $8 !~ /^i[0-9]+$/ || $12 != "note" substr($8,2){bad=1} END{exit bad || NR!=20}' "$CODEV_OPINIONS"
) && ok "并发发现/意见写入行完整且字段关联正确" || bad "并发追加破坏 TSV"
(
  export CODEV_OPINIONS="$CODEV_DIR/long-opinions.tsv"
  long_note=$(head -c 70000 /dev/zero | tr '\0' x)
  for i in $(seq 1 8); do codev_opinion_add repo doc 1 agent model 判断 "i$i" 采纳 P1 fix "$i:$long_note" & done
  wait
  awk -F'\t' 'NF!=13 || length($12)!=70002 || substr($12,1,1)!=substr($8,2){bad=1} END{exit bad || NR!=8}' "$CODEV_OPINIONS"
) && ok "长记录并发也不分段交错" || bad "长记录被并发切碎"
(
  export CODEV_OPINIONS="$CODEV_DIR/broken-opinions.tsv"
  codev_opinion_add repo doc 1 claude model 判断 broken 采纳 P1 fix -
  printf 'partial\tcorrupt\n' >> "$CODEV_OPINIONS"
  codev_opinions broken > "$CODEV_DIR/broken-replay.txt"
  [ $? -ne 0 ] && ! grep -q '可进执行清单' "$CODEV_DIR/broken-replay.txt"
) && ok "损坏行不会被忽略后误判可执行" || bad "坏行被忽略并错误放行"
REPO=$(mktemp -d -t codevreview.XXXXXX)
(
  cd "$REPO" && git init -q &&
  printf original > "$CODEV_DIR/codev-out-immutable.txt" && codev_archive immutable 1 >/dev/null &&
  codev_archive immutable 1 >/dev/null &&
  printf changed > "$CODEV_DIR/codev-out-immutable.txt"
  codev_archive immutable 1 > "$CODEV_DIR/archive-conflict.txt" 2>&1
  [ $? -ne 0 ] && [ "$(cat .superpowers/codev/immutable/r1/codev-out-immutable.txt)" = original ]
) && ok "同内容可重复归档，不同内容不能覆盖已归档轮次" || bad "历史归档被新内容覆盖"
rm -rf "$REPO"

echo "41. 第三轮全库自审：失败恢复、共享读锁与当前会话保护"
mk recover '{"type":"result","result":"PASS","usage":{"input_tokens":2,"output_tokens":3},"total_cost_usd":0.25}' ''
before=$(cat "$CODEV_DIR/codev-out-recover.txt")
mkdir "$CODEV_DIR/codev-metrics-recover.json"
r=$(report recover 0)
[ "$(cat "$CODEV_DIR/codev-out-recover.txt")" = "$before" ] && ok "计量保存失败保留原始结果供重试" || bad "计量失败已不可恢复地解包正文"
case "$r" in *'✔'*) bad "结果保存失败仍宣称完成" "$r";; *'未能完成解析或保存'*) ok "结果保存失败明确要求重试";; *) bad "保存失败没有明确提示" "$r";; esac
rmdir "$CODEV_DIR/codev-metrics-recover.json"
r=$(report recover 0)
case "$r" in *'✔'*'tokens 5'*'0.250 USD'*) ok "修复存储故障后重试恢复完整计量";; *) bad "重试丢失原始用量" "$r";; esac
[ -f "$CODEV_DIR/codev-metrics-recover.json" ] && [ -z "$(find "$CODEV_DIR/codev-metrics-recover.json" \( -perm -004 -o -perm -040 \))" ] && ok "归一化 metrics 仅本人可读" || bad "归一化 metrics 缺失或扩大权限"
mk parserless '{"type":"result","is_error":true,"result":"PASS"}' ''
r=$(
  command() { if [ "${1:-}" = -v ] && [ "${2:-}" = python3 ]; then return 1; fi; builtin command "$@"; }
  report parserless 0
)
case "$r" in *'✔'*) bad "没有解析器时结构化错误被判成功" "$r";; *'未能完成解析或保存'*) ok "缺少解析器时不猜测结构化结果成功";; *) bad "缺少解析器无明确提示" "$r";; esac
r=$(python3() { return 127; }; report parserless 0)
case "$r" in *'✔'*) bad "损坏解析器时结构化错误被判成功" "$r";; *'未能完成解析或保存'*) ok "解析器异常退出也保守报告失败";; *) bad "解析器异常未识别" "$r";; esac
mk bracket '[P1] 参数校验遗漏' ''
r=$(report bracket 0)
case "$r" in *'✔'*) ok "普通方括号开头的评审正文仍可呈现";; *) bad "把普通正文当成损坏结构化结果" "$r";; esac

(
  gc_root="$CODEV_DIR/gc-paths"
  mkdir -p "$gc_root/real/codev.current" "$gc_root/real/codev.stale" "$gc_root/real/codev.parent/nested"
  ln -s "$gc_root/real" "$gc_root/alias"
  printf active > "$gc_root/real/codev.current/data"
  find "$gc_root/real" -exec touch -t 202001010000 {} +
  CODEV_DIR="$gc_root/alias/codev.current" TMPDIR="$gc_root/real" codev_sbox_gc >/dev/null
  [ -f "$gc_root/real/codev.current/data" ] && [ ! -e "$gc_root/real/codev.stale" ]
) && ok "GC 识别当前会话的符号链接路径且仍清理过期会话" || bad "GC 误删符号链接表示的当前会话"
(
  gc_root="$CODEV_DIR/gc-trailing"
  mkdir -p "$gc_root/codev.current"
  find "$gc_root" -exec touch -t 202001010000 {} +
  CODEV_DIR="$gc_root/codev.current/" TMPDIR="$gc_root" codev_sbox_gc >/dev/null
  [ -d "$gc_root/codev.current" ]
) && ok "GC 忽略当前会话路径的尾斜杠差异" || bad "GC 误删尾斜杠路径的当前会话"
(
  gc_root="$CODEV_DIR/gc-ancestor"
  mkdir -p "$gc_root/codev.parent/nested"
  find "$gc_root" -exec touch -t 202001010000 {} +
  CODEV_DIR="$gc_root/codev.parent/nested" TMPDIR="$gc_root" codev_sbox_gc >/dev/null
  [ -d "$gc_root/codev.parent/nested" ]
) && ok "GC 不删除包含当前会话的过期父目录" || bad "GC 经父目录误删当前会话"

# 写者暂停在最后一列之前，此时磁盘上的半行恰好像旧 12 列记录。
# 无共享读锁的回放会把新立场放进旧任务组，仍允许执行原任务中的旧一致意见。
cat > "$CODEV_DIR/paused-append.py" <<'CODEV_PAUSED_PY'
import fcntl, os, sys, time
dest, payload, signal = sys.argv[1:]
with open(payload, "rb") as f:
    row = f.read()
split = row.rfind(b"\t")
with open(dest, "ab", buffering=0) as f:
    fcntl.flock(f, fcntl.LOCK_EX)
    f.write(row[:split])
    with open(signal, "w"):
        pass
    # 尽早结束旧库的错误读取；新库等待共享锁，1 秒后释放即可读到完整行。
    deadline = time.monotonic() + 1
    while not os.path.exists(signal + ".read") and time.monotonic() < deadline:
        time.sleep(0.01)
    f.write(row[split:])
CODEV_PAUSED_PY
(
  export CODEV_OPINIONS="$CODEV_DIR/read-lock.tsv" CODEV_TASK_ID=read-lock
  codev_opinion_add repo doc 1 claude model 判断 issue 采纳 P1 fix -
  codev_opinion_add repo doc 1 codex model 判断 issue 采纳 P1 fix -
  CODEV_OPINIONS="$CODEV_DIR/append-row.tsv" codev_opinion_add repo doc 1 codex model 判断 issue 存疑 P1 fix changed
  signal="$CODEV_DIR/paused-ready"
  python3 "$CODEV_DIR/paused-append.py" "$CODEV_OPINIONS" "$CODEV_DIR/append-row.tsv" "$signal" & writer=$!
  for i in $(seq 1 200); do [ -f "$signal" ] && break; sleep 0.01; done
  [ -f "$signal" ] || { wait "$writer"; exit 1; }
  codev_opinions issue repo doc 1 read-lock > "$signal.result"
  read_rc=$?
  : > "$signal.read"
  wait "$writer" || exit 1
  [ "$read_rc" = 0 ] && grep -q '未达成一致' "$signal.result" && ! grep -q '可进执行清单' "$signal.result"
) && ok "意见回放等待正在写入的新立场，不能按旧一致放行" || bad "回放读取半行后错误执行旧判断"

for reader in codev_ledger_recent codev_session_summary codev_stats codev_opinions; do
  (
    mkdir -p "$CODEV_DIR/unreadable.tsv"
    export CODEV_LEDGER="$CODEV_DIR/unreadable.tsv" CODEV_FINDINGS="$CODEV_DIR/unreadable.tsv" CODEV_OPINIONS="$CODEV_DIR/unreadable.tsv"
    "$reader" agent > "$CODEV_DIR/read-error.txt" 2>&1
    [ $? -ne 0 ] && ! grep -q '为空\|无账本记录\|可进执行清单' "$CODEV_DIR/read-error.txt"
  ) && ok "$reader 不把读取失败当成空账本" || bad "$reader 掩盖读取失败"
done
for field in agent issue; do
  for blank in '' '   '; do
    (
      export CODEV_OPINIONS="$CODEV_DIR/invalid-identity.tsv"
      rm -f "$CODEV_OPINIONS"
      if [ "$field" = agent ]; then
        codev_opinion_add repo doc 1 "$blank" model 判断 issue 采纳 P1 fix - >/dev/null 2>&1
      else
        codev_opinion_add repo doc 1 agent model 判断 "$blank" 采纳 P1 fix - >/dev/null 2>&1
      fi
      [ $? -ne 0 ] && [ ! -s "$CODEV_OPINIONS" ]
    ) && ok "意见写入拒绝空白 $field" || bad "意见接口写入了自身无法有效回放的 $field"
  done
done

echo "42. 第四轮全库自审：未绑定变量的文件清单、写入失败自报、跳过路径不打运行中"
# 42a 未绑定变量：`codev_commit_round "$DOC $CHANGELOG"` 少绑一个就展开成空 token，旧行为是静默丢弃
# 只提交剩下的文件却返回 0 并打 ✔（实测提交只含文档、log 仍是 ` M`）。三种位置都要拒收。
# 每个形状【独立仓库】：清单被误接受时会真的产生提交，共用一个仓库会让后面的断言读到被改过的树
# （实测在修复前的库上，第一条提交掉 a.md 后，"开头为空"和"合法单文件"两条都因"没有待提交的改动"
#  给出与本意相反的结论）。回归测试要指向病因，不能互相污染。
mkrb() { local d; d=$(mktemp -d -t codevrb.XXXXXX); ( cd "$d" && git init -q && git config user.email t@t \
  && git config user.name t && echo a > a.md && echo b > log.md && echo c > c.md && git add -A \
  && git commit -qm init && echo a2 > a.md && echo b2 > log.md && echo c2 > c.md ) >/dev/null 2>&1; printf '%s' "$d"; }
EMPTY=
# ANSI C 引号保留真实换行；不能通过 $(printf ...) 构造，否则结尾换行在调用前就消失了。
for shape in "a.md $EMPTY" "$EMPTY a.md" "a.md $EMPTY c.md" $'a.md\n\n' $'a.md\n\n\n' $'a.md\nlog.md\n\n'; do
  RB=$(mkrb)
  before_head=$(git -C "$RB" rev-parse HEAD)
  ( cd "$RB" && codev_commit_round "$shape" 1 x 0 - m ) >/dev/null 2>&1 \
    && bad "空白占位未被拒: [$shape]" || ok "拒收含空白占位的文件清单: [$shape]"
  # 不只看 rc：真正要防的是"提交了一部分还报成功"，所以断言树没被动过
  [ "$(git -C "$RB" rev-parse HEAD)" = "$before_head" ] && git -C "$RB" diff --cached --quiet && ok "被拒后没有产生提交或暂存改动: [$shape]" \
    || bad "被拒后仍产生了提交: [$shape]"
  rm -rf "$RB"
done
# 合法形状不能被误伤：单文件、单空格多文件、换行分隔（heredoc 常带一个结尾换行）
RB=$(mkrb); ( cd "$RB" && codev_commit_round "a.md" 1 x 0 - 单文件 ) >/dev/null 2>&1 && ok "合法单文件照常提交" || bad "合法单文件被误拒"; rm -rf "$RB"
RB=$(mkrb); ( cd "$RB" && codev_commit_round "log.md c.md" 2 x 0 - 多文件 ) >/dev/null 2>&1 && ok "合法多文件照常提交" || bad "合法多文件被误拒"; rm -rf "$RB"
for shape in $'a.md\n' $'a.md\nlog.md' $'a.md\nlog.md\n'; do
  RB=$(mkrb)
  (
    cd "$RB" && codev_commit_round "$shape" 3 x 0 - 换行 >/dev/null 2>&1 || exit 1
    expected=$(printf '%s' "$shape")
    [ "$(git show --format= --name-only HEAD)" = "$expected" ] && git diff --cached --quiet
  ) && ok "真实换行清单完整提交: [$shape]" || bad "换行清单被拒或漏提交: [$shape]"
  rm -rf "$RB"
done
# 42b 写入失败必须自报：调用方按「逐条 codev_finding_add」批量记，没人逐条查 rc，
# 只返回 1 的话这条发现就和写成功的混在一起、事后从台账里彻底消失（对照组 codev_ledger_append 一直是会喊的）。
FAILDIR=$(mktemp -d -t codevfail.XXXXXX)
# 父路径是【普通文件】→ 库里的 makedirs 直接失败，是最干净的"写不进去"。
# （用不存在的多级目录不行：写入路径会自己 makedirs 建出来，写反而成功。）
: > "$FAILDIR/blocker"
r=$( CODEV_FINDINGS="$FAILDIR/blocker/f.tsv" CODEV_DIR="$FAILDIR" \
     codev_finding_add r d 1 a m id P1 A 采纳 成立 独家 "会丢的发现" 2>&1 )
case "$r" in *未记入台账*) ok "发现写入失败会自报";; *) bad "发现写入失败无提示" "$r";; esac
r=$( CODEV_OPINIONS="$FAILDIR/blocker/o.tsv" CODEV_DIR="$FAILDIR" \
     codev_opinion_add r d 1 a m 判断 i 采纳 P1 甲 - 2>&1 )
case "$r" in *未记入记录*) ok "意见写入失败会自报";; *) bad "意见写入失败无提示" "$r";; esac
rm -rf "$FAILDIR"
# 42c 无 timeout 时不能先打 ▶ 再打 ⏭：SKILL 通用机制 D 让 Claude 按 ▶ 行建"运行中"状态板，
# 先 ▶ 会让一个根本没启动的 agent 在板上挂成运行中。两个入口行为必须一致。
r=$(CODEV_TO= codev_bg_native fakeagent true 2>&1)
case "$r" in *"▶"*) bad "native 跳过路径仍打了 ▶ 运行中" "$r";; *"⏭"*) ok "native 无 timeout 只打 ⏭";; *) bad "native 跳过路径无输出" "$r";; esac
r=$(CODEV_TO= codev_bg_sandboxed fakeagent true 2>&1)
case "$r" in *"▶"*) bad "sandboxed 跳过路径仍打了 ▶" "$r";; *"⏭"*) ok "sandboxed 无 timeout 只打 ⏭";; *) bad "sandboxed 跳过路径无输出" "$r";; esac

echo "43. 9/11-9/25 使用审计回流：过载归类、模型名归一、轮次/agent 列收口、轮次趋势"
# 43a gemini 503 / Claude 529 Overloaded：stdout 空、stderr 无 ERROR 前缀。旧版抽不到错误行 → empty/error，
# 账本看不出"上游过载"，下一会话照样把它推荐上去（实测 gemini 7 次调用 4 次撞 503）。
mk gemini "" 'Error: {"error":{"message":"{\n  \"error\": {\n    \"code\": 503,\n    \"message\": \"This model is currently experiencing high demand.\"}}"}
    at async Turn.run (file:///x/chunk.js:1:1) {
  status: 503
}'
r=$(codev_classify gemini 1 "$CODEV_DIR/codev-out-gemini.txt" "$CODEV_DIR/codev-err-gemini.txt"); [ "$r" = quota ] && ok "gemini 503 → quota" || bad "gemini 503 判成 $r"
codev_prepare_call self >/dev/null || bad "prepare self 失败"; mk self "" "API Error 529 Overloaded（两次重试均在产出前中断，无报告）"
r=$(codev_classify self 0 "$CODEV_DIR/codev-out-self.txt" "$CODEV_DIR/codev-err-self.txt"); [ "$r" = quota ] && ok "self 529 Overloaded → quota" || bad "529 判成 $r"
r=$(report self 0); case "$r" in *"⛔"*过载*"529 Overloaded"*) ok "翻牌带过载与原句";; *) bad "翻牌缺过载/原句" "$r";; esac
# 正文里讨论 503 的评审不能被误杀（同 429 的既有保护）
mk x "## A. 已查证
- P2 网关对上游 503 未重试，见 gateway.py:40" ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = ok ] && ok "正文含 503 仍 ok" || bad "正文含 503 判成 $r"
# 43b 裸 default 归一成 <agent>-default：同一默认模型三种写法会把 codev_stats 拆成三桶
[ "$(CODEV_MODEL_codebuddy=default codev_model_of codebuddy)" = codebuddy-default ] && ok "default → codebuddy-default" || bad "default 未归一"
[ "$(CODEV_MODEL_codebuddy=codebuddy-default codev_model_of codebuddy)" = codebuddy-default ] && ok "显式模型名原样" || bad "显式模型名被改"
# 43c 轮次：r12 与 12 写进台账都是 12；纯 r / 空 / 非数字拒收
export CODEV_FINDINGS="$CODEV_DIR/f43.tsv" CODEV_OPINIONS="$CODEV_DIR/o43.tsv"
codev_finding_add ntms doc-43 r12 codex m r12-codex-01 P1 A 采纳 成立 独家 "带 r 前缀" 2>/dev/null
codev_finding_add ntms doc-43 12 pi m r12-pi-01 P2 A 采纳 成立 共同 "纯数字" 2>/dev/null
[ "$(cut -f4 "$CODEV_FINDINGS" | sort -u | tr '\n' ' ')" = "12 " ] && ok "r12/12 归一为 12" || bad "轮次未归一" "$(cut -f4 "$CODEV_FINDINGS")"
codev_finding_add ntms doc-43 r codex m id P1 A 采纳 成立 独家 x 2>/dev/null && bad "轮次 r 未被拒" || ok "拒收轮次 r"
codev_opinion_add ntms doc-43 十二 codex m 判断 id 采纳 P1 甲 - 2>/dev/null && bad "中文轮次未被拒" || ok "拒收非数字轮次"
codev_opinion_add ntms doc-43 r3 codex m 判断 id 采纳 P1 甲 - 2>/dev/null && [ "$(tail -n1 "$CODEV_OPINIONS" | cut -f4)" = 3 ] && ok "意见记录 r3 → 3" || bad "意见记录轮次未归一"
# 43d agent 列只能是标签：模型名/备注混进来会让回放把同一主体当成两个人
codev_finding_add ntms doc-43 1 "self claude-opus-5" m id P1 A 采纳 成立 独家 x 2>/dev/null && bad "agent 含模型名未被拒" || ok "finding_add 拒收 agent 含模型名"
codev_opinion_add ntms doc-43 1 "pi deepseek-v4-pro 实跑" m 评审 id 提出 P1 甲 - 2>/dev/null && bad "agent 含备注未被拒" || ok "opinion_add 拒收 agent 含备注"
codev_opinion_add ntms doc-43 1 Codex m 评审 id 提出 P1 甲 - 2>/dev/null && bad "大写 agent 未被拒" || ok "拒收大写 agent"
codev_finding_add ntms doc-43 1 post-self m id P1 A 采纳 成立 独家 x 2>/dev/null && ok "post-self / 连字符标签放行" || bad "合法标签被拒"
# 43e 轮次趋势：按轮列 发现/声称 P1/成立 P1/agent，≥5 轮提示上限；r 前缀的旧行也算进同一轮
codev_finding_add ntms doc-43 1 codex m r1-codex-02 P1 A 驳回 不成立 独家 x >/dev/null 2>&1
printf '2026-09-01T00:00\tntms\tdoc-43\tr5\tcodex\tm\tr5-codex-01\tP1\tA\t采纳\t成立\t独家\t旧行 r 前缀\n' >> "$CODEV_FINDINGS"
r=$(codev_round_trend ntms doc-43)
case "$r" in *"r1 "*"声称 P1  2"*"亲验成立 P1  1"*) ok "第 1 轮计数正确（声称 2 成立 1）";; *) bad "第 1 轮计数错" "$r";; esac
case "$r" in *"r12 "*"codex,pi"*) ok "第 12 轮列出参与 agent";; *) bad "第 12 轮 agent 列表错" "$r";; esac
case "$r" in *"累计 12 轮"*"第 5 轮上限"*) ok "≥5 轮给出上限提示";; *) bad "缺上限提示" "$r";; esac
case "$r" in *"r5 "*"声称 P1  1"*) ok "旧行 r5 计入第 5 轮";; *) bad "r 前缀旧行未计入" "$r";; esac
r=$(codev_round_trend ntms no-such-doc); case "$r" in *"没有任何轮次"*) ok "无记录对象给提示";; *) bad "无记录提示错" "$r";; esac
codev_round_trend ntms 2>/dev/null && bad "缺参未被拒" || ok "round_trend 缺参拒收"
# 43f self/check 漏落盘守卫：子 agent 返回了几万 token 的报告、编排器却没先 Write 进正文文件就 report → 旧版记成 empty
# （9/11-9/25 六次）。有 token 数却没正文 = 漏落盘，拒绝记账；真正的空回复（token 0）仍照常归类。
codev_prepare_call self >/dev/null || bad "prepare self 失败"; mk self "" ""
n0=$(wc -l < "$CODEV_LEDGER" | tr -d ' ')
r=$(CODEV_TOKENS_self=183000 codev_report self 0 "$CODEV_DIR/codev-err-self.txt" 2>&1); rc=$?
case "$rc:$r" in 1:*"正文与错误文件都为空"*) ok "有 token、正文与错误都空 → 拒绝记账并提示落盘";; *) bad "漏落盘未被拦（rc=${rc}）" "$r";; esac
[ "$(wc -l < "$CODEV_LEDGER" | tr -d ' ')" = "$n0" ] && ok "拒绝时账本不加行" || bad "拒绝时仍写了账本"
r=$(CODEV_TOKENS_self=0 codev_report self 0 "$CODEV_DIR/codev-err-self.txt" 2>&1)
case "$r" in *"空输出"*) ok "token 0 的真空回复仍记 empty";; *) bad "真空回复处理错" "$r";; esac
codev_prepare_call self >/dev/null || bad "prepare self 失败"; mk self "## A. 已查证
- P2 x" ""
r=$(CODEV_TOKENS_self=183000 codev_report self 0 "$CODEV_DIR/codev-err-self.txt" 2>&1)
case "$r" in *"✔ self"*"tokens 183000"*) ok "落盘后照常 ✔ 并带 token";; *) bad "落盘后未 ✔" "$r";; esac
# 43g 副本没铺成而退回空目录 = 退化：✔ 后要追加警告、账本备注要留痕；prepare_call 清掉上一轮的标记
mk reasonix "## A. 已查证
- P2 y" ""
printf '%s' "副本没铺成，退回隔离空目录（超闸门 / 非 git / 铺失败）" > "$CODEV_DIR/codev-degraded-reasonix"
r=$(report reasonix 0)
case "$r" in *"✔ reasonix"*"没有代码视野"*"隔离空目录"*) ok "退化运行 ✔ 后附警告并带原因";; *) bad "退化运行无警告" "$r";; esac
case "$(tail -n1 "$CODEV_LEDGER" | cut -f12)" in *"退化:无代码视野"*) ok "账本备注记退化";; *) bad "账本备注缺退化" "$(tail -n1 "$CODEV_LEDGER")";; esac
codev_prepare_call reasonix >/dev/null 2>&1
[ -e "$CODEV_DIR/codev-degraded-reasonix" ] && bad "prepare_call 没清退化标记" || ok "prepare_call 清掉退化标记"
mk reasonix "## A. 已查证
- P2 y" ""
r=$(report reasonix 0)
case "$r" in *"没有代码视野"*) bad "无标记时误报退化" "$r";; *"✔ reasonix"*) ok "无标记时不报退化";; *) bad "正常 ✔ 丢失" "$r";; esac

echo "44. 9/11-9/25 使用审计回流（二）：假错误行、钉子不匹配不启动、会话名告警、提示词闸门、扫描分诊、probe 含 pi"
# 44a codex 工具轨迹里带行号的源码不是错误行；真 4xx/5xx 状态行仍是
mk codex "## A. 已查证
- P2 x" "354  void qc.invalidateQueries({ queryKey: ['x'] })
310 ) -> None:
  311 await repo.insert(
tokens used
1,234"
r=$(report codex 0); case "$r" in *"stderr 含错误行"*) bad "源码行号被当错误行" "$r";; *"✔ codex"*) ok "带行号源码不算错误行";; *) bad "✔ 丢失" "$r";; esac
mk codebuddy "## A. 已查证
- P2 x" "429 您的使用量已超出频率限制
500 Internal Server Error"
r=$(report codebuddy 0); case "$r" in *"stderr 含错误行"*"429 您的"*"500 Internal"*) ok "非 codex 的 4xx/5xx 状态行仍是错误行";; *) bad "真状态行漏了" "$r";; esac
# 44b 钉住的母本 ≠ 当前母本 → 不启动（⛔），不退回空目录、不写账本
GITB=$(mktemp -d -t codevpin.XXXXXX); ( cd "$GITB" && git init -q && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init && echo a > a.txt && git add a.txt && git -c user.email=t@t -c user.name=t commit -q -m a )
printf '%s' "$CODEV_DIR/codev-master-repo.deadbeef00000000" > "$CODEV_DIR/codev-scanned-master"
n0=$(wc -l < "$CODEV_LEDGER" | tr -d ' ')
r=$( cd "$GITB" && codev_bg_sandboxed fakepin sh -c 'echo ran' 2>&1 ); rc=$?
case "$r" in *"⛔ fakepin 未启动"*) ok "钉子不匹配 → ⛔ 未启动";; *) bad "钉子不匹配仍启动/无 ⛔" "$r";; esac
case "$r" in *"▶"*|*"✔"*) bad "钉子不匹配还打了 ▶/✔" "$r";; *) ok "不打 ▶/✔";; esac
[ "$(wc -l < "$CODEV_LEDGER" | tr -d ' ')" = "$n0" ] && ok "未启动不写账本" || bad "未启动却写了账本"
[ -s "$CODEV_DIR/codev-out-fakepin.txt" ] && bad "未启动却有输出" || ok "未启动无输出文件"
rm -f "$CODEV_DIR/codev-scanned-master"; chmod -R u+w "$GITB" 2>/dev/null; rm -rf "$GITB"
# 44c 会话目录名缺随机后缀 → source 时告警（只告警不拦）
NOSUF=$(mktemp -d -t codevx.XXXXXX)/codev; mkdir -p "$NOSUF"
r=$( CODEV_DIR="$NOSUF" $TEST_SH -c 'source "$LIB0" && echo sourced' 2>&1 ); 
case "$r" in *"不像 mktemp"*sourced*) ok "固定目录名告警且仍可用";; *) bad "固定目录名未告警/不可用" "$r";; esac
r=$( $TEST_SH -c 'source "$LIB0" && echo sourced' 2>&1 ); case "$r" in *"不像 mktemp"*) bad "mktemp 目录误告警" "$r";; *sourced*) ok "mktemp 目录不告警";; *) bad "source 失败" "$r";; esac
rm -rf "${NOSUF%/codev}"
# 44d 提示词闸门：按 agent 阈值
rm -f "$CODEV_DIR"/codev-prompt-*.txt
r=$(codev_prompt_gate 2>&1) && bad "无提示词时应返回 1" || ok "无提示词时返回 1 并提示"
head -c 30000 /dev/zero | tr '\0' a > "$CODEV_DIR/codev-prompt-codebuddy.txt"
head -c 30000 /dev/zero | tr '\0' a > "$CODEV_DIR/codev-prompt-codex.txt"
head -c 47000 /dev/zero | tr '\0' a > "$CODEV_DIR/codev-prompt-reasonix.txt"
r=$(codev_prompt_gate 2>&1); rc=$?
[ "$rc" = 1 ] && ok "有超标返回 1" || bad "超标未返回 1（rc=${rc}）" "$r"
case "$r" in *"✘ codebuddy"*"✔ codex"*"✘ reasonix"*) ok "codebuddy 25KB / codex 50KB / reasonix 45KB 各按阈值";; *) bad "阈值判定错" "$r";; esac
head -c 20000 /dev/zero | tr '\0' a > "$CODEV_DIR/codev-prompt-codebuddy.txt"; head -c 40000 /dev/zero | tr '\0' a > "$CODEV_DIR/codev-prompt-reasonix.txt"
codev_prompt_gate >/dev/null 2>&1 && ok "全部达标返回 0" || bad "全部达标却返回非 0"
rm -f "$CODEV_DIR"/codev-prompt-*.txt
# 44e 扫描分诊：按文件聚合 + 高置信形态
r=$(printf '%s\n' 'src/a.py:12:    token = request.headers.get("X-Token")' 'src/a.py:40:    api_key = "sk-abcdefghijklmnopqrstuvwxyz0123456789"' 'tests/fixtures/x.sql:1:-- password column' 'k.pem:3:-----BEGIN RSA PRIVATE KEY-----' 'cfg.yml:2:aws_key: AKIAABCDEFGHIJKLMNOP' | codev_scan_triage); rc=$?
[ "$rc" = 3 ] && ok "有高置信命中返回 3" || bad "高置信未返回 3（rc=${rc}）" "$r"
case "$r" in *"5 命中 / 4 个来源"*"高置信 3 条"*) ok "聚合计数正确";; *) bad "聚合计数错" "$r";; esac
case "$r" in *"src/a.py:40"*"k.pem"*"cfg.yml"*) ok "三条高置信都列出";; *) bad "高置信漏列" "$r";; esac
hi=$(printf '%s\n' "$r" | sed -n '/^高置信/,/^其余命中原文/p')
case "$hi" in *"src/a.py:12"*) bad "普通变量名被当高置信" "$r";; *) ok "变量名 token 不算高置信";; esac
r=$(printf '%s\n' 'src/a.py:12:    token = request.headers.get("X-Token")' | codev_scan_triage); rc=$?
[ "$rc" = 0 ] && ok "只有噪音返回 0" || bad "噪音返回 $rc" "$r"
r=$(printf '' | codev_scan_triage); [ "$?" = 0 ] && ok "空输入返回 0" || bad "空输入返回非 0" "$r"
# 44f probe 探测 pi
r=$(PATH=/nonexistent codev_probe 2>/dev/null); case "$r" in *"MISS pi"*|*"OK   pi"*) ok "probe 列出 pi";; *) bad "probe 没列 pi" "$r";; esac

echo "45. f2ef64a 评审回流：过载词只认 stderr、状态行不回退、codex 不认裸号行、闸门 zsh 安全、分诊不放过真密钥、轮次/agent/归档口径一致"
# 45a 短 stdout 里讨论 overloaded/503 的正常回复不能被判 quota（f2ef64a 前是 ok）
mk x "Yes. When the connection pool is overloaded the worker returns 503 and the client backs off; that path looks correct to me." ""
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = ok ] && ok "短回复谈 overloaded/503 → ok" || bad "短回复被判 $r"
# 45b 状态码后紧跟标点的真错误行仍被抽出（f2ef64a 前：401 → auth）
mk x "" '401 {"error":"unauthorized"}'
r=$(codev_classify x 1 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = auth ] && ok "401 {…} → auth" || bad "401 {…} 判成 $r"
mk x "" '403 - Forbidden: token lacks scope'
r=$(codev_classify x 0 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = error ] && ok "403 - … rc=0 → error（不是 empty）" || bad "403 - … 判成 $r"
mk x "" '429 (Too Many Requests)'
r=$(codev_classify x 1 "$CODEV_DIR/codev-out-x.txt" "$CODEV_DIR/codev-err-x.txt"); [ "$r" = quota ] && ok "429 (…) → quota" || bad "429 (…) 判成 $r"
# 45c 成功码行不是错误行
mk x "## A. 已查证
- P2 x" '  status: 200
  { "code": 200, "msg": "ok" }'
r=$(report x 0); case "$r" in *"stderr 含错误行"*) bad "200 行被当错误行" "$r";; *"✔ x"*) ok "status: 200 / code 200 不算错误行";; *) bad "✔ 丢失" "$r";; esac
# 45d codex：回显源码/夹具里的 4xx/5xx 号与 status 行都不算；空 stdout 时不被判 quota；ERROR: 行照常
mk codex "## A. 已查证
- P2 x" '412  const handler = async (req) => {
  503  return overloaded ? retry() : ok
    status: 503
  { "code": 429 }
tokens used
1,234'
r=$(report codex 0); case "$r" in *"stderr 含错误行"*) bad "codex 回显被当错误行" "$r";; *"✔ codex"*) ok "codex 回显 4xx/5xx 源码与夹具不算错误行";; *) bad "✔ 丢失" "$r";; esac
: > "$CODEV_DIR/codev-out-codex.txt"
r=$(codev_classify codex 0 "$CODEV_DIR/codev-out-codex.txt" "$CODEV_DIR/codev-err-codex.txt"); [ "$r" = empty ] && ok "codex 空 stdout + 回显 503 源码 → empty（不是 quota）" || bad "codex 回显判成 $r"
printf '%s\n' '503  return overloaded' 'ERROR: You have hit your usage limit.' > "$CODEV_DIR/codev-err-codex.txt"
r=$(codev_classify codex 0 "$CODEV_DIR/codev-out-codex.txt" "$CODEV_DIR/codev-err-codex.txt"); [ "$r" = quota ] && ok "codex ERROR: 行仍判 quota" || bad "codex ERROR 行判成 $r"
# 45e 闸门在 zsh/bash 下没有提示词文件时不中断后续命令
r=$(CODEV_DIR="$(mktemp -d -t codevgate.XXXXXX)" $TEST_SH -c 'source "$LIB0" 2>/dev/null; codev_prompt_gate; echo "after rc=$?"; rm -rf "$CODEV_DIR"' 2>&1)
case "$r" in *"先写提示词"*"after rc=1"*) ok "无提示词：提示 + rc=1 + 后续命令照跑";; *) bad "无提示词时中断或无提示" "$r";; esac
# 45f 分诊：真密钥各种形态必须高置信；引用不算；无文件名输入按"未带文件名"聚合；其余命中打出原文
r=$(printf '%s\n' 'cfg/.env:4:DB_PASSWORD=Sup3r!S3cret#2024' 'deploy/app.yml:7:  password: "hunter2-prod"' 'src/s.py:3:JWT_SECRET = "k9$Lp@2x!Qz"' 'config/prod.yml:9:  api_key: plainwordsecret' | codev_scan_triage); rc=$?
[ "$rc" = 3 ] && ok "特殊字符/短值/配置裸值密钥 → rc=3" || bad "真密钥被放过（rc=${rc}）" "$r"
case "$r" in *"高置信 4 条"*) ok "四条全部高置信";; *) bad "高置信条数错" "$r";; esac
r=$(printf '%s\n' 'src/a.py:12:    password = settings.DATABASE_PASSWORD_VALUE' 'src/b.py:3:    token = os.environ["API_TOKEN"]' 'src/c.ts:8:  const secret = process.env.SECRET;' 'k8s/x.yml:4:  password: ${DB_PASSWORD}' 'src/d.py:9:  if password == "":' | codev_scan_triage); rc=$?
[ "$rc" = 0 ] && ok "属性/环境变量/占位符引用与比较 → rc=0" || bad "引用被当真密钥（rc=${rc}）" "$r"
case "$r" in *"其余命中原文"*"settings.DATABASE_PASSWORD_VALUE"*) ok "噪音命中打出原文";; *) bad "噪音没打原文" "$r";; esac
r=$(printf '%s\n' '44:token = request.headers.get("X")' '47:api_key = "sk-abcdefghijklmnopqrstuvwxyz"' '49:password column' | codev_scan_triage); rc=$?
case "$rc:$r" in 3:*"3 命中 / 1 个来源"*"(未带文件名)"*"行 47"*) ok "无文件名输入按一桶聚合、行号标成 行 N";; *) bad "无文件名输入处理错（rc=${rc}）" "$r";; esac
# 45g 轮次口径：前导零、读取端 r 前缀、归档接受 rN
export CODEV_FINDINGS="$CODEV_DIR/f45.tsv" CODEV_OPINIONS="$CODEV_DIR/o45.tsv"
codev_finding_add ntms d45 05 codex m a P1 A 采纳 成立 独家 x 2>/dev/null; codev_finding_add ntms d45 5 pi m b P2 A 采纳 成立 共同 y 2>/dev/null
[ "$(cut -f4 "$CODEV_FINDINGS" | sort -u | tr '\n' ' ')" = "5 " ] && ok "05/5 归一为 5" || bad "前导零未归一" "$(cut -f4 "$CODEV_FINDINGS")"
codev_finding_add ntms d45 0 codex m c P1 A 采纳 成立 独家 x 2>/dev/null && bad "轮次 0 未被拒" || ok "拒收轮次 0"
printf '2026-09-01T00:00\tntms\td45\t05\tcodex\tm\told\tP1\tA\t采纳\t成立\t独家\t旧行 05\n' >> "$CODEV_FINDINGS"
r=$(codev_round_trend ntms d45); case "$r" in *"r5 "*"发现   3"*) ok "round_trend 把旧 05 行并入 r5";; *) bad "round_trend 漏 05 行" "$r";; esac
codev_opinion_add ntms d45 r3 codex m 判断 r3-codex-01 采纳 P1 甲 - 2>/dev/null
printf '2026-09-01T00:00\tntms\td45\tr3\tclaude\tm\t判断\tr3-codex-01\t采纳\tP1\t甲\t-\t%s\n' "${CODEV_TASK_ID:-$(basename "$CODEV_DIR")}" >> "$CODEV_OPINIONS"
r=$(codev_opinions r3-codex-01 ntms d45 r3)
case "$r" in *"判断 codex(m)"*"判断 claude(m)"*"一致采纳同一修法"*) [ "$(printf '%s\n' "$r" | grep -c '^r3-codex-01 ')" = 1 ] && ok "按 r3 筛选：旧 r3 行与新 3 行同组、两位判断者一起计票" || bad "新旧轮次拆成两组" "$r";; *) bad "按 r3 筛选未把新旧行合组" "$r";; esac
r=$(codev_opinions r3-codex-01 ntms d45 03); case "$r" in *"一致采纳同一修法"*) ok "按 03 筛选同样命中";; *) bad "03 筛选错" "$r";; esac
AR=$(mktemp -d -t codevarch.XXXXXX); ( cd "$AR" && git init -q && git -c user.email=t@t -c user.name=t commit -q --allow-empty -m i
  printf 'p' > "$CODEV_DIR/codev-prompt-zz.txt"; codev_archive slug45 r12 >/dev/null 2>&1 && [ -f "$AR/.superpowers/codev/slug45/r12/codev-prompt-zz.txt" ] ) \
  && ok "codev_archive 接受 r12 → r12 目录" || bad "codev_archive 拒收 r12"
( cd "$AR" && codev_archive slug45 x1 >/dev/null 2>&1 ) && bad "非数字轮次未被拒" || ok "codev_archive 拒收非数字轮次"
rm -f "$CODEV_DIR/codev-prompt-zz.txt"; rm -rf "$AR"
# 45h agent 列：夹换行的值不能绕过校验
codev_finding_add ntms d45 1 "$(printf 'codex\nself claude-opus-5')" m id P1 A 采纳 成立 独家 x 2>/dev/null && bad "换行 agent 未被拒" || ok "拒收夹换行的 agent"
codev_opinion_add ntms d45 1 "$(printf 'codex\nx')" m 评审 id 提出 P1 甲 - 2>/dev/null && bad "意见换行 agent 未被拒" || ok "意见记录拒收夹换行的 agent"
# 45i self 以 529 结束：err 写了错误原句、token>0、无正文 → 照常记账并归 quota（不再被守卫拒绝）
codev_prepare_call self >/dev/null || bad "prepare self 失败"; : > "$CODEV_DIR/codev-out-self.txt"; printf '%s\n' 'API Error 529 Overloaded' > "$CODEV_DIR/codev-err-self.txt"
n0=$(wc -l < "$CODEV_LEDGER" | tr -d ' ')
r=$(CODEV_TOKENS_self=45000 codev_report self 0 "$CODEV_DIR/codev-err-self.txt" 2>&1)
case "$r" in *"⛔ self"*过载*) ok "self 529 + token>0 → ⛔ 过载";; *) bad "self 529 未归过载" "$r";; esac
[ "$(wc -l < "$CODEV_LEDGER" | tr -d ' ')" = "$((n0+1))" ] && [ "$(tail -n1 "$CODEV_LEDGER" | cut -f5)" = quota ] && ok "记一行 quota" || bad "529 未记账或类别错" "$(tail -n1 "$CODEV_LEDGER")"
# 45j 副本 0 文件同样打退化标记
GITZ=$(mktemp -d -t codevzero.XXXXXX); ( cd "$GITZ" && git init -q && echo x > .env && git add -f .env && git -c user.email=t@t -c user.name=t commit -q -m e )
r=$( cd "$GITZ" && codev_bg_sandboxed fakezero sh -c 'echo "## A. 已查证"; echo "- P2 z"' 2>&1 )
case "$r" in *"副本内 0 个文件"*"✔ fakezero"*"没有代码视野"*) ok "0 文件副本 ✔ 后附无代码视野警告";; *) bad "0 文件副本未警告" "$r";; esac
case "$(tail -n1 "$CODEV_LEDGER" | cut -f12)" in *"退化:无代码视野"*) ok "0 文件副本账本备注记退化";; *) bad "0 文件副本备注缺退化" "$(tail -n1 "$CODEV_LEDGER")";; esac
chmod -R u+w "$GITZ" 2>/dev/null; rm -rf "$GITZ"

echo "46. 5861656 评审回流：self/check 调用戳、真实错误格式、stdout 错误句式、codex 只认 ERROR:、分诊规则叠加、轮次协议、回流 diff、闸门链接"
cls46() { printf '%s' "$2" > "$CODEV_DIR/codev-out-$1.txt"; printf '%s\n' "$3" > "$CODEV_DIR/codev-err-$1.txt"; codev_classify "$1" "$4" "$CODEV_DIR/codev-out-$1.txt" "$CODEV_DIR/codev-err-$1.txt"; }
# 46a 多轮复用 CODEV_DIR：第 1 轮 self 成功，第 2 轮撞 529 只写 err → 不得出现 ✔，且旧正文被清掉
codev_prepare_call self >/dev/null; printf '## A. 已查证\n- P2 第一轮的发现\n' > "$CODEV_DIR/codev-out-self.txt"
CODEV_TOKENS_self=100 codev_report self 0 "$CODEV_DIR/codev-err-self.txt" >/dev/null 2>&1
r=$(printf '%s\n' 'API Error: 529 {"type":"error","error":{"type":"overloaded_error"}}' > "$CODEV_DIR/codev-err-self.txt"; CODEV_TOKENS_self=45000 codev_report self 0 "$CODEV_DIR/codev-err-self.txt" 2>&1); rc=$?
case "$rc:$r" in 1:*"没有本轮调用戳"*) ok "第 2 轮漏 prepare → 拒绝记账（不会把第 1 轮报告当 ✔）";; *) bad "漏 prepare 未被拦（rc=${rc}）" "$r";; esac
codev_prepare_call self >/dev/null; [ -s "$CODEV_DIR/codev-out-self.txt" ] && bad "prepare 未清旧正文" || ok "prepare 清掉上一轮正文"
printf '%s\n' 'API Error: 529 {"type":"error","error":{"type":"overloaded_error"}}' > "$CODEV_DIR/codev-err-self.txt"
r=$(CODEV_TOKENS_self=45000 codev_report self 0 "$CODEV_DIR/codev-err-self.txt" 2>&1)
case "$r" in *"⛔ self"*过载*"API Error: 529"*) ok "按流程走：带冒号 529 → ⛔ 过载";; *) bad "带冒号 529 未归过载" "$r";; esac
r=$(CODEV_TOKENS_self=45000 codev_report self 0 "$CODEV_DIR/codev-err-self.txt" 2>&1); rc=$?
[ "$rc" = 1 ] && ok "同一份文件不能记第二次（戳已消费）" || bad "戳未消费，重复记账"
# 46b 真实错误格式（stderr）
[ "$(cls46 x '' 'API Error: 529 {"type":"error","error":{"type":"overloaded_error"}}' 0)" = quota ] && ok "API Error: 529 {…} → quota" || bad "带冒号 529 未归 quota"
[ "$(cls46 gemini '' '[API Error: {"error":{"code":503,"message":"Unavailable"}}]' 1)" = quota ] && ok "[API Error: {code:503}] → quota" || bad "gemini 包装 503 掉出 quota"
[ "$(cls46 gemini '' '{"error":{"code":429,"message":"Resource has been exhausted"}}' 1)" = quota ] && ok "行首 {\"error\":{code:429}} → quota" || bad "单行 JSON 429 掉出 quota"
[ "$(cls46 x '' '  { "code": 200, "msg": "ok" }' 0)" = empty ] && ok "code 200 夹具不算错误" || bad "code 200 被当错误"
# 46c stdout 本身是错误句式（rc=0）→ quota；讨论过载的正常短回复 → ok
[ "$(cls46 x 'API Error: 529 overloaded_error' '' 0)" = quota ] && ok "stdout 'API Error: 529 …' → quota" || bad "stdout 529 被判 ✔"
[ "$(cls46 x 'The service is currently unavailable' '' 0)" = quota ] && ok "stdout '服务不可用' 句 → quota" || bad "stdout unavailable 被判 ✔"
[ "$(cls46 x 'Error: request failed' '' 0)" = error ] && ok "stdout 'Error: …' 其它错误 → error（不当评审）" || bad "stdout Error: 被判 ✔"
[ "$(cls46 x 'Yes. When the connection pool is overloaded the worker returns 503 and the client backs off; that path looks correct to me.' '' 0)" = ok ] && ok "讨论过载的正常短回复仍 ok" || bad "正常短回复被误杀"
[ "$(cls46 x 'The API is unavailable to anonymous users by design, which matches the spec.' '' 0)" = ok ] && ok "含 unavailable 的正常句不误杀" || bad "正常句被判 quota"
# 46d 非 codex：行号回显不是状态行；真状态行保留
[ "$(cls46 reasonix '' '413:  const x = 1' 0)" = empty ] && ok "413: 源码回显 → 不抽" || bad "413: 被当状态行"
[ "$(cls46 reasonix '' '503:  return overloaded' 0)" = empty ] && ok "503: 源码回显不判 quota" || bad "503: 被判 quota"
[ "$(cls46 codebuddy '' '401 {"error":"unauthorized"}' 1)" = auth ] && ok "401 {…} 仍 auth" || bad "401 {…} 丢失"
[ "$(cls46 codebuddy '' '429 (Too Many Requests)' 1)" = quota ] && ok "429 (…) 仍 quota" || bad "429 (…) 丢失"
[ "$(cls46 reasonix '' 'src/x.ts: const s = "context canceled";' 0)" = empty ] && ok "非 codex 源码里的 context canceled 字面量不算" || bad "context canceled 字面量被抽"
[ "$(cls46 reasonix '' '错误： context canceled' 1)" = error ] && ok "reasonix 真实 context canceled 仍抽出" || bad "真 context canceled 丢失"
[ "$(cls46 codebuddy '' 'Max turns (12) exceeded' 1)" = turns ] && ok "Max turns (12) exceeded 仍 turns" || bad "真 Max turns 丢失"
# 46e codex：只认行首 ERROR:；回显的源码/夹具一概不认
[ "$(cls46 codex '' '12: const s = "context canceled";' 0)" = empty ] && ok "codex 回显 context canceled → 不抽" || bad "codex 回显 context canceled 被抽"
[ "$(cls46 codex '' '12: const s = "Max turns";' 0)" = empty ] && ok "codex 回显 Max turns → 不判 turns" || bad "codex 回显判成 turns"
[ "$(cls46 codex '' '  error: "quota",' 0)" = empty ] && ok "codex 回显 error: 夹具 → 不判 quota" || bad "codex 回显 error: 被判 quota"
[ "$(cls46 codex '' "ERROR: You've hit your usage limit. Upgrade to Pro or try again at 2:15 PM." 1)" = quota ] && ok "codex 真实 ERROR: usage limit → quota" || bad "codex 真实额度错误丢失"
# 46f 分诊：叠加规则的正例（rc=3）与负例（rc=0）
tri46() { printf '%s\n' "$1" | codev_scan_triage >/dev/null 2>&1; echo $?; }
for l in "a.sh:1:export GITHUB_TOKEN=ghp_$(printf 'A%.0s' $(seq 36))" "1:STRIPE_SECRET_KEY=sk_live_$(printf 'A%.0s' $(seq 24))" \
  's.py:1:SECRET_KEY = os.environ.get("SECRET_KEY", "django-insecure-8f#k2abcdef")' 'm.go:1:	apiKey := "sk_live_abcdefghijklmnop"' \
  'Makefile:3:API_KEY := sk-live-abcdefghijklmnopqrstu' 'r.sh:1:DB_PASSWORD=${DB_PASSWORD:-hunter2prod}' \
  'a.py:1:password = os.environ["PASSWORD"]; api_key = "sk_live_abcdefghijklmnopqrstuv"' 'cfg/.env:4:DB_PASSWORD=Sup3r!S3cret#2024' \
  'deploy/app.yml:7:  password: "environment-prod-2024"'; do
  [ "$(tri46 "$l")" = 3 ] && ok "高置信：${l%%:*}" || bad "漏报：$l"
done
for l in 'config.json:3:  "max_tokens": 4096' 'app.yml:2:token_ttl: 3600' 'package-lock.json:9:    "js-tokens": "^4.0.0"' \
  'a.ts:4:const token = await getToken();' 'k.ts:1:  tokenType: "Bearer"' 'a.yml:1:secret_name: my-prod-secret' \
  'src/a.py:12:    password = settings.DATABASE_PASSWORD_VALUE' 'x.py:1:SECRET_KEY = os.getenv("SECRET_KEY")' 'k8s/x.yml:4:  password: ${DB_PASSWORD}' \
  'src/d.py:9:  if password == "":' 'a.py:2:def get_token(self, token: str) -> str:'; do
  [ "$(tri46 "$l")" = 0 ] && ok "非高置信：${l%%:*}" || bad "误报：$l"
done
long="x.py:1:note_token = compute($(printf 'a%.0s' $(seq 170))) + 'TAILVALUE'"
r=$(printf '%s\n' "$long" | codev_scan_triage); case "$r" in *TAILVALUE*) ok "其余原文不截断（第 161 字符后可见）";; *) bad "原文被截断" "$r";; esac
r=$(for i in $(seq 205); do echo "f.py:$i:token_name_$i = x"; done | codev_scan_triage); rc=$?
case "$rc:$r" in 4:*"还有 5 行没列出"*) ok "超过 200 行 → rc=4 检查未完成";; *) bad "超量原文未标未完成（rc=${rc}）" "$(printf '%s' "$r" | tail -2)";; esac
# 46g 轮次协议：opinions 非法筛选拒收、非法历史行阻断结论；commit_round 写规范轮次；prev_round_commit 归一
export CODEV_OPINIONS="$CODEV_DIR/o46.tsv"
codev_opinion_add ntms d46 1 claude m 判断 i46 采纳 P1 甲 - >/dev/null 2>&1; codev_opinion_add ntms d46 2 claude m 判断 i46 采纳 P1 甲 - >/dev/null 2>&1
for bad_r in r 0 r0 abc; do codev_opinions i46 ntms d46 "$bad_r" >/dev/null 2>&1 && bad "非法筛选 $bad_r 被接受" || ok "非法轮次筛选 $bad_r 拒收"; done
r=$(codev_opinions i46 ntms d46); case "$r" in *"r1 "*"r2 "*) ok "空筛选才回放全部轮次";; *) bad "空筛选回放错" "$r";; esac
printf '2026-09-01T00:00\tntms\td46\tabc\tclaude\tm\t判断\ti46\t采纳\tP1\t甲\t-\tt\n' >> "$CODEV_OPINIONS"
r=$(codev_opinions i46 ntms d46 2>&1); rc=$?
case "$rc:$r" in 1:*"损坏"*) ok "非法历史轮次计为损坏行、不给执行结论";; *) bad "非法历史轮次未阻断（rc=${rc}）" "$r";; esac
RR=$(mktemp -d -t codevrnd.XXXXXX)
( cd "$RR" && git init -q && git config user.email t@t && git config user.name t && echo a > f && git add f && git commit -qm i \
  && echo b >> f && codev_commit_round f r3 x 0 - s >/dev/null 2>&1 && git log -1 --format=%B | grep -qx 'Codev-Round: 3' ) \
  && ok "commit_round r3 → trailer 写 3" || bad "trailer 未归一"
( cd "$RR" && echo c >> f && codev_commit_round f 08 x 0 - s >/dev/null 2>&1 && git log -1 --format=%B | grep -qx 'Codev-Round: 8' ) \
  && ok "commit_round 08 → trailer 写 8" || bad "08 trailer 未归一"
( cd "$RR" && [ -n "$(codev_prev_round_commit f 4)" ] && [ -n "$(codev_prev_round_commit f r9)" ] && [ -n "$(codev_prev_round_commit f 09)" ] ) \
  && ok "prev_round_commit 接受 4 / r9 / 09" || bad "prev_round_commit 归一失败"
( cd "$RR" && git commit -q --allow-empty -m "old
    
Codev-Round: r5" && echo d >> f && git commit -qam "old2

Codev-Round: 06" && [ "$(codev_prev_round_commit f 7)" = "$(git rev-parse HEAD)" ] ) \
  && ok "历史 trailer 06 能被第 7 轮找到" || bad "历史 trailer 前导零匹配失败"
( cd "$RR" && codev_prev_round_commit f x >/dev/null 2>&1 ) && bad "非法轮次未拒" || ok "prev_round_commit 非法轮次返回非零"
# 46h 回流 diff：回流已提交且工作树干净时，git diff "$PREV^" 仍包含那次回流
( cd "$RR" && echo e > d.md && git add d.md && git commit -qm base && echo f >> d.md && codev_commit_round d.md 1 x 0 - s >/dev/null 2>&1 \
  && P=$(codev_prev_round_commit d.md 2) && [ -z "$(git diff "$P" -- d.md)" ] && git diff "$P^" -- d.md | grep -q '^+f' ) \
  && ok "git diff \$PREV^ 含上一轮回流（\$PREV 本身为空）" || bad "回流 diff 写法验证失败"
rm -rf "$RR"
# 46i 闸门：符号链接按目标算、断链报错
GD=$(mktemp -d -t codevgd.XXXXXX); head -c 60000 /dev/zero > "$GD/big.txt"
r=$( CODEV_DIR="$GD"; printf 'x' > "$GD/codev-prompt-codex.txt"; ln -s "$GD/big.txt" "$GD/codev-prompt-reasonix.txt"; codev_prompt_gate 2>&1 ); rc=$?
case "$rc:$r" in 1:*"✘ reasonix"*) ok "超限符号链接提示词被检出";; *) bad "符号链接被跳过（rc=${rc}）" "$r";; esac
r=$( CODEV_DIR="$GD"; rm -f "$GD/big.txt"; codev_prompt_gate 2>&1 ); rc=$?
case "$rc:$r" in 1:*"断链"*) ok "断链提示词报 ✘";; *) bad "断链未报（rc=${rc}）" "$r";; esac
rm -rf "$GD"

echo "47. 只读参数守卫（2026-09-26 各家 CLI 只读实测矩阵）：缺必备参数或带放行参数 → 不启动"
ro_ok()  { if codev_readonly_argv_check "$@" >/dev/null; then ok "放行：$*"; else bad "应放行却被拒：$*" "$(codev_readonly_argv_check "$@")"; fi; }
ro_bad() { if codev_readonly_argv_check "$@" >/dev/null; then bad "应拒绝却放行：$*"; else ok "拒绝：$*"; fi; }
# skill 里的正确写法（均实测三项写入被拒）
ro_ok codex codex exec PROMPT -s read-only -c 'approval_policy="never"' -c 'model_reasoning_effort="medium"'
ro_ok codex codex review PROMPT -c 'model_reasoning_effort="medium"'
ro_ok gemini env GEMINI_CLI_TRUST_WORKSPACE=true gemini -p PROMPT --approval-mode plan
ro_ok reasonix reasonix run PROMPT --effort high --permission-mode read-only --metrics m.json -p
ro_ok pi pi -p --provider deepseek --model deepseek-v4-pro --thinking high --no-session --no-context-files --tools read,grep,find,ls -- PROMPT
ro_ok codebuddy codebuddy --effort minimal --max-turns 64 --tools "Read,Glob,Grep" --output-format json -p PROMPT
ro_ok qoderclicn qoderclicn --reasoning-effort medium --tools "Read,Glob,Grep" -p PROMPT
ro_ok opencode opencode run --agent plan PROMPT
ro_ok codebuddy codebuddy --tools "" -p PROMPT
# 旧写法与缺参数（实测可写）
ro_bad pi pi -p --no-session --exclude-tools edit,write -- PROMPT
ro_bad reasonix reasonix run PROMPT --effort high -p
ro_bad codex codex exec PROMPT -c 'model_reasoning_effort="medium"'
ro_bad gemini env GEMINI_CLI_TRUST_WORKSPACE=true gemini -p PROMPT
ro_bad codebuddy codebuddy --effort minimal -p PROMPT
ro_bad opencode opencode run PROMPT
# 白名单里混进写工具
ro_bad pi pi -p --tools read,bash -- PROMPT
ro_bad codebuddy codebuddy --tools "Read,Glob,Grep,Bash" -p PROMPT
ro_bad qoderclicn qoderclicn --tools "Read,Write" -p PROMPT
# 放行类参数（正向对照里都写到了仓库外）
ro_bad codex codex exec PROMPT -s read-only --dangerously-bypass-approvals-and-sandbox
ro_bad codex codex exec PROMPT -s workspace-write
ro_bad gemini gemini -p PROMPT --approval-mode yolo
ro_bad gemini gemini -p PROMPT --approval-mode plan --yolo
ro_bad reasonix reasonix run PROMPT --permission-mode danger-full-access -p
ro_bad codebuddy codebuddy --tools "Read,Glob,Grep" -y -p PROMPT
ro_bad qoderclicn qoderclicn --tools "Read,Glob,Grep" --dangerously-skip-permissions -p PROMPT
ro_bad opencode opencode run --agent plan --auto PROMPT
# 提示词正文里出现这些字样不误判（整元素精确匹配）
ro_ok gemini gemini -p "评审里提到 --yolo 与 -y 与 danger-full-access 的风险" --approval-mode plan
# 未登记 agent 不校验
ro_ok fakeagent true
# grok（1.0.44 实测）：--tools 白名单 + 禁 use_tool/search_tool（否则经 use_tool 可调 MCP 工具）
ro_ok grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool
ro_ok grok grok -p PROMPT --tools=read_file,list_dir,grep --disallowed-tools=search_tool,use_tool --reasoning-effort high
# 同一选项重复：clap 报 cannot be used multiple times（1.0.44 实测），守卫先拒
ro_bad grok grok -p PROMPT --tools "read_file, grep" --disallowed-tools use_tool --disallowed-tools search_tool
ro_bad grok grok -p PROMPT --tools read_file --tools grep --disallowed-tools search_tool,use_tool
# 离开沙盒 cwd / CLI 自己写仓库的参数（实测 --cwd 直接读到指定目录）
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --cwd /tmp
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --worktree
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --resume abc --restore-code
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --continue
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --permission-mode auto
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --permission-mode=dontAsk
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool
ro_bad grok grok -p PROMPT --permission-mode plan
ro_bad grok grok -p PROMPT --tools read_file,write --disallowed-tools search_tool,use_tool
ro_bad grok grok -p PROMPT --tools run_terminal_command --disallowed-tools search_tool,use_tool
ro_bad grok grok -p PROMPT --tools "" --disallowed-tools search_tool,use_tool
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --always-approve
ro_bad grok grok -p PROMPT --tools read_file,list_dir,grep --disallowed-tools search_tool,use_tool --agents '{}'
# kimi（2.1.1 实测）：-p 不能与 --plan 同用，只读靠 --agent-file 档案的 tools 白名单
KF=$(codev_kimi_agent_file); [ -f "$KF" ] && [ "$(stat -f %Lp "$KF" 2>/dev/null || stat -c %a "$KF")" = 600 ] \
  && ok "codev_kimi_agent_file 写出 0600 档案" || bad "kimi 档案未写出或权限不是 0600" "$KF"
ro_ok kimi kimi -p PROMPT --agent-file "$KF"
ro_ok kimi kimi -p PROMPT "--agent-file=$KF" -m kimi-for-coding/k3
ro_bad kimi kimi -p PROMPT
# 相对路径：CLI 是 cd 进沙盒后启动的，核对的与加载的不是同一个文件
( cd "$CODEV_DIR" && codev_readonly_argv_check kimi kimi -p PROMPT --agent-file ./codev-kimi-readonly.md >/dev/null ) && bad "kimi 相对路径 --agent-file 被放行" || ok "拒绝：kimi 相对路径 --agent-file"
# 已存在的 0644 档案重写后仍是 0600
chmod 644 "$KF"; KF2=$(codev_kimi_agent_file); [ "$(stat -f %Lp "$KF2" 2>/dev/null || stat -c %a "$KF2")" = 600 ] && ok "重写已存在档案后仍 0600" || bad "重写后档案权限不是 0600"
ro_bad kimi kimi -p PROMPT --agent-file "$KF" --agent-file "$KF"
ro_bad kimi kimi -p PROMPT --agent-file "$KF" --auto
ro_bad kimi kimi -p PROMPT --agent-file "$KF" -y
ro_bad kimi kimi -p PROMPT --agent-file "$KF" --agent okabe
ro_bad kimi kimi -p PROMPT --agent-file "$KF" --add-dir /
ro_bad kimi kimi -p PROMPT --agent-file "$CODEV_DIR/no-such.md"
KB="$CODEV_DIR/kimi-bad.md"
printf '%s\n' --- 'name: x' 'description: x' 'tools: Read, Bash' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: "*"' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools:' '  - Read' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: Read' 'tools: Bash' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' --- 'tools: Read' > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: [Read, Grep]' --- body > "$KB"; ro_ok kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: "Read, Grep"' --- body > "$KB"; ro_ok kimi kimi -p PROMPT --agent-file "$KB"
# 多行 YAML 值：kimi 2.1.1 用真 YAML 解析，这三种都会折成 Read,Bash（实测），守卫必须拒
printf '%s\n' --- 'name: x' 'description: x' 'tools: Read,' '  Bash' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: [Read,' 'Bash]' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: "Read,' 'Bash"' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: >' '  Read' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: [Read] Bash' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
printf '%s\n' --- 'name: x' 'description: x' 'tools: Read' 'description2: y' '  cont' --- body > "$KB"; ro_bad kimi kimi -p PROMPT --agent-file "$KB"
# 通配符不能靠 bash 文件名展开蒙混过关（cwd 里放一个叫 Read 的文件）
GW=$(mktemp -d -t codevgw.XXXXXX); : > "$GW/Read"
printf '%s\n' --- 'name: x' 'description: x' 'tools: *' --- body > "$KB"
r=$(cd "$GW" && codev_readonly_argv_check kimi kimi -p PROMPT --agent-file "$KB" >/dev/null && echo PASS); [ -z "$r" ] && ok "kimi tools: * 在含 Read 文件的 cwd 下仍拒绝" || bad "kimi tools: * 被文件名展开放行"
r=$(cd "$GW" && codev_readonly_argv_check codebuddy codebuddy --tools '*' -p PROMPT >/dev/null && echo PASS); [ -z "$r" ] && ok "--tools * 在含 Read 文件的 cwd 下仍拒绝" || bad "--tools * 被文件名展开放行"
# extglob / 字符类：逐项核对跑在 set -f 子 shell 里，不再依赖调用方的 glob 选项
r=$(cd "$GW" && { shopt -s extglob 2>/dev/null; setopt KSH_GLOB 2>/dev/null; codev_readonly_argv_check codebuddy codebuddy --tools '@(Read)' -p PROMPT >/dev/null && echo PASS; }); [ -z "$r" ] && ok "--tools @(Read) 在 extglob 下仍拒绝" || bad "--tools @(Read) 被 extglob 展开放行"
r=$(cd "$GW" && codev_readonly_argv_check codebuddy codebuddy --tools '[R]ead' -p PROMPT >/dev/null && echo PASS); [ -z "$r" ] && ok "--tools [R]ead 仍拒绝" || bad "--tools [R]ead 被展开放行"
rm -rf "$GW"
rm -f "$KB"
# 集成：不合规时不启动、不写账本、不留输出
n0=$(wc -l < "$CODEV_LEDGER" | tr -d ' ')
r=$(codev_bg_sandboxed pi sh -c 'echo SHOULD-NOT-RUN' --exclude-tools edit,write 2>&1)
case "$r" in *"⛔ pi 未启动"*"只读参数不合规"*) ok "sandboxed：pi 旧写法 → ⛔ 未启动";; *) bad "sandboxed 未拦 pi 旧写法" "$r";; esac
case "$r" in *SHOULD-NOT-RUN*|*"▶"*) bad "被拦后仍启动了" "$r";; *) ok "被拦后没有启动";; esac
r=$(codev_bg_native gemini sh -c 'echo SHOULD-NOT-RUN' --approval-mode yolo 2>&1)
case "$r" in *"⛔ gemini 未启动"*"放行类参数"*) ok "native：gemini yolo → ⛔ 未启动";; *) bad "native 未拦 yolo" "$r";; esac
[ "$(wc -l < "$CODEV_LEDGER" | tr -d ' ')" = "$n0" ] && ok "被拦的调用不写账本" || bad "被拦的调用写了账本"
[ -s "$CODEV_DIR/codev-out-gemini.txt" ] && bad "被拦后留下输出" || ok "被拦后输出文件为空"

echo "48. 2026-11-25 两月使用审计回流：开场白后限流、超时过载、Claude 重置时间、UTF-8 清洗、归档防串轮与 worktree 落主仓、子 agent 计量告警"
# 48a kimi/grok 先吐开场白到 stdout、中途撞限流以 rc=1 退出 → quota（而非 error）；gemini 持续 503 撞超时且零正文 → quota
mk kimi "• 我先读 spec 全文和核实清单涉及的代码文件。
" "error: failed to run prompt: provider.auth_error: 403 You've reached your 5-hour usage limit. Your quota will reset when the current 5-hour window ends."
r=$(report kimi 1)
case "$r" in *"⛔ kimi 额度"*5-hour*) ok "kimi 开场白 + stderr 限流 rc=1 → ⛔ quota";; *) bad "kimi 开场白限流漏判" "$r";; esac
case "$(tail -n1 "$CODEV_LEDGER" | cut -f5,12)" in "quota	重置 current 5-hour window ends") ok "kimi 5h 窗口写入账本备注";; *) bad "kimi 备注错" "$(tail -n1 "$CODEV_LEDGER")";; esac
mk grok "我先按核实清单把 spec 和对应后端实现对上，再只针对和 v0 不一致或没覆盖的地方给出挑战。" "Error: You’ve reached your free Grok Build usage limit for now."
[ "$(codev_classify grok 1 "$CODEV_DIR/codev-out-grok.txt" "$CODEV_DIR/codev-err-grok.txt")" = quota ] && ok "grok 开场白 + stderr 限流 rc=1 → quota" || bad "grok 开场白限流漏判"
# 若已有评审结论标记且 rc=1，仍保留 error 不误判
mk kimi "## A. 已查证
- P1 auth.py:12" "error: unexpected EOF"
[ "$(codev_classify kimi 1 "$CODEV_DIR/codev-out-kimi.txt" "$CODEV_DIR/codev-err-kimi.txt")" = error ] && ok "已有评审结论但 rc=1 → 仍为 error" || bad "有结论 rc=1 分类错"
# gemini 内部重试 10 次 high demand 直至撞 124 超时且零正文 → quota + 备注超时前持续过载
mk gemini "" "    at async GeminiClient.processTurn (file:///x.js:1:1)
Attempt 10 failed: This model is currently experiencing high demand. Spikes in demand are usually temporary. Please try again later.. Max attempts reached"
r=$(report gemini 124)
case "$r" in *"⛔ gemini 额度"*"high demand"*) ok "gemini 503 重试撞 124 超时 → ⛔ quota";; *) bad "gemini 超时过载未归 quota" "$r";; esac
case "$(tail -n1 "$CODEV_LEDGER" | cut -f5,12)" in "quota	"*"超时前持续过载/限流"*) ok "账本备注标明超时前持续过载";; *) bad "超时过载备注缺失" "$(tail -n1 "$CODEV_LEDGER")";; esac
# 普通无过载的 124 仍是 timeout
mk gemini "" "Error: socket hang up"
[ "$(codev_classify gemini 124 "$CODEV_DIR/codev-out-gemini.txt" "$CODEV_DIR/codev-err-gemini.txt")" = timeout ] && ok "非限流的 124 仍为 timeout" || bad "普通超时误判"

# 48b Claude Code 无 at 的 resets <time> 重置时间提取 + 跨时段恢复备注
codev_prepare_call self >/dev/null
: > "$CODEV_DIR/codev-out-self.txt"
printf '%s\n' "API Error: Request rejected (429) · Claude Code: You've hit your 5-hour limit · resets 12:10am (Asia/Taipei) (error type rate_limit, HTTP 429)" > "$CODEV_DIR/codev-err-self.txt"
CODEV_T0=$(( $(date +%s) - 18000 )) report self 1 >/dev/null
case "$(tail -n1 "$CODEV_LEDGER" | cut -f5,12)" in "quota	重置 12:10am (Asia/Taipei); 跨时段恢复") ok "Claude 无 at 的 resets 时间与跨时段恢复均写入备注";; *) bad "Claude 重置时间或跨时段备注错" "$(tail -n1 "$CODEV_LEDGER")";; esac

# 48c codev_tsv_append 非法 UTF-8 字节清洗（复现 10/31 全角右括号吞首字节残留 \xbc\x89）
export CODEV_OPINIONS="$CODEV_DIR/utf8-opinions.tsv"
bad_bytes=$(printf '见 spec 回流（\xbc\x89')
codev_opinion_add ntms utf8-doc 1 claude m 判断 r1-check-01 采纳 P1 "$bad_bytes" "编排器亲验" >/dev/null 2>&1
python3 -c 'import sys; open(sys.argv[1], encoding="utf-8").read()' "$CODEV_OPINIONS" 2>/dev/null \
  && ok "含残损字节的写入落盘后仍是合法 UTF-8" || bad "opinions.tsv 仍写入非法 UTF-8"
case "$(codev_opinions r1-check-01 ntms utf8-doc 1)" in *"可进执行清单"*) ok "清洗后 codev_opinions 正常回放";; *) bad "清洗后回放异常";; esac

# 48d codev_archive：多轮复用会话目录自动过滤未重跑 agent、支持阶段标签、worktree 落主仓库根
AR48=$(mktemp -d "${TMPDIR:-/tmp}/codevar48.XXXXXX"); CDIR48=$(mktemp -d "${TMPDIR:-/tmp}/codevc48.XXXXXX")
WT48=$(mktemp -d "${TMPDIR:-/tmp}/codevwt48.XXXXXX"); rm -rf "$WT48"
(
  export CODEV_DIR="$CDIR48"
  cd "$AR48" && git init -q && git config user.email t@t && git config user.name t && echo a > a.txt && git add a.txt && git commit -qm init
  codev_prepare_call codex >/dev/null; printf 'r1 codex' > "$CDIR48/codev-out-codex.txt"; printf 'p1' > "$CDIR48/codev-prompt-codex.txt"
  codev_prepare_call reasonix >/dev/null; printf 'r1 rx' > "$CDIR48/codev-out-reasonix.txt"; printf 'prx' > "$CDIR48/codev-prompt-reasonix.txt"
  codev_archive doc48 1 >/dev/null || exit 11
  # 第 2 轮只重跑了 codex，reasonix 留在会话目录未动
  codev_prepare_call codex >/dev/null; printf 'r2 codex' > "$CDIR48/codev-out-codex.txt"
  codev_archive doc48 2 >/dev/null || exit 12
  # 同轮幂等重复调用仍成功
  codev_archive doc48 2 >/dev/null || exit 13
  [ -f "$AR48/.superpowers/codev/doc48/r1/codev-out-reasonix.txt" ] || exit 14
  [ -f "$AR48/.superpowers/codev/doc48/r2/codev-out-codex.txt" ] || exit 15
  [ ! -e "$AR48/.superpowers/codev/doc48/r2/codev-out-reasonix.txt" ] || exit 16
  # 没有任何新输出就归档第 3 轮 → 拒绝把旧文件原样拷成新轮次
  if codev_archive doc48 3 >/dev/null 2>&1; then exit 17; fi
  # 受控阶段标签：r2-post / 3-check / challenge 放行，非法后缀拒收
  codev_prepare_call check >/dev/null; printf 'post check' > "$CDIR48/codev-out-check.txt"
  codev_archive doc48 r2-post >/dev/null || exit 18
  [ -f "$AR48/.superpowers/codev/doc48/r2-post/codev-out-check.txt" ] && [ ! -e "$AR48/.superpowers/codev/doc48/r2-post/codev-out-codex.txt" ] || exit 19
  codev_prepare_call codex >/dev/null; printf 'chal' > "$CDIR48/codev-out-codex.txt"
  codev_archive doc48 challenge >/dev/null && [ -f "$AR48/.superpowers/codev/doc48/challenge/codev-out-codex.txt" ] || exit 20
  if codev_archive doc48 r2-evil >/dev/null 2>&1; then exit 21; fi
  # linked worktree 下归档落主仓库根，删 worktree 后归档仍在
  git worktree add -q "$WT48" -b wt48 >/dev/null 2>&1
  cd "$WT48" && codev_prepare_call codex >/dev/null && printf 'wt out' > "$CDIR48/codev-out-codex.txt"
  codev_archive wt-slug 1 >/dev/null || exit 22
  cd "$AR48" && git worktree remove --force "$WT48" >/dev/null 2>&1
  [ -f "$AR48/.superpowers/codev/wt-slug/r1/codev-out-codex.txt" ] || exit 23
); rc=$?
[ "$rc" = 0 ] && ok "codev_archive：跨轮防残留 + 同轮幂等 + 空变更拒归档 + 阶段后缀 + worktree 落主仓库根" || bad "codev_archive 48d 失败（exit=$rc）"
rm -rf "$AR48" "$CDIR48" "$WT48"

# 48e self/check 成功但未传 CODEV_TOKENS 时附 ⚠️ 警告；round_trend 检测第 3 轮起 P1 反弹
codev_prepare_call check >/dev/null; mk check "## 必须修
- x" ""
r=$(unset CODEV_TOKENS_check; report check 0)
case "$r" in *"✔ check 完成"*"⚠️ 未传有效 CODEV_TOKENS_check"*) ok "check 漏传 token 时 ✔ 后附告警";; *) bad "check 漏传 token 未告警" "$r";; esac
export CODEV_FINDINGS="$CODEV_DIR/f48.tsv"
codev_finding_add ntms reb48 1 codex m r1-1 P1 A 采纳 成立 独家 a >/dev/null
codev_finding_add ntms reb48 2 codex m r2-1 P2 A 采纳 成立 独家 b >/dev/null
codev_finding_add ntms reb48 3 codex m r3-1 P1 A 采纳 成立 独家 c >/dev/null
case "$(codev_round_trend ntms reb48)" in *"检测到第 3 轮起 P1 反弹"*) ok "round_trend 检出第 3 轮 P1 反弹并提示按章节冻结";; *) bad "round_trend 未报 P1 反弹" "$(codev_round_trend ntms reb48)";; esac

echo "49. 新增 dsh external agent：只读 patch 生成与守卫 + NDJSON 解包计量 + MISSING_CREDENTIAL/429 分类 + probe"
# 49a codev_dsh_patch_file 写出 0600 补丁且重写保留 0600，codev_dsh_patch_file_ok 校验严格闭合
DP=$(codev_dsh_patch_file)
[ -f "$DP" ] && [ "$(stat -f %Lp "$DP" 2>/dev/null || stat -c %a "$DP")" = 600 ] \
  && ok "codev_dsh_patch_file 写出 0600 只读补丁" || bad "dsh 补丁未写出或权限不是 0600" "$DP"
chmod 644 "$DP"; DP2=$(codev_dsh_patch_file)
[ "$(stat -f %Lp "$DP2" 2>/dev/null || stat -c %a "$DP2")" = 600 ] \
  && ok "dsh 补丁重写后仍 0600" || bad "dsh 补丁重写后权限不是 0600"
ro_ok dsh env DSH_PERMISSION_MODE=read-only dsh --profile headless --patch "$DP" --json -- PROMPT
ro_ok dsh dsh headless "--patch=$DP" --json PROMPT
ro_ok dsh dsh --profile headless --patch "$DP" --json -- "评审里提到 --yolo 与 --patch 的风险"
ro_ok dsh dsh --profile headless --patch "$DP" --json -- --patch /tmp/not-a-patch
ro_bad dsh env DSH_PERMISSION_MODE=danger-full-access dsh --profile headless --patch "$DP" --json -- PROMPT
ro_bad dsh env DSH_PERMISSION_MODE=workspace-write dsh --profile headless --patch "$DP" --json -- PROMPT
ro_bad dsh dsh plugin --profile headless add foo
ro_bad dsh dsh --profile web --patch "$DP" --json -- PROMPT
ro_bad dsh dsh tui --patch "$DP" --json -- PROMPT
ro_bad dsh dsh --patch "$DP" --json -- PROMPT
ro_bad dsh dsh --profile headless --json -- PROMPT
ro_bad dsh dsh --profile headless --patch "$DP" --patch "$DP" --json -- PROMPT
ro_bad dsh dsh --profile headless --patch ./codev-dsh-readonly.patch.yml --json -- PROMPT
ro_bad dsh dsh --profile headless --patch "$DP" --from-default-profile web --json -- PROMPT
ro_bad dsh dsh --profile headless --patch "$DP" --session-id session-1 --json -- PROMPT
ro_bad dsh dsh --profile headless --patch "$DP" --dump-config
ro_bad dsh dsh --profile headless --patch "$DP" --yolo -- PROMPT
ro_bad dsh sh -c true --profile headless --patch "$DP"

DBAD="$CODEV_DIR/dsh-bad.patch.yml"
# 含 !!js / workspace-write / danger-full-access / insert: 均拒
printf '%s\n' '- id: sandbox-policy' '  config:' '    mode: read-only' '- id: approval' '  config:' '    policy: never' '- id: tool-bash' '  disabled: !!js true' '- id: tool-pwsh' '  disabled: true' '- id: tool-jobs' '  disabled: true' '- id: tool-web' '  disabled: true' > "$DBAD"
ro_bad dsh dsh --profile headless --patch "$DBAD" --json -- PROMPT
printf '%s\n' '- id: sandbox-policy' '  config:' '    mode: workspace-write' '- id: approval' '  config:' '    policy: never' '- id: tool-bash' '  disabled: true' '- id: tool-pwsh' '  disabled: true' '- id: tool-jobs' '  disabled: true' '- id: tool-web' '  disabled: true' > "$DBAD"
ro_bad dsh dsh --profile headless --patch "$DBAD" --json -- PROMPT
printf '%s\n' '- id: sandbox-policy' '  config:' '    mode: read-only' '# danger-full-access' > "$DBAD"
ro_bad dsh dsh --profile headless --patch "$DBAD" --json -- PROMPT
printf '%s\n' 'insert:' '- id: tool-bash' '  disabled: false' > "$DBAD"
ro_bad dsh dsh --profile headless --patch "$DBAD" --json -- PROMPT
# 缺 mode: read-only / policy: never / disabled: false / 重复覆盖均拒
printf '%s\n' '- id: approval' '  config:' '    policy: never' '- id: tool-bash' '  disabled: true' '- id: tool-pwsh' '  disabled: true' '- id: tool-jobs' '  disabled: true' '- id: tool-web' '  disabled: true' > "$DBAD"
ro_bad dsh dsh --profile headless --patch "$DBAD" --json -- PROMPT
printf '%s\n' '- id: sandbox-policy' '  config:' '    mode: read-only' '- id: approval' '  config:' '    policy: ask' '- id: tool-bash' '  disabled: true' '- id: tool-pwsh' '  disabled: true' '- id: tool-jobs' '  disabled: true' '- id: tool-web' '  disabled: true' > "$DBAD"
ro_bad dsh dsh --profile headless --patch "$DBAD" --json -- PROMPT
printf '%s\n' '- id: sandbox-policy' '  config:' '    mode: read-only' '- id: approval' '  config:' '    policy: never' '- id: tool-bash' '  disabled: false' '- id: tool-pwsh' '  disabled: true' '- id: tool-jobs' '  disabled: true' '- id: tool-web' '  disabled: true' > "$DBAD"
ro_bad dsh dsh --profile headless --patch "$DBAD" --json -- PROMPT
printf '%s\n' '- id: sandbox-policy' '  config:' '    mode: read-only' '- id: approval' '  config:' '    policy: never' '- id: tool-bash' '  disabled: true' '- id: tool-pwsh' '  disabled: true' '- id: tool-jobs' '  disabled: true' '- id: tool-web' '  disabled: true' '- id: tool-bash' '  disabled: false' > "$DBAD"
ro_bad dsh dsh --profile headless --patch "$DBAD" --json -- PROMPT
rm -f "$DBAD"

# 49b dsh --json NDJSON 多步解包、token 累加与 reasoning stderr 降噪
codev_prepare_call dsh >/dev/null
cat > "$CODEV_DIR/codev-out-dsh.txt" <<'DSH_OK_JSON'
{"type":"session","sessionId":"session-dsh-ok","cwd":"/tmp/r"}
{"type":"status","phase":"turn_start","turn":1}
{"type":"status","phase":"step_start","turn":1,"step":1}
{"type":"tool_call","callId":"c1","tool":"read","input":{"file_path":"a.txt"}}
{"type":"tool_result","callId":"c1","status":"completed","result":"hello"}
{"type":"status","phase":"step_end","turn":1,"step":1,"usage":{"inputTokens":1200,"outputTokens":50,"totalTokens":1250}}
{"type":"status","phase":"step_start","turn":1,"step":2}
{"type":"text","text":"### A. 已查证\n- 无问题 PASS"}
{"type":"status","phase":"step_end","turn":1,"step":2,"usage":{"inputTokens":1300,"outputTokens":75,"totalTokens":1375}}
{"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"completed"}}
{"type":"final","text":"### A. 已查证\n- 无问题 PASS"}
DSH_OK_JSON
printf '%s\n' 'dsh: reasoning:' 'let me think about step 1...' > "$CODEV_DIR/codev-err-dsh.txt"
CODEV_MODEL_dsh=deepseek-flash r=$(report dsh 0)
case "$r" in *"✔ dsh 完成 exit=0"*"tokens 2625"*) ok "dsh NDJSON 解包并累加多步 tokens=2625";; *) bad "dsh 解包/计量失败" "$r";; esac
case "$r" in *"stderr 含错误行"*) bad "dsh: reasoning: 误报为错误行" "$r";; *) ok "dsh: reasoning: 不触发 stderr 错误警告";; esac
[ "$(cat "$CODEV_DIR/codev-out-dsh.txt")" = "### A. 已查证
- 无问题 PASS" ] && ok "dsh 正文已解包还原" || bad "dsh 正文解包错误" "$(cat "$CODEV_DIR/codev-out-dsh.txt")"
r_idem=$(CODEV_MODEL_dsh=deepseek-flash report dsh 0)
case "$r_idem" in *"✔ dsh 完成"*"tokens 2625"*) ok "dsh 重复 report 幂等通过";; *) bad "dsh 重复 report 异常" "$r_idem";; esac

# 49c MISSING_CREDENTIAL → auth（不被 unwrap_rc=11 降级为 error），429 → quota，pre-turn error → error
codev_prepare_call dsh >/dev/null
cat > "$CODEV_DIR/codev-out-dsh.txt" <<'DSH_AUTH_JSON'
{"type":"session","sessionId":"session-dsh-auth","cwd":"/tmp/r"}
{"type":"status","phase":"turn_start","turn":1}
{"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"error","error":{"code":"MISSING_CREDENTIAL","message":"llm-deepseek: no API key"}}}
{"type":"final","text":""}
DSH_AUTH_JSON
printf '%s\n' 'dsh: MISSING_CREDENTIAL: llm-deepseek: no API key' > "$CODEV_DIR/codev-err-dsh.txt"
r_auth=$(CODEV_MODEL_dsh=deepseek-flash report dsh 1)
case "$r_auth" in *"⛔ dsh 鉴权失败"*) ok "dsh MISSING_CREDENTIAL 归为 auth（未降级为 error）";; *) bad "dsh MISSING_CREDENTIAL 分类错" "$r_auth";; esac

codev_prepare_call dsh >/dev/null
cat > "$CODEV_DIR/codev-out-dsh.txt" <<'DSH_429_JSON'
{"type":"session","sessionId":"session-dsh-429","cwd":"/tmp/r"}
{"type":"status","phase":"turn_start","turn":1}
{"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"error","error":{"code":"RATE_LIMIT","message":"429 Too Many Requests"}}}
{"type":"final","text":""}
DSH_429_JSON
printf '%s\n' 'dsh: RATE_LIMIT: 429 Too Many Requests' > "$CODEV_DIR/codev-err-dsh.txt"
r_429=$(CODEV_MODEL_dsh=deepseek-flash report dsh 1)
case "$r_429" in *"⛔ dsh 额度"*) ok "dsh 429 归为 quota（未降级为 error）";; *) bad "dsh 429 分类错" "$r_429";; esac

codev_prepare_call dsh >/dev/null
printf '%s\n' '{"type":"error","message":"unknown option --bad"}' > "$CODEV_DIR/codev-out-dsh.txt"
printf '%s\n' "dsh: unknown option '--bad'" > "$CODEV_DIR/codev-err-dsh.txt"
r_pre=$(CODEV_MODEL_dsh=deepseek-flash report dsh 1)
case "$r_pre" in *"⚠️ dsh 非零退出"*) ok "dsh pre-turn error 归为 error";; *) bad "dsh pre-turn error 分类错" "$r_pre";; esac

# 49d codev_probe 探测 dsh
r_pr=$(PATH=/nonexistent codev_probe 2>/dev/null)
case "$r_pr" in *"MISS dsh"*|*"OK   dsh"*) ok "probe 列出 dsh";; *) bad "probe 没列 dsh" "$r_pr";; esac

echo "50. 2026-12-30 使用审计修复：500MB 闸门与精确退化原因 + 子 shell PATH 补全/127 + report 默认参 + 限流/鉴权归类 + dsh --json 守卫 + model/cached/AGY 计量 + P0/column 校验"
# 50a CODEV_MAX_COPY_KB 默认 512000 与退化具体原因透传
r=$(unset CODEV_MAX_COPY_KB; source "$LIB" 2>/dev/null; echo "$CODEV_MAX_COPY_KB")
[ "$r" = 512000 ] && ok "CODEV_MAX_COPY_KB 默认 512000" || bad "CODEV_MAX_COPY_KB 默认错误" "$r"

REPO50=$(mktemp -d -t codev50.XXXXXX)
FB50=$(mktemp -d -t codev50bin.XXXXXX)
( cd "$REPO50" && git init -q && git config user.email t@t && git config user.name t \
  && head -c 200000 /dev/zero | tr '\0' 'x' > big50.txt && git add -A && git commit -qm i >/dev/null )
printf '#!/bin/sh\necho "### A. 已查证\n- PASS"\n' > "$FB50/reasonix"
chmod +x "$FB50/reasonix"
r_deg=$( cd "$REPO50" && PATH="$FB50:$PATH" CODEV_MAX_COPY_KB=50 codev_bg_sandboxed reasonix reasonix --permission-mode read-only -p hi 2>&1 )
case "$r_deg" in *"没有代码视野（工作区体积 "*"超闸门 50KB）"*) ok "超闸门退化附精确原因";; *) bad "超闸门退化未附精确原因" "$r_deg";; esac

# 50b codev_augment_subshell_path 不改父 shell PATH 且在子 shell 增量补全 + 保留既有优先序；rc=127 打印提示
OLD_P50="$PATH"
codev_prepare_call check >/dev/null; printf 'line1\n' > "$CODEV_DIR/codev-err-check.txt"
r_127=$(codev_report check 127 2>&1)
case "$r_127" in *"命令或依赖未找到（exit=127"*) ok "exit=127 打印 PATH 排查提示";; *) bad "exit=127 未提示 PATH" "$r_127";; esac
( cd "$REPO50" && PATH="/bin:/usr/bin:$PATH" CODEV_EXTRA_PATHS="$FB50" codev_bg_sandboxed reasonix env sh -c 'command -v reasonix' --permission-mode read-only -p hi >/dev/null 2>&1 )
EX50=$(mktemp -d -t codev50ex.XXXXXX)
printf '#!/bin/sh\necho from_extra\n' > "$EX50/mytool50"
printf '#!/bin/sh\necho from_primary\n' > "$FB50/mytool50"
chmod +x "$EX50/mytool50" "$FB50/mytool50"
r_path=$( ( PATH="$FB50:/usr/bin:/bin"; CODEV_EXTRA_PATHS="$EX50"; codev_augment_subshell_path; mytool50 ) )
[ "$r_path" = "from_primary" ] && ok "子 shell PATH 补全保留用户前置优先级" || bad "子 shell PATH 覆盖前置优先级" "$r_path"
r_path2=$( ( PATH="/usr/bin:/bin"; CODEV_EXTRA_PATHS="$EX50"; codev_augment_subshell_path; command -v mytool50 ) )
[ "$r_path2" = "$EX50/mytool50" ] && ok "子 shell PATH 补全缺失目录" || bad "子 shell PATH 未补全缺失目录" "$r_path2"
[ "$PATH" = "$OLD_P50" ] && ok "父 shell PATH 未被污染" || bad "父 shell PATH 被修改" "$PATH"
rm -rf "$REPO50" "$FB50" "$EX50"

# 50c codev_report 省略 $2/$3 使用默认 rc=0 与 codev-err-$agent.txt
codev_prepare_call check >/dev/null
printf '## 已查证\n- ok\n' > "$CODEV_DIR/codev-out-check.txt"
r_om=$(CODEV_TOKENS_check=500 codev_report check 2>&1)
case "$r_om" in *"✔ check 完成 exit=0"*"tokens 500"*) ok "codev_report 省略 rc/err 默认生效";; *) bad "codev_report 省略参数失败" "$r_om";; esac

# 50d Free Tier retry-in 限流、OAuth 过期与 kimi provider.auth_error 分类
codev_prepare_call gemini >/dev/null
printf '%s\n' 'You have reached your Free Tier rate limit for gemini. Please retry in 23s.' > "$CODEV_DIR/codev-err-gemini.txt"
r_ft=$(report gemini 1)
case "$r_ft" in *"⛔ gemini 额度"*"Please retry in 23s"*) ok "Free Tier retry in 归 quota 并识别重试提示";; *) bad "Free Tier 分类错" "$r_ft";; esac
( tail -n 1 "$CODEV_LEDGER" | grep -q '重置 23s' ) && ok "账本记入 重置 23s" || bad "账本漏 重置 23s" "$(tail -n 1 "$CODEV_LEDGER")"

codev_prepare_call pi >/dev/null
printf '%s\n' 'Error: OAuth refresh failed for deepseek: token expired, please re-authenticate' > "$CODEV_DIR/codev-err-pi.txt"
r_oa=$(report pi 1)
case "$r_oa" in *"⛔ pi 鉴权失败"*) ok "OAuth refresh failed 归 auth";; *) bad "OAuth 分类错" "$r_oa";; esac

codev_prepare_call kimi >/dev/null
printf '%s\n' 'Error: provider.auth_error - Upgrade your plan; account does not have access to model' > "$CODEV_DIR/codev-err-kimi.txt"
r_ka=$(report kimi 1)
case "$r_ka" in *"⛔ kimi 鉴权失败"*) ok "kimi provider.auth_error 归 auth";; *) bad "kimi auth_error 分类错" "$r_ka";; esac

# 50e dsh 缺少 --json 必须被 codev_readonly_argv_check 拒绝
ro_bad dsh dsh --profile headless --patch "$DP" -- PROMPT

# 50f JSON / NDJSON model 与 cached_tokens 抽取及 codev_model_of / codev_metric
codev_prepare_call codebuddy >/dev/null
cat > "$CODEV_DIR/codev-out-codebuddy.txt" <<'CB50_JSON'
[{"type":"assistant","message":{"model":"hy4flash-free"}},{"type":"result","subtype":"success","is_error":false,"result":"### A. 已查证\n- PASS","usage":{"input_tokens":100,"cache_read_input_tokens":40,"output_tokens":20},"total_cost_usd":0}]
CB50_JSON
r_cb50=$(unset CODEV_MODEL_codebuddy; report codebuddy 0)
case "$r_cb50" in *"✔ codebuddy 完成"*"tokens 120"*"0.000 USD"*) ok "codebuddy 解包 tokens/0 cost";; *) bad "codebuddy 解包异常" "$r_cb50";; esac
[ "$(codev_metric codebuddy model)" = "hy4flash-free" ] && ok "codev_metric model 抽取 hy4flash-free" || bad "codev_metric model 错" "$(codev_metric codebuddy model)"
[ "$(codev_metric codebuddy cached_tokens)" = "40" ] && ok "codev_metric cached_tokens=40" || bad "cached_tokens 错" "$(codev_metric codebuddy cached_tokens)"
[ "$(unset CODEV_MODEL_codebuddy; codev_model_of codebuddy)" = "hy4flash-free" ] && ok "codev_model_of 回填 metrics 模型" || bad "codev_model_of 回填错" "$(unset CODEV_MODEL_codebuddy; codev_model_of codebuddy)"
[ "$(CODEV_MODEL_codebuddy=custom-cb codev_model_of codebuddy)" = "custom-cb" ] && ok "CODEV_MODEL 优先于 metrics" || bad "CODEV_MODEL 优先级错"

codev_prepare_call dsh >/dev/null
cat > "$CODEV_DIR/codev-out-dsh.txt" <<'DSH50_JSON'
{"type":"session","sessionId":"s50","model":"deepseek-flash"}
{"type":"status","phase":"step_end","turn":1,"step":1,"usage":{"inputTokens":200,"outputTokens":30,"cachedTokens":80}}
{"type":"status","phase":"turn_end","turn":1,"reason":{"kind":"completed"}}
{"type":"final","text":"### A. 已查证\n- PASS"}
DSH50_JSON
r_dsh50=$(unset CODEV_MODEL_dsh; report dsh 0)
[ "$(codev_metric dsh model)" = "deepseek-flash" ] && ok "dsh NDJSON 抽取 model" || bad "dsh model 错" "$(codev_metric dsh model)"
[ "$(codev_metric dsh cached_tokens)" = "80" ] && ok "dsh NDJSON 抽取 cachedTokens" || bad "dsh cached_tokens 错" "$(codev_metric dsh cached_tokens)"

# 50g CODEV_AGY_CONV_<agent> 从 Antigravity transcript.jsonl 去重提取 tokens 与 model
AGY50=$(mktemp -d -t agy50.XXXXXX)
mkdir -p "$AGY50/conv-uuid-50/.system_generated/logs"
cat > "$AGY50/conv-uuid-50/.system_generated/logs/transcript.jsonl" <<'AGY50_TX'
{"type":"PLANNER_RESPONSE","step_index":0,"input_tokens":100,"cache_read_tokens":50,"output_tokens":10,"model":"gemini-3-pro"}
{"type":"PLANNER_RESPONSE","step_index":0,"input_tokens":100,"cache_read_tokens":50,"output_tokens":25,"model":"gemini-3-pro"}
{"type":"PLANNER_RESPONSE","step_index":1,"input_tokens":200,"cache_creation_tokens":30,"output_tokens":45,"model":"gemini-3-pro"}
AGY50_TX
codev_prepare_call check >/dev/null
printf '## 已查证\n- PASS\n' > "$CODEV_DIR/codev-out-check.txt"
r_agy50=$(unset CODEV_TOKENS_check CODEV_MODEL_check; CODEV_AGY_BRAIN_DIR="$AGY50" CODEV_AGY_CONV_check="conv-uuid-50" codev_report check 0 2>&1)
case "$r_agy50" in *"tokens 450"*) ok "CODEV_AGY_CONV 抽取去重 tokens 450";; *) bad "CODEV_AGY_CONV tokens 错" "$r_agy50";; esac
r_agym50=$(unset CODEV_MODEL_check; CODEV_AGY_BRAIN_DIR="$AGY50" CODEV_AGY_CONV_check="conv-uuid-50" codev_model_of check)
[ "$r_agym50" = "gemini-3-pro" ] && ok "CODEV_AGY_CONV 回填 model" || bad "CODEV_AGY_CONV model 错" "$r_agym50"
rm -rf "$AGY50"

# 50h codev_finding_add 校验 severity(P0..P3) 与 column(A|B)，round_trend/stats 纳入 P0
SAVED_FIN50="$CODEV_FINDINGS"
export CODEV_FINDINGS="$CODEV_DIR/f50.tsv"
codev_finding_add ntms doc50 1 codex gpt-6 r1-01 P4 A 采纳 成立 独家 bad_sev 2>/dev/null && bad "非法 severity P4 未被拒" || ok "finding_add 拒收 P4"
codev_finding_add ntms doc50 1 codex gpt-6 r1-02 P1 C 采纳 成立 独家 bad_col 2>/dev/null && bad "非法 column C 未被拒" || ok "finding_add 拒收 C 栏"
codev_finding_add ntms doc50 1 codex gpt-6 r1-03 P0 A 采纳 成立 独家 p0_bug 2>/dev/null && ok "finding_add 放行 P0" || bad "finding_add 拒收 P0"
codev_finding_add ntms doc50 2 codex gpt-6 r2-01 P2 B 驳回 不成立 共同 p2_item 2>/dev/null
codev_finding_add ntms doc50 3 codex gpt-6 r3-01 P0 A 采纳 成立 独家 p0_reb 2>/dev/null
r_st50=$(codev_stats ntms)
case "$r_st50" in *"P1 2/2  独家成立 2"*) ok "codev_stats 计入 P0";; *) bad "codev_stats 漏计 P0" "$r_st50";; esac
r_tr50=$(codev_round_trend ntms doc50)
case "$r_tr50" in *"r1   发现   1 ｜ 声称 P1  1 ｜ 亲验成立 P1  1"*"检测到第 3 轮起 P1 反弹"*) ok "codev_round_trend 计入 P0 并检出 P0 反弹";; *) bad "codev_round_trend 漏计 P0" "$r_tr50";; esac
export CODEV_FINDINGS="$SAVED_FIN50"

echo "51. MySkill C-1..C-4 增补门禁：ANSI CSI 剥离 + 402/弯引号/短输出/0.000? + probe 冷却标注 + -t0/-model 回退 + dest_dir/.archive-state.json + codex approval_policy=never"
# 51a C-1: opencode ANSI CSI 剥离 + pi/reasonix 402: / status 402: + grok 弯引号 You’ve + 短输出检查 + 0.000 ? 抑制
codev_prepare_call opencode >/dev/null
printf '\033[0m\n> plan · gemini-4-neon\n\033[0m\n\033[91m\033[1mError: \033[0mYou exceeded your current quota, please check your plan.\n' > "$CODEV_DIR/codev-err-opencode.txt"
r_ansi=$(codev_err_lines "$CODEV_DIR/codev-err-opencode.txt" opencode)
case "$r_ansi" in *$'\033'*) bad "codev_err_lines 残留 ANSI 转义" "$r_ansi";; *"Error: You exceeded your current quota"*) ok "opencode ANSI CSI 已剥离并提取 Error 行";; *) bad "opencode ANSI 剥离后漏提取" "$r_ansi";; esac
r_op51=$(report opencode 1)
case "$r_op51" in *$'\033'*) bad "codev_report 输出残留 ANSI" "$r_op51";; *"⛔ opencode 额度"*"Error: You exceeded"*) ok "opencode ANSI 错误归 quota 且输出干净";; *) bad "opencode ANSI 归类错" "$r_op51";; esac

codev_prepare_call pi >/dev/null
printf '%s\n' '402: {"message":"Insufficient Balance","type":"insufficient_balance_error"}' > "$CODEV_DIR/codev-err-pi.txt"
r_pi402=$(report pi 1)
case "$r_pi402" in *"⛔ pi 额度"*"402:"*) ok "pi 402: 归 quota 并保留错误行";; *) bad "pi 402: 归类错" "$r_pi402";; esac

codev_prepare_call reasonix >/dev/null
printf '%s\n' '错误： deepseek-pro: status 402: {"error":{"message":"Insufficient Balance"}}' > "$CODEV_DIR/codev-err-reasonix.txt"
cat > "$CODEV_DIR/codev-metrics-reasonix.json" <<'M51_ZERO'
{"prompt_tokens":0,"completion_tokens":0,"cost":0,"currency":"","cost_complete":false,"duration_ms":848,"outcome":"error_during_execution"}
M51_ZERO
[ -z "$(codev_metric reasonix cost)" ] && ok "codev_metric 抑制 0.000 ? 占位噪声" || bad "0.000 ? 未抑制" "$(codev_metric reasonix cost)"
printf '%s\n' '{"prompt_tokens":10,"completion_tokens":5,"cost":0,"currency":"USD"}' > "$CODEV_DIR/codev-metrics-pi.json"
[ "$(codev_metric pi cost)" = "0.000 USD" ] && ok "codev_metric 保留已知币种 0.000 USD" || bad "0.000 USD 被误抑制" "$(codev_metric pi cost)"
printf '%s\n' '{"prompt_tokens":10,"completion_tokens":5,"cost":0.5,"currency":""}' > "$CODEV_DIR/codev-metrics-pi.json"
[ "$(codev_metric pi cost)" = "0.500 ?" ] && ok "codev_metric 保留非零未知币种 0.500 ?" || bad "0.500 ? 被误抑制" "$(codev_metric pi cost)"
r_rx402=$(report reasonix 1)
case "$r_rx402" in *"0.000 ?"*) bad "report 输出含 0.000 ?" "$r_rx402";; *"⛔ reasonix 额度"*"status 402:"*) ok "reasonix status 402: 归 quota 且无 0.000 ?";; *) bad "reasonix status 402: 归类错" "$r_rx402";; esac

codev_prepare_call grok >/dev/null
printf '%s\n' 'You’ve reached your free Grok Build usage limit for now.' > "$CODEV_DIR/codev-out-grok.txt"
r_gk51=$(report grok 0)
case "$r_gk51" in *"⛔ grok 额度"*"You’ve reached"*) ok "grok 弯引号 You’ve 短 stdout 归 quota";; *) bad "grok 弯引号归类错" "$r_gk51";; esac

codev_prepare_call qoderclicn >/dev/null
printf '%s\n' 'getaddrinfo ENOTFOUND gateway.qoder.com.cn' > "$CODEV_DIR/codev-out-qoderclicn.txt"
r_qd51=$(report qoderclicn 0)
case "$r_qd51" in *"⚠️ qoderclicn 非零退出"*) ok "1 行网络报错 stdout 不误报 ✔";; *) bad "1 行网络报错误判" "$r_qd51";; esac

codev_prepare_call kimi >/dev/null
printf '%s\n' '正在读取当前仓库变更文件，马上开始评审分析。' > "$CODEV_DIR/codev-out-kimi.txt"
r_km51=$(report kimi 0)
case "$r_km51" in *"⚠️ 输出极短（仅 1 行"* ) ok "极短 1 行开场白附待核警告";; *) bad "极短 1 行开场白漏警告" "$r_km51";; esac
( tail -n 1 "$CODEV_LEDGER" | grep -q '短输出待核' ) && ok "极短输出账本记 短输出待核" || bad "账本漏 短输出待核" "$(tail -n 1 "$CODEV_LEDGER")"

codev_prepare_call kimi >/dev/null
printf '%s\n' '## 结论' '- PASS' > "$CODEV_DIR/codev-out-kimi.txt"
r_km_ok=$(report kimi 0)
case "$r_km_ok" in *"输出极短"*) bad "有效结论标记被误报极短" "$r_km_ok";; *"✔ kimi 完成"*) ok "含结论标记短输出不误警";; *) bad "含结论标记输出异常" "$r_km_ok";; esac

# 51b C-2: codev_probe active [冷却至 <target>] annotation
SAVED_LEDGER51="$CODEV_LEDGER"
export CODEV_LEDGER="$CODEV_DIR/ledger51.tsv"
BIN51=$(mktemp -d -t codev51bin.XXXXXX)
for ag51 in codex gemini pi grok; do
  printf '#!/bin/sh\nexit 0\n' > "$BIN51/$ag51"
  chmod +x "$BIN51/$ag51"
done
TS_NOW51=$(date +%Y-%m-%dT%H:%M)
TS_PAST51=$(python3 -c 'import datetime as dt; print((dt.datetime.now() - dt.timedelta(hours=3)).strftime("%Y-%m-%dT%H:%M"))')
cat > "$CODEV_LEDGER" <<LED51
${TS_NOW51}	s51	gemini	gemini-default	quota	1	10	100	0	-	-	重置 2h
${TS_NOW51}	s51	codex	gpt-5.4	quota	1	12	100	0	-	-	重置 90m
${TS_PAST51}	s51	pi	deepseek-v4-pro	quota	1	15	100	0	-	-	重置 1h
${TS_NOW51}	s51	grok	grok-default	quota	1	9	100	0	-	-	重置 2h
${TS_NOW51}	s51	grok	grok-default	ok	0	20	100	500	200	-	-
LED51
r_pb51=$(PATH="$BIN51:$PATH" codev_probe 2>/dev/null)
case "$r_pb51" in *"OK   gemini"*"[冷却至 "*) ok "probe gemini 活跃 quota 显示 [冷却至 ...]";; *) bad "probe gemini 漏冷却标注" "$r_pb51";; esac
case "$r_pb51" in *"OK   codex"*"[冷却至 "*) ok "probe codex 活跃 quota 显示 [冷却至 ...]";; *) bad "probe codex 漏冷却标注" "$r_pb51";; esac
line_pi51=$(printf '%s\n' "$r_pb51" | grep '^OK   pi' || true)
case "$line_pi51" in *"[冷却至"*) bad "已过期 quota 误标冷却" "$line_pi51";; *) ok "已过期 quota 不标冷却";; esac
line_gk51=$(printf '%s\n' "$r_pb51" | grep '^OK   grok' || true)
case "$line_gk51" in *"[冷却至"*) bad "后续 ok 已解除仍误标冷却" "$line_gk51";; *) ok "后续 ok 后不标冷却";; esac
rm -rf "$BIN51"
export CODEV_LEDGER="$SAVED_LEDGER51"

# 51c C-3: $CODEV_DIR/<agent>-t0 & $CODEV_DIR/<agent>-model fallback + env override + prepare_call cleanup
codev_prepare_call check >/dev/null
printf '%s\n' "$(( $(date +%s) - 35 ))" > "$CODEV_DIR/check-t0"
printf '%s\n' 'claude-sonnet-file' > "$CODEV_DIR/check-model"
printf '## 已查证\n- PASS\n' > "$CODEV_DIR/codev-out-check.txt"
r_fb51=$(unset CODEV_T0 CODEV_MODEL_check; CODEV_TOKENS_check=321 codev_report check 0 2>&1)
case "$r_fb51" in *"✔ check 完成 exit=0"*"用时 3"[567]"s"*"tokens 321"*) ok "CODEV_T0 缺省回退读取 <agent>-t0";; *) bad "check-t0 回退失败" "$r_fb51";; esac
( tail -n 1 "$CODEV_LEDGER" | grep -q '	check	claude-sonnet-file	ok	' ) && ok "<agent>-model 回退写入账本" || bad "<agent>-model 未入账" "$(tail -n 1 "$CODEV_LEDGER")"

codev_prepare_call check >/dev/null
printf '100\n' > "$CODEV_DIR/check-t0"
printf 'stale-file-model\n' > "$CODEV_DIR/check-model"
printf '## 已查证\n- PASS\n' > "$CODEV_DIR/codev-out-check.txt"
r_ov51=$(CODEV_T0=$(( $(date +%s) - 7 )) CODEV_MODEL_check=env-model-auth CODEV_TOKENS_check=111 codev_report check 0 2>&1)
case "$r_ov51" in *"用时 "[789]"s"*) ok "显式 CODEV_T0 优先于 <agent>-t0";; *) bad "CODEV_T0 优先级错" "$r_ov51";; esac
( tail -n 1 "$CODEV_LEDGER" | grep -q '	check	env-model-auth	ok	' ) && ok "显式 CODEV_MODEL 优先于 <agent>-model" || bad "CODEV_MODEL 优先级错" "$(tail -n 1 "$CODEV_LEDGER")"

printf 'default\n' > "$CODEV_DIR/qoderclicn-model"
[ "$(unset CODEV_MODEL_qoderclicn; codev_model_of qoderclicn)" = "qoderclicn-default" ] && ok "<agent>-model default 归一" || bad "<agent>-model default 未归一" "$(unset CODEV_MODEL_qoderclicn; codev_model_of qoderclicn)"

codev_prepare_call check >/dev/null
[ ! -e "$CODEV_DIR/check-t0" ] && [ ! -e "$CODEV_DIR/check-model" ] && ok "codev_prepare_call 清理陈旧 -t0 与 -model" || bad "prepare_call 未清理 -t0/-model"
[ "$(unset CODEV_MODEL_check; codev_model_of check)" = "unknown" ] && ok "清理后 check model 回到 unknown" || bad "清理后 check model 残留" "$(unset CODEV_MODEL_check; codev_model_of check)"

# 51d C-4: codev_archive <dest_dir>/.archive-state.json 跨 CODEV_DIR 会话持久化 + codex exec approval_policy=never
SAVED_CD51="$CODEV_DIR"
REPO51=$(mktemp -d -t codev51arch.XXXXXX)
CD51_1=$(mktemp -d -t codev51cd1.XXXXXX)
CD51_2=$(mktemp -d -t codev51cd2.XXXXXX)
( cd "$REPO51" && git init -q && git config user.email t@t && git config user.name t && echo x > a.txt && git add -A && git commit -qm i >/dev/null )

CODEV_DIR="$CD51_1"
codev_prepare_call codex >/dev/null
printf 'codex r1 output\n' > "$CD51_1/codev-out-codex.txt"
r_a1=$( cd "$REPO51" && CODEV_DIR="$CD51_1" codev_archive slug51 1 2>&1 )
DEST51="$REPO51/.superpowers/codev/slug51"
[ -f "$DEST51/r1/codev-out-codex.txt" ] && ok "session 1 归档 r1 成功" || bad "session 1 归档 r1 失败" "$r_a1"
[ -f "$DEST51/.archive-state.json" ] && [ ! -e "$CD51_1/.codev-archive-state.json" ] && [ ! -e "$DEST51/r1/.archive-state.json" ] && ok ".archive-state.json 写入 dest_dir 而非 r1 或 CODEV_DIR" || bad ".archive-state.json 位置错误"

CODEV_DIR="$CD51_2"
codev_prepare_call dsh >/dev/null
printf 'dsh r2 output\n' > "$CD51_2/codev-out-dsh.txt"
r_a2=$( cd "$REPO51" && CODEV_DIR="$CD51_2" codev_archive slug51 2 2>&1 )
[ -f "$DEST51/r2/codev-out-dsh.txt" ] && ok "跨 CODEV_DIR session 2 归档 r2 成功" || bad "session 2 归档 r2 失败" "$r_a2"
python3 - "$DEST51/.archive-state.json" "$REPO51" <<'CHK51_STATE' && ok "dest_dir/.archive-state.json 保留跨会话双 agent 基线" || bad "dest_dir/.archive-state.json 状态丢失"
import json, os, sys
s = json.load(open(sys.argv[1]))
root = os.path.realpath(sys.argv[2])
rec = s[root + "\nslug51"]
assert rec["cur_round"] == "r2"
assert "codex" in rec["last_sigs"] and "dsh" in rec["last_sigs"]
CHK51_STATE

# 回到 session 1 未重跑 codex 直接尝试归档 r3 必须因已归档过（经 dest_dir/.archive-state.json 跨会话记忆）被拒
CODEV_DIR="$CD51_1"
r_a3=$( cd "$REPO51" && CODEV_DIR="$CD51_1" codev_archive slug51 3 2>&1 ); rc_a3=$?
[ "$rc_a3" -ne 0 ] && [ ! -e "$DEST51/r3" ] && ok "切换回 session 1 未重跑 agent 跨会话防重归档拦截" || bad "跨会话防重归档失效 (rc=$rc_a3)" "$r_a3"

CODEV_DIR="$SAVED_CD51"
rm -rf "$REPO51" "$CD51_1" "$CD51_2"

ro_ok codex codex exec PROMPT -s read-only --config 'approval_policy=never'
ro_bad codex codex exec PROMPT -s read-only -c 'model_reasoning_effort="medium"'
ro_bad codex codex exec PROMPT -s read-only -c 'approval_policy="on-request"'
ro_bad codex codex exec PROMPT -s read-only -a on-request -c 'approval_policy="never"'
ro_bad codex codex exec PROMPT -s read-only -- -c 'approval_policy="never"'

echo "52. Clash Party 三层零密钥代理预检（codev_proxy_check + 三大入口拦截）"
T52=$(mktemp -d -t codev52.XXXXXX)
M52_OK="$T52/mock_ok"
M52_OFF="$T52/mock_off"
mkdir -p "$M52_OK" "$M52_OFF"
printf 'utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n' > "$M52_OK/ifconfig.out"
printf '198.18/15          utun4              UCSg              utun4\n' > "$M52_OK/netstat.out"
printf '{"mode":"rule","tun":{"enable":true}}\n' > "$M52_OK/api.json"
printf '7890\n' > "$M52_OK/ports_open"

# 52a: 开关、非法脱敏截断、URL 校验与脱敏、Mock 目录前置、ALLOW_DIRECT_ONCE 横幅、坏 python3 桩、非导出变量
r52=$(PATH=/nonexistent CODEV_PROXY_GUARD=off codev_proxy_check 2>"$T52/err52a.txt"); rc52=$?
[ "$rc52" = 0 ] && [ -z "$r52" ] && [ ! -s "$T52/err52a.txt" ] && ok "52a: CODEV_PROXY_GUARD=off + PATH=/nonexistent 静默放行" || bad "52a: off 旁路异常 ($rc52)" "$r52"

r52=$(CODEV_PROXY_GUARD=false codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_GUARD_INVALID_CONFIG:*) true;; *) false;; esac && ok "52a: 未知 CODEV_PROXY_GUARD Fail-Closed" || bad "52a: 未知开关未拦截 ($rc52)" "$r52"

bad_gm=$(printf 'false\nSECRET_KEY_123456789012345678901234567890')
r52=$(CODEV_PROXY_GUARD="$bad_gm" CODEV_ALLOW_DIRECT_ONCE=1 codev_proxy_check 2>/dev/null); rc52=$?
case "$r52" in PROXY_GUARD_INVALID_CONFIG:*falseSECRET_KEY_1234567890123456*)
  case "$r52" in *78901234567*) bad "52a: 开关脱敏未截断" "$r52";; *) [ "$rc52" = 1 ] && ok "52a: 控制符剔除截断 <=32 且不被 ALLOW_DIRECT_ONCE 旁路" || bad "52a: rc=$rc52" "$r52";; esac ;;
*) bad "52a: 控制符脱敏失败" "$r52" ;; esac

bad_u_err52=0
for bad_u in \
  "http://10.0.0.2:9090" \
  "http://0.0.0.0:9090" \
  "http://[::]:9090" \
  "http://example.com:9090" \
  "http://127.0.0.1:" \
  "http://[::1]:" \
  "http://127.0.0.1:0" \
  "http://127.0.0.1:65536" \
  "http://127.0.0.1:9090/evil" \
  "http://127.0.0.1:9090?a=1" \
  "file:///etc/passwd" \
  "http://127.0.0.1:9090 " \
  "$(printf 'http://127.0.0.1:9090\nx')"
do
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_API_URL="$bad_u" CODEV_PROXY_MOCK_DIR="$M52_OK" CODEV_ALLOW_DIRECT_ONCE=1 codev_proxy_check 2>"$T52/uerr.txt"); rc52=$?
  if [ "$rc52" != 1 ] || [ -s "$T52/uerr.txt" ] || ! case "$r52" in PROXY_INVALID_API_URL:*) true;; *) false;; esac; then
    bad "52a: 非法 URL 未拦截 ($bad_u, rc=$rc52)" "$r52"
    bad_u_err52=1
  fi
done
[ "$bad_u_err52" = 0 ] && ok "52a: 非回环/0.0.0.0/::/空端口/越界端口/控制符 URL 均早于 ALLOW_DIRECT_ONCE 拒绝"

r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_API_URL="http://u52:TOP_SECRET_URL_PW@127.0.0.1:9090" CODEV_PROXY_MOCK_DIR="$M52_OK" codev_proxy_check 2>"$T52/uerr2.txt"); rc52=$?
[ "$rc52" = 1 ] && ! printf '%s%s' "$r52" "$(cat "$T52/uerr2.txt")" | grep -q 'TOP_SECRET_URL_PW' && case "$r52" in PROXY_INVALID_API_URL:*) ok "52a: URL 凭据剥离无泄露";; *) bad "52a: URL 凭据错误码错" "$r52";; esac || bad "52a: URL 凭据泄露或未拦截" "$r52"

r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_API_URL="http://127.0.0.1:9090/" CODEV_PROXY_MOCK_DIR="$M52_OK" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && [ -z "$r52" ] && ok "52a: 回环 URL 尾斜杠归一通过" || bad "52a: 回环尾斜杠 URL 失败 ($rc52)" "$r52"

r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$T52/no_such_dir" CODEV_ALLOW_DIRECT_ONCE=1 codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"mock dir missing"*) ok "52a: 缺失 MOCK_DIR 早于 ALLOW_DIRECT_ONCE 拦截";; *) bad "52a: 缺失 MOCK_DIR 异常 ($rc52)" "$r52";; esac

r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_OFF" CODEV_ALLOW_DIRECT_ONCE=1 codev_proxy_check 2>"$T52/dir_err.txt"); rc52=$?
[ "$rc52" = 0 ] && [ -z "$r52" ] && grep -q 'CODEV_ALLOW_DIRECT_ONCE=1 已启用：已跳过 Clash Party 代理预检（实际出站路径未验证）' "$T52/dir_err.txt" && ok "52a: CODEV_ALLOW_DIRECT_ONCE=1 零 stdout 且 stderr 打横幅" || bad "52a: ALLOW_DIRECT_ONCE 横幅异常 ($rc52)" "$r52 / $(cat "$T52/dir_err.txt")"

mkdir -p "$T52/badpy"
printf '#!/bin/sh\nexit 1\n' > "$T52/badpy/python3"
chmod +x "$T52/badpy/python3"
r52=$(PATH="$T52/badpy:$PATH" CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_OK" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_PYTHON3_UNAVAILABLE:*) ok "52a: 非 /usr/bin 坏 python3 桩直接报 PROXY_PYTHON3_UNAVAILABLE";; *) bad "52a: 坏 python3 桩报错异常 ($rc52)" "$r52";; esac

r52=$( ( unset CODEV_PROXY_GUARD; CODEV_PROXY_GUARD=auto; CODEV_PROXY_MOCK_DIR="$M52_OK"; codev_proxy_check ) 2>/dev/null ); rc52=$?
[ "$rc52" = 0 ] && [ -z "$r52" ] && [ "${CODEV_PROXY_GUARD:-}" = "off" ] && ok "52a: 非导出 shell 变量透传且不污染父 shell" || bad "52a: 非导出变量透传异常 ($rc52)" "$r52"

# 52b: L1/L2a/L3 真值表、精确路由边界、tun_via_default + tun.enable、仅核心 pgrep -x mihomo
r52=$(CODEV_PROXY_GUARD=clash_party CODEV_PROXY_MOCK_DIR="$M52_OK" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && [ -z "$r52" ] && ok "52b: tun_via_198_18 + api(rule) + port 7890 放行" || bad "52b: TUN 正常态失败 ($rc52)" "$r52"

M52_SYS="$T52/mock_sys"
mkdir -p "$M52_SYS"
printf 'en0: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500\n' > "$M52_SYS/ifconfig.out"
printf '<dictionary> {\n  HTTPEnable : 1\n  HTTPProxy : 127.0.0.1\n}\n' > "$M52_SYS/scutil.out"
printf '{"mode":"global","tun":{"enable":false}}\n' > "$M52_SYS/api.json"
printf '4321\n' > "$M52_SYS/pgrep.out"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_SYS" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && ok "52b: sysproxy + api(global,tun=false) + pgrep mihomo 放行" || bad "52b: sysproxy 态失败 ($rc52)" "$r52"

M52_DIR="$T52/mock_direct"
cp -R "$M52_OK" "$M52_DIR"
printf '{"mode":"direct","tun":{"enable":true}}\n' > "$M52_DIR/api.json"
printf '12345\n' > "$M52_DIR/pgrep.out"
printf '<dictionary> {\n  HTTPEnable : 1\n  HTTPProxy : 127.0.0.1\n}\n' > "$M52_DIR/scutil.out"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_DIR" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_DIRECT_MODE:*) ok "52b: api(direct) 压倒 TUN/sysproxy/port/pgrep 硬拒";; *) bad "52b: direct 未硬拒 ($rc52)" "$r52";; esac

M52_NEG1="$T52/mock_198_180"
mkdir -p "$M52_NEG1"
printf 'utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n' > "$M52_NEG1/ifconfig.out"
printf '198.180.0.0/16     utun4              UCSg              utun4\n128.0/10           utun4              UCSg              utun4\n' > "$M52_NEG1/netstat.out"
printf '{"mode":"rule","tun":{"enable":true}}\n' > "$M52_NEG1/api.json"
printf '7890\n' > "$M52_NEG1/ports_open"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_NEG1" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"tun19818=0 tundflt=0 clash_tun=0"*) ok "52b: 198.180.0.0/16 与 128.0/10 负例不被误判";; *) bad "52b: 路由前缀负例误判 ($rc52)" "$r52";; esac

M52_VPN="$T52/mock_vpn"
mkdir -p "$M52_VPN"
printf 'utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n' > "$M52_VPN/ifconfig.out"
printf 'default            link#20            UCSg              utun3\n' > "$M52_VPN/netstat.out"
printf '7890\n' > "$M52_VPN/ports_open"
printf '{"mode":"rule"}\n' > "$M52_VPN/api.json"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_VPN" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"clash_tun=0"*) ok "52b: VPN default + tun.enable 缺失拦截";; *) bad "52b: VPN default 误放行 ($rc52)" "$r52";; esac
printf '{"mode":"rule","tun":{"enable":false}}\n' > "$M52_VPN/api.json"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_VPN" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && ok "52b: VPN default + tun.enable=false 无 sysproxy 拦截" || bad "52b: VPN tun=false 误放行 ($rc52)" "$r52"
printf '{"mode":"rule","tun":{"enable":true}}\n' > "$M52_VPN/api.json"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_VPN" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && ok "52b: tun_via_default + tun.enable=true 放行" || bad "52b: tun_via_default + tun=true 失败 ($rc52)" "$r52"
printf '{"mode":"rule","tun":{"enable":false}}\n' > "$M52_VPN/api.json"
printf '<dictionary> {\n  HTTPSEnable : 1\n  HTTPSProxy : ::1\n}\n' > "$M52_VPN/scutil.out"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_VPN" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && ok "52b: VPN default + tun=false + scutil 回环代理放行" || bad "52b: VPN + sysproxy 失败 ($rc52)" "$r52"

M52_L3="$T52/mock_l3"
cp -R "$M52_OK" "$M52_L3"
rm -f "$M52_L3/ports_open"
printf '' > "$M52_L3/pgrep.out"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_L3" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"ports=0 proc=0"*) ok "52b: 无端口且 mihomo 未活拦截";; *) bad "52b: L3 空 pgrep 误放行 ($rc52)" "$r52";; esac
printf '9981\n' > "$M52_L3/pgrep.out"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_L3" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && ok "52b: mihomo 核心进程存活放行" || bad "52b: mihomo 存活失败 ($rc52)" "$r52"

r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_OFF" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"tun19818=0 tundflt=0 clash_tun=0 sysproxy=0 mode=unknown"*"ports=0 proc=0"*) ok "52b: 空 MOCK_DIR 全隔离宿主机并输出完整摘要";; *) bad "52b: 空 MOCK_DIR 异常 ($rc52)" "$r52";; esac

# 52c: 401/403 YAML 回退、ELOOP 软链、FIFO、分块截断、多候选、内联流、JSON bool、跨来源、EIO 注入、零密钥、live HTTP/Seatbelt
M52_401="$T52/mock_401"
cp -R "$M52_OK" "$M52_401"
rm -f "$M52_401/api.json"
printf '401\n' > "$M52_401/api.status"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"auth=1"*) ok "52c: 401 且无 yaml_paths Fail-Closed";; *) bad "52c: 401 空 YAML 异常 ($rc52)" "$r52";; esac

# symlink (ELOOP) + ports.eperm -> eperm_l2 MUST stay 0!
printf 'mode: rule\ntun:\n  enable: true\n' > "$T52/real_sym.yaml"
ln -s "$T52/real_sym.yaml" "$T52/sym.yaml"
mkfifo "$T52/fifo.yaml"
printf '%s\n%s\n' "$T52/sym.yaml" "$T52/fifo.yaml" > "$M52_401/yaml_paths"
printf '1\n' > "$M52_401/ports.eperm"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"eperm=0/0/1"*) ok "52c: symlink(ELOOP) 与 FIFO 安全跳过且不置 eperm_l2";; *) bad "52c: symlink/FIFO 异常 ($rc52)" "$r52";; esac
rm -f "$M52_401/ports.eperm"

# >256KB YAML with secret, tun.enable: false before nodes
python3 - "$T52/big_secret.yaml" <<'GEN52_BIG'
import sys
with open(sys.argv[1], "w", encoding="utf-8") as f:
    f.write("port: 7890\nmode: 'rule' # inline\nsecret: TOP_SECRET_YAML_52C\ntun:\n  enable: false\nproxies:\n")
    row = "  - {name: n, server: 1.2.3.4, password: PASS_SECRET_NODE}\n"
    f.write(row * 5000)
GEN52_BIG
printf '%s\n' "$T52/big_secret.yaml" > "$M52_401/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>"$T52/big_err.txt"); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"mode=rule tun_enable=false"*) true;; *) false;; esac && ! printf '%s%s' "$r52" "$(cat "$T52/big_err.txt")" | grep -qE 'TOP_SECRET_YAML_52C|PASS_SECRET_NODE' && ok "52c: >256KB YAML 解析 tun=false 且零密钥泄露" || bad "52c: >256KB YAML 失败 ($rc52)" "$r52"
printf '<dictionary> {\n  HTTPEnable : 1\n  HTTPProxy : 127.0.0.1\n}\n' > "$M52_401/scutil.out"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && ok "52c: >256KB YAML 叠加 sysproxy 放行" || bad "52c: >256KB + sysproxy 失败 ($rc52)" "$r52"
rm -f "$M52_401/scutil.out"

# Single-line >256KB no-newline YAML
python3 -c 'import sys; open(sys.argv[1], "wb").write(b"x" * 270000)' "$T52/single_line_270k.yaml"
printf '%s\n' "$T52/single_line_270k.yaml" > "$M52_401/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"tun_enable=truncated"*) ok "52c: 单行 >256KB 无换行 YAML 置 truncated 并拦截";; *) bad "52c: 单行 >256KB 异常 ($rc52)" "$r52";; esac

# Line-cap & byte-cap truncation (tun.enable: true before mode: rule / mode: direct past cap) + 2-candidate permutations
python3 - "$T52" <<'GEN52_TRUNC'
import os, sys
t = sys.argv[1]
with open(os.path.join(t, "linecap_rule.yaml"), "w") as f:
    f.write("tun:\n  enable: true\n" + ("# pad\n" * 500) + "mode: rule\n")
with open(os.path.join(t, "linecap_direct.yaml"), "w") as f:
    f.write("tun:\n  enable: true\n" + ("# pad\n" * 500) + "mode: direct\n")
pad_line = "# " + ("p" * 1000) + "\n"
with open(os.path.join(t, "bytecap_rule.yaml"), "w") as f:
    f.write("tun:\n  enable: true\n" + (pad_line * 265) + "mode: rule\n")
with open(os.path.join(t, "bytecap_direct.yaml"), "w") as f:
    f.write("tun:\n  enable: true\n" + (pad_line * 265) + "mode: direct\n")
with open(os.path.join(t, "good_rule.yaml"), "w") as f:
    f.write("mode: rule\ntun:\n  enable: true\n")
with open(os.path.join(t, "good_direct.yaml"), "w") as f:
    f.write("mode: direct\ntun:\n  enable: true\n")
with open(os.path.join(t, "good_tun_false.yaml"), "w") as f:
    f.write("mode: rule\ntun:\n  enable: false\n")
with open(os.path.join(t, "bogus_mode.yaml"), "w") as f:
    f.write("mode: bogus\ntun:\n  enable: true\n")
with open(os.path.join(t, "nomode_tun_false.yaml"), "w") as f:
    f.write("tun:\n  enable: false\n")
GEN52_TRUNC

M52_APIRULE="$T52/mock_api_rule_notun"
cp -R "$M52_OK" "$M52_APIRULE"
printf '{"mode":"rule"}\n' > "$M52_APIRULE/api.json"

for tf in linecap_rule.yaml linecap_direct.yaml bytecap_rule.yaml bytecap_direct.yaml; do
  printf '%s\n' "$T52/$tf" > "$M52_401/yaml_paths"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] && case "$r52" in *"tun_enable=truncated"*) true;; *) false;; esac || bad "52c: 401+$tf 未按 truncated 拦截 ($rc52)" "$r52"
  printf '%s\n' "$T52/$tf" > "$M52_APIRULE/yaml_paths"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_APIRULE" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] && case "$r52" in *"mode=rule tun_enable=truncated"*) true;; *) false;; esac || bad "52c: api(rule)+$tf 未拦截 ($rc52)" "$r52"
done
ok "52c: 行上限(500)与字节上限(262,144B)截断在 401 及 api(rule) 下均置 truncated 拦截"

for tf in linecap_rule.yaml bytecap_rule.yaml; do
  printf '%s\n%s\n' "$T52/$tf" "$T52/good_rule.yaml" > "$M52_401/yaml_paths"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] && case "$r52" in *"tun_enable=truncated"*) true;; *) false;; esac || bad "52c: 排列 [$tf, good] 未拦截 ($rc52)" "$r52"
  printf '%s\n%s\n' "$T52/good_rule.yaml" "$T52/$tf" > "$M52_401/yaml_paths"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] && case "$r52" in *"tun_enable=truncated"*) true;; *) false;; esac || bad "52c: 排列 [good, $tf] 未拦截 ($rc52)" "$r52"
done
ok "52c: 行上限/字节上限双排列 [truncated, good] 与 [good, truncated] 均拦截"

# rule->direct, direct->rule, EPERM->direct, bogus_mode permutations, tun conflict permutations
printf '%s\n%s\n' "$T52/good_rule.yaml" "$T52/good_direct.yaml" > "$M52_401/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_DIRECT_MODE:*) true;; *) false;; esac || bad "52c: rule->direct 未硬拒 ($rc52)" "$r52"

printf '%s\n%s\n' "$T52/good_direct.yaml" "$T52/good_rule.yaml" > "$M52_401/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_DIRECT_MODE:*) true;; *) false;; esac || bad "52c: direct->rule 未硬拒 ($rc52)" "$r52"

printf '%s\n%s\n' "$T52/good_rule.yaml" "$T52/good_direct.yaml" > "$M52_401/yaml_paths"
printf '%s\n' "$T52/good_rule.yaml" > "$M52_401/yaml_eperm_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_DIRECT_MODE:*) ok "52c: rule->direct / direct->rule / EPERM->direct 均硬拒";; *) bad "52c: EPERM->direct 未硬拒 ($rc52)" "$r52";; esac
rm -f "$M52_401/yaml_eperm_paths"

for p1_52 in "$T52/bogus_mode.yaml" "$T52/good_rule.yaml"; do
  if [ "$p1_52" = "$T52/bogus_mode.yaml" ]; then p2_52="$T52/good_rule.yaml"; else p2_52="$T52/bogus_mode.yaml"; fi
  printf '%s\n%s\n' "$p1_52" "$p2_52" > "$M52_401/yaml_paths"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] && case "$r52" in PROXY_INACTIVE_CONFIRM_REQUIRED:*"mode=unknown"*) true;; *) false;; esac || bad "52c: 401+[bogus, rule] 排列未拒 ($rc52)" "$r52"
done
ok "52c: 401 下 [mode: bogus, rule+tun=true] 双排列均拦截"

printf '%s\n' "$T52/nomode_tun_false.yaml" > "$M52_APIRULE/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_APIRULE" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=false"*) ok "52c: api(rule)+单无 mode tun=false 拦截";; *) bad "52c: 单无 mode tun=false 未拦截 ($rc52)" "$r52";; esac

printf '%s\n%s\n' "$T52/good_rule.yaml" "$T52/nomode_tun_false.yaml" > "$M52_APIRULE/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_APIRULE" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=false"*) true;; *) false;; esac || bad "52c: [rule+tun=true, nomode tun=false] 未拦截 ($rc52)" "$r52"
printf '%s\n%s\n' "$T52/nomode_tun_false.yaml" "$T52/good_rule.yaml" > "$M52_APIRULE/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_APIRULE" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=false"*) ok "52c: [rule+tun=true, nomode tun=false] 双排列均拦截";; *) bad "52c: [nomode tun=false, rule+tun=true] 未拦截 ($rc52)" "$r52";; esac

# Inline flow tun: { ... } & JSON strict bool & cross-source 6-matrix
printf 'mode: rule\ntun: { note: "enable: true", nested: { enable: true } }\n' > "$T52/flow1.yaml"
printf '%s\n' "$T52/flow1.yaml" > "$M52_401/yaml_paths"
printf 'utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n' > "$M52_401/ifconfig.out"
printf 'default            link#20            UCSg              utun3\n' > "$M52_401/netstat.out"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=unknown"*) ok "52c: 内联流忽略引号及 nested enable";; *) bad "52c: 内联流误解析 ($rc52)" "$r52";; esac

printf 'mode: rule\ntun: { nested: { enable: true }, enable: false }\n' > "$T52/flow2.yaml"
printf '%s\n' "$T52/flow2.yaml" > "$M52_401/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=false"*) ok "52c: 内联流顶层 depth=1 enable=false 命中";; *) bad "52c: 内联流 enable=false 失败 ($rc52)" "$r52";; esac

printf 'mode: rule\ntun: { enable: true } # trailing enable: false\n' > "$T52/flow3.yaml"
printf '%s\n' "$T52/flow3.yaml" > "$M52_401/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_401" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && ok "52c: 内联流剥尾注后识别 enable=true 放行" || bad "52c: 内联流尾注失败 ($rc52)" "$r52"

M52_BOOL="$T52/mock_bool"
cp -R "$M52_VPN" "$M52_BOOL"
rm -f "$M52_BOOL/scutil.out"
printf '{"mode":"rule","tun":{"enable":"false"}}\n' > "$M52_BOOL/api.json"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_BOOL" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=unknown"*) ok "52c: JSON 字符串 \"false\" 严格视为 unknown";; *) bad "52c: JSON 非 bool 误接收 ($rc52)" "$r52";; esac

M52_XS="$T52/mock_xs"
cp -R "$M52_OK" "$M52_XS"
printf 'utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n' > "$M52_XS/ifconfig.out"
printf 'default            link#20            UCSg              utun3\n' > "$M52_XS/netstat.out"
# (1) api(rule, tun=false) + yaml(rule, tun=true) -> skip YAML -> tun_enable=false
printf '{"mode":"rule","tun":{"enable":false}}\n' > "$M52_XS/api.json"
printf '%s\n' "$T52/good_rule.yaml" > "$M52_XS/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_XS" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=false"*) true;; *) false;; esac || bad "52c: xs(1) 失败 ($rc52)" "$r52"
# (2) api(rule, tun=true) + yaml(direct) -> skip YAML -> pass
printf '{"mode":"rule","tun":{"enable":true}}\n' > "$M52_XS/api.json"
printf '%s\n' "$T52/good_direct.yaml" > "$M52_XS/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_XS" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] || bad "52c: xs(2) 失败 ($rc52)" "$r52"
# (3) api(rule, tun=missing) + yaml(rule, tun=false) -> tun_enable=false
printf '{"mode":"rule"}\n' > "$M52_XS/api.json"
printf '%s\n' "$T52/good_tun_false.yaml" > "$M52_XS/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_XS" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=false"*) true;; *) false;; esac || bad "52c: xs(3) 失败 ($rc52)" "$r52"
# (4) api(rule, tun=missing) + yaml(direct) -> PROXY_DIRECT_MODE
printf '%s\n' "$T52/good_direct.yaml" > "$M52_XS/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_XS" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in PROXY_DIRECT_MODE:*) true;; *) false;; esac || bad "52c: xs(4) 失败 ($rc52)" "$r52"
# (5) api(rule, tun=missing) + yaml(truncated) -> tun_enable=truncated
printf '%s\n' "$T52/linecap_rule.yaml" > "$M52_XS/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_XS" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=truncated"*) true;; *) false;; esac || bad "52c: xs(5) 失败 ($rc52)" "$r52"
# (6) api(200, mode=None, tun=false) + yaml(rule, tun=true) -> tun_enable=false
printf '{"tun":{"enable":false}}\n' > "$M52_XS/api.json"
printf '%s\n' "$T52/good_rule.yaml" > "$M52_XS/yaml_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_XS" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && case "$r52" in *"tun_enable=false"*) ok "52c: 跨来源合并 6 场景全通过";; *) bad "52c: xs(6) 失败 ($rc52)" "$r52";; esac

# EIO injection via extracted production CODEV_PROXY_PY + st_ino routing, plus zero-secret tail & API secret & live HTTP/Seatbelt fallback
python3 - "$LIB" "$T52" <<'CHK52_PY' && ok "52c: 生产 EIO(st_ino 路由) 双排列拦截 + 零密钥 + 回环/Seatbelt Opener 验证通过" || bad "52c: EIO/零密钥/回环 Opener 验证失败"
import errno, http.server, io, os, sys, threading, urllib.request
from email.message import Message

lib_txt = open(sys.argv[1], encoding="utf-8").read()
tdir = sys.argv[2]
start_tag = "\"$py_bin\" - <<'CODEV_PROXY_PY'\n"
end_tag = "\nCODEV_PROXY_PY\n"
s_idx = lib_txt.index(start_tag) + len(start_tag)
e_idx = lib_txt.index(end_tag, s_idx)
py_src = lib_txt[s_idx:e_idx]
ns = {"__name__": "codev_proxy_test"}
exec(py_src, ns)

# Zero-secret check on no-\n tail line & API extra fields
tail_yaml = os.path.join(tdir, "tail_secret.yaml")
with open(tail_yaml, "wb") as f:
    f.write(b"mode: bogus\nsecret: TAIL_SECRET_NO_NL")
m_sec = os.path.join(tdir, "mock_secret")
os.makedirs(m_sec, exist_ok=True)
with open(os.path.join(m_sec, "ifconfig.out"), "w") as f:
    f.write("utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n")
with open(os.path.join(m_sec, "netstat.out"), "w") as f:
    f.write("198.18/15 utun4 UCSg utun4\n")
with open(os.path.join(m_sec, "ports_open"), "w") as f:
    f.write("7890\n")
with open(os.path.join(m_sec, "api.json"), "w") as f:
    f.write('{"secret":"API_SECRET_52C","extra":"EXTRA_SECRET"}')
with open(os.path.join(m_sec, "yaml_paths"), "w") as f:
    f.write(tail_yaml + "\n")
rc, out_s, err_s = ns["_probe_clash_party"]({"CODEV_PROXY_MOCK_DIR": m_sec})
assert rc == 1
for tok in ("TAIL_SECRET_NO_NL", "API_SECRET_52C", "EXTRA_SECRET"):
    assert tok not in out_s and tok not in err_s, tok

# EIO injection (only target st_ino fails on chunk 2; sibling good_rule.yaml uses os.read)
eio_tun_false = os.path.join(tdir, "eio_tun_false.yaml")
with open(eio_tun_false, "w") as f:
    # No mode: before EIO! >8192B padding after tun.enable: false ensures chunk 2 runs before EOF
    f.write("tun:\n  enable: false\n" + ("# pad\n" * 1500))
eio_notun = os.path.join(tdir, "eio_notun.yaml")
with open(eio_notun, "w") as f:
    f.write("port: 7890\n" + ("# pad\n" * 1500))
good_yaml = os.path.join(tdir, "good_rule.yaml")

for mode_case in ("401", "api_rule"):
    mdir = os.path.join(tdir, f"mock_eio_{mode_case}")
    os.makedirs(mdir, exist_ok=True)
    with open(os.path.join(mdir, "ifconfig.out"), "w") as f:
        f.write("utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n")
    with open(os.path.join(mdir, "netstat.out"), "w") as f:
        f.write("198.18/15 utun4 UCSg utun4\n")
    with open(os.path.join(mdir, "ports_open"), "w") as f:
        f.write("7890\n")
    if mode_case == "401":
        with open(os.path.join(mdir, "api.status"), "w") as f:
            f.write("401\n")
    else:
        with open(os.path.join(mdir, "api.json"), "w") as f:
            f.write('{"mode":"rule"}\n')

    for target_p in (eio_tun_false, eio_notun):
        target_ino = os.stat(target_p).st_ino
        for pair in ([target_p, good_yaml], [good_yaml, target_p]):
            with open(os.path.join(mdir, "yaml_paths"), "w") as f:
                f.write("\n".join(pair) + "\n")
            seen_calls = {}
            def _eio_read(fd, n, _t=target_ino, _s=seen_calls):
                ino = os.fstat(fd).st_ino
                if ino != _t:
                    return os.read(fd, n)
                cnt = _s.get(fd, 0) + 1
                _s[fd] = cnt
                if target_p == eio_notun or cnt >= 2:
                    raise OSError(errno.EIO, "simulated EIO")
                return os.read(fd, n)
            rc_e, out_e, _ = ns["_probe_clash_party"]({"CODEV_PROXY_MOCK_DIR": mdir}, read_fn=_eio_read)
            assert rc_e == 1 and "PROXY_INACTIVE_CONFIRM_REQUIRED" in out_e, (mode_case, target_p, pair, rc_e, out_e)

# Live 127.0.0.1:0 HTTP test (with Seatbelt EPERM/EACCES fallback through production _build_clash_opener)
saved_hp = os.environ.get("http_proxy")
os.environ["http_proxy"] = "http://127.0.0.1:19999"
try:
    class _H(http.server.BaseHTTPRequestHandler):
        def do_GET(self):
            if self.path == "/configs":
                self.server.hits += 1
                if getattr(self.server, "mode_302", False):
                    self.send_response(302)
                    self.send_header("Location", "http://example.com/")
                    self.end_headers()
                else:
                    body = b'{"mode":"rule","tun":{"enable":true}}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)
        def log_message(self, *args):
            pass
    try:
        srv = http.server.HTTPServer(("127.0.0.1", 0), _H)
        srv.mode_302 = False
        srv.hits = 0
        port = srv.server_address[1]
        th = threading.Thread(target=srv.serve_forever, daemon=True)
        th.start()
        try:
            m_live = os.path.join(tdir, "mock_live")
            os.makedirs(m_live, exist_ok=True)
            with open(os.path.join(m_live, "ifconfig.out"), "w") as f:
                f.write("en0: flags=8863<UP,BROADCAST,SMART,RUNNING> mtu 1500\n")
            with open(os.path.join(m_live, "scutil.out"), "w") as f:
                f.write("<dictionary> {\n  HTTPEnable : 1\n  HTTPProxy : 127.0.0.1\n}\n")
            with open(os.path.join(m_live, "pgrep.out"), "w") as f:
                f.write("4321\n")
            with open(os.path.join(m_live, "api.live"), "w") as f:
                f.write("1\n")
            rc_l, out_l, _ = ns["_probe_clash_party"](
                {"CODEV_PROXY_MOCK_DIR": m_live, "CODEV_PROXY_API_URL": f"http://127.0.0.1:{port}"}
            )
            if srv.hits == 0 and rc_l == 1 and "eperm=0/1/" in out_l:
                raise PermissionError(errno.EPERM, "Seatbelt loopback connect EPERM")
            assert srv.hits >= 1 and rc_l == 0, (srv.hits, rc_l, out_l)
            srv.mode_302 = True
            rc_302, out_302, _ = ns["_probe_clash_party"](
                {"CODEV_PROXY_MOCK_DIR": m_live, "CODEV_PROXY_API_URL": f"http://127.0.0.1:{port}"}
            )
            assert srv.hits >= 2 and rc_302 == 1 and "PROXY_INACTIVE_CONFIRM_REQUIRED" in out_302, (srv.hits, rc_302, out_302)
        finally:
            srv.shutdown()
            srv.server_close()
    except (OSError, urllib.error.URLError) as exc:
        if not ns["_is_perm_errno"](exc):
            raise
        class _MockHTTPHandler(urllib.request.HTTPHandler):
            def __init__(self, code, body, hdrs=None):
                super().__init__()
                self._code = code
                self._body = body
                self._hdrs = hdrs or {}
            def http_open(self, req):
                # ProxyHandler({}) must keep req.host on 127.0.0.1:9090, never 127.0.0.1:19999 or redirect target
                assert req.host == "127.0.0.1:9090" and "example.com" not in req.full_url, (req.host, req.full_url)
                m = Message()
                for k, v in self._hdrs.items():
                    m[k] = v
                resp = urllib.request.addinfourl(io.BytesIO(self._body), m, req.full_url, code=self._code)
                resp.msg = "OK"
                return resp
        am, at, auth, ep, unv = ns["_fetch_clash_configs"](
            "http://127.0.0.1:9090", extra_handlers=(_MockHTTPHandler(200, b'{"mode":"rule","tun":{"enable":true}}'),)
        )
        assert (am, at, auth, ep, unv) == ("rule", True, False, False, False)
        am2, at2, auth2, ep2, unv2 = ns["_fetch_clash_configs"](
            "http://127.0.0.1:9090", extra_handlers=(_MockHTTPHandler(302, b"", {"Location": "http://example.com/"}),)
        )
        assert (am2, at2, auth2, ep2, unv2) == (None, None, False, False, False)
finally:
    if saved_hp is None:
        os.environ.pop("http_proxy", None)
    else:
        os.environ["http_proxy"] = saved_hp
CHK52_PY

# 52d: Seatbelt EPERM 回退与反洗白（仅认 tun_via_198_18）
M52_EP="$T52/mock_eperm"
mkdir -p "$M52_EP"
printf 'utun4: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n' > "$M52_EP/ifconfig.out"
printf '198.18/15          utun4              UCSg              utun4\n' > "$M52_EP/netstat.out"
printf '1\n' > "$M52_EP/route.eperm"
printf '1\n' > "$M52_EP/api.eperm"
printf '1\n' > "$M52_EP/ports.eperm"
printf '3\n' > "$M52_EP/pgrep.rc"
printf 'sysmon request failed with error: sysmond service not found\n' > "$M52_EP/pgrep.err"
printf '%s\n' "$T52/good_rule.yaml" > "$M52_EP/yaml_paths"
printf '%s\n' "$T52/good_rule.yaml" > "$M52_EP/yaml_eperm_paths"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_EP" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 0 ] && ok "52d: Seatbelt 全 EPERM + tun_via_198_18 回退放行" || bad "52d: Seatbelt EPERM 回退失败 ($rc52)" "$r52"

printf 'utun3: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n' > "$M52_EP/ifconfig.out"
printf 'default            link#20            UCSg              utun3\n' > "$M52_EP/netstat.out"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_EP" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && ok "52d: Seatbelt EPERM + 仅 tun_via_default 不误放行" || bad "52d: EPERM+default 误放行 ($rc52)" "$r52"

printf '1\n' > "$M52_EP/ifconfig.eperm"
printf '1\n' > "$M52_EP/netstat.eperm"
printf 'utun0\n' > "$M52_EP/if_nameindex"
r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_EP" codev_proxy_check 2>/dev/null); rc52=$?
[ "$rc52" = 1 ] && ok "52d: ifconfig/netstat EPERM + 孤立 if_nameindex utun0 不误放行" || bad "52d: 孤立 if_nameindex 误放行 ($rc52)" "$r52"

# 反洗白：tun_via_198_18=1 + L3 活，可读 missing/bogus 与 EPERM 组合及 L2a EPERM/200 组合均拦截
printf 'tun:\n  enable: true\n' > "$T52/missing_mode.yaml"
M52_LW="$T52/mock_launder"
cp -R "$M52_OK" "$M52_LW"
rm -f "$M52_LW/api.json"
printf '401\n' > "$M52_LW/api.status"
for bad_y in "$T52/missing_mode.yaml" "$T52/bogus_mode.yaml"; do
  printf '%s\n%s\n' "$bad_y" "$T52/good_rule.yaml" > "$M52_LW/yaml_paths"
  printf '%s\n' "$T52/good_rule.yaml" > "$M52_LW/yaml_eperm_paths"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_LW" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] || bad "52d: 401+[bad,EPERM] 洗白失败 ($bad_y)" "$r52"
  printf '%s\n%s\n' "$T52/good_rule.yaml" "$bad_y" > "$M52_LW/yaml_paths"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_LW" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] || bad "52d: 401+[EPERM,bad] 洗白失败 ($bad_y)" "$r52"
done
rm -f "$M52_LW/api.status" "$M52_LW/yaml_eperm_paths"
printf '1\n' > "$M52_LW/api.eperm"
for bad_y in "$T52/missing_mode.yaml" "$T52/bogus_mode.yaml"; do
  printf '%s\n' "$bad_y" > "$M52_LW/yaml_paths"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_LW" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] || bad "52d: L2a EPERM + $bad_y 洗白失败" "$r52"
done
rm -f "$M52_LW/api.eperm"
printf '%s\n' "$T52/good_rule.yaml" > "$M52_LW/yaml_paths"
printf '%s\n' "$T52/good_rule.yaml" > "$M52_LW/yaml_eperm_paths"
for bad_api in '{}' '{"mode":"bogus"}'; do
  printf '%s\n' "$bad_api" > "$M52_LW/api.json"
  r52=$(CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_LW" codev_proxy_check 2>/dev/null); rc52=$?
  [ "$rc52" = 1 ] || bad "52d: HTTP 200 $bad_api + L2b EPERM 洗白失败" "$r52"
done
ok "52d: 可读缺失/非法配置不被 L2a/L2b EPERM 洗白放行"

# 52e: 三大入口集成门禁（codev_bg_native / codev_bg_sandboxed / codev_probe）
CD52=$(mktemp -d -t codev52cd.XXXXXX)
BIN52="$T52/bin52"
TD52="$T52/tmp52"
mkdir -p "$BIN52" "$TD52"
printf '#!/bin/sh\ntouch "%s/codex_called"\necho "## 结论\n- PASS"\n' "$T52" > "$BIN52/codex"
printf '#!/bin/sh\ntouch "%s/reasonix_called"\necho "## 结论\n- PASS"\n' "$T52" > "$BIN52/reasonix"
chmod +x "$BIN52/codex" "$BIN52/reasonix"
LED52="$T52/ledger52.tsv"
PR52="$T52/prompt52.txt"
printf 'review prompt\n' > "$PR52"

printf 'PASS\n' > "$CD52/codev-out-codex.txt"
r_bg1=$(export CODEV_DIR="$CD52" CODEV_LEDGER="$LED52" TMPDIR="$TD52" PATH="$BIN52:$PATH" CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_OFF"; codev_bg_native codex codex exec "$(cat "$PR52")" -s read-only -c 'approval_policy="never"' 2>&1); rc_bg1=$?
[ "$rc_bg1" = 1 ] && [ ! -s "$CD52/codev-out-codex.txt" ] && [ ! -e "$T52/codex_called" ] && case "$r_bg1" in *"⛔ codex 未启动"*PROXY_INACTIVE_CONFIRM_REQUIRED*) true;; *) false;; esac && ok "52e: codev_bg_native 拦截且清空旧 stdout 并零调用 CLI" || bad "52e: bg_native 未清空或未拦截 ($rc_bg1)" "$r_bg1"

printf 'PASS\n' > "$CD52/codev-out-reasonix.txt"
r_bg2=$(export CODEV_DIR="$CD52" CODEV_LEDGER="$LED52" TMPDIR="$TD52" PATH="$BIN52:$PATH" CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_DIR"; codev_bg_sandboxed reasonix reasonix run "$(cat "$PR52")" --effort high --permission-mode read-only -p 2>&1); rc_bg2=$?
[ "$rc_bg2" = 1 ] && [ ! -s "$CD52/codev-out-reasonix.txt" ] && [ ! -e "$T52/reasonix_called" ] && [ ! -e "$LED52" ] && [ -z "$(find "$TD52" -maxdepth 1 -name 'codev-sbox.*' 2>/dev/null)" ] && case "$r_bg2" in *"⛔ reasonix 未启动"*PROXY_DIRECT_MODE*) true;; *) false;; esac && ok "52e: codev_bg_sandboxed direct 模式拦截、清旧输出、无沙盒残留与零账本" || bad "52e: bg_sandboxed direct 拦截异常 ($rc_bg2)" "$r_bg2"

r_noto=$(export CODEV_DIR="$CD52" CODEV_LEDGER="$LED52" TMPDIR="$TD52" PATH="$BIN52:$PATH" CODEV_TO="" CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_OFF"; codev_bg_native codex codex exec "$(cat "$PR52")" -s read-only -c 'approval_policy="never"' 2>&1); rc_noto=$?
[ "$rc_noto" = 1 ] && case "$r_noto" in *"⛔ codex 未启动"*) true;; *) false;; esac && ok "52e: 缺 CODEV_TO 时仍先于 ⏭ 跳过执行代理预检拦截" || bad "52e: 缺 CODEV_TO 未先拦截 ($rc_noto)" "$r_noto"

printf 'KEEP_ME\n' > "$CD52/codev-out-codex.txt"
r_pb_blk=$(export CODEV_DIR="$CD52" CODEV_LEDGER="$LED52" TMPDIR="$TD52" PATH="$BIN52:$PATH" CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_OFF"; codev_probe 2>&1); rc_pb_blk=$?
[ "$rc_pb_blk" = 1 ] && [ "$(cat "$CD52/codev-out-codex.txt")" = "KEEP_ME" ] && [ ! -e "$LED52" ] && case "$r_pb_blk" in *"OK   "*|*"MISS "*) false;; *"⛔ 外部评审代理预检未通过"*) true;; *) false;; esac && ok "52e: codev_probe 拦截保留既有 codev-out-*.txt、零 OK/MISS 且零账本" || bad "52e: codev_probe 拦截异常 ($rc_pb_blk)" "$r_pb_blk"

r_pb_ok=$(export CODEV_DIR="$CD52" CODEV_LEDGER="$LED52" TMPDIR="$TD52" PATH="$BIN52:$PATH" CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_OK"; codev_probe 2>/dev/null); rc_pb_ok=$?
[ "$rc_pb_ok" = 0 ] && case "$r_pb_ok" in *"OK   codex"*) true;; *) false;; esac && ok "52e: codev_probe 活跃代理放行输出 OK" || bad "52e: codev_probe 放行异常 ($rc_pb_ok)" "$r_pb_ok"

(
  export CODEV_DIR="$CD52" CODEV_LEDGER="$LED52" TMPDIR="$TD52" PATH="$BIN52:$PATH" CODEV_PROXY_GUARD=auto CODEV_PROXY_MOCK_DIR="$M52_OFF"
  CODEV_ALLOW_DIRECT_ONCE=1 codev_bg_native codex codex exec "$(cat "$PR52")" -s read-only -c 'approval_policy="never"' >"$T52/seq1.out" 2>"$T52/seq1.err"
  printf '%s' "$?" >"$T52/seq1.rc"
  codev_bg_native codex codex exec "$(cat "$PR52")" -s read-only -c 'approval_policy="never"' >"$T52/seq2.out" 2>&1
  printf '%s' "$?" >"$T52/seq2.rc"
)
r_seq1=$(cat "$T52/seq1.out"); rc_seq1=$(cat "$T52/seq1.rc")
r_seq2=$(cat "$T52/seq2.out"); rc_seq2=$(cat "$T52/seq2.rc")
[ "$rc_seq1" = 0 ] && grep -q 'CODEV_ALLOW_DIRECT_ONCE=1 已启用' "$T52/seq1.err" && case "$r_seq1" in *"✔ codex 完成"*) true;; *) false;; esac && [ "$rc_seq2" = 1 ] && [ ! -s "$CD52/codev-out-codex.txt" ] && case "$r_seq2" in *"⛔ codex 未启动"*) true;; *) false;; esac && ok "52e: 单次 ALLOW_DIRECT_ONCE 前缀仅生效一次，第二次同 shell 调用恢复拦截" || bad "52e: 单次前缀泄漏或二次未拦截 (rc1=$rc_seq1, rc2=$rc_seq2)" "$r_seq1 / $r_seq2"

rm -rf "$T52" "$CD52"

chmod -R u+w "$CODEV_DIR" 2>/dev/null; rm -rf "$CODEV_DIR"   # 母本是 a-w 的，先恢复写权限
echo; echo "pass=$pass fail=$fail"
[ "$fail" = 0 ]
