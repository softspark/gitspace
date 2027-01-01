#!/usr/bin/env bash
# gitspace test suite.
#
# Runs against a throwaway HOME so it never touches the developer's real
# ~/.gitconfig, ~/.ssh/config or workspaces.conf. No network access required.
set -uo pipefail
unset GH_TOKEN GITHUB_TOKEN

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PASS=0
FAIL=0

ok()   { PASS=$((PASS + 1)); printf '  \033[32mok\033[0m   %s\n' "$1"; }
bad()  { FAIL=$((FAIL + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '       %s\n' "$2"; }
head_() { printf '\n\033[36m%s\033[0m\n' "$1"; }
# Called from branches that only run on a machine missing zsh or carrying an
# older git, which is why it went years without existing: nothing here reached
# it until the signing tests learned to take the other path.
skip() { printf '  \033[33mskip\033[0m %s\n' "$1"; }

# Physical path on purpose: git's own `includeIf gitdir:` does not resolve
# symlinks either, and on macOS mktemp hands back /var/... while git reports
# /private/var/... A fixture built on the symlinked form tests nothing.
SANDBOX="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$SANDBOX"' EXIT

export HOME="$SANDBOX/home"
export GITSPACE_CONF="$HOME/.config/git/workspaces.conf"
export GITSPACE_ROUTES="$HOME/.config/git/routes.gitconfig"
export GITSPACE_LIB="$HOME/.config/git/hooks"
mkdir -p "$HOME/.config/git/hooks" "$HOME/.ssh"

# Minimal ssh config so alias resolution has something to find.
cat > "$HOME/.ssh/config" <<'SSHCFG'
Host github-acme
    HostName github.com
    User git

Host gitlab-acme
    HostName gitlab.example.com
    User git
SSHCFG

install -m 0755 "$REPO/lib/resolve.sh" "$REPO/lib/guard.sh" \
                "$REPO/lib/pre-commit" "$REPO/lib/pre-push" "$GITSPACE_LIB/"

WS="$HOME/ws/Acme"
NESTED="$WS/nested"
mkdir -p "$NESTED"
cat > "$GITSPACE_CONF" <<CONF
# test fixture
Acme|$WS|dev@acme.test|acme-bot|github-acme,gitlab-acme
Nested|$NESTED|nested@acme.test||github-acme
CONF

git config --global user.useConfigOnly true
git config --global init.defaultBranch main
cat >> "$HOME/.gitconfig" <<GITCFG
[includeIf "gitdir:$WS/"]
	path = $HOME/.gitconfig-Acme
[includeIf "gitdir:$NESTED/"]
	path = $HOME/.gitconfig-Nested
GITCFG
# user.name is not optional: useConfigOnly refuses a commit without one.
printf '[user]\n\tname = Acme Bot\n\temail = dev@acme.test\n[core]\n\thooksPath = %s\n' "$GITSPACE_LIB" > "$HOME/.gitconfig-Acme"
printf '[user]\n\tname = Nested Bot\n\temail = nested@acme.test\n[core]\n\thooksPath = %s\n' "$GITSPACE_LIB" > "$HOME/.gitconfig-Nested"

new_repo() { rm -rf "$1"; mkdir -p "$1"; git -C "$1" init -q; echo x > "$1/f.txt"; git -C "$1" add f.txt; }

# --------------------------------------------------------------------------
head_ "guard: workspace resolution"

new_repo "$WS/repo"
if git -C "$WS/repo" commit -q -m t 2>/dev/null; then
  got=$(git -C "$WS/repo" log -1 --format=%ae)
  if [ "$got" = "dev@acme.test" ]; then
    ok "commit in a workspace is signed with its e-mail"
  else
    bad "wrong signing address" "got $got"
  fi
else
  bad "commit in a valid workspace was refused"
fi

# The nested workspace must win over its parent (longest prefix).
new_repo "$NESTED/repo"
if git -C "$NESTED/repo" commit -q -m t 2>/dev/null; then
  got=$(git -C "$NESTED/repo" log -1 --format=%ae)
  if [ "$got" = "nested@acme.test" ]; then
    ok "nested workspace wins over its parent"
  else
    bad "nested workspace lost to parent" "got $got"
  fi
else
  bad "commit in the nested workspace was refused"
fi

# --------------------------------------------------------------------------
head_ "guard: refusals"

new_repo "$WS/wrong"
git -C "$WS/wrong" config user.email intruder@example.com
if git -C "$WS/wrong" commit -q -m t 2>/dev/null; then
  bad "a commit with the wrong e-mail was allowed"
else
  ok "commit with the wrong e-mail is refused"
fi

OUT="$SANDBOX/outside"
new_repo "$OUT"
if git -C "$OUT" commit -q -m t 2>/dev/null; then
  bad "a commit outside every workspace was allowed"
else
  ok "commit outside every workspace is refused"
fi

# --------------------------------------------------------------------------
head_ "pre-push"

new_repo "$WS/push"
git -C "$WS/push" commit -q -m t
git -C "$WS/push" remote add origin "github-acme:acme/thing.git"
mkdir -p "$HOME/.config/gh"
printf 'github.com:\n  user: acme-bot\n' > "$HOME/.config/gh/hosts.yml"
if (cd "$WS/push" && sh "$GITSPACE_LIB/pre-push" origin "github-acme:acme/thing.git" </dev/null >/dev/null 2>&1); then
  ok "push with a matching alias and gh account passes"
else
  bad "push with a matching alias and gh account was refused"
fi

printf 'github.com:\n  user: someone-else\n' > "$HOME/.config/gh/hosts.yml"
if (cd "$WS/push" && sh "$GITSPACE_LIB/pre-push" origin "github-acme:acme/thing.git" </dev/null >/dev/null 2>&1); then
  bad "push with the wrong gh account was allowed"
else
  ok "push with the wrong gh account is refused"
fi
printf 'github.com:\n  user: acme-bot\n' > "$HOME/.config/gh/hosts.yml"

git -C "$WS/push" remote set-url origin "git@github.com:acme/thing.git"
if (cd "$WS/push" && sh "$GITSPACE_LIB/pre-push" origin "git@github.com:acme/thing.git" </dev/null >/dev/null 2>&1); then
  bad "push over a non-aliased GitHub remote was allowed"
else
  ok "push over a non-aliased remote is refused"
fi

# A remote URL can carry credentials, including in its query string.
git -C "$WS/push" remote set-url origin "https://gitlab.example.test/repo?token=push-fixture"
out=$(cd "$WS/push" && sh "$GITSPACE_LIB/pre-push" origin </dev/null 2>&1)
rc=$?
if [ "$rc" -eq 1 ] && [[ "$out" == *"wrong key"* && "$out" != *push-fixture* ]]; then
  ok "a wrong-key refusal hides the remote URL"
else
  bad "expected a wrong-key refusal without the remote URL"
fi

# A GitLab remote must not be judged by the gh account.
git -C "$WS/push" remote set-url origin "gitlab-acme:group/sub/thing.git"
printf 'github.com:\n  user: someone-else\n' > "$HOME/.config/gh/hosts.yml"
if (cd "$WS/push" && sh "$GITSPACE_LIB/pre-push" origin "gitlab-acme:group/sub/thing.git" </dev/null >/dev/null 2>&1); then
  ok "GitLab remote ignores the active gh account"
else
  bad "GitLab remote was blocked by the gh account check"
fi

# --------------------------------------------------------------------------
head_ "hook chaining"

new_repo "$WS/chain"
git -C "$WS/chain" commit -q -m t
mkdir -p "$WS/chain/.git/hooks"
printf '#!/bin/sh\necho CHAINED\nexit 0\n' > "$WS/chain/.git/hooks/pre-push"
chmod +x "$WS/chain/.git/hooks/pre-push"
git -C "$WS/chain" remote add origin "github-acme:acme/thing.git"
printf 'github.com:\n  user: acme-bot\n' > "$HOME/.config/gh/hosts.yml"
out=$(cd "$WS/chain" && sh "$GITSPACE_LIB/pre-push" origin "github-acme:acme/thing.git" </dev/null 2>&1)
case "$out" in
  *CHAINED*) ok "the repository's own pre-push still runs" ;;
  *)         bad "repository hook was not chained" "output: $out" ;;
