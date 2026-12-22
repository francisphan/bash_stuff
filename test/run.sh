#!/bin/bash

############### Tests for repo-sync and bash_profile ###############
# Runs the real files against local bare repos in a throwaway HOME. curl,
# tailscale and ssh are stubbed, so nothing leaves this machine. Needs jq.

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)" || exit 1
trap 'rm -rf "$TMP"' EXIT
FAILED=0

export HOME="$TMP/home" PEER_HOME="$TMP/peer" PATH="$TMP/stubs:$PATH"
unset XDG_CONFIG_HOME XDG_STATE_HOME "${!GIT_CONFIG_@}" "${!REPO_SYNC_@}"
export GIT_CONFIG_NOSYSTEM=1 REPO_SYNC_HOSTS="here there"
mkdir -p "$HOME/workspace" "$PEER_HOME/workspace" "$TMP/stubs" "$TMP/remotes"

git config --global user.name Test
git config --global user.email test@example.com
git config --global init.defaultBranch main
cp "$HOME/.gitconfig" "$PEER_HOME/"

stub() { printf '#!/bin/bash\n%s\n' "$2" > "$TMP/stubs/$1"; chmod +x "$TMP/stubs/$1"; }
stub curl 'exit 0'
stub hostname 'echo here'
stub tailscale 'echo "{\"Peer\":{\"x\":{\"HostName\":\"there\",\"Online\":true,\"TailscaleIPs\":[\"192.0.2.1\"]}}}"'
stub ssh 'HOME="$PEER_HOME" exec bash -s'

check() {   # check "what" <command...>
    if "${@:2}"; then echo "ok   - $1"; else echo "FAIL - $1"; FAILED=1; fi
}
has()   { grep -qF -- "$2" "$STATE/$1"; }
lacks() { ! has "$@"; }
STATE="$HOME/.local/state/repo-sync"

commit() { echo "$2" >> "$1/$2"; git -C "$1" add -A; git -C "$1" commit -qm "$2"; }

# A remote with one commit on main, cloned into $2
published() {
    git init -q --bare "$TMP/remotes/$1.git"
    git clone -q "$TMP/remotes/$1.git" "$2/$1" 2>/dev/null
    commit "$2/$1" first
    git -C "$2/$1" push -q origin main
}

# A branch that was pushed with two commits and squash-merged, its remote deleted
squash_merged() {
    git -C "$1" checkout -q -b topic
    commit "$1" a; commit "$1" b
    git -C "$1" push -q -u origin topic
    git -C "$1" checkout -q main
    git -C "$1" merge -q --squash topic >/dev/null
    git -C "$1" commit -qm "topic (squashed)"
    git -C "$1" push -q origin main
    git -C "$1" push -q origin --delete topic
}

W="$HOME/workspace"

#========== Unpushed commits with a gone upstream ==========
git init -q --bare "$TMP/remotes/empty.git"
git clone -q "$TMP/remotes/empty.git" "$W/empty" 2>/dev/null
commit "$W/empty" first

published squashed "$W"; squash_merged "$W/squashed"

published merged "$W"
git -C "$W/merged" checkout -q -b topic
commit "$W/merged" a
git -C "$W/merged" push -q -u origin topic
git -C "$W/merged" push -q origin topic:main
git -C "$W/merged" push -q origin --delete topic

git init -q --bare "$TMP/remotes/peer-empty.git"
git clone -q "$TMP/remotes/peer-empty.git" "$PEER_HOME/workspace/peer-empty" 2>/dev/null
commit "$PEER_HOME/workspace/peer-empty" first
published peer-squashed "$PEER_HOME/workspace"; squash_merged "$PEER_HOME/workspace/peer-squashed"
git clone -q "$TMP/remotes/peer-empty.git" "$W/peer-empty" 2>/dev/null
git clone -q "$TMP/remotes/peer-squashed.git" "$W/peer-squashed"

#========== A branch tracking a branch of another name ==========
published wip "$W"
git -C "$W/wip" checkout -q -b feature origin/main
commit "$W/wip" half-done
published ahead "$W"
commit "$W/ahead" second

"$REPO/bin/repo-sync" run >/dev/null
check "commits in a clone of an empty repo need attention" has attention "empty: unpushed commits (main:1)"
check "the same on the peer needs attention"                has attention "peer-empty: there has unpushed commits (main:1)"
check "a squash-merged branch does not need attention"      lacks attention "squashed"
check "a squash-merged branch is listed as info"            has status "- squashed: commits on no remote (topic:2)"
check "the same on the peer is listed as info"              has status "- peer-squashed: there has commits on no remote (topic:2)"
check "a merged branch is not mentioned"                    lacks status "merged: commits on no remote"

REPO_SYNC_AUTO_PUSH=1 "$REPO/bin/repo-sync" run >/dev/null
check "auto-push leaves main alone when feature tracks it"  test "$(git -C "$TMP/remotes/wip.git" rev-list --count main)" = 1
check "the feature branch is reported as unpushed"          has attention "wip: unpushed commits (feature:1)"
check "auto-push still pushes a branch of the same name"    test "$(git -C "$TMP/remotes/ahead.git" rev-list --count main)" = 2

#========== bash_profile ==========
mkdir -p "$HOME/.local/bin"
cp "$REPO/profiles/bash_profile" "$HOME/.bash_profile"
login_path() { env -i HOME="$HOME" TERM=dumb bash -lc 'printf "\n%s\n" "$PATH"' 2>/dev/null | tail -1; }
count_bin()  { tr : '\n' <<< "$1" | grep -cxF "$HOME/.local/bin"; }
check "a login shell has ~/.local/bin on PATH"              test "$(count_bin "$(login_path)")" = 1
echo 'PATH="$HOME/.local/bin:$PATH"' > "$HOME/.bashrc"
check "it is not added twice when .bashrc adds it"          test "$(count_bin "$(login_path)")" = 1

exit "$FAILED"
