#!/usr/bin/env bash
# smoke.sh — интеграционные проверки оркестратора на фейках gh/opencode/tmux и
# временном git-репозитории. Не трогает реальный репозиторий и GitHub.
#
# Проверяет (план revision 3, Issue #13):
#  - идемпотентность up (без дубликатов worktree/сессий/окон);
#  - полный поток planning -> plan_review -> approved -> implementing -> pr_ready
#    -> review -> changes_requested -> pr_ready -> ready_to_merge -> done;
#  - привязку утверждения к ревизии (аннулирование agent:approved при новой ревизии);
#  - блокировку зависимостями и автоматическое снятие;
#  - изоляцию ошибок; запрет merge и human-labels для оркестратора;
#  - очередь при >3 Issues; поведение при отсутствии labels в репозитории;
#  - переключение Architect -> Coder в ОДНОЙ сессии (по фейку — тот же SID);
#  - doctor и --dry-run.

set -uo pipefail

TESTS_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
AGENTS_DIR="$(dirname "$TESTS_DIR")"
REPO_SRC="$(cd "$AGENTS_DIR/../.." && pwd)"

PASS=0
FAIL=0
CUR=""
export GIT_BIN="${GIT_BIN:-git}"

begin() { CUR="$1"; echo "== $1"; }
ok()   { PASS=$((PASS+1)); echo "  ok: $1"; }
bad()  { FAIL=$((FAIL+1)); echo "  FAIL: $1"; }

expect_eq() { # <desc> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (ожидалось '$2', получено '$3')"; fi
}

