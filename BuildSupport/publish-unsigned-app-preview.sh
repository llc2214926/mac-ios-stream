#!/bin/bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REPO="llc2214926/mac-ios-stream"
BRANCH="master"
VERSION="0.4.0"
BUILD_NUMBER="14"
PREVIEW="preview.5"
TAG="v${VERSION}-${PREVIEW}"
OUTPUT="$ROOT/build/release/packages/$TAG"
LOG_DIR="$ROOT/build/release/logs"
MAC_ZIP="$OUTPUT/Nearview-${VERSION}-${PREVIEW}-macOS-arm64-unsigned.zip"
IOS_IPA="$OUTPUT/Nearview-${VERSION}-${PREVIEW}-iOS-arm64-unsigned.ipa"
LICENSES_ZIP="$OUTPUT/Nearview-${VERSION}-third-party-licenses.zip"
SUMS="$OUTPUT/SHA256SUMS.txt"
NOTES="$OUTPUT/RELEASE-NOTES.txt"
BUILD_ONLY=false
REUSE_BUILD=false

fail() { printf '发布已停止：%s\n' "$*" >&2; exit 1; }
case "${1:-}" in
    "") ;;
    --build-only) BUILD_ONLY=true ;;
    --reuse-build) REUSE_BUILD=true ;;
    *) fail '用法：publish-unsigned-app-preview.sh [--build-only | --reuse-build]' ;;
esac
cd "$ROOT"

for tool in xcodebuild ditto shasum codesign lipo unzip git; do
    command -v "$tool" >/dev/null 2>&1 || fail "缺少命令：$tool"
done
[[ "$(git branch --show-current)" == "$BRANCH" ]] || fail "请切换到 $BRANCH 分支"
git diff --quiet || fail '存在已跟踪的未提交修改；请先检查并提交'
git diff --cached --quiet || fail '存在已暂存但未提交的修改；请先检查并提交'
other_untracked="$(git ls-files --others --exclude-standard | grep -Ev '^(\.pi/|BuildSupport/publish-unsigned-app-preview\.sh$)' || true)"
[[ -z "$other_untracked" ]] || fail "发现未跟踪文件；请先检查：$other_untracked"
git rev-parse --verify origin/master >/dev/null 2>&1 || fail '缺少 origin/master；请先刷新远端分支'
git merge-base --is-ancestor origin/master HEAD || fail '本地 master 与远端 master 已分叉，请先同步'

changed_paths="$(git diff --name-only origin/master...HEAD)"
if printf '%s\n' "$changed_paths" | grep -Ei '(^|/)(tests?|verification|fixtures?)(/|$)|(^|/)[^/]*(test|spec)[^/]*\.(swift|m|mm|h|json|py|sh)$'; then
    fail '待发布提交包含测试代码；请排除测试改动'
fi

mkdir -p "$OUTPUT" "$LOG_DIR"
STAGE="$(mktemp -d "$ROOT/build/release/.nearview-unsigned-${TAG}.XXXXXX")"
trap 'rm -rf "$STAGE"' EXIT
PACKAGE_STAGE="$STAGE/package"
STAGED_MAC_ZIP="$PACKAGE_STAGE/$(basename "$MAC_ZIP")"
STAGED_IOS_IPA="$PACKAGE_STAGE/$(basename "$IOS_IPA")"
STAGED_LICENSES_ZIP="$PACKAGE_STAGE/$(basename "$LICENSES_ZIP")"
STAGED_SUMS="$PACKAGE_STAGE/$(basename "$SUMS")"
STAGED_NOTES="$PACKAGE_STAGE/$(basename "$NOTES")"