esac

# --------------------------------------------------------------------------
head_ "workspace records"
if command -v zsh >/dev/null 2>&1; then
  records="$SANDBOX/records"
  mkdir -p "$records"
  printf '# fixture\n' > "$records/workspaces.conf"
  record_command() {
    HOME="$records" GITSPACE_CONF="$records/workspaces.conf" GITSPACE_ROUTES="$records/routes.gitconfig" zsh -c '
      source "$1"; shift; gitspace "$@"
    ' zsh "$REPO/gitspace.plugin.zsh" "$@" >/dev/null 2>&1
  }

  for field in --as --email --gh --alias --name path; do
    value='bad|field'
    case "$field" in
      --email|--name) value=$'bad\nfield' ;;
      --gh) value=$'bad\rfield' ;;
    esac
    args=("$records/new" "$field" "$value")
    if [ "$field" = path ]; then args=("$records/$value" --as valid); fi
    record_command add --email test@example.test "${args[@]}"
    rc=$?
    if [ "$rc" -eq 2 ] && [ "$(cat "$records/workspaces.conf")" = '# fixture' ]; then
      ok "add rejects record separators in $field"
    else
      bad "add failed to reject a record separator in $field before writing"
    fi
  done

  printf 'aXb|%s/other|other@example.test|||\n' "$records" >> "$records/workspaces.conf"
  control="$SANDBOX/control.gitconfig"
  printf '# control\n' > "$control"
  if GITSPACE_ROUTES="$control" record_command add "$records/new" --as a.b --email test@example.test; then
    ok "a dot in a new workspace name matches literally"
  else
    bad "a distinct workspace was treated as a duplicate"
  fi
  if GITSPACE_ROUTES="$control" record_command remove a.b && grep -q '^aXb|' "$records/workspaces.conf" &&
      ! grep -Fq 'a.b|' "$records/workspaces.conf" && ! record_command remove 'a.*'; then
    ok "remove matches only the exact workspace name"
  else
    bad "remove treated a workspace name as a pattern"
  fi
  if printf '# control\n' | cmp -s - "$control" && [ -f "$records/routes.gitconfig" ]; then
    ok "add and remove leave inherited routes untouched in record tests"
  else
    bad "record tests wrote routes outside their fixture"
  fi

  printf 'aXb@example.test old\na.b@example.test stale\n' > "$records/allowed_signers"
  printf 'ssh-ed25519 fixture\n' > "$records/key.pub"
  if HOME="$records" GITSPACE_CONF="$records/workspaces.conf" zsh -c '
      source "$1"; _gs_register_signer a.b@example.test "$HOME/key.pub"
    ' zsh "$REPO/gitspace.plugin.zsh" &&
      [ "$(cat "$records/allowed_signers")" = 'aXb@example.test old
a.b@example.test namespaces="git" ssh-ed25519 fixture' ]; then
    ok "signer registration replaces only the exact address"
  else
    bad "signer registration changed the wrong records"
  fi

  for name in '' '#hidden' $' \t#hidden'; do
    args=("$records/hidden" --as "$name")
    if [ -z "$name" ]; then args=(/); fi
    cp "$records/workspaces.conf" "$records/before"
    record_command add "${args[@]}" --email test@example.test
    rc=$?
    if [ "$rc" -eq 2 ] && cmp -s "$records/before" "$records/workspaces.conf" && [ ! -d "$records/hidden" ]; then
      ok "add rejects an empty or commented workspace name before writing"
    else
      bad "add accepted an empty or commented workspace name"
    fi
  done
  if record_command add "$records/visible" --as 'team #1' --email test@example.test &&
      record_command remove 'team #1'; then
    ok "a hash inside a workspace name remains valid"
  else
    bad "a hash inside a workspace name broke registration or removal"
  fi

  # Fail only the rewrite, leaving the workspace lookup and path helpers intact.
  for failure in signer:awk signer:print signer:mv remove:awk remove:mv; do
    work="$SANDBOX/$failure"
    mkdir -p "$work"
    target=allowed_signers
    if [[ "$failure" == remove:* ]]; then target=workspaces.conf; fi
    cp "$records/$target" "$work/$target"
    HOME="$work" TMPDIR="$work" GITSPACE_CONF="$work/workspaces.conf" \
      GITSPACE_ROUTES="$work/routes.gitconfig" zsh -s -- "$REPO/gitspace.plugin.zsh" "$failure" "$records/key.pub" <<'ZSH'
source "$1"
failure=$2
awk() {
  if [[ "$failure" == *:awk && "${argv[-1]}" == "$HOME/"* ]]; then return 1; fi
  command awk "$@"
}
print() {
  if [[ "$failure" == signer:print && "$*" == *namespaces=* ]]; then return 1; fi
  builtin print "$@"
}
mv() {
  if [[ "$failure" == *:mv ]]; then return 1; fi
  command mv "$@"
}
if [[ "$failure" == signer:* ]]; then
  _gs_register_signer a.b@example.test "$3"
else
  gitspace remove aXb
fi
ZSH
    rc=$?
    if [ "$rc" -eq 1 ] && cmp -s "$records/$target" "$work/$target" &&
        [ "$(find "$work" ! -path "$work" -print)" = "$work/$target" ]; then
      ok "$failure preserves the original and leaves no temporary file"
    else
      bad "$failure failed to protect the original or clean up"
    fi
  done

  cp "$records/workspaces.conf" "$records/before"
  HOME="$records" GITSPACE_CONF="$records/workspaces.conf" GITSPACE_ROUTES="$records/routes.gitconfig" \
    zsh -s -- "$REPO/gitspace.plugin.zsh" >/dev/null 2>&1 <<'ZSH'
source "$1"
_gs_git_can_sign_ssh() { return 0; }
_gs_alias_host() { print github.com; }
_gs_alias_key() { print -r -- "$HOME/key"; }
_gs_register_signer() { return 1; }
gitspace add "$HOME/failed" --email test@example.test --alias github-test --sign
ZSH
  rc=$?
  if [ "$rc" -eq 1 ] && cmp -s "$records/before" "$records/workspaces.conf" && [ ! -e "$records/.gitconfig-failed" ]; then
    ok "add stops before registration when the signer update fails"
  else
    bad "add ignored a failed signer update"
  fi
else
  skip "workspace records (zsh unavailable)"
fi

# --------------------------------------------------------------------------
head_ "signing (--sign)"

# A real key pair, so the signing path is exercised rather than mocked.
ssh-keygen -t ed25519 -f "$HOME/.ssh/id_ed25519_acme" -N "" -q -C "acme"
cat >> "$HOME/.ssh/config" <<SSHCFG

Host github-signed
    HostName github.com
    User git
    IdentityFile $HOME/.ssh/id_ed25519_acme
SSHCFG

# git learned ssh signing in 2.34, and this suite has to run on whatever git the
# machine has. On an older one the correct behaviour is a refusal, not a signed
# commit: writing gpg.format = ssh there makes EVERY commit in the workspace die
# on "bad config variable". So the branch is chosen here and both are asserted.
GITV=$(git --version | awk '{print $3}')
GITMAJ=${GITV%%.*}; GITMIN=${GITV#*.}; GITMIN=${GITMIN%%.*}
if [ "$GITMAJ" -gt 2 ] || { [ "$GITMAJ" -eq 2 ] && [ "$GITMIN" -ge 34 ]; }; then
  GIT_CAN_SIGN=1
else
  GIT_CAN_SIGN=0
fi

if command -v zsh >/dev/null 2>&1 && [ "$GIT_CAN_SIGN" -eq 0 ]; then
  out=$(zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
                source '$REPO/gitspace.plugin.zsh'
                gitspace add '$HOME/ws/OldGit' --email s@acme.test --name S \
                             --alias github-signed --sign" 2>&1)
  case "$out" in
    *"cannot sign with ssh"*) ok "--sign is refused on git $GITV (needs 2.34)" ;;
    *) bad "--sign was accepted on a git that cannot do it" "$out" ;;
  esac
  if [ -f "$HOME/.gitconfig-OldGit" ]; then
    bad "the refused workspace was written anyway - commits there would break"
  else
    ok "nothing was written for the refused workspace"
  fi
fi

if command -v zsh >/dev/null 2>&1 && [ "$GIT_CAN_SIGN" -eq 1 ]; then
  SIGNED="$HOME/ws/Signed"
  zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
          source '$REPO/gitspace.plugin.zsh'
          gitspace add '$SIGNED' --email signer@acme.test --name Signer \
                       --alias github-signed --sign" >/dev/null 2>&1

  cfg="$HOME/.gitconfig-Signed"
  if grep -qE '^[[:space:]]*gpgsign[[:space:]]*=[[:space:]]*true' "$cfg" 2>/dev/null; then
    ok "--sign writes commit.gpgsign"
  else
    bad "--sign did not enable gpgsign"
  fi
  if grep -q 'format = ssh' "$cfg" 2>/dev/null; then
    ok "--sign sets gpg.format = ssh"
  else
    bad "gpg.format not set to ssh"
  fi
  if grep -q "signer@acme.test " "$HOME/.config/git/allowed_signers" 2>/dev/null; then
    ok "--sign registers the key in allowed_signers"
  else
    bad "allowed_signers not updated"
  fi

  # A real signed commit must verify against that allowed-signers file.
  mkdir -p "$SIGNED/r" && git -C "$SIGNED/r" init -q
  echo x > "$SIGNED/r/f" && git -C "$SIGNED/r" add f
  if git -C "$SIGNED/r" commit -q -m signed 2>/dev/null; then
    if git -C "$SIGNED/r" log -1 --show-signature 2>&1 | grep -q 'Good .*signature'; then
      ok "a signed commit verifies locally"
    else
      bad "signed commit does not verify" "$(git -C "$SIGNED/r" log -1 --show-signature 2>&1 | head -2 | tr '\n' ' ')"
    fi
  else
    bad "signed commit was refused"
  fi

  # --sign without an alias has no key to sign with and must refuse.
  out=$(zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
                source '$REPO/gitspace.plugin.zsh'
                gitspace add '$HOME/ws/NoKey' --email x@acme.test --sign" 2>&1)
  case "$out" in
    *"needs at least one --alias"*) ok "--sign without --alias is refused" ;;
    *) bad "--sign without --alias was accepted" ;;
  esac
