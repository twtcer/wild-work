#!/usr/bin/env bash
# sync-upstream.sh —— 从上游 rockswang/wild-work 拉取更新并合入当前分支。
#
# 本仓是 fork：origin = twtcer/wild-work，upstream = rockswang/wild-work。
# 历史一直走「merge upstream/master」而不是 rebase（fork 独有的决议项/文档必须保留），
# 脚本按这条既定路线固化，避免每次手工 fetch/备份/合并漏步骤。
#
# 用法：
#   scripts/sync-upstream.sh                     # fetch + 备份分支 + merge upstream/master
#   scripts/sync-upstream.sh --check             # 合并后再跑 go build/vet/test
#   scripts/sync-upstream.sh --merge-only        # 跳过 fetch（离线/已手动 fetch 过）
#   scripts/sync-upstream.sh --branch master --upstream feature/x
#
# 行为约定：
#   * 工作区不干净直接退出（不 stash、不强制覆盖——用户的改动必须先自己处理）。
#   * 合并前打备份分支 backup/pre-upstream-<日期>-<短 sha>，失败可整条回退。
#   * 冲突时不自动 --abort：留在冲突态给用户逐个判定后 `git commit`。
#     **文档冲突一律取并集**（AGENTS.md §R123）：docs/决议项.md 与 AGENTS.md 是
#     追加型文件，两边条目都保留、按号排序；不要 `--ours/--theirs` 丢掉对方的条目。
#     只有代码/接口冲突才算真冲突。
#
# 依赖：git。--check 额外需要 go。
set -euo pipefail

UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-master}"
LOCAL_BRANCH=""
DO_FETCH=1
DO_CHECK=0

usage() { sed -n '2,26p' "$0" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --check) DO_CHECK=1 ;;
    --merge-only) DO_FETCH=0 ;;
    --branch) LOCAL_BRANCH="${2:?--branch 需要值}"; shift ;;
    --upstream) UPSTREAM_BRANCH="${2:?--upstream 需要值}"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数: $1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

cd "$(git rev-parse --show-toplevel)"
LOCAL_BRANCH="${LOCAL_BRANCH:-$(git rev-parse --abbrev-ref HEAD)}"

die() { echo "❌ $*" >&2; exit 1; }

# ---- 前置检查 ----
git remote get-url "$UPSTREAM_REMOTE" >/dev/null 2>&1 \
  || die "没有 remote '$UPSTREAM_REMOTE'，先执行：git remote add $UPSTREAM_REMOTE https://github.com/rockswang/wild-work.git"
git rev-parse --verify --quiet "refs/heads/$LOCAL_BRANCH" >/dev/null \
  || die "本地分支 '$LOCAL_BRANCH' 不存在"

# 只看已跟踪文件的改动：未跟踪文件（新脚本、临时产物）与合并互不干扰，
# 真有路径会被合并覆盖时 git 自己会拒绝（不会静默覆盖）。
if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  git status --short --untracked-files=no >&2
  die "工作区有未提交改动，先提交或清理（脚本不做 stash，避免把用户改动卷进合并）"
fi

# ---- fetch ----
if [[ "$DO_FETCH" == 1 ]]; then
  echo "→ git fetch $UPSTREAM_REMOTE --prune --tags"
  git fetch "$UPSTREAM_REMOTE" --prune --tags
fi

UPSTREAM_REF="$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
git rev-parse --verify --quiet "$UPSTREAM_REF" >/dev/null || die "找不到 $UPSTREAM_REF"

echo
echo "当前分支 : $LOCAL_BRANCH ($(git rev-parse --short HEAD))"
echo "上游分支 : $UPSTREAM_REF ($(git rev-parse --short "$UPSTREAM_REF"))"
echo

if git merge-base --is-ancestor "$UPSTREAM_REF" HEAD; then
  echo "✅ 已包含上游全部提交，无需合并。"
  exit 0
fi

echo "→ 待合入提交（上游有、本地没有）："
git --no-pager log --oneline --no-decorate "HEAD..$UPSTREAM_REF" | sed 's/^/   /'
echo
echo "→ 本地独有提交（将被保留）："
git --no-pager log --oneline --no-decorate "$UPSTREAM_REF..HEAD" | sed 's/^/   /'
echo

# 上游版本号（仅提示，方便写 RELEASES）
UPSTREAM_VER="$(git show "$UPSTREAM_REF:internal/app/app.go" 2>/dev/null \
  | sed -n 's/^\s*Version\s*=\s*"\([^"]*\)".*/\1/p' | head -1 || true)"
[[ -n "$UPSTREAM_VER" ]] && echo "上游版本号 : $UPSTREAM_VER"

# ---- 备份 ----
BACKUP="backup/pre-upstream-$(date +%Y%m%d-%H%M%S)-$(git rev-parse --short HEAD)"
if git show-ref --verify --quiet "refs/heads/$BACKUP"; then
  die "备份分支 $BACKUP 已存在"
fi
git branch "$BACKUP" HEAD
echo "→ 备份分支 : ${BACKUP}（回退：git reset --hard ${BACKUP}）"
echo

# ---- merge ----
set +e
git merge --no-ff "$UPSTREAM_REF" -m "merge: upstream/$UPSTREAM_BRANCH (${UPSTREAM_VER:-$(git rev-parse --short "$UPSTREAM_REF")})"
MERGE_RC=$?
set -e

if [[ $MERGE_RC -ne 0 ]]; then
  echo
  echo "⚠️  合并有冲突，已停在冲突态（未 abort）。"
  echo "冲突文件："
  git -c core.quotepath=false diff --name-only --diff-filter=U | sed 's/^/   /'
  cat <<'EOF'

处理口径（AGENTS.md R123）：
  * docs/决议项.md、AGENTS.md、README.md 等追加型文档 ⇒ **手工取并集**：打开冲突标记处，
    两边条目都保留、按号排序（markdown 表格行行相连，插行不得带空行）。
    不要 `git checkout --ours/--theirs` 整文件二选一，那会丢掉对方条目。
  * 上游条目若实质推翻本仓已定决议 ⇒ 停下来问用户（§0.2 不推翻已定决议）。
  * 代码/接口冲突才算真冲突，逐处语义合并后：
    ```
    git add <files> && git commit        # 或 git merge --abort 回退到备份分支
    ```
EOF
  exit 1
fi

echo
echo "✅ 合并完成：$(git rev-parse --short HEAD)"

# ---- 可选校验 ----
if [[ "$DO_CHECK" == 1 ]]; then
  echo
  echo "→ go build ./... && go vet ./... && go test ./..."
  go build ./... && go vet ./... && go test ./...
  echo "✅ 校验通过"
  echo
  echo "提示：本次改动若要出包，仍需按 AGENTS.md §4 重建 dist 产物并 bump 版本/RELEASES。"
fi