keep_final_artifacts() {
    local extracted="$STAGE/final-mac"
    local target="$OUTPUT/Nearview Mac.app"
    local replacement="$OUTPUT/.Nearview Mac.app.new"
    local backup="$STAGE/previous-mac-app"
    ditto -x -k "$MAC_ZIP" "$extracted"
    [[ -d "$extracted/Nearview Mac.app" ]] || fail '无法从 Mac ZIP 提取最终 App'
    rm -rf "$replacement"
    ditto "$extracted/Nearview Mac.app" "$replacement"
    if [[ -e "$target" ]]; then mv "$target" "$backup" || fail '无法备份现有 Mac App'; fi
    if mv "$replacement" "$target"; then
        rm -rf "$backup"
    else
        rm -rf "$replacement" "$target"
        [[ -e "$backup" ]] && mv "$backup" "$target" || true
        fail '无法替换最终 Mac App'
    fi
}

promote_package_outputs() {
    local backup="$STAGE/previous-package"
    local target staged
    local -a targets=("$MAC_ZIP" "$IOS_IPA" "$LICENSES_ZIP" "$SUMS" "$NOTES")
    local -a staged_files=("$STAGED_MAC_ZIP" "$STAGED_IOS_IPA" "$STAGED_LICENSES_ZIP" "$STAGED_SUMS" "$STAGED_NOTES")
    local -a moved_old=()
    local -a moved_new=()
    mkdir -p "$backup"
    for staged in "${staged_files[@]}"; do
        [[ -f "$staged" ]] || fail "缺少待替换的发布文件：$staged"
    done
    for target in "${targets[@]}"; do
        if [[ -e "$target" || -L "$target" ]]; then
            if ! mv "$target" "$backup/$(basename "$target")"; then
                for target in "${moved_old[@]}"; do mv "$backup/$(basename "$target")" "$target" || true; done
                fail "无法备份旧发布文件：$target"
            fi
            moved_old+=("$target")
        fi
    done
    for staged in "${staged_files[@]}"; do
        target="$OUTPUT/$(basename "$staged")"
        if ! mv "$staged" "$target"; then
            for target in "${moved_new[@]}"; do rm -rf "$target"; done
            for target in "${moved_old[@]}"; do mv "$backup/$(basename "$target")" "$target" || true; done
            fail "无法安装新发布文件：$target"
        fi
        moved_new+=("$target")
    done
    rm -rf "$backup"
}

build_archive() {
    local platform="$1" scheme="$2" destination="$3"
    local archive="$STAGE/$platform.xcarchive"
    local derived="$STAGE/DerivedData-$platform"
    local log="$LOG_DIR/$TAG-$platform.log"
    local -a extra_flags=()
    if ! /usr/bin/sandbox-exec -p '(version 1)(allow default)' /usr/bin/true >/dev/null 2>&1; then
        extra_flags+=('OTHER_SWIFT_FLAGS=$(inherited) -disable-sandbox')
    fi
    printf '构建 %s Release（无分发签名），日志：%s\n' "$scheme" "$log"
    if ! TMPDIR=/tmp xcodebuild archive \
        -project "$ROOT/Nearview.xcodeproj" \
        -scheme "$scheme" \
        -configuration Release \
        -destination "$destination" \
        -archivePath "$archive" \
        -derivedDataPath "$derived" \
        MARKETING_VERSION="$VERSION" \
        CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
        ARCHS=arm64 \
        SWIFT_OPTIMIZATION_LEVEL=-O \
        SWIFT_COMPILATION_MODE=wholemodule \
        GCC_OPTIMIZATION_LEVEL=s \
        CODE_SIGNING_ALLOWED=NO \
        CODE_SIGNING_REQUIRED=NO \
        CODE_SIGN_IDENTITY='' \
        DEVELOPMENT_TEAM='' \
        "${extra_flags[@]}" \
        archive >"$log" 2>&1; then
        grep -E ' error:| warning:|ARCHIVE FAILED|BUILD FAILED' "$log" | tail -60 || true
        fail "$scheme 构建失败；请查看 $log"
    fi
    grep -E ' error:| warning:|ARCHIVE SUCCEEDED|BUILD SUCCEEDED' "$log" | tail -30 || true
}