else
  skip "signing tests (zsh not installed)"
fi

# --------------------------------------------------------------------------
head_ "doctor: key existence"

if command -v zsh >/dev/null 2>&1; then
  cat >> "$HOME/.ssh/config" <<SSHCFG

Host github-ghostkey
    HostName github.com
    User git
    IdentityFile $HOME/.ssh/does_not_exist
SSHCFG
  printf 'Ghost|%s/ws/Ghost|ghost@acme.test||github-ghostkey\n' "$HOME" >> "$GITSPACE_CONF"
  mkdir -p "$HOME/ws/Ghost"
  out=$(zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
                source '$REPO/gitspace.plugin.zsh'; gitspace doctor" 2>&1)
  case "$out" in
    *"key missing"*) ok "doctor reports a missing IdentityFile" ;;
    *) bad "doctor accepted an alias whose key does not exist" ;;
  esac
  # Keep the rest of the suite deterministic.
  grep -v '^Ghost|' "$GITSPACE_CONF" > "$SANDBOX/c" && mv "$SANDBOX/c" "$GITSPACE_CONF"
else
  skip "doctor key tests (zsh not installed)"
fi

# --------------------------------------------------------------------------
head_ "audit"

if command -v zsh >/dev/null 2>&1; then
  # Plant a commit authored as the OTHER workspace's identity.
  new_repo "$WS/leaky"
  git -C "$WS/leaky" -c user.email=nested@acme.test -c user.name=N \
      commit -q -m leak --no-verify
  out=$(zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
                source '$REPO/gitspace.plugin.zsh'; gitspace audit" 2>&1)
  case "$out" in
    *"leaky"*"wrong workspace identity"*) ok "audit detects identity leakage" ;;
    *) bad "audit missed a commit authored as another workspace" ;;
  esac
  # A third party's address must NOT be a finding.
  new_repo "$WS/thirdparty"
  git -C "$WS/thirdparty" -c user.email=colleague@example.com -c user.name=C \
      commit -q -m ext --no-verify
  out=$(zsh -c "source '$REPO/gitspace.plugin.zsh'; gitspace audit" 2>&1)
  case "$out" in
    *"thirdparty"*) bad "audit flagged a third-party author as a finding" ;;
    *) ok "audit ignores third-party authors" ;;
  esac

  # The JSON contract covers real repositories, hostile URLs, nested ownership,
  # linked worktrees and escaped paths. No token or e-mail belongs in the report.
  audit_repo="$WS/quote\"slash\\repo"$'\t\nż'
  new_repo "$audit_repo"
  git -C "$audit_repo" remote add origin 'https://user:secret-token@example.test/r.git'
  git -C "$WS/leaky" worktree add -q --detach "$WS/linked" HEAD
  git -C "$WS/leaky" worktree add -q --detach "$WS/.worktrees/leaky" HEAD
  git -C "$NESTED/repo" worktree add -q --detach "$NESTED/.worktrees/owned" HEAD
  printf 'uncommitted fixture\n' > "$NESTED/.worktrees/owned/audit-fixture.txt"
  git -C "$WS/leaky" config core.fsmonitor "touch '$SANDBOX/fsmonitor-ran'"
  root_repo="$SANDBOX/root-workspace"
  new_repo "$root_repo"
  git -C "$root_repo" remote add origin 'https://example.test/r.git'
  printf 'Root|%s|dev@acme.test||github-acme\n' "$root_repo" >> "$GITSPACE_CONF"
  zsh -c "source '$REPO/gitspace.plugin.zsh'; gitspace audit --json" > "$SANDBOX/audit.json"
  audit_code=$?
  if [ "$audit_code" -eq 1 ] && node --input-type=module - "$SANDBOX/audit.json" "$audit_repo" "$NESTED/repo" "$WS/linked" "$root_repo" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
