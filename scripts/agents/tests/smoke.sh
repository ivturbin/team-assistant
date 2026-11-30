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
  # убираем окружение предыдущего сценария
  if [ -n "${ENV_ROOT:-}" ] && [ -d "${ENV_ROOT:-}" ]; then
    git -C "$ENV_ROOT/repo" worktree list --porcelain 2>/dev/null | grep '^worktree ' | \
      while read -r _ w; do [ -d "$w" ] && git -C "$ENV_ROOT/repo" worktree remove --force "$w" 2>/dev/null; done
    rm -rf "$ENV_ROOT"
  fi
  ENV_ROOT="$(mktemp -d /tmp/opencode/orch-smoke.XXXXXX)"
  export ENV_ROOT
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

human_unlabel() { # <N> <label> — снятие label человеком/внешним процессом (мимо оркестратора)
  python3 - "$FAKE_DATA" "$1" "$2" <<'EOF'
import json, sys
p, n, label = sys.argv[1:4]
f = p + "/issues.json"
d = json.load(open(f))
d[n]["labels"] = [l for l in d[n]["labels"] if l != label]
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
  ok "выполнен interrupt сессии"
else bad "interrupt сессии не вызывался"; fi
if python3 -c "
import json,sys
d=json.load(open('$FAKE_DATA/issues.json'))
ok=any('остановлена (остановка ПОДТВЕРЖДЕНА' in c['body'] for c in d['14']['comments'])
sys.exit(0 if ok else 1)"; then ok "комментарий об остановке — с явным подтверждением"; else bad "нет подтверждённой формулировки об остановке"; fi
if [ "$(python3 -c "import json;print(json.load(open('$FAKE_DATA/sessions.json'))['$SID14'].get('busy', False))")" = "False" ]; then
  ok "fake-сессия перешла в idle после interrupt"
else bad "сессия осталась busy после interrupt (подтверждение не должно было пройти)"; fi
if gh_calls | grep -qF -- "issue edit 14 --remove-label agent:approved"; then :; fi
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

# ============ S2b/S2c/S2d: остановка НЕ подтверждена -> безопасная блокировка ============
begin "S2b ошибка API interrupt: blocked/stop-failed, не plan_review, без ложных заявлений"
export STOP_WAIT=2
human_stop_setup() { # общая подготовка: issue до состояния implementing с живым процессом-агентом
  local num="$1"
  seed_issue "$num" "Cart API $num" "text"
  orch up "$num" >/dev/null 2>&1
  add_comment "$num" 2101 "<!-- agent-plan issue=$num revision=1 -->
План v1."
  tick "$num" >/dev/null
  human_label "$num" agent:approved
  tick "$num" >/dev/null
  expect_eq "S2: $num implementing" "implementing" "$(state_get $num STATE)"
  sleep 60 &
  export STOP_SIM_PID=$!
  printf '%s' "$STOP_SIM_PID" > "$STATE_DIR/run-issue-$num.pid"
}
stop_unconfirmed_asserts() { # <num> <sid> [gh_calls_baseline]
  local bl="${3:-0}"
  new_calls() { tail -n +$((bl+1)) "$FAKE_DATA/gh-calls.log" 2>/dev/null; }
  expect_eq "blocked (не plan_review)" "blocked" "$(state_get "$1" STATE)"
  case "$(state_get "$1" BLOCK_REASON)" in
    *stop-failed*) ok "BLOCK_REASON содержит stop-failed" ;;
    *) bad "BLOCK_REASON=$(state_get "$1" BLOCK_REASON)" ;;
  esac
  if python3 -c "
import json,sys
d=json.load(open('$FAKE_DATA/issues.json'))
ok=any('НЕ смог подтвердить остановку' in c['body'] for c in d['$1']['comments'])
sys.exit(0 if ok else 1)"; then ok "диагностика в Issue: остановка не подтверждена"; else bad "нет диагностического комментария"; fi
  if python3 -c "
