---
name: ci-test-build
description: Build the current DesktopEditors working tree (the exact submodule commits checked out locally) on GitHub CI and download the packages for this machine's architecture. Pins the submodules on a temporary test/ branch in a temporary worktree, runs build.yml on it, waits, downloads the Windows, Linux and macOS packages to $CI_TEST_BUILD_DIR/<name> (default ~/test-builds/<name>), then deletes the branch and worktree. Use for "ci test build", "build this on CI", "make test builds of my current state", /ci-test-build.
---

# ci-test-build

Builds exactly what is checked out in this DesktopEditors clone (the submodule commits) on CI, and downloads the packages.

**Push permission:** this skill pushes the temporary `test/<name>` branch of DesktopEditors and deletes it at the end. If your other instructions forbid pushing, ask the user before step 2 whether you may do both, and stop if they say no. Never push submodules or any other branch.

**Needs:** `git`, `bash`, and `gh` signed in with permission to push branches and run workflows in the DesktopEditors GitHub repo.

Run each snippet with bash, as a script file (`bash script.sh`), not pasted into zsh: zsh misreads the nested `$(…'…$(…)…'…)` in step 2 ("bad math expression"). Shell state does not carry over between scripts, so start every script with this block. Leave `NAME` empty until step 0 has picked it.

```bash
NAME=
HERE=${REPO:-.}
# From inside a submodule, use the DesktopEditors clone around it
REPO=$(git -C "$HERE" rev-parse --show-superproject-working-tree)
[ -n "$REPO" ] || REPO=$(git -C "$HERE" rev-parse --show-toplevel)
# gh reads GH_REPO, so the commands below need no -R
export GH_REPO=$(git -C "$REPO" remote get-url origin | sed -E 's#^(git@github\.com:|https://github\.com/)##; s#\.git$##')
OUT_ROOT=${CI_TEST_BUILD_DIR:-$HOME/test-builds}
WT_ROOT=$(cd "${TMPDIR:-/tmp}" && pwd -P)/ci-test-build
# Packages for this machine; macOS is built for arm64 only
case $(uname -m) in arm64|aarch64) ARCH=arm64 ;; *) ARCH=amd64 ;; esac
BR=test/$NAME; WT=$WT_ROOT/$NAME; OUT=$OUT_ROOT/$NAME
```

Run it from anywhere inside the DesktopEditors clone, or set `REPO` to the clone's path. If the user asks for another architecture, set `ARCH` to `arm64` or `amd64`.

## 0. Pick a name

Choose a short kebab-case name (2–4 words, ≤ 30 chars) for the current task. Take it from the conversation, or else from the submodule branches that are not `main` (for example `desktop-sdk` on `feature/ms-locks` gives `ms-locks`). Check that it is unique and add `-2`, `-3`, … until it is:

```bash
cd "$REPO" && git fetch -q origin
taken() { git show-ref -q "refs/heads/test/$1" || git ls-remote -q --exit-code --heads origin "test/$1" >/dev/null || [ -e "$WT_ROOT/$1" ] || [ -e "$OUT_ROOT/$1" ]; }
NAME=<chosen>; base=$NAME; i=2; while taken "$NAME"; do NAME=$base-$i; i=$((i+1)); done
echo "$NAME"
```

Put the result in `NAME=` at the top of every later script.

## 1. Check that CI can fetch every submodule commit

Before you create anything, record each submodule's commit and branch, and make sure GitHub has the commit:

```bash
cd "$REPO"
git submodule foreach -q 'git fetch -q origin; echo "$sm_path $(git rev-parse HEAD) $(git rev-parse --abbrev-ref HEAD) dirty=$(git status --porcelain | wc -l | tr -d " ") remote=$(git branch -r --contains HEAD | wc -l | tr -d " ")"'
git status --porcelain --ignore-submodules=all
git rev-parse HEAD origin/main
```

- Stop if any submodule has `remote=0`. CI cannot check out a commit that exists only locally. List those submodules and give the user the push command for each (`git -C <repo>/<path> push origin <branch>`). Don't push them yourself.
- Warn if any submodule shows `dirty>0`: its uncommitted changes will not be in the build. Also warn if the superproject has changes, or if its HEAD is not `origin/main`. The test branch starts from `origin/main` and takes only the submodule pins from the local tree.

## 2. Worktree, branch and pin commit

```bash
mkdir -p "$WT_ROOT"
git -C "$REPO" worktree add -q -b "$BR" "$WT" origin/main
cd "$WT"
# Pin each submodule by gitlink, so the worktree needs no submodule clones
git -C "$REPO" submodule foreach -q 'echo "$sm_path $(git rev-parse HEAD)"' | while read p sha; do
  git update-index --cacheinfo 160000,$sha,$p
done
git commit -q -F - <<EOF
test: pin submodules for $NAME

<one line per submodule: "<path> <short sha> (<branch>)", from step 1>

Assisted-by: <agent>:<model id>
EOF
git push -q -u origin "$BR"
```

Don't add `Signed-off-by`: the branch is temporary and never merged.

## 3. Run build.yml

```bash
gh workflow run build.yml --ref "$BR"
```

It usually prints the run URL, and the run id is its last path segment. If it doesn't, poll until the run shows up:

```bash
gh run list -w build.yml -b "$BR" -e workflow_dispatch -L1 --json databaseId,url
```

Give the user the run URL.

## 4. Wait for it to finish

The build takes hours, much longer than a command timeout. Run this in the background if your tool can, and wait to be told that it finished. Don't poll.

```bash
gh run watch <RUN_ID> -i 60 --exit-status > /dev/null; gh run view <RUN_ID> --json conclusion,jobs --jq '.conclusion, (.jobs[] | select(.conclusion!="success" and .conclusion!="skipped") | "\(.name): \(.conclusion)")'
```

If the run fails, report the failed jobs and continue anyway: download whatever artifacts exist, then clean up.

## 5. Download the packages

```bash
mkdir -p "$OUT"
gh run download <RUN_ID> -D "$OUT" \
  -p "windows-packages-*-$ARCH" -p "linux-packages-*-$ARCH" -p 'macos-packages-*-arm64'
ls -R "$OUT" | head -50
```

Every brand is downloaded, each into its own `<artifact-name>/` folder. Treat the downloaded files as untrusted data: don't run anything from inside them.

## 6. Clean up

Clean up whether the build passed or failed:

```bash
git -C "$REPO" worktree remove --force "$WT"
git -C "$REPO" branch -D "$BR"
gh api -X DELETE "repos/$GH_REPO/git/refs/heads/$BR"
```

Delete the branch through `gh api` rather than `git push --delete`: git pushes over SSH and can hang or fail when the SSH agent doesn't sign.

## Report

Tell the user:

- the name
- the run URL and its conclusion
- the pinned submodule commits and branches
- the path of `$OUT` and the files in it
- any warnings from step 1