const [file, quoted, nested, linked, root] = process.argv.slice(2);
const raw = readFileSync(file, 'utf8');
const report = JSON.parse(raw);
assert.equal(report.schemaVersion, 1);
assert(report.findings.some(f => f.repository === quoted && f.ruleId === 'remote-alias'));
assert(report.findings.some(f => f.repository === linked && f.ruleId === 'identity-leak'));
assert.equal(report.findings.filter(f => f.repository.endsWith('/.worktrees/leaky') && f.ruleId === 'identity-leak').length, 1);
assert(report.findings.some(f => f.repository.endsWith('/.worktrees/owned') && f.ruleId === 'dirty-worktree'));
assert(!report.findings.some(f => f.repository.endsWith('/.worktrees/owned') && f.ruleId === 'identity-leak'));
assert.equal(report.findings.filter(f => f.repository === root && f.ruleId === 'remote-alias').length, 1);
assert(!report.findings.some(f => f.repository === nested && f.ruleId === 'identity-leak'));
assert(!report.findings.some(f => f.repository.endsWith('/thirdparty') && f.ruleId === 'identity-leak'));
assert(!raw.includes('secret-token'));
assert(!raw.includes('@acme.test'));
JS
  then ok "JSON audit detects leaks and worktrees without leaking URL credentials or misclassifying nested repos"
  else bad "JSON audit contract failed"; fi
  if [ ! -e "$SANDBOX/fsmonitor-ran" ]; then
    ok "audit does not execute repository fsmonitor hooks"
  else bad "audit executed a repository hook"; fi

  zsh -c "source '$REPO/gitspace.plugin.zsh'; gitspace audit --sarif" > "$SANDBOX/audit.sarif"
  if node --input-type=module - "$SANDBOX/audit.sarif" "$audit_repo" <<'JS'
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
const raw = readFileSync(process.argv[2], 'utf8');
const report = JSON.parse(raw);
assert.equal(report.version, '2.1.0');
assert(report.runs[0].results.some(result => result.ruleId === 'remote-alias'
  && result.level === 'error'
  && fileURLToPath(result.locations[0].physicalLocation.artifactLocation.uri) === process.argv[3]));
