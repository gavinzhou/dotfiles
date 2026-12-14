#!/bin/bash
# Tests dot_claude/modify_settings.json.tmpl and dot_codex/modify_private_config.toml.tmpl
# with a fake `op`. Run from the repo root: bash test-agent-config.sh
set -euo pipefail

src=$PWD
fail=0
check() { if eval "$2"; then echo "ok   $1"; else echo "FAIL $1"; fail=1; fi; }

work=$(mktemp -d)
(
  trap 'rm -rf "$work"' EXIT
  claude=$(chezmoi --source "$src" execute-template < dot_claude/modify_settings.json.tmpl)
  codex=$(chezmoi --source "$src" execute-template < dot_codex/modify_private_config.toml.tmpl)

  # Fake op: prints test-<field> when OP_OK=1, else fails like a locked vault.
  mkdir "$work/bin"
  cat > "$work/bin/op" <<'EOF'
#!/bin/bash
[[ -z ${OP_LOG:-} ]] || echo "$*" >> "$OP_LOG"
[[ ${OP_OK:-0} == 1 ]] || exit 1
echo "test-${2##*/}"
EOF
  chmod +x "$work/bin/op"
  export PATH="$work/bin:$PATH"

  # run <script> <input file>: callers redirect stdout to a file, so trailing
  # newlines survive; a failing script fails the run (set -e) unless checked.
  run() { /bin/bash -c "$1" < "$2"; }

  # Claude: a new Mac gets the baseline.
  : > "$work/empty"
  run "$claude" "$work/empty" > "$work/c1"
  check "claude: empty file becomes the baseline" \
    '[[ $(jq -S . "$work/c1") == "$(jq -S . claude-settings.json)" ]]'

  # Claude: local-only keys and allow entries pass through untouched.
  jq '. + {autoMode: {soft_deny: ["x"]}} | .permissions.allow += ["Bash(ls:*)"]' \
    claude-settings.json > "$work/c2"
  run "$claude" "$work/c2" > "$work/c2.out"
  check "claude: unchanged file passes through byte for byte" 'cmp -s "$work/c2" "$work/c2.out"'

  # Claude: a changed shared key is put back; local keys and allow order stay.
  jq '.tui = "default" | .autoMode = {a: 1} | .permissions.allow = ["Bash(ls:*)"]' \
    claude-settings.json > "$work/c3"
  run "$claude" "$work/c3" > "$work/c3.out"
  check "claude: shared key restored" '[[ $(jq -r .tui "$work/c3.out") == fullscreen ]]'
  check "claude: autoMode kept" '[[ $(jq -c .autoMode "$work/c3.out") == "{\"a\":1}" ]]'
  check "claude: allow keeps local first, adds shared" \
    '[[ $(jq -c .permissions.allow "$work/c3.out") == "[\"Bash(ls:*)\",\"Read(~/Code/**)\"]" ]]'

  # Codex: a new Mac with 1Password unlocked gets every MCP secret.
  OP_OK=1 run "$codex" "$work/empty" > "$work/x1"
  yq -p toml -o json . "$work/x1" > "$work/x1.json"
  check "codex: slack token filled" \
    '[[ $(jq -r ".mcp_servers[\"slack-official\"].http_headers.Authorization" "$work/x1.json") == "Bearer test-SLACK_MCP_TOKEN" ]]'
  check "codex: stitch key filled" \
    '[[ $(jq -r ".mcp_servers.stitch.http_headers[\"X-Goog-Api-Key\"]" "$work/x1.json") == test-STITCH_API_KEY ]]'
  check "codex: penpot url filled" \
    '[[ $(jq -r .mcp_servers.penpot.url "$work/x1.json") == "https://design.penpot.app/mcp/stream?userToken=test-PENPOT_MCP_TOKEN" ]]'
  check "codex: shared model set" '[[ $(jq -r .model "$work/x1.json") == "$(yq -p toml -oy .model codex-config.toml)" ]]'

  # Codex: unchanged file (secrets, app-written keys) passes through, op unused.
  { cat "$work/x1"; printf '\n[projects."/tmp/x"]\ntrust_level = "trusted"\n'; } > "$work/x2"
  run "$codex" "$work/x2" > "$work/x2.out"
  check "codex: unchanged file passes through byte for byte" 'cmp -s "$work/x2" "$work/x2.out"'

  # Codex: without 1Password, servers missing a secret are left out, not half set.
  run "$codex" "$work/empty" > "$work/x3" 2> "$work/x3.err"
  yq -p toml -o json . "$work/x3" > "$work/x3.json"
  check "codex: no secret, no server" \
    '[[ $(jq -c "[.mcp_servers | keys[]?]" "$work/x3.json") == "[]" ]]'
  check "codex: says what it left out" '[[ $(grep -c "left out" "$work/x3.err") == 3 ]]'
  check "codex: no secret text in output" '! grep -q "test-" "$work/x3"'

  # Codex: an existing file missing a server's secret (removed on purpose) never
  # asks 1Password, so a daily sync can't prompt for Touch ID.
  jq 'del(.mcp_servers.penpot)' "$work/x1.json" | yq -p json -o toml . > "$work/x4"
  OP_OK=1 OP_LOG="$work/op.log" run "$codex" "$work/x4" > "$work/x4.out"
  check "codex: existing file never calls op" '[[ ! -e $work/op.log ]]'
  check "codex: removed server stays removed" 'cmp -s "$work/x4" "$work/x4.out"'

  # Codex: a secret that is only its prefix is not a secret; the server goes,
  # still without asking 1Password.
  jq '.mcp_servers["slack-official"].http_headers.Authorization = "Bearer "' "$work/x1.json" |
    yq -p json -o toml . > "$work/x5"
  OP_OK=1 OP_LOG="$work/op.log" run "$codex" "$work/x5" | yq -p toml -o json . > "$work/x5.json"
  check "codex: empty token drops the server" '[[ $(jq ".mcp_servers | has(\"slack-official\")" "$work/x5.json") == false ]]'
  check "codex: empty token never calls op" '[[ ! -e $work/op.log ]]'

  # Codex: a config that is only comments is treated as empty, not an error.
  printf '# nothing yet\n' > "$work/x6"
  check "codex: comment-only file works" 'run "$codex" "$work/x6" 2>/dev/null | yq -p toml -e .model >/dev/null'

  # Claude: local hooks stay; the shared PreToolUse hook is added beside them,
  # also when the event already has a local entry.
  jq '.hooks = {SessionStart: [{hooks: [{type: "command", command: "rex"}]}],
                PreToolUse: [{matcher: "Bash", hooks: [{type: "command", command: "x"}]}]}' \
    claude-settings.json > "$work/c5"
  run "$claude" "$work/c5" > "$work/c5.out"
  check "claude: local SessionStart hook kept" '[[ $(jq -r ".hooks.SessionStart[0].hooks[0].command" "$work/c5.out") == rex ]]'
  check "claude: local PreToolUse kept first, shared added" \
    '[[ $(jq -c "[.hooks.PreToolUse[].matcher]" "$work/c5.out") == "$(jq -c "[\"Bash\"] + [.hooks.PreToolUse[].matcher]" claude-settings.json)" ]]'
  jq 'del(.hooks.PreToolUse) | .hooks.SessionStart = [{hooks: [{type: "command", command: "rex"}]}]' \
    claude-settings.json > "$work/c6"
  run "$claude" "$work/c6" > "$work/c6.out"
  check "claude: missing PreToolUse hook is added" \
    '[[ $(jq -c .hooks.PreToolUse "$work/c6.out") == "$(jq -c .hooks.PreToolUse claude-settings.json)" ]]'
  run "$claude" "$work/c6.out" > "$work/c6.again"
  check "claude: merged hooks pass through the next time" 'cmp -s "$work/c6.out" "$work/c6.again"'

  # Claude: a local hook entry with a shared matcher (the old shared "ask" hook
  # from #23) is replaced, not kept beside the new one; other local hooks stay.
  jq '.hooks.PreToolUse = [{matcher: "Bash", hooks: [{type: "command", command: "x"}]},
        (.hooks.PreToolUse[] | .hooks[0].command = "old ask hook")]
      | .hooks.SessionStart = [{hooks: [{type: "command", command: "rex"}]}]' \
    claude-settings.json > "$work/c7"
  run "$claude" "$work/c7" > "$work/c7.out"
  check "claude: old shared hook replaced, not duplicated" \
    '[[ $(jq -c .hooks.PreToolUse "$work/c7.out") == "$(jq -c "[{matcher: \"Bash\", hooks: [{type: \"command\", command: \"x\"}]}] + .hooks.PreToolUse" claude-settings.json)" ]]'
  check "claude: no old hook left" '! grep -q "old ask hook" "$work/c7.out"'
  check "claude: SessionStart kept beside replaced hook" '[[ $(jq -r ".hooks.SessionStart[0].hooks[0].command" "$work/c7.out") == rex ]]'

  # Pabbit-Support send hook: only approve_draft and set_status match. Bypass
  # mode is denied; other modes get no decision (the normal permission flow and
  # auto mode's checks decide); unreadable input is denied.
  matcher=$(jq -r '.hooks.PreToolUse[] | select(.matcher | contains("Pabbit-Support")) | .matcher' claude-settings.json)
  hook=$(jq -r '.hooks.PreToolUse[] | select(.matcher | contains("Pabbit-Support")) | .hooks[0].command' claude-settings.json)
  for t in approve_draft set_status; do
    check "send hook: matches $t" 'grep -Eq "$matcher" <<< "mcp__claude_ai_Pabbit-Support__$t"'
  done
  for t in mcp__claude_ai_Pabbit-Support__get_ticket mcp__claude_ai_Pabbit-Support__draft_reply \
    mcp__claude_ai_Pabbit-Support__approve_draft_v2 xmcp__claude_ai_Pabbit-Support__set_status \
    mcp__claude_ai_Pabbit-Support__list_tickets Bash; do
    check "send hook: skips $t" '! grep -Eq "$matcher" <<< "$t"'
  done
  # decision <stdin text>: the hook's permissionDecision, or "none" for no output.
  decision() {
    local out
    out=$(printf '%s' "$1" | /bin/sh -c "$hook") || return 1
    if [[ -z $out ]]; then echo none; else jq -r '.hookSpecificOutput | "\(.hookEventName) \(.permissionDecision)"' <<< "$out"; fi
  }
  input() { printf '{"tool_name":"mcp__claude_ai_Pabbit-Support__approve_draft","permission_mode":"%s","tool_input":{"body":"x"}}' "$1"; }
  check "send hook: denies in bypassPermissions mode" '[[ $(decision "$(input bypassPermissions)") == "PreToolUse deny" ]]'
  check "send hook: bypass reason says to switch to auto" \
    'input bypassPermissions | /bin/sh -c "$hook" | jq -e ".hookSpecificOutput.permissionDecisionReason | contains(\"auto\")" >/dev/null'
  for mode in auto default acceptEdits plan dontAsk; do
    check "send hook: no decision in $mode mode" '[[ $(decision "$(input $mode)") == none ]]'
  done
  for bad in '' 'not json' '{"tool_name":"x"}' '{"permission_mode":null}' '[]' '5' \
    '{"permission_mode":"auto"}{"permission_mode":"auto"}'; do
    check "send hook: denies input $bad" '[[ $(decision "$bad") == "PreToolUse deny" ]]'
  done
  # A jq that prints and then fails gives one deny only.
  mkdir "$work/badjq"; printf '#!/bin/sh\necho "{\\"partial\\":1}"\nexit 2\n' > "$work/badjq/jq"; chmod +x "$work/badjq/jq"
  check "send hook: a failing jq gives exactly one deny" \
    '[[ $(input auto | PATH="$work/badjq:$PATH" /bin/sh -c "$hook" | jq -cs "map(.hookSpecificOutput.permissionDecision)") == "[\"deny\"]" ]]'
  # Without jq the hook still answers deny.
  check "send hook: denies when jq is missing" \
    '[[ $(input auto | PATH=/nonexistent /bin/sh -c "$hook" | /usr/bin/python3 -c "import json,sys; print(json.load(sys.stdin)[\"hookSpecificOutput\"][\"permissionDecision\"])") == deny ]]'
  check "send hook: a failing or timed-out hook blocks the call" \
    '[[ $(jq -r ".hooks.PreToolUse[] | select(.matcher | contains(\"Pabbit-Support\")) | .hooks[0].onFailure" claude-settings.json) == block ]]'

  # Claude: shared hooks that are not event -> array stop the apply, so a broken
  # baseline can't wipe local hooks.
  for bad in 'null' 'false' '{"PreToolUse": null}' '{"PreToolUse": {}}'; do
    jq --argjson h "$bad" '.hooks = $h' claude-settings.json > "$work/bad-base.json"
    bad_claude=$(sed "s|$src/claude-settings.json|$work/bad-base.json|" <<< "$claude")
    check "claude: shared hooks $bad fail" \
      '! run "$bad_claude" "$work/c5" >/dev/null 2> "$work/bad.err" && grep -q "hooks must map" "$work/bad.err"'
  done

  # Claude: a settings file holding two JSON documents stops the apply.
  printf '{}\n{}\n' > "$work/c4"
  check "claude: two JSON documents fail" '! run "$claude" "$work/c4" >/dev/null 2>&1'

  # Failures reach the test: a script that exits non-zero is not a pass.
  check "run passes exit codes through" '! run "exit 23" "$work/empty"'

  exit "$fail"
) || fail=1

# The temp directory must be gone afterwards.
check "temp directory removed" '[[ ! -e $work ]]'
exit "$fail"
