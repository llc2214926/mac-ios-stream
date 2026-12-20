#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RELEASE_DIR="${RELEASE_DIR:-$ROOT/build/release/packages}"
VERSION="0.3.0"
TAG="v${VERSION}"
MAC_ZIP="$RELEASE_DIR/Nearview-${VERSION}-macOS-arm64.zip"
IOS_IPA="$RELEASE_DIR/Nearview-${VERSION}-iOS.ipa"
SUMS="$RELEASE_DIR/SHA256SUMS.txt"
NOTES="$RELEASE_DIR/RELEASE-NOTES.txt"
fail() { printf '发布已停止：%s\n' "$*" >&2; exit 1; }

for file in "$MAC_ZIP" "$IOS_IPA" "$SUMS" "$NOTES"; do
    [[ -f "$file" ]] || fail "缺少已正式签名的发布文件：$file"
done
(
    cd "$RELEASE_DIR"
    shasum -a 256 -c "$(basename "$SUMS")"
)

STAGE="$(mktemp -d "${TMPDIR:-/tmp}/nearview-publish.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
ditto -x -k "$MAC_ZIP" "$STAGE/mac"
ditto -x -k "$IOS_IPA" "$STAGE/ios"
MAC_APP="$STAGE/mac/Nearview Mac.app"
IOS_APP="$STAGE/ios/Payload/Nearview iOS.app"
[[ -d "$MAC_APP" ]] || fail 'Mac ZIP 中缺少 app bundle'
[[ -d "$IOS_APP" ]] || fail 'IPA 中缺少 iOS app bundle'
[[ -f "$IOS_APP/embedded.mobileprovision" ]] || fail 'IPA 缺少有效分发描述文件'

codesign --verify --deep --strict "$MAC_APP" || fail 'Mac app 签名无效'
MAC_SIGNATURE="$(codesign --display --verbose=2 "$MAC_APP" 2>&1 || true)"
[[ "$MAC_SIGNATURE" == *"Authority=Developer ID Application:"* ]] || fail 'Mac app 必须使用 Developer ID Application 正式签名'
spctl --assess --type execute --verbose=2 "$MAC_APP" || fail 'Mac app 未通过 Gatekeeper（需完成公证与 stapling）'
codesign --verify --deep --strict "$IOS_APP" || fail 'iOS app 签名无效'
IOS_SIGNATURE="$(codesign --display --verbose=2 "$IOS_APP" 2>&1 || true)"
[[ "$IOS_SIGNATURE" == *"Authority=Apple Distribution:"* || "$IOS_SIGNATURE" == *"Authority=iPhone Distribution:"* ]] || fail 'iOS app 必须使用 Apple Distribution 正式签名'

cd "$ROOT"
[[ -z "$(git status --porcelain)" ]] || fail '工作区有未提交更改；先检查并提交应用源码（排除所有测试代码）'
[[ "$(git rev-parse "${TAG}^{commit}")" == "$(git rev-parse HEAD)" ]] || fail "$TAG 必须指向已提交的当前源码"
git remote get-url origin >/dev/null 2>&1 || fail '尚未配置 GitHub origin 远端'
REMOTE_TAGS="$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")" || fail "无法查询远端标签 $TAG"
REMOTE_TAG_COMMIT="$(printf '%s\n' "$REMOTE_TAGS" | awk -v tag="refs/tags/$TAG" '$2 == tag { sha = $1 } END { print sha }')"
REMOTE_PEELED_COMMIT="$(printf '%s\n' "$REMOTE_TAGS" | awk -v tag="refs/tags/$TAG^{}" '$2 == tag { sha = $1 } END { print sha }')"
[[ -n "$REMOTE_TAG_COMMIT" ]] || fail "$TAG 尚未推送到 origin；请先由你本人推送源码与 tag"
[[ "${REMOTE_PEELED_COMMIT:-$REMOTE_TAG_COMMIT}" == "$(git rev-parse HEAD)" ]] || fail "$TAG 指向与当前 HEAD 不同的提交"
gh auth status >/dev/null 2>&1 || fail '请先用 gh auth login 登录有该仓库发布权限的账号'

REPO="$(gh repo view --json nameWithOwner --jq .nameWithOwner)"
# 该操作会在 GitHub 创建正式 Release 并上传三个附件；只由用户在终端运行本脚本。
printf '即将为 %s 创建 GitHub Release %s 并上传 Mac、iOS 与 SHA256 文件。\n' "$REPO" "$TAG"
gh release create "$TAG" "$MAC_ZIP" "$IOS_IPA" "$SUMS" \
    --repo "$REPO" --verify-tag --title "近映 ${VERSION}" --notes-file "$NOTES"