assert(!raw.includes('secret-token'));
JS
  then ok "SARIF maps real findings to correctly escaped artifact URIs"
  else bad "SARIF audit contract failed"; fi

  for invalid in '--limit' '--limit 0' '--limit nope' '--unknown' 'stray'; do
    zsh -c "source '$REPO/gitspace.plugin.zsh'; gitspace audit $invalid" >/dev/null 2>&1
    if [ "$?" -eq 2 ]; then ok "audit rejects $invalid"; else bad "audit accepted $invalid"; fi
  done
else
  skip "audit tests (zsh not installed)"
fi

# --------------------------------------------------------------------------
head_ "doctor: stale installed hooks"

if command -v zsh >/dev/null 2>&1; then
  # The installed hooks are copies; the plugin may be a symlink to a checkout.
  # A drifted copy must be reported, not assumed current.
  cp "$GITSPACE_LIB/guard.sh" "$SANDBOX/guard.orig"
  printf '\n# drifted\n' >> "$GITSPACE_LIB/guard.sh"
  out=$(zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
                source '$REPO/gitspace.plugin.zsh'; gitspace doctor" 2>&1)
  case "$out" in
    *"guard.sh differs from the plugin source"*) ok "doctor detects a stale installed hook" ;;
    *) bad "doctor did not notice a drifted hook" ;;
  esac
  cp "$SANDBOX/guard.orig" "$GITSPACE_LIB/guard.sh"

  out=$(zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
                source '$REPO/gitspace.plugin.zsh'; gitspace doctor" 2>&1)
  case "$out" in
    *"differs from the plugin source"*) bad "doctor reports drift on identical hooks" ;;
    *) ok "matching hooks are not reported as drifted" ;;
  esac
