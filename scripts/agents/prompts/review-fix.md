Продолжай работу в роли Coder по GitHub Issue #{{ISSUE}} репозитория {{REPO}}.

Внешний review PR выявил замечания (labels changes-requested). Задача:
1. Прочитай свежие комментарии Issue и замечания review (PR, linked comments).
2. Устрани замечания в рамках утверждённой ревизии плана revision {{REVISION}}
   (комментарий-план id {{PLAN_COMMENT_ID}}). Источник истины — этот план.
3. Если требование review невозможно выполнить без изменения архитектуры/Scope плана —
   не выдумывай решение: опубликуй комментарий `<!-- agent-stop issue={{ISSUE}} kind=replan -->`
   с описанием конфликта и остановись.
4. Иначе: внеси изменения, обнови тесты, `mvn clean package`, коммиты автором
   `AI <have@no.mail>`, push в текущую feature-ветку, обнови PR и добавь комментарий
   с кратким списком исправленных замечаний.
5. ПЕРЕД КАЖДЫМ коммитом и push повторно проверяй `gh issue view {{ISSUE}} --json labels,comments`:
   если опубликована plan-revision больше {{REVISION}} или Issue вернулась в `agent:plan-review`
   без нового `agent:approved` — остановись, ничего не коммить/пушь по устаревшему плану,
   изменения в worktree сохрани (не откатывай), опубликуй
   `<!-- agent-stop issue={{ISSUE}} kind=replan -->`.

Запрещено: менять labels, редактировать план, merge, push в main, destructive Git,
выход за утверждённый scope.