import json,sys
d=json.load(open('$FAKE_DATA/issues.json'))
bad=any('остановка ПОДТВЕРЖДЕНА' in c['body'] for c in d['$1']['comments'])
sys.exit(1 if bad else 0)"; then ok "ложное сообщение об успешной остановке отсутствует"; else bad "оркестратор заявил об успешной остановке вопреки фактам"; fi
  if new_calls | grep -qF -- "issue edit $1 --add-label agent:plan-review"; then
    bad "перевод в plan_review при неподтверждённой остановке"
  else ok "в plan_review не переводил (после аннулирования)"; fi
  if new_calls | grep -qF -- "issue edit $1 --add-label agent:blocked"; then ok "выставлен agent:blocked"; else bad "agent:blocked не выставлен"; fi
  if new_calls | grep -qF -- "issue edit $1 --remove-label agent:implementing"; then ok "agent:implementing снят"; else bad "agent:implementing не снят"; fi
  # следующая реализация не запускается, пока блок не снят
  PROMPTS_X="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$2']['prompts']))")"
  tick "$1" >/dev/null
  PROMPTS_X2="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$2']['prompts']))")"
  expect_eq "реализация не продолжается после сбоя остановки" "$PROMPTS_X" "$PROMPTS_X2"
}
new_env
seed_issue 14 "Cart API" "text"
orch up 14 >/dev/null 2>&1
SID14="$(state_get 14 SESSION_ID)"
add_comment 14 2101 "<!-- agent-plan issue=14 revision=1 -->
План v1."
tick 14 >/dev/null
human_label 14 agent:approved
tick 14 >/dev/null
sleep 60 &
LPID14=$!
printf '%s' "$LPID14" > "$STATE_DIR/run-issue-14.pid"
GH_BASELINE="$(wc -l < "$FAKE_DATA/gh-calls.log")"
add_comment 14 2102 "<!-- agent-plan issue=14 revision=2 -->
План v2."
export FAKE_FAIL_INTERRUPT=1
tick 14 >/dev/null
unset FAKE_FAIL_INTERRUPT
stop_unconfirmed_asserts 14 "$SID14" "$GH_BASELINE"
kill "$LPID14" 2>/dev/null

begin "S2c сессия не перешла в idle: остановка не подтверждена"
new_env
human_stop_setup 15
SID15="$(state_get 15 SESSION_ID)"
add_comment 15 2301 "<!-- agent-plan issue=15 revision=2 -->
План v2 для 15."
export FAKE_BUSY=1
tick 15 >/dev/null
unset FAKE_BUSY
expect_eq "blocked из-за незавершённой остановки" "blocked" "$(state_get 15 STATE)"
case "$(state_get 15 BLOCK_REASON)" in *stop-failed*) ok "stop-failed зафиксирован" ;; *) bad "нет stop-failed: $(state_get 15 BLOCK_REASON)" ;; esac
kill "$STOP_SIM_PID" 2>/dev/null
if grep -qF "api post /api/session/$SID15/interrupt" "$FAKE_DATA/opencode-calls.log"; then ok "interrupt реально вызван (но idle не достигнут)"; else bad "interrupt не вызывался"; fi

begin "S2d клиентский процесс не завершился: остановка не подтверждена"
new_env
human_stop_setup 16
kill "$STOP_SIM_PID" 2>/dev/null
# зомби-процесс: kill -0 проходит, TERM/KILL не завершают состояние процесса
python3 - > "$ENV_ROOT/zpid" <<'PY' &
import os, time
pid = os.fork()
if pid == 0:
    os._exit(0)