else
  skip "hook drift tests (zsh not installed)"
fi

# --------------------------------------------------------------------------
head_ "installer"

if node --check "$REPO/bin/gitspace-install.mjs" 2>/dev/null; then
  ok "installer parses"
else
  bad "installer has a syntax error"
fi

out=$(node "$REPO/bin/gitspace-install.mjs" path 2>&1)
if [ "$out" = "$REPO" ]; then
  ok "installer reports its package directory"
else
  bad "wrong package directory" "got $out"
fi

# --------------------------------------------------------------------------
head_ "gh wrapper"

# The wrapper exists for the shells the chpwd hook cannot reach, so it is tested
# the way they use it: through $PATH, with no plugin sourced anywhere.
#
# Two directories: the wrapper goes in the first, a stub standing in for the
# real gh in the second. The stub answers `auth token --user X` with a token
# naming the account. Other commands report only which fixture matched.
GHBIN="$SANDBOX/ghbin"
GHREAL="$SANDBOX/ghreal"
mkdir -p "$GHBIN" "$GHREAL"
install -m 0755 "$REPO/lib/gh" "$GHBIN/gh"
cat > "$GHREAL/gh" <<'STUBGH'
#!/bin/sh
if [ "${1:-}" = auth ] && [ "${2:-}" = token ]; then
  printf 'tok-for-%s\n' "${4:-}"
  exit 0