verify_app_bundles() {
    local ios_app="$1" mac_app="$2"
    [[ -d "$ios_app" && -d "$mac_app" ]] || fail '缺少 iOS 或 Mac App bundle'
    [[ ! -e "$ios_app/embedded.mobileprovision" ]] || fail 'iOS App 意外包含 provisioning profile'
    [[ -f "$ios_app/Frameworks/MobileVLCKit.framework/MobileVLCKit" ]] || fail 'iOS App 缺少 MobileVLCKit'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$ios_app/Info.plist")" == 'app.nearview.ios' ]] || fail 'iOS Bundle ID 不匹配'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$ios_app/Info.plist")" == "$VERSION" ]] || fail 'iOS App 版本不匹配'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$ios_app/Info.plist")" == "$BUILD_NUMBER" ]] || fail 'iOS App build number 不匹配'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$mac_app/Contents/Info.plist")" == 'app.nearview.mac' ]] || fail 'Mac Bundle ID 不匹配'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$mac_app/Contents/Info.plist")" == "$VERSION" ]] || fail 'Mac App 版本不匹配'
    [[ "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$mac_app/Contents/Info.plist")" == "$BUILD_NUMBER" ]] || fail 'Mac App build number 不匹配'
    lipo -verify_arch arm64 "$ios_app/Nearview iOS" >/dev/null || fail 'iOS App 缺少 arm64 可执行文件'
    lipo -verify_arch arm64 "$mac_app/Contents/MacOS/Nearview Mac" >/dev/null || fail 'Mac App 缺少 arm64 可执行文件'
    codesign --verify --deep --strict "$mac_app" || fail 'Mac App 代码签名校验失败'
    local mac_entitlements ios_signature mac_signature
    mac_entitlements="$(codesign -d --entitlements :- "$mac_app" 2>/dev/null || true)"
    [[ "$mac_entitlements" == *'com.apple.security.app-sandbox'* ]] || fail 'Mac App 缺少 App Sandbox entitlement'
    ios_signature="$(codesign -dv --verbose=2 "$ios_app" 2>&1 || true)"
    [[ "$ios_signature" == *'code object is not signed at all'* ]] || fail 'iOS App 并非无签名构建'
    mac_signature="$(codesign -dv --verbose=2 "$mac_app" 2>&1 || true)"
    [[ "$mac_signature" != *'Authority=Developer ID Application:'* ]] || fail 'Mac App 意外使用了 Developer ID 分发签名'
}

if [[ "$REUSE_BUILD" == true ]]; then
    for existing in "$MAC_ZIP" "$IOS_IPA" "$LICENSES_ZIP" "$SUMS" "$NOTES"; do
        [[ -f "$existing" ]] || fail "缺少已构建产物（请先运行 --build-only 或去掉 --reuse-build）：$existing"
    done
    grep -Fxq "源码标签：${TAG}" "$NOTES" || fail "现有 RELEASE-NOTES 标签与 ${TAG} 不一致；请重新构建"
    grep -Fxq "源码提交：$(git rev-parse HEAD)" "$NOTES" || fail '现有构建产物对应的源码提交与当前 HEAD 不一致；请重新构建'
    (
        cd "$OUTPUT"
        shasum -a 256 -c "$(basename "$SUMS")"
    ) || fail '现有构建产物的 SHA256 校验失败'
    unzip -tq "$MAC_ZIP" || fail 'Mac ZIP 校验失败'
    unzip -tq "$IOS_IPA" || fail 'iOS IPA 校验失败'
    unzip -tq "$LICENSES_ZIP" || fail '第三方许可证包校验失败'
    VERIFY_DIR="$STAGE/verify-existing"
    ditto -x -k "$MAC_ZIP" "$VERIFY_DIR/mac"
    ditto -x -k "$IOS_IPA" "$VERIFY_DIR/ios"
    verify_app_bundles "$VERIFY_DIR/ios/Payload/Nearview iOS.app" "$VERIFY_DIR/mac/Nearview Mac.app"
    printf '已复用并校验通过现有构建产物（提交 %s）：\n' "$(git rev-parse --short HEAD)"
    ls -lh "$MAC_ZIP" "$IOS_IPA" "$LICENSES_ZIP" "$SUMS" "$NOTES"