print(pid, flush=True)
time.sleep(600)
PY
ZOMBIE_PARENT=$!
ZOMBIE_WAIT=0
until [ -s "$ENV_ROOT/zpid" ] || [ "$ZOMBIE_WAIT" -ge 5 ]; do sleep 0.5; ZOMBIE_WAIT=$((ZOMBIE_WAIT+1)); done
ZOMBIE_PID="$(cat "$ENV_ROOT/zpid")"
printf '%s' "$ZOMBIE_PID" > "$STATE_DIR/run-issue-16.pid"
GH16_BASE="$(wc -l < "$FAKE_DATA/gh-calls.log")"
add_comment 16 2401 "<!-- agent-plan issue=16 revision=2 -->
План v2 для 16."
tick 16 >/dev/null
expect_eq "blocked (клиент жив)" "blocked" "$(state_get 16 STATE)"
case "$(state_get 16 BLOCK_REASON)" in *stop-failed*) ok "stop-failed зафиксирован" ;; *) bad "нет stop-failed: $(state_get 16 BLOCK_REASON)" ;; esac
if [ -f "$STATE_DIR/run-issue-16.pid" ]; then ok "pid-файл сохранён для диагностики"; else bad "pid-файл удалён при неподтверждённой остановке"; fi
if python3 -c "
import json,sys
d=json.load(open('$FAKE_DATA/issues.json'))
sys.exit(0 if any('НЕ смог подтвердить остановку' in c['body'] for c in d['16']['comments']) else 1)"; then ok "диагностика в Issue (S2d)"; else bad "нет комментария в S2d"; fi
if tail -n +$((GH16_BASE+1)) "$FAKE_DATA/gh-calls.log" | grep -qF -- "issue edit 16 --add-label agent:plan-review"; then bad "S2d: ушёл в plan_review без подтверждения"; else ok "S2d: не переводил в plan_review (после аннулирования)"; fi
# cleanup: убиваем родителя — зомби репатуится init'ом и исчезает
kill "$ZOMBIE_PARENT" 2>/dev/null || true

begin "S2e interrupt вернул ошибку, но клиент уже завершён и сессия не активна: остановка всё равно НЕ подтверждается"
new_env
export STOP_WAIT=2
human_stop_setup 17
SID17="$(state_get 17 SESSION_ID)"
kill "$STOP_SIM_PID" 2>/dev/null
wait "$STOP_SIM_PID" 2>/dev/null
rm -f "$STATE_DIR/run-issue-17.pid"          # клиент уже завершён
python3 - "$FAKE_DATA" "$SID17" <<'EOF'      # сессия не числится активной (busy=False)
import json, sys
p, sid = sys.argv[1:3]
f = p + "/sessions.json"
d = json.load(open(f))
d[sid]["busy"] = False
json.dump(d, open(f, "w"))
EOF
add_comment 17 2501 "<!-- agent-plan issue=17 revision=2 -->
План v2 для 17."
export FAKE_FAIL_INTERRUPT=1
tick 17 >/dev/null
unset FAKE_FAIL_INTERRUPT
expect_eq "S2e: blocked, а не plan_review" "blocked" "$(state_get 17 STATE)"
case "$(state_get 17 BLOCK_REASON)" in
  *stop-failed*) ok "S2e: ошибка API не молча проигнорирована (stop-failed)" ;;
  *) bad "S2e: BLOCK_REASON=$(state_get 17 BLOCK_REASON)" ;;
esac
if python3 -c "
import json,sys
d=json.load(open('$FAKE_DATA/issues.json'))
sys.exit(1 if any('остановка ПОДТВЕРЖДЕНА' in c['body'] for c in d['17']['comments']) else 0)"; then ok "S2e: ложного заявления об остановке нет"; else bad "S2e: заявлено об успешной остановке при ошибке API"; fi
  # контроль: retry подтверждает остановку и завершает прерванный переход в plan_review
  orch retry 17 >/dev/null 2>&1 || true
  expect_eq "S2e: retry -> plan_review (не слепой restart реализации)" "plan_review" "$(state_get 17 STATE)"
  human_label 17 agent:approved
  tick 17 >/dev/null
  expect_eq "S2e: утверждение rev2 восстанавливает поток" "implementing" "$(state_get 17 STATE)"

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

