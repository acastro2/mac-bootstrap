# shellcheck shell=bash
# lib/phases/49-claude-plugins.sh — install the Claude Code marketplaces and
# enabled plugins declared in ~/.claude/settings.json. Runs after config-repos
# so the settings file is present. A plugin that needs a login or a manual
# marketplace is reported as a warning, never a failed run.
# Contract: docs/den/CONTRACT.md ("Host vs VM").

den_phase claude-plugins \
  --title "Claude Code plugins" \
  --about "marketplaces and enabled plugins from ~/.claude/settings.json" \
  --os any \
  --needs "gh net"

phase_claude_plugins() {
  local settings="$HOME/.claude/settings.json"
  local known="$HOME/.claude/plugins/known_marketplaces.json"
  local installed="$HOME/.claude/plugins/installed_plugins.json"
  local claude="" failed="" name="" repo="" id="" market="" out=""

  if command -v claude >/dev/null 2>&1; then
    claude=$(command -v claude)
  elif [ -x "$HOME/.local/bin/claude" ]; then
    claude="$HOME/.local/bin/claude"
  fi
  if [ -z "$claude" ]; then
    den_skip "Claude Code is not installed" "den up --only=agents"
  fi
  if [ ! -f "$settings" ]; then
    den_skip "$HOME/.claude/settings.json is missing" "den up --only=config-repos"
  fi
  if ! command -v jq >/dev/null 2>&1; then
    den_skip "jq is not installed" "den up --only=packages"
  fi

  while IFS=$'\t' read -r name repo; do
    [ -n "$name" ] || continue
    if [ -f "$known" ] && jq -e --arg n "$name" '.[$n]' "$known" >/dev/null 2>&1; then
      continue
    fi
    [ -n "$repo" ] || continue
    ui_step "adding marketplace $name ($repo)"
    if out=$("$claude" plugin marketplace add "$repo" 2>&1); then
      ui_ok "marketplace $name added"
    else
      ui_warn "marketplace $name failed: ${out##*$'\n'}"
      failed="$failed marketplace:$name"
    fi
  done < <(jq -r '.extraKnownMarketplaces // {} | to_entries[] | [.key, (.value.source.repo // "")] | @tsv' "$settings")

  while IFS= read -r id; do
    [ -n "$id" ] || continue
    market=${id#*@}
    case $market in
      builtin|synced) continue ;;
    esac
    if [ -f "$installed" ] && jq -e --arg id "$id" '.plugins[$id]' "$installed" >/dev/null 2>&1; then
      continue
    fi
    if [ ! -f "$known" ] || ! jq -e --arg m "$market" '.[$m]' "$known" >/dev/null 2>&1; then
      ui_warn "plugin $id: marketplace $market is not configured; add it, then run den up --only=claude-plugins"
      continue
    fi
    ui_step "installing Claude plugin $id"
    if out=$("$claude" plugin install -y "$id" 2>&1); then
      ui_ok "plugin $id installed"
    else
      ui_warn "plugin $id failed: ${out##*$'\n'}"
      failed="$failed $id"
    fi
  done < <(jq -r '.enabledPlugins // {} | to_entries[] | select(.value == true) | .key' "$settings")

  if [ -n "$failed" ]; then
    ui_warn "some Claude plugins did not install:$failed (run den up --only=claude-plugins after login)"
  else
    ui_ok "Claude plugins are installed"
  fi
  return 0
}