else
    build_archive ios 'Nearview iOS' 'generic/platform=iOS'
    build_archive mac 'Nearview Mac' 'generic/platform=macOS'

    IOS_APP="$STAGE/ios.xcarchive/Products/Applications/Nearview iOS.app"
    MAC_APP="$STAGE/mac.xcarchive/Products/Applications/Nearview Mac.app"
    [[ -d "$MAC_APP" ]] || fail 'Xcode Archive 中缺少 Mac App'
    codesign --force --sign - --timestamp=none --entitlements "$ROOT/BuildSupport/Mac.entitlements" "$MAC_APP" || fail 'Mac App 本地沙盒签名失败'
    verify_app_bundles "$IOS_APP" "$MAC_APP"

    PAYLOAD="$STAGE/ipa/Payload"
    mkdir -p "$PAYLOAD" "$PACKAGE_STAGE"
    ditto "$IOS_APP" "$PAYLOAD/Nearview iOS.app"
    ditto -c -k --sequesterRsrc --keepParent "$MAC_APP" "$STAGED_MAC_ZIP"
    ditto -c -k --sequesterRsrc "$STAGE/ipa" "$STAGED_IOS_IPA"
    ditto -c -k --sequesterRsrc "$ROOT/ThirdParty" "$STAGED_LICENSES_ZIP"
    unzip -tq "$STAGED_MAC_ZIP" || fail 'Mac ZIP 校验失败'
    unzip -tq "$STAGED_IOS_IPA" || fail 'iOS IPA 校验失败'
    unzip -tq "$STAGED_LICENSES_ZIP" || fail '第三方许可证包校验失败'
    IOS_ARCHIVE_FILES="$(unzip -Z1 "$STAGED_IOS_IPA")" || fail 'IPA ZIP 目录读取失败'
    [[ "$IOS_ARCHIVE_FILES" == *'Payload/Nearview iOS.app/Frameworks/MobileVLCKit.framework/MobileVLCKit'* ]] || fail 'IPA 中缺少 MobileVLCKit.framework'
    [[ "$IOS_ARCHIVE_FILES" == *'Payload/Nearview iOS.app/Info.plist'* ]] || fail 'IPA 中缺少 App Info.plist'

    cat >"$STAGED_NOTES" <<EOF
近映 ${VERSION}（build ${BUILD_NUMBER}）— 无签名测试预览版
源码标签：${TAG}
源码提交：$(git rev-parse HEAD)

附件包含 Apple Silicon arm64 macOS App ZIP、无签名 iOS IPA、第三方许可证文本包及 SHA256 校验文件。两个 App 均以 Release 配置构建；未使用 Apple 分发签名身份，也未进行公证。

重要限制：iOS IPA 未签名且没有 provisioning profile，不能直接安装到 iPhone；需使用 Xcode 和开发者签名重新签名。macOS App 没有 Developer ID 签名或公证，Gatekeeper 可能阻止打开；仅供测试，请勿作为正式发行版。

MobileVLCKit 使用 LGPL 2.1。许可证文本随附件提供；分发方仍需自行确认 LGPL 对可替换/重新链接、对应源代码和许可告知的适用义务。
EOF
    (
        cd "$PACKAGE_STAGE"
        shasum -a 256 "$(basename "$STAGED_MAC_ZIP")" "$(basename "$STAGED_IOS_IPA")" "$(basename "$STAGED_LICENSES_ZIP")" >"$(basename "$STAGED_SUMS")"
        shasum -a 256 -c "$(basename "$STAGED_SUMS")"
    )
    promote_package_outputs
    printf '\n本地构建完成：\n'
    ls -lh "$MAC_ZIP" "$IOS_IPA" "$LICENSES_ZIP" "$SUMS" "$NOTES"
    IPA_ARCHIVE_FILES="$(unzip -Z1 "$IOS_IPA")" || fail 'IPA ZIP 目录读取失败'
    printf 'IPA 内 provisioning profile：'
    if [[ "$IPA_ARCHIVE_FILES" == *'embedded.mobileprovision'* ]]; then fail 'IPA 意外包含 provisioning profile'; else echo '无'; fi