new_env() { # -> экспортирует изолированное окружение сценария
  ENV_ROOT="$(mktemp -d /tmp/opencode/orch-smoke.XXXXXX)"
  export FAKE_DATA="$ENV_ROOT/data"
  mkdir -p "$FAKE_DATA" "$ENV_ROOT/bin"
  cp "$TESTS_DIR"/fakes/gh "$TESTS_DIR"/fakes/opencode "$TESTS_DIR"/fakes/tmux "$ENV_ROOT/bin/"
  chmod +x "$ENV_ROOT/bin"/*
  # временный git-репозиторий: bare origin + clone
  git init -q --bare "$ENV_ROOT/origin.git"
  git -C "$ENV_ROOT/origin.git" symbolic-ref HEAD refs/heads/main
  git init -q -b main "$ENV_ROOT/seed"
  (cd "$ENV_ROOT/seed" && git -c user.name=t -c user.email=t@t add -A 2>/dev/null; \
   echo x > "$ENV_ROOT/seed/README" && git -C "$ENV_ROOT/seed" add -A && \
   git -C "$ENV_ROOT/seed" -c user.name=t -c user.email=t@t commit -qm init && \
   git -C "$ENV_ROOT/seed" remote add origin "$ENV_ROOT/origin.git" && \
   git -C "$ENV_ROOT/seed" push -q origin main)
  git clone -q "$ENV_ROOT/origin.git" "$ENV_ROOT/repo"
  export REPO_ROOT="$ENV_ROOT/repo"
  export STATE_DIR="$ENV_ROOT/state"
  export WORKTREES_ROOT="$ENV_ROOT/worktrees"
  export GH="$ENV_ROOT/bin/gh"
  export OPENCODE_BIN="$ENV_ROOT/bin/opencode"
  export TMUX_BIN="$ENV_ROOT/bin/tmux"
  export GH_REPO="fake/repo"
  export TMUX_SESSION="smoke-agents"
  export SESSION_WAIT=8
  export MAX_PARALLEL="${MAX_PARALLEL_OVERRIDE:-3}"
  export STAGE_TIMEOUT=0
  # базовый набор labels репозитория (как после setup-labels.sh)
  python3 - "$FAKE_DATA" <<'EOF'
import json, sys, os
labels = ["agent:ready","agent:planning","agent:plan-review","agent:approved",
          "agent:implementing","agent:pr-ready","agent:review","agent:changes-requested",
          "agent:ready-to-merge","agent:done","agent:blocked"]
json.dump(labels, open(os.path.join(sys.argv[1], "labels.json"), "w"))
json.dump({}, open(os.path.join(sys.argv[1], "issues.json"), "w"))
json.dump({}, open(os.path.join(sys.argv[1], "prs.json"), "w"))
json.dump({}, open(os.path.join(sys.argv[1], "sessions.json"), "w"))
EOF
}

seed_issue() { # <N> <title> <body>
  python3 - "$FAKE_DATA" "$1" "$2" "$3" <<'EOF'
import json, sys
p, n, title, body = sys.argv[1:5]
f = p + "/issues.json"
d = json.load(open(f))
d.setdefault(n, {"labels": [], "comments": [], "state": "OPEN"})
d[n]["title"] = title
d[n]["body"] = body
json.dump(d, open(f, "w"), ensure_ascii=False)
EOF
}

add_comment() { # <N> <id> <body>
  python3 - "$FAKE_DATA" "$1" "$2" "$3" <<'EOF'
import json, sys
p, n, cid, body = sys.argv[1:5]
f = p + "/issues.json"
d = json.load(open(f))
d[n]["comments"].append({"id": int(cid), "body": body})
json.dump(d, open(f, "w"), ensure_ascii=False)
EOF
}

human_label() { # <N> <label> — имитация действий человека (мимо оркестратора)
  python3 - "$FAKE_DATA" "$1" "$2" <<'EOF'
import json, sys
p, n, label = sys.argv[1:4]
f = p + "/issues.json"
d = json.load(open(f))
if label not in d[n]["labels"]:
    d[n]["labels"].append(label)
json.dump(d, open(f, "w"), ensure_ascii=False)
EOF
}

close_issue() { # <N>
  python3 - "$FAKE_DATA" "$1" <<'EOF'
import json, sys
p, n = sys.argv[1:3]
f = p + "/issues.json"
d = json.load(open(f))
d[n]["state"] = "CLOSED"
json.dump(d, open(f, "w"))
EOF
}

add_pr() { # <N-ignored> <branch> <url>
  python3 - "$FAKE_DATA" "$2" "$3" <<'EOF'
import json, sys
p, head, url = sys.argv[1:4]
f = p + "/prs.json"
d = json.load(open(f))
d[head] = {"url": url}
json.dump(d, open(f, "w"))
EOF
}

state_get() { # <N> <KEY>
  local v
  v="$(grep -m1 "^$2=" "$STATE_DIR/issue-$1.env" 2>/dev/null | cut -d= -f2-)" || true
  printf '%s' "${v}" | sed -E "s/^'(.*)'$/\1/; s/^\"(.*)\"$/\1/"
}

tick() { # <N> — один шаг watch
  ORCH_LIB_ONLY=1 bash -c "source '$AGENTS_DIR/orchestrate.sh'; watch_tick '$1'" >/dev/null 2>&1
}

orch() { "$AGENTS_DIR/orchestrate.sh" "$@"; }

gh_calls() { cat "$FAKE_DATA/gh-calls.log" 2>/dev/null || true; }
oc_calls() { cat "$FAKE_DATA/opencode-calls.log" 2>/dev/null || true; }

ses_get() { # <SID> <field>
  python3 - "$FAKE_DATA" "$1" "$2" <<'EOF'
import json, sys
p, sid, field = sys.argv[1:4]
d = json.load(open(p + "/sessions.json"))
s = d.get(sid, {})
print(s.get(field, ""))
EOF
}

# ============ S1: полный поток ============
begin "S1 полный поток planning -> ... -> done"
new_env
seed_issue 13 "Add widget endpoint" "## Зависимости

На момент создания задачи блокирующие зависимости не определены."
orch up 13 >/dev/null 2>&1
expect_eq "state=planning" "planning" "$(state_get 13 STATE)"
SID13="$(state_get 13 SESSION_ID)"
case "$SID13" in
  ses_*) ok "SESSION_ID создан OpenCode (префикс ses_)" ;;
  *) bad "SESSION_ID отсутствует/некорректен: '$SID13'" ;;
esac
if gh_calls | grep -qF -- "issue edit 13 --add-label agent:planning"; then ok "agent:planning выставлен"; else bad "agent:planning не выставлен"; fi
if [ -d "$WORKTREES_ROOT/issue-13" ]; then ok "worktree создан"; else bad "worktree не создан"; fi
if "$GIT_BIN" -C "$REPO_ROOT" worktree list | grep -q "issue-13"; then ok "worktree зарегистрирован"; else bad "worktree не зарегистрирован"; fi
if "$TMUX_BIN" list-windows -t "$TMUX_SESSION" 2>/dev/null | grep -qx "issue-13"; then ok "tmux-окно открыто"; else bad "tmux-окно не открыто"; fi
expect_eq "агент сессии — architect" "issue-architect" "$(ses_get "$SID13" agent)"

add_comment 13 2001 "<!-- agent-plan issue=13 revision=1 -->
План: шаг 1, шаг 2."
tick 13 >/dev/null
expect_eq "state=plan_review" "plan_review" "$(state_get 13 STATE)"
expect_eq "PLAN_REVISION" "1" "$(state_get 13 PLAN_REVISION)"
expect_eq "PLAN_COMMENT_ID" "2001" "$(state_get 13 PLAN_COMMENT_ID)"

human_label 13 agent:approved
tick 13 >/dev/null
expect_eq "state=implementing" "implementing" "$(state_get 13 STATE)"
expect_eq "APPROVED_REVISION=1" "1" "$(state_get 13 APPROVED_REVISION)"
expect_eq "та же сессия для Coder" "$SID13" "$(state_get 13 SESSION_ID)"
expect_eq "агент сессии переключён в ОДНОЙ сессии" "issue-coder" "$(ses_get "$SID13" agent)"
if gh_calls | grep -qF -- "--add-label agent:approved"; then bad "оркестратор сам поставил agent:approved"; else ok "agent:approved не выставлялся оркестратором"; fi
NPC="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$SID13']['prompts']))")"
expect_eq "промпт реализации отправлен (2-й в сессии)" "2" "$NPC"
if python3 -c "
import json,sys
d=json.load(open('$FAKE_DATA/sessions.json'))
p=d['$SID13']['prompts'][1]
sys.exit(0 if ('revision 1' in p or 'revision={{REVISION}}' in p) and 'agent-stop' in p else 1)"; then
  ok "промпт Coder содержит ревизию и инструкцию самопроверки"
else bad "промпт Coder не содержит обязательных элементов"; fi

add_pr x "feature/issue-13-add-widget-endpoint" "https://fake/pr/1"
tick 13 >/dev/null
expect_eq "state=pr_ready" "pr_ready" "$(state_get 13 STATE)"
expect_eq "PR_URL сохранён" "https://fake/pr/1" "$(state_get 13 PR_URL)"

human_label 13 agent:review
tick 13 >/dev/null
expect_eq "state=review" "review" "$(state_get 13 STATE)"

human_label 13 agent:changes-requested
tick 13 >/dev/null
expect_eq "changes-requested -> implementing" "implementing" "$(state_get 13 STATE)"
NPC="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$SID13']['prompts']))")"
expect_eq "промпт исправления отправлен (3-й)" "3" "$NPC"
tick 13 >/dev/null
expect_eq "обновлённый PR -> pr_ready" "pr_ready" "$(state_get 13 STATE)"

human_label 13 agent:ready-to-merge
tick 13 >/dev/null
expect_eq "state=ready_to_merge" "ready_to_merge" "$(state_get 13 STATE)"

close_issue 13
tick 13 >/dev/null
expect_eq "close -> done" "done" "$(state_get 13 STATE)"
if gh_calls | grep -qF -- "--add-label agent:done"; then ok "agent:done выставлен оркестратором при закрытии"; else bad "agent:done не выставлен"; fi
if gh_calls | grep -qF -- "--remove-label agent:ready-to-merge"; then ok "активные human-labels сняты при закрытии"; else bad "ready-to-merge не снят"; fi

# ============ S2: привязка утверждения к ревизии + остановка активной реализации ============
begin "S2 новая ревизия аннулирует agent:approved и останавливает реализацию"
new_env
seed_issue 14 "Cart API" "text"
orch up 14 >/dev/null 2>&1
SID14="$(state_get 14 SESSION_ID)"
add_comment 14 2101 "<!-- agent-plan issue=14 revision=1 -->
План v1."
tick 14 >/dev/null
human_label 14 agent:approved
tick 14 >/dev/null
expect_eq "implementing rev1" "implementing" "$(state_get 14 STATE)"
# имитируем живую реализацию: фоновый процесс-агент + запись pid как в оркестраторе
sleep 60 &
FAKE_AGENT_PID=$!
printf '%s' "$FAKE_AGENT_PID" > "$STATE_DIR/run-issue-14.pid"
PROMPTS_BEFORE="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$SID14']['prompts']))")"
add_comment 14 2102 "<!-- agent-plan issue=14 revision=2 -->
План v2 после замечаний."
tick 14 >/dev/null
expect_eq "новая ревизия -> plan_review" "plan_review" "$(state_get 14 STATE)"
expect_eq "PLAN_REVISION=2" "2" "$(state_get 14 PLAN_REVISION)"
expect_eq "APPROVED_REVISION очищен" "" "$(state_get 14 APPROVED_REVISION)"
if gh_calls | grep -qF -- "issue edit 14 --remove-label agent:approved"; then ok "старый agent:approved снят оркестратором"; else bad "agent:approved не снят"; fi
sleep 1
if kill -0 "$FAKE_AGENT_PID" 2>/dev/null; then
  bad "процесс агента не остановлен при аннулировании ревизии"
  kill "$FAKE_AGENT_PID" 2>/dev/null
else ok "активная реализация остановлена (процесс агента завершён)"; fi
if [ -f "$STATE_DIR/run-issue-14.pid" ]; then bad "pid-файл не удалён"; else ok "pid-файл очищен"; fi
if grep -qF "api post /api/session/$SID14/interrupt" "$FAKE_DATA/opencode-calls.log"; then
  ok "выполнен interrupt сессии (серверная остановка, worktree не трогается)"
else bad "interrupt сессии не вызывался"; fi
if gh_calls | grep -qF -- "issue comment 14"; then ok "оркестратор известил Issue об остановке"; else bad "нет комментария об остановке"; fi
PROMPTS_AFTER="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$SID14']['prompts']))")"
expect_eq "новые промпты Coder не отправлялись" "$PROMPTS_BEFORE" "$PROMPTS_AFTER"
tick 14 >/dev/null
PROMPTS_AFTER2="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$SID14']['prompts']))")"
expect_eq "без утверждения реализация не перезапускается" "$PROMPTS_BEFORE" "$PROMPTS_AFTER2"
# ре-утверждение новой ревизии
human_label 14 agent:approved
tick 14 >/dev/null
expect_eq "утверждение rev2 работает" "implementing" "$(state_get 14 STATE)"
expect_eq "APPROVED_REVISION=2" "2" "$(state_get 14 APPROVED_REVISION)"

# ============ S3: запреты ============
begin "S3 gh_safe, human-labels и статические guards Coder"
if bash -c "source '$AGENTS_DIR/lib.sh'; add_label 13 agent:approved" >/dev/null 2>&1; then
  bad "add_label agent:approved не заблокирован"
else ok "add_label agent:approved заблокирован (только человек)"; fi
for hl in agent:review agent:changes-requested agent:ready-to-merge; do
  if bash -c "source '$AGENTS_DIR/lib.sh'; add_label 13 $hl" >/dev/null 2>&1; then
    bad "add_label $hl не заблокирован"
  else ok "add_label $hl заблокирован"; fi
done
if bash -c "source '$AGENTS_DIR/lib.sh'; gh_safe pr merge 13" >/dev/null 2>&1; then
  bad "gh_safe пропустил pr merge"
else ok "gh_safe аварийно завершает gh pr merge"; fi
if bash -c "source '$AGENTS_DIR/lib.sh'; gh_safe api /repos/x" >/dev/null 2>&1; then
  bad "gh_safe пропустил gh api"
else ok "gh_safe запрещает прямой gh api"; fi
# все упоминания merge в скриптах — только в запрещающих конструкциях
badlines="$(grep -RnE 'pr merge' "$AGENTS_DIR" --include='*.sh' \
  | grep -v tests/ | grep -vE 'FORBIDDEN|# |\*|запрещ|merge PR' || true)"
if [ -z "$badlines" ]; then ok "в скриптах нет merge-команд (только запреты)"; else bad "найдены merge-вызовы: $badlines"; fi
# Coder обязан повторно проверять актуальность ревизии перед commit/push и не откатывать worktree
if grep -q "BEFORE each" "$REPO_SRC/.opencode/agents/issue-coder.md" \
   && grep -q "never reset, clean or revert" "$REPO_SRC/.opencode/agents/issue-coder.md"; then
  ok "agent-файл issue-coder содержит pre-commit/push re-check и запрет отката"
else bad "в issue-coder.md нет обязательной повторной проверки перед commit/push"; fi
if grep -q "ПЕРЕД КАЖДЫМ" "$AGENTS_DIR/prompts/coder.md" \
   && grep -q "ПЕРЕД КАЖДЫМ" "$AGENTS_DIR/prompts/review-fix.md"; then
  ok "промпты coder/review-fix содержат повторную проверку перед commit/push"
else bad "в промптах отсутствует повторная проверка"; fi

# ============ S4: зависимости ============
begin "S4 незакрытая зависимость блокирует реализацию, закрытие снимает блок"
new_env
seed_issue 14 "Dep" "simple"
seed_issue 15 "Order API" "## Зависимости

Блокирует #14."
orch up 15 >/dev/null 2>&1
add_comment 15 2201 "<!-- agent-plan issue=15 revision=1 -->
План."
tick 15 >/dev/null
human_label 15 agent:approved
tick 15 >/dev/null
expect_eq "blocked из-за зависимости" "blocked" "$(state_get 15 STATE)"
expect_eq "причина dependency" "dependency" "$(state_get 15 BLOCK_REASON)"
if gh_calls | grep -qF -- "--add-label agent:blocked"; then ok "agent:blocked выставлен"; else bad "agent:blocked не выставлен"; fi
SID15="$(state_get 15 SESSION_ID)"
NPC="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$SID15']['prompts']))")"
expect_eq "Coder не запускался (1 промпт)" "1" "$NPC"
close_issue 14
tick 15 >/dev/null
expect_eq "после закрытия зависимости — implementing" "implementing" "$(state_get 15 STATE)"
NPC="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$SID15']['prompts']))")"
expect_eq "Coder запущен автоматически (2 промпта)" "2" "$NPC"

# ============ S5: изоляция ошибок ============
begin "S5 ошибка одного потока не мешает остальным"
new_env
seed_issue 13 "Good one" "text"
# Issue 99 не заведена в фейке -> недоступна
orch up 13 99 >/dev/null 2>&1
expect_eq "рабочий поток запущен" "planning" "$(state_get 13 STATE)"
expect_eq "битый поток помечен" "blocked" "$(state_get 99 STATE)"
expect_eq "причина: issue-not-open" "issue-not-open" "$(state_get 99 BLOCK_REASON)"

# ============ S6: очередь при >3 + автопродвижение ============
begin "S6 более трёх Issues: первые три стартуют, остальные в очереди и продвигаются автоматически"
new_env
for i in 21 22 23 24; do seed_issue $i "Task $i" "text"; done
orch up 21 22 23 24 >/dev/null 2>&1
expect_eq "21 planning" "planning" "$(state_get 21 STATE)"
expect_eq "22 planning" "planning" "$(state_get 22 STATE)"
expect_eq "23 planning" "planning" "$(state_get 23 STATE)"
expect_eq "24 в очереди" "ready" "$(state_get 24 STATE)"
expect_eq "позиция очереди" "1" "$(state_get 24 QUEUE_POSITION)"
if gh_calls | grep -qF -- "issue edit 24 --add-label agent:ready"; then ok "очередь помечена agent:ready"; else bad "agent:ready для очереди не выставлен"; fi
# освобождение слота: 21 закрывается -> done, очередь продвигается watch'ем автоматически
close_issue 21
tick 21 >/dev/null
expect_eq "21 done" "done" "$(state_get 21 STATE)"
tick 24 >/dev/null
expect_eq "24 автоматически запущен из очереди" "planning" "$(state_get 24 STATE)"
if [ -n "$(state_get 24 SESSION_ID)" ]; then ok "для 24 создана сессия"; else bad "сессия 24 не создана"; fi
if [ -d "$WORKTREES_ROOT/issue-24" ]; then ok "для 24 создан worktree"; else bad "worktree 24 не создан"; fi
if gh_calls | grep -qF -- "issue edit 24 --add-label agent:planning"; then ok "24 переведена в agent:planning"; else bad "agent:planning для 24 не выставлен"; fi

# ============ S7: идемпотентность повторного up ============
begin "S7 повторный up не создаёт дубликаты"
NS_BEFORE="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))))")"
WT_BEFORE="$("$GIT_BIN" -C "$REPO_ROOT" worktree list | wc -l)"
SID22="$(state_get 22 SESSION_ID)"
orch up 22 >/dev/null 2>&1
NS_AFTER="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))))")"
WT_AFTER="$("$GIT_BIN" -C "$REPO_ROOT" worktree list | wc -l)"
expect_eq "сессии не удвоены" "$NS_BEFORE" "$NS_AFTER"
expect_eq "worktree не удвоены" "$WT_BEFORE" "$WT_AFTER"
expect_eq "та же SESSION_ID" "$SID22" "$(state_get 22 SESSION_ID)"
expect_eq "state не сброшен" "planning" "$(state_get 22 STATE)"
NW="$(python3 -c "import json;print(json.load(open('$FAKE_DATA/tmux.json'))['$TMUX_SESSION']['windows'].count('issue-22'))")"
expect_eq "одно окно issue-22" "1" "$NW"

# ============ S8: labels ещё не созданы ============
begin "S8 при отсутствии agent-labels в репозитории запуск продолжается без меток"
new_env
python3 -c "import json;json.dump(['bug','docs'],open('$FAKE_DATA/labels.json','w'))"
seed_issue 31 "No labels yet" "text"
orch up 31 >/dev/null 2>&1
expect_eq "поток всё равно запущен" "planning" "$(state_get 31 STATE)"
if gh_calls | grep -qF -- "--add-label"; then bad "оркестратор пытался ставить несуществующие labels"; else ok "label-операции пропущены (warning в логе)"; fi

# ============ S9: dry-run и doctor ============
begin "S9 dry-run и doctor"
new_env
seed_issue 41 "Dry" "text"
orch up --dry-run 41 >/dev/null 2>&1
if [ -d "$WORKTREES_ROOT/issue-41" ]; then bad "dry-run создал worktree"; else ok "dry-run не создаёт worktree"; fi
NS="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))))")"
expect_eq "dry-run не создаёт сессии" "0" "$NS"
if orch doctor >/dev/null 2>&1; then ok "doctor проходит на фейках"; else bad "doctor завершился ошибкой"; fi

# ============ S10: setup-labels идемпотентен ============
begin "S10 setup-labels.sh"
new_env
python3 -c "import json;json.dump([],open('$FAKE_DATA/labels.json','w'))"
if "$AGENTS_DIR/setup-labels.sh" >/dev/null 2>&1; then ok "setup-labels выполнен"; else bad "setup-labels упал"; fi
NL="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/labels.json'))))")"
expect_eq "создано ровно 11 меток" "11" "$NL"
if "$AGENTS_DIR/setup-labels.sh" >/dev/null 2>&1 && NL2="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/labels.json'))))")" && [ "$NL" = "$NL2" ]; then
  ok "повторный запуск идемпотентен"
else bad "повторный setup-labels изменил набор"; fi

# ============ S11: недоступный origin останавливает запуск новой Issue ============
begin "S11 ошибка git fetch — запуск останавливается, устаревшая база не используется"
new_env
cat > "$ENV_ROOT/bin/git-strict" <<'EOF'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = "fetch" ]; then
    echo "fatal: unable to access origin (injected)" >&2
    exit 128
  fi
done
exec git "$@"
EOF
chmod +x "$ENV_ROOT/bin/git-strict"
export GIT_BIN="$ENV_ROOT/bin/git-strict"
seed_issue 51 "Fetch strict" "text"
orch up 51 >/dev/null 2>&1
expect_eq "blocked из-за fetch" "blocked" "$(state_get 51 STATE)"
expect_eq "причина git-fetch" "git-fetch" "$(state_get 51 BLOCK_REASON)"
if [ -d "$WORKTREES_ROOT/issue-51" ]; then bad "worktree создан вопреки ошибке fetch"; else ok "worktree не создан"; fi
NS="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))))")"
expect_eq "сессия не создана" "0" "$NS"
if gh_calls | grep -qF -- "issue comment 51"; then ok "диагностика опубликована в Issue"; else bad "нет комментария с диагностикой"; fi
unset GIT_BIN
export GIT_BIN=git
# retry после восстановления доступа — полный повторный запуск (PREV_STATE пуст)
orch retry 51 >/dev/null 2>&1 || true
expect_eq "retry: повторный запуск с нуля" "planning" "$(state_get 51 STATE)"

echo
echo "Итог smoke: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
