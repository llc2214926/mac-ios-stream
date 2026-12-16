#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="llc2214926/mac-ios-stream"
BRANCH="master"
TAG="v0.3.1-preview.1"

fail() { printf '发布已停止：%s\n' "$*" >&2; exit 1; }
cd "$ROOT"

[[ "$(git branch --show-current)" == "$BRANCH" ]] || fail "请切换到 $BRANCH 分支"
git remote get-url origin >/dev/null 2>&1 || fail '未配置 origin 远端'
git rev-parse --verify origin/master >/dev/null 2>&1 || fail '缺少 origin/master；请先在本地刷新远端分支'
git merge-base --is-ancestor origin/master HEAD || fail '本地 master 与远端 master 已分叉，请先处理同步'
git diff --quiet && git diff --cached --quiet || fail '存在已跟踪的未提交修改；请先检查并处理'

other_untracked="$(git ls-files --others --exclude-standard | grep -Ev '^(\.pi/|BuildSupport/publish-source-preview\.sh$)' || true)"
[[ -z "$other_untracked" ]] || fail "发现未跟踪文件；请先检查：$other_untracked"

changed_paths="$(git diff --name-only origin/master...HEAD)"
if printf '%s\n' "$changed_paths" | grep -Ei '(^|/)(tests?|verification|fixtures?)(/|$)|(^|/)[^/]*(test|spec)[^/]*\.(swift|m|mm|h|json|py|sh)$'; then
    fail '待发布的提交包含测试代码；请排除测试改动'
fi

HEAD_COMMIT="$(git rev-parse HEAD)"
LOCAL_TAG_COMMIT=""
if git show-ref --verify --quiet "refs/tags/$TAG"; then
    LOCAL_TAG_COMMIT="$(git rev-parse "$TAG^{commit}")"
    [[ "$LOCAL_TAG_COMMIT" == "$HEAD_COMMIT" ]] || fail "$TAG 已存在但不指向当前提交"
fi

REMOTE_TAGS="$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")" || fail '查询 origin 标签失败'
REMOTE_TAG_COMMIT="$(printf '%s\n' "$REMOTE_TAGS" | awk -v tag="refs/tags/$TAG" '$2 == tag { sha = $1 } END { print sha }')"
REMOTE_PEELED_COMMIT="$(printf '%s\n' "$REMOTE_TAGS" | awk -v tag="refs/tags/$TAG^{}" '$2 == tag { sha = $1 } END { print sha }')"
if [[ -n "$REMOTE_TAG_COMMIT" ]]; then
    [[ "${REMOTE_PEELED_COMMIT:-$REMOTE_TAG_COMMIT}" == "$HEAD_COMMIT" ]] || fail "$TAG 已在远端存在且指向不同提交"
fi

gh auth status >/dev/null 2>&1 || fail '请先运行 gh auth login 登录有发布权限的账号'
ACTUAL_REPO="$(gh repo view "$REPO" --json nameWithOwner --jq .nameWithOwner)" || fail '无法确认 GitHub 仓库'
[[ "$ACTUAL_REPO" == "$REPO" ]] || fail "GitHub 仓库不匹配：$ACTUAL_REPO"
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    fail "$TAG 的 GitHub Release 已存在"
fi

echo "将从提交 ${HEAD_COMMIT:0:12} 发布源码预览版 ${TAG}（仓库：${REPO}）。"
echo '不会上传安装包；GitHub 将公开此标签对应的源码归档。'
echo '远端副作用：推送 master（如有未推送提交）、推送预览标签，并创建公开的 GitHub 预发布版。'
read -r -p '确认继续？输入 yes 才会执行：' confirmation
[[ "$confirmation" == yes ]] || { echo '已取消，未推送或创建 Release。'; exit 0; }

if [[ -z "$LOCAL_TAG_COMMIT" ]]; then
    git tag -a "$TAG" -m "近映 $TAG 源码预览版" "$HEAD_COMMIT"
fi

git push origin "$BRANCH"
if [[ -z "$REMOTE_TAG_COMMIT" ]]; then
    git push origin "$TAG"
fi

gh release create "$TAG" \
    --repo "$REPO" \
    --verify-tag \
    --prerelease \
    --title "近映 ${TAG}（源码预览）" \
    --notes '源码预览版，包含播放缓存与音视频轨道诊断改进。此版本不附带已签名安装包；不能作为可直接安装的正式发行版。'