fi

if [[ "$BUILD_ONLY" == true ]]; then
    keep_final_artifacts
    printf '\n本地最终文件：\n'
    ls -ld "$OUTPUT/Nearview Mac.app" "$IOS_IPA"
    echo '仅构建模式：未创建标签、推送代码或发布 GitHub Release。'
    exit 0
fi

for tool in gh awk; do
    command -v "$tool" >/dev/null 2>&1 || fail "缺少命令：$tool"
done
HEAD_COMMIT="$(git rev-parse HEAD)"
LOCAL_TAG_COMMIT=""
if git show-ref --verify --quiet "refs/tags/$TAG"; then
    LOCAL_TAG_COMMIT="$(git rev-parse "$TAG^{commit}")"
    [[ "$LOCAL_TAG_COMMIT" == "$HEAD_COMMIT" ]] || fail "$TAG 已存在但指向其他提交"
fi
REMOTE_TAGS="$(git ls-remote --tags origin "refs/tags/$TAG" "refs/tags/$TAG^{}")" || fail '查询 GitHub 标签失败'
REMOTE_TAG_COMMIT="$(printf '%s\n' "$REMOTE_TAGS" | awk -v tag="refs/tags/$TAG" '$2 == tag { sha = $1 } END { print sha }')"
REMOTE_PEELED_COMMIT="$(printf '%s\n' "$REMOTE_TAGS" | awk -v tag="refs/tags/$TAG^{}" '$2 == tag { sha = $1 } END { print sha }')"
if [[ -n "$REMOTE_TAG_COMMIT" ]]; then
    [[ "${REMOTE_PEELED_COMMIT:-$REMOTE_TAG_COMMIT}" == "$HEAD_COMMIT" ]] || fail "$TAG 已在 GitHub 存在且指向其他提交"
fi
gh auth status >/dev/null 2>&1 || fail '请先运行 gh auth login 登录有发布权限的账号'
ACTUAL_REPO="$(gh repo view "$REPO" --json nameWithOwner --jq .nameWithOwner)" || fail '无法确认 GitHub 仓库'
[[ "$ACTUAL_REPO" == "$REPO" ]] || fail "GitHub 仓库不匹配：$ACTUAL_REPO"
if gh release view "$TAG" --repo "$REPO" >/dev/null 2>&1; then
    fail "$TAG 的 GitHub Release 已存在"
fi

printf '\n将为公开仓库 %s 发布 %s，并上传以下附件：\n' "$REPO" "$TAG"
printf '  %s\n  %s\n  %s\n  %s\n  %s\n' "$MAC_ZIP" "$IOS_IPA" "$LICENSES_ZIP" "$SUMS" "$NOTES"
echo '远端副作用：推送 master（如有未推送提交）、推送预览标签，并创建公开的 GitHub Pre-release。'
echo 'iOS IPA 未签名，不可直接安装；Mac App 未经 Developer ID 签名或公证。'
read -r -p '确认继续？输入 yes 才会推送并创建 Release：' confirmation
[[ "$confirmation" == yes ]] || { echo '已取消；本地附件已生成，未推送或创建 Release。'; exit 0; }

if [[ -z "$LOCAL_TAG_COMMIT" ]]; then
    git tag -a "$TAG" -m "近映 ${TAG} 无签名 App 测试预览版" "$HEAD_COMMIT"
fi
git push origin "$BRANCH"
if [[ -z "$REMOTE_TAG_COMMIT" ]]; then
    git push origin "$TAG"
fi
gh release create "$TAG" "$MAC_ZIP" "$IOS_IPA" "$LICENSES_ZIP" "$SUMS" "$NOTES" \
    --repo "$REPO" \
    --verify-tag \
    --prerelease \
    --title "近映 ${VERSION}（无签名 App 测试预览）" \
    --notes-file "$NOTES"
keep_final_artifacts
printf '\n本地最终文件：\n'
ls -ld "$OUTPUT/Nearview Mac.app" "$IOS_IPA"