fi
case "${GH_TOKEN:-}" in
  '') token='<unset>' ;;
  tok-for-acme-bot) token=workspace ;;
  caller-token) token=caller ;;
  *) token=unexpected ;;
esac
printf 'ran=%s GH_TOKEN=%s\n' "${1:-}" "$token"
STUBGH
chmod +x "$GHREAL/gh"

out=$(GH_TOKEN=unexpected-fixture "$GHREAL/gh" api user)
if [[ "$out" == "ran=api GH_TOKEN=unexpected" ]]; then
  ok "the gh stub hides unexpected tokens"
else
  bad "the gh stub failed to redact an unexpected token"
fi

wrapped() { ( cd "$1" && PATH="$GHBIN:$GHREAL:/usr/bin:/bin" gh "${@:2}" 2>&1 ); }

out=$(wrapped "$WS" api user)
case "$out" in
  *"GH_TOKEN=workspace"*) ok "the workspace account is used without switching" ;;
  *) bad "wrapper did not supply the workspace account" "$out" ;;
esac

# Nested workspaces resolve by longest prefix here as everywhere else, and this
# one binds no account: an empty field must mean "leave gh alone", not "".
out=$(wrapped "$NESTED" api user)
case "$out" in
  *"GH_TOKEN=<unset>"*) ok "a workspace with no gh account is left alone" ;;
  *) bad "wrapper invented an account for a workspace that binds none" "$out" ;;
esac

out=$(wrapped "$SANDBOX" api user)
case "$out" in
  *"GH_TOKEN=<unset>"*) ok "outside every workspace the call is untouched" ;;
  *) bad "wrapper acted outside a workspace" "$out" ;;
esac

# `gh auth switch` refuses to run while GH_TOKEN is set, and `gh auth status`
# reports the token's account as the active one. Handing a token to the command
# people use to inspect their identity would make it lie.
out=$(wrapped "$WS" auth status)
case "$out" in
  *"GH_TOKEN=<unset>"*) ok "gh auth is never given a token" ;;
  *) bad "wrapper injected a token into gh auth" "$out" ;;
esac

# CI sets GH_TOKEN on purpose. A wrapper that overrides it decides it knows
# better than the caller.
out=$( cd "$WS" && PATH="$GHBIN:$GHREAL:/usr/bin:/bin" GH_TOKEN=caller-token gh api user 2>&1 )
case "$out" in
  *"GH_TOKEN=caller"*) ok "a token the caller set is not overridden" ;;
  *) bad "wrapper overrode the caller's GH_TOKEN" "$out" ;;
esac

# With only the wrapper on $PATH there is no other gh to find — and no dirname,
# cut or grep either, which is how this went wrong the first time: self-detection
# that shells out cannot run when $PATH is the thing being stripped, so the
# wrapper failed to recognise itself and exec'd itself forever.
#
# Bounded on purpose. A regression here is an infinite exec loop, and a test
# that hangs reports nothing, blocks CI and has to be killed by hand; five
# seconds and a verdict is worth more than a perfect diagnosis that never
# arrives.
bounded() {
  local secs=$1; shift
  ( "$@" ) >"$SANDBOX/bounded.out" 2>&1 &
  local pid=$!
  ( sleep "$secs"; kill -9 "$pid" 2>/dev/null ) >/dev/null 2>&1 &
  local killer=$!
  wait "$pid"; local rc=$?
  { kill -9 "$killer"; wait "$killer"; } 2>/dev/null
  return $rc
}

bounded 5 env -i HOME="$HOME" GITSPACE_CONF="$GITSPACE_CONF" GITSPACE_LIB="$GITSPACE_LIB" \
             PATH="$GHBIN" "$GHBIN/gh" api user
rc=$?
out=$(cat "$SANDBOX/bounded.out")
if [ "$rc" -eq 137 ]; then
  bad "the wrapper recursed instead of reporting a missing gh (killed after 5s)" "$out"
elif [ "$rc" -eq 127 ] && printf '%s' "$out" | grep -q 'gitspace:'; then
  ok "with no real gh the wrapper reports it instead of recursing"