# ============ S12: технический барьер (git guard) против гонки с watch ============
begin "S12 плановые guard'ы блокируют commit/push по устаревшему плану независимо от watch и промпта"
new_env
seed_issue 14 "Cart API" "text"
orch up 14 >/dev/null 2>&1
add_comment 14 2101 "<!-- agent-plan issue=14 revision=1 -->
План v1."
tick 14 >/dev/null
human_label 14 agent:approved
tick 14 >/dev/null
expect_eq "implementing (guard установлены)" "implementing" "$(state_get 14 STATE)"
WT14="$(state_get 14 WORKTREE)"
GD="$(git -C "$WT14" rev-parse --git-dir)"; case "$GD" in /*) : ;; *) GD="$WT14/$GD" ;; esac
if [ -x "$GD/guards/pre-commit" ] && [ -x "$GD/guards/pre-push" ]; then
  ok "pre-commit и pre-push установлены локально для worktree"
else bad "guard-файлы не установлены"; fi
if [ "$(git -C "$WT14" config --worktree core.hooksPath)" = "$GD/guards" ]; then
  ok "core.hooksPath настроен на guards worktree"
else bad "core.hooksPath не настроен"; fi
# другие worktree того же репозитория не затронуты
GD_MAIN="$(git -C "$REPO_ROOT" rev-parse --git-path hooks)"
if [ "$GD_MAIN" != "$GD/guards" ]; then ok "хуки основного checkout не перехвачены"; else bad "hooksPath влияет на весь репозиторий"; fi
# 1) валидная фаза: commit разрешён
if bash "$GD/guards/pre-commit" >/dev/null 2>&1; then ok "valid phase: pre-commit разрешает"; else bad "pre-commit блокирует валидный этап"; fi
# 2) ГОНКА: опубликована rev2, watch ЕЩЁ НЕ выполнялся — guard обязан отказать уже сейчас
add_comment 14 2102 "<!-- agent-plan issue=14 revision=2 -->
План v2."
if bash "$GD/guards/pre-commit" >/dev/null 2>&1; then bad "race: pre-commit пропустил commit по устаревшему плану"; else ok "race: pre-commit отклоняет commit до срабатывания watch"; fi
if bash "$GD/guards/pre-push" >/dev/null 2>&1; then bad "race: pre-push пропустил push по устаревшему плану"; else ok "race: pre-push отклоняет push до срабатывания watch"; fi
# 3) после шага watch (labels переведены) guard остаётся отказывающим
tick 14 >/dev/null
expect_eq "watch подтвердил остановку -> plan_review" "plan_review" "$(state_get 14 STATE)"
if bash "$GD/guards/pre-commit" >/dev/null 2>&1; then bad "guard не отказывает после аннулирования"; else ok "после аннулирования guard продолжает отказывать"; fi
# 4) ре-утверждение rev2: start_coder переустанавливает guard на новую ревизию — разрешено
human_label 14 agent:approved
tick 14 >/dev/null
expect_eq "implementing rev2" "implementing" "$(state_get 14 STATE)"
if bash "$GD/guards/pre-commit" >/dev/null 2>&1; then ok "новая ревизия: pre-commit снова разрешает"; else bad "guard не переинсталлирован под rev2"; fi
# 5) fail-closed: GitHub недоступен -> guard отказывает
FAKE_GH_FAIL=1 bash "$GD/guards/pre-commit" >/dev/null 2>&1 && bad "guard пропустил при недоступном GitHub" || ok "fail-closed: при недоступном GitHub commit отказывается"
FAKE_GH_FAIL=1 bash "$GD/guards/pre-push" >/dev/null 2>&1 && bad "pre-push пропустил при недоступном GitHub" || ok "fail-closed и для push"
# 6) работа не откатывается: изменения в worktree остаются нетронутыми при остановке
echo change-to-keep > "$WT14/local-change.txt"
add_comment 14 2103 "<!-- agent-plan issue=14 revision=3 -->
План v3."
tick 14 >/dev/null
if [ -f "$WT14/local-change.txt" ] && [ "$(cat "$WT14/local-change.txt")" = "change-to-keep" ]; then
  ok "изменения в worktree сохранены после аннулирования (без отката)"
else bad "изменения в worktree тронуты"; fi

# ============ S13: привязка guard'а к живому approval ============
begin "S13 снятие agent:approved блокирует commit/push (даже с agent:implementing), повторное утверждение разрешает; fix-режим — свои правила"
new_env
seed_issue 14 "Cart API" "text"
orch up 14 >/dev/null 2>&1
add_comment 14 2101 "<!-- agent-plan issue=14 revision=1 -->
План v1."
tick 14 >/dev/null
human_label 14 agent:approved
tick 14 >/dev/null
expect_eq "implementing (approve-guard)" "implementing" "$(state_get 14 STATE)"
WT14="$(state_get 14 WORKTREE)"
GD14="$(git -C "$WT14" rev-parse --git-dir)"; case "$GD14" in /*) : ;; *) GD14="$WT14/$GD14" ;; esac
PC="$GD14/guards/pre-commit"; PP="$GD14/guards/pre-push"
# базовое состояние: approved+implementing, rev актуальна -> разрешено
if bash "$PC" >/dev/null 2>&1; then ok "approve-режим: живой approval — commit разрешён"; else bad "запретил при живом approval"; fi
# снятие approval БЕЗ новой ревизии (реакция человека), implementing остаётся
human_unlabel 14 agent:approved
if "$GH" --repo "$GH_REPO" issue view 14 --json labels --jq '.labels[].name' | grep -Fxq "agent:implementing"; then
  ok "предпосылка: agent:implementing всё ещё выставлен"
else bad "предпосылка нарушена: implementing уже снят"; fi
if bash "$PC" >/dev/null 2>&1; then bad "approved снят, но commit разрешён"; else ok "approval снят -> commit блокируется немедленно (implementing ещё остался)"; fi
if bash "$PP" >/dev/null 2>&1; then bad "approved снят, но push разрешён"; else ok "approval снят -> push блокируется"; fi
# повторное утверждение той же ревизии -> снова разрешено
human_label 14 agent:approved
if bash "$PC" >/dev/null 2>&1; then ok "повторный approval — commit снова разрешён"; else bad "не пустил после повторного approval"; fi
# kill-switch agent:blocked
human_label 14 agent:blocked
if bash "$PC" >/dev/null 2>&1; then bad "agent:blocked не остановил commit"; else ok "agent:blocked — немедленный kill-switch"; fi
human_unlabel 14 agent:blocked
if bash "$PC" >/dev/null 2>&1; then ok "снятие blocked вернуло разрешение"; else bad "остался блок после снятия blocked"; fi
# перевод в plan-review (человек/внешний процесс) без смены ревизии
human_label 14 agent:plan-review
if bash "$PC" >/dev/null 2>&1; then bad "plan-review не остановил commit"; else ok "agent:plan-review — блокировка"; fi
human_unlabel 14 agent:plan-review
# fix-режим: штатный цикл правок (approved снят оркестратором при pr_ready)
add_pr x "feature/issue-14-cart-api" "https://fake/pr/14"
tick 14 >/dev/null
expect_eq "pr_ready" "pr_ready" "$(state_get 14 STATE)"
human_label 14 agent:review
human_label 14 agent:changes-requested
tick 14 >/dev/null   # pr_ready -> review
tick 14 >/dev/null   # review -> implementing (fix)
expect_eq "changes-requested -> implementing (fix)" "implementing" "$(state_get 14 STATE)"
if grep -q 'MODE="fix"' "$PC"; then ok "guard переустановлен в режиме fix"; else bad "режим fix не применён"; fi
if bash "$PC" >/dev/null 2>&1; then ok "fix-режим: правки review без approval разрешены"; else bad "fix-режим заблокировал легальные правки"; fi
# в fix-режиме публикация новой ревизии всё равно блокирует
add_comment 14 2102 "<!-- agent-plan issue=14 revision=2 -->
План v2."
if bash "$PC" >/dev/null 2>&1; then bad "fix-режим пропустил commit по устаревшей ревизии"; else ok "fix-режим: новая ревизия блокирует мгновенно"; fi
if bash "$PP" >/dev/null 2>&1; then bad "fix-режим пропустил push по устаревшей ревизии"; else ok "fix-режим: push тоже блокируется"; fi
# TOCTOU-документация: guard проверяет GitHub в момент запуска хука (не атомарно с коммитом)
if grep -q "TOCTOU" "$REPO_SRC/scripts/agents/prompts/plan-guard.sh"; then ok "TOCTOU-окно задокументировано в guard"; else bad "нет документации TOCTOU"; fi

begin "S2f interrupt OK и клиент завершён, но GET /api/session/active недоступен: остановка НЕ подтверждена (неопределимость != отсутствие)"
new_env
export STOP_WAIT=2
human_stop_setup 18
SID18="$(state_get 18 SESSION_ID)"
kill "$STOP_SIM_PID" 2>/dev/null
wait "$STOP_SIM_PID" 2>/dev/null
rm -f "$STATE_DIR/run-issue-18.pid"          # клиент уже завершён
python3 - "$FAKE_DATA" "$SID18" <<'EOF'      # interrupt сейчас успешен: пометим idle,
import json, sys                             # чтобы сбой показал именно GET active
p, sid = sys.argv[1:3]
f = p + "/sessions.json"
d = json.load(open(f))
d[sid]["busy"] = False
json.dump(d, open(f, "w"))
EOF
add_comment 18 2701 "<!-- agent-plan issue=18 revision=2 -->
План v2 для 18."
export FAKE_ACTIVE_FAIL=1
tick 18 >/dev/null
unset FAKE_ACTIVE_FAIL
expect_eq "S2f: blocked, а не plan_review" "blocked" "$(state_get 18 STATE)"
case "$(state_get 18 BLOCK_REASON)" in
  *stop-failed*) ok "S2f: ошибка GET active не трактована как «сессии нет» (stop-failed)" ;;
  *) bad "S2f: BLOCK_REASON=$(state_get 18 BLOCK_REASON)" ;;
esac
if python3 -c "
import json,sys
d=json.load(open('$FAKE_DATA/issues.json'))
sys.exit(1 if any('остановка ПОДТВЕРЖДЕНА' in c['body'] for c in d['18']['comments']) else 0)"; then ok "S2f: ложного подтверждения нет"; else bad "S2f: заявлено об успешной остановке"; fi
# после восстановления API retry корректно завершает прерванный переход
orch retry 18 >/dev/null 2>&1 || true
expect_eq "S2f: retry после восстановления GET active -> plan_review" "plan_review" "$(state_get 18 STATE)"
human_label 18 agent:approved
tick 18 >/dev/null
expect_eq "S2f: утверждение rev2 восстанавливает поток" "implementing" "$(state_get 18 STATE)"
P18="$(python3 -c "import json;print(len(json.load(open('$FAKE_DATA/sessions.json'))['$SID18']['prompts']))")"
if [ "$P18" -ge 2 ]; then ok "S2f: реализация стартовала только после утверждения"; else bad "S2f: промптов мало: $P18"; fi

begin "S14 oc_session_running: настоящий JSON-парсер, три различимых состояния"
new_env
# создаём заведомо активную сессию
"$OPENCODE_BIN" run --format json "busy marker" >/dev/null 2>&1
SID14S="$(python3 -c "import json;print(sorted(json.load(open('$FAKE_DATA/sessions.json')))[0])")"
probe() { bash -c "source '$AGENTS_DIR/lib.sh'; oc_session_running '$1' && echo 0 || echo \$?"; }
probe_body() { # <sid> <raw-body>
  bash -c "source '$AGENTS_DIR/lib.sh'; FAKE_ACTIVE_BODY='$2' oc_session_running '$1' && echo 0 || echo \$?"
}
expect_eq "активная сессия (реестр) -> 0" "0" "$(probe "$SID14S")"
"$OPENCODE_BIN" api post "/api/session/$SID14S/interrupt" >/dev/null 2>&1
expect_eq "корректный пустой data (реестр после interrupt) -> 1" "1" "$(probe "$SID14S")"
expect_eq "корректный пустой data (явный body) -> 1" "1" "$(probe_body sid_x '{"data": {}}')"
expect_eq "полная структура с другой сессией -> 1" "1" \
  "$(probe_body sid_x '{"data":{"other_sid":{"type":"running"}}}')"
# структурно некорректные ответы: всегда 2, никогда 1
expect_eq '{"data": null} -> 2' "2" "$(probe_body sid_x '{"data": null}')"
expect_eq '{"data": []} -> 2' "2" "$(probe_body sid_x '{"data": []}')"
expect_eq '{"data": "sid_x"} -> 2' "2" "$(probe_body sid_x '{"data": "sid_x"}')"
expect_eq 'отсутствие data -> 2' "2" "$(probe_body sid_x '{"foo": 1}')"
expect_eq 'root не object -> 2' "2" "$(probe_body sid_x '[{"data": {}}]')"
expect_eq 'значения data не objects -> 2' "2" "$(probe_body sid_x '{"data":{"ses_a":"running"}}')"
expect_eq 'not-json -> 2' "2" "$(probe_body sid_x 'not-a-json')"
expect_eq 'JSON с мусором после объекта -> 2' "2" "$(probe_body sid_x '{"data":{}}garbage')"
expect_eq 'пустое тело -> 2' "2" "$(probe_body sid_x '')"
# SID только в строковом значении, но НЕ среди ключей data -> 1 (прежний grep дал бы 0)
expect_eq "sid в строковом значении, нет среди ключей data -> 1" "1" \
  "$(probe_body ses_target '{"data":{"other":{"type":"running"}},"note":"ссылка на ses_target в тексте"}')"
expect_eq "sid в строковом значении при пустом data -> 1" "1" \
  "$(probe_body ses_target '{"data":{},"note":"ses_target"}')"
# недоступный API / бинарник
export FAKE_ACTIVE_FAIL=1
expect_eq "ошибка API -> 2 (не 1!)" "2" "$(probe "$SID14S")"
unset FAKE_ACTIVE_FAIL
export FAKE_ACTIVE_JUNK=1
expect_eq "некорректный (не-JSON) ответ -> 2" "2" "$(probe "$SID14S")"
unset FAKE_ACTIVE_JUNK
expect_eq "полностью недоступный сервис -> 2" "2" \
  "$(OPENCODE_BIN="$ENV_ROOT/bin/no-such-opencode" bash -c "source '$AGENTS_DIR/lib.sh'; oc_session_running ses_x && echo 0 || echo \$?")"

begin "S15 stop_active_run интеграция: невалидная структура GET не подтверждает остановку"
new_env
mkdir -p "$STATE_DIR"
export STOP_WAIT=2
"$OPENCODE_BIN" run --format json "x" >/dev/null 2>&1
SID15S="$(python3 -c "import json;print(sorted(json.load(open('$FAKE_DATA/sessions.json')))[0])")"
"$OPENCODE_BIN" api post "/api/session/$SID15S/interrupt" >/dev/null 2>&1  # interrupt OK, idle
STB="$ENV_ROOT/stop.sh"
printf "source '%s'\nstop_active_run 15 '%s'\n" "$AGENTS_DIR/lib.sh" "$SID15S" > "$STB"
stoprc() { FAKE_ACTIVE_BODY="$1" bash "$STB" >/dev/null 2>&1; echo $?; }
expect_eq 'stop при {"data": null} -> не подтверждено (1)' "1" "$(stoprc '{"data": null}')"
expect_eq 'stop при {"data": []} -> не подтверждено (1)' "1" "$(stoprc '{"data": []}')"
expect_eq 'stop при невалидном JSON -> не подтверждено (1)' "1" "$(stoprc 'garbage{')"
expect_eq 'stop при ошибке API -> не подтверждено (1)' "1" \
  "$(FAKE_ACTIVE_FAIL=1 bash "$STB" >/dev/null 2>&1; echo $?)"
expect_eq 'control: валидный пустой data -> подтверждено (0)' "0" "$(stoprc '{"data": {}}')"

echo
echo "Итог smoke: PASS=$PASS FAIL=$FAIL"
if [ -n "${ENV_ROOT:-}" ]; then
  git -C "$ENV_ROOT/repo" worktree list --porcelain 2>/dev/null | grep '^worktree ' | \
    while read -r _ w; do [ -d "$w" ] && git -C "$ENV_ROOT/repo" worktree remove --force "$w" 2>/dev/null; done
  rm -rf "$ENV_ROOT"
fi
[ "$FAIL" -eq 0 ]
