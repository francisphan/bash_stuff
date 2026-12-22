#!/bin/bash

############### Tests for repo-sync, setup.sh and the profiles ###############
# Runs the real files against local bare repos in a throwaway HOME. curl,
# tailscale and ssh are stubbed, so nothing leaves this machine. Needs jq; the tmux check is
# skipped where tmux is missing.

REPO="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)" || exit 1
trap 'tmux -L test kill-server 2>/dev/null; rm -rf "$TMP"' EXIT
FAILED=0

export HOME="$TMP/home" PEER_HOME="$TMP/peer" PATH="$TMP/stubs:$PATH"
unset XDG_CONFIG_HOME XDG_STATE_HOME "${!GIT_CONFIG_@}" "${!REPO_SYNC_@}"
export TMUX_TMPDIR="$TMP"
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

#========== Linked worktrees ==========
published parent "$W"
git -C "$W/parent" worktree add -q "$W/parent-wt" -b fix 2>/dev/null
published peer-parent "$PEER_HOME/workspace"
git -C "$PEER_HOME/workspace/peer-parent" worktree add -q "$PEER_HOME/workspace/peer-parent-wt" -b fix 2>/dev/null
# Its .git is a file too, but it is a repo of its own
published peer-moved "$PEER_HOME/workspace"
git -C "$PEER_HOME/workspace/peer-moved" init -q --separate-git-dir "$PEER_HOME/moved.git"

"$REPO/bin/repo-sync" run >/dev/null
check "commits in a clone of an empty repo need attention" has attention "empty: unpushed commits (main:1)"
check "the same on the peer needs attention"                has attention "peer-empty: there has unpushed commits (main:1)"
check "a squash-merged branch does not need attention"      lacks attention "squashed"
check "a squash-merged branch is listed as info"            has status "- squashed: commits on no remote (topic:2)"
check "the same on the peer is listed as info"              has status "- peer-squashed: there has commits on no remote (topic:2)"
check "a merged branch is not mentioned"                    lacks status "merged: commits on no remote"

check "a repo on the peer is cloned"                        test -d "$W/peer-parent/.git"
check "a worktree on the peer is not cloned"                test ! -e "$W/peer-parent-wt"
check "a repo with its git dir elsewhere is cloned"         test -d "$W/peer-moved/.git"
check "a repo missing on the peer is mentioned"             has status "- parent: not on there"
check "a worktree is not said to be missing on the peer"    lacks status "parent-wt: not on there"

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
rm "$HOME/.bashrc"

# Runs a command in an interactive shell that has the profile loaded
profiled() { (cd "$1" && env -i HOME="$HOME" PATH="$PATH" TERM=dumb bash --norc -ic ". ~/.bash_profile; $2" 2>/dev/null) | sed 's/^\x1b\[2 q//'; }
published clean "$TMP"; published dirty "$TMP"; echo change > "$TMP/dirty/untracked"
check "no dirty marker outside a repo"                      test "$(profiled "$TMP" parse_git_dirty)" = ""
check "no dirty marker in a clean repo"                     test "$(profiled "$TMP/clean" parse_git_dirty)" = ""
check "a dirty marker in a repo with changes"               test "$(profiled "$TMP/dirty" parse_git_dirty)" = "*"
top="$(profiled "$TMP" 'history -c; history -s foo 1; history -s bar; history -s foo 2; topcommands' | awk '{print $1, $2}')"
check "topcommands counts commands"                         test "$top" = $'2 foo\n1 bar'

#========== tmux note ==========
if command -v tmux >/dev/null; then
    tmux -L test -f "$REPO/profiles/tmux.conf" new-session -d -s one -x 200 -y 50 bash
    tmux -L test new-session -d -s two bash
    status_right() { tmux -L test display-message -p -t "$1:" '#{E:status-right}'; }
    in_one() { TMUX="$(tmux -L test display-message -p -t one: '#{socket_path},#{pid},0')" \
        TMUX_PANE="$(tmux -L test display-message -p -t one: '#{pane_id}')" \
        bash -c ". '$REPO/profiles/bash_profile'; $1" >/dev/null 2>&1; }
    before="$(status_right one)"
    in_one 'tnote deploying PR "#12"'
    check "tnote shows the note on the status bar"          grep -qF "deploying PR #12" <<< "$(status_right one)"
    check "the note stays in its own session"               test "$(status_right two)" = "$before"
    in_one tnote
    check "tnote without a note clears it"                  test "$(status_right one)" = "$before"
else
    echo "skip - tmux is not installed"
fi

#========== setup.sh ==========
# Only .vimrc exists, so the answers are for it and for repo-sync
echo old > "$HOME/.vimrc"
rm "$HOME/.bash_profile"
printf 'q\ny\nn\n' | "$REPO/setup.sh" >"$TMP/setup.out" 2>&1
check "setup.sh takes the answer given after a typo"        cmp -s "$REPO/profiles/vimrc" "$HOME/.vimrc"
check "setup.sh says that the typo was invalid"             grep -qF "Invalid choice" "$TMP/setup.out"

exit "$FAILED"