else
  bad "wrapper did not handle a missing real gh" "rc=$rc $out"
fi

# The point of the whole design is that no terminal changes another one's
# account. Asserted on the source rather than on hosts.yml, which other tests in
# this suite write for their own fixtures: the property is "this file never
# switches", and that is exactly what it reads.
if grep -q 'auth switch' "$REPO/lib/gh"; then
  bad "the wrapper switches accounts - that is the global state it exists to avoid"
else
  ok "the wrapper never switches the active account"
fi

# --------------------------------------------------------------------------
head_ "owner routes"

# A package manager fetches a git dependency from its own cache directory, where
# no workspace includeIf applies. The route must reach it there, so it is tested
# from a directory outside every workspace.
if command -v zsh >/dev/null 2>&1; then
  ROUTES="$HOME/.config/git/routes.gitconfig"
  zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
          source '$REPO/gitspace.plugin.zsh'; gitspace install" >/dev/null 2>&1

  CACHE="$SANDBOX/pkg-cache/dep"
  rm -rf "$CACHE"; mkdir -p "$CACHE"; git -C "$CACHE" init -q
  git -C "$CACHE" remote add origin "git@github.com:acme-bot/dep.git"
  got=$(git -C "$CACHE" ls-remote --get-url origin)
  if [ "$got" = "github-acme:acme-bot/dep.git" ]; then
    ok "outside every workspace, the gh account's repositories go over its alias"
  else
    bad "owner route not applied outside the workspace" "got $got"
  fi

  git -C "$CACHE" remote set-url origin "https://github.com/acme-bot/dep.git"
  got=$(git -C "$CACHE" ls-remote --get-url origin)
  if [ "$got" = "github-acme:acme-bot/dep.git" ]; then
    ok "the https form is routed as well"
  else
    bad "https remote of the gh account not routed" "got $got"
  fi

  git -C "$CACHE" remote set-url origin "git@github.com:stranger/dep.git"
  got=$(git -C "$CACHE" ls-remote --get-url origin)
  if [ "$got" = "git@github.com:stranger/dep.git" ]; then
    ok "another owner's repositories are left alone"
  else
    bad "a foreign owner was rerouted" "got $got"
  fi

  # Only the github.com alias carries the account; the GitLab one never does.
  if grep -q 'gitlab-acme' "$ROUTES"; then
    bad "a gh account was routed over a non-GitHub alias"
  else
    ok "routes use the workspace's GitHub alias only"
  fi

  out=$(zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
                source '$REPO/gitspace.plugin.zsh'; gitspace doctor" 2>&1)
  case "$out" in
    *"github.com:acme-bot/* -> github-acme"*) ok "doctor lists the route" ;;
    *) bad "doctor does not list the route" "$out" ;;
  esac

  # A row added by hand, without gitspace add, leaves the routes behind.
  printf 'Late|%s/ws/Late|late@acme.test|late-bot|github-acme\n' "$HOME" >> "$GITSPACE_CONF"
  mkdir -p "$HOME/ws/Late"
  out=$(zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
                source '$REPO/gitspace.plugin.zsh'; gitspace doctor" 2>&1)
  case "$out" in
    *"routes.gitconfig is out of date"*) ok "doctor reports routes behind workspaces.conf" ;;
    *) bad "doctor accepted stale routes" ;;
  esac

  zsh -c "GITSPACE_CONF='$GITSPACE_CONF' GITSPACE_LIB='$GITSPACE_LIB'
          source '$REPO/gitspace.plugin.zsh'; gitspace remove Late" >/dev/null 2>&1
  if grep -q 'late-bot' "$ROUTES"; then
    bad "remove left the workspace's route behind"
  else
    ok "remove drops the workspace's route"
  fi

  if [ "$(grep -c "path = $ROUTES" "$HOME/.gitconfig")" -eq 1 ]; then
    ok "the routes are included once, however often they are rewritten"
  else
    bad "routes include missing or duplicated in ~/.gitconfig"
  fi
else
  skip "owner route tests (zsh not installed)"
fi

# --------------------------------------------------------------------------
head_ "zsh syntax"

if command -v zsh >/dev/null 2>&1; then
  for f in gitspace.plugin.zsh _gitspace; do
    if zsh -n "$REPO/$f" 2>/dev/null; then ok "$f parses"; else bad "$f has a syntax error"; fi
  done
else
  printf '  \033[33mskip\033[0m zsh not installed\n'
fi

# --------------------------------------------------------------------------
printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
