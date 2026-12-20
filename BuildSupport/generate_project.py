import hashlib
import json
import re
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
PROJECT = ROOT / "Nearview.xcodeproj"
PROJECT.mkdir(exist_ok=True)
objects = {}

def ident(name):
    value = hashlib.sha256(name.encode()).hexdigest()[:24].upper()
    if value in objects:
        raise ValueError(f"duplicate object id: {name}")
    return value

def add(key, isa, **props):
    object_id = ident(key)
    objects[object_id] = {"isa": isa, **props}
    return object_id

def quoted(value):
    if re.fullmatch(r"[A-Za-z0-9_./$-]+", str(value)):
        return str(value)
    return json.dumps(value, ensure_ascii=False)

def render(value, indent=0):
    if value is True:
        return "YES"
    if value is False:
        return "NO"
    if isinstance(value, str):
        return quoted(value)
    if isinstance(value, list):
        if not value:
            return "()"
        pad = "\t" * (indent + 1)
        end = "\t" * indent
        return "(\n" + "".join(f"{pad}{render(item, indent + 1)},\n" for item in value) + f"{end})"
    if isinstance(value, dict):
        if not value:
            return "{}"
        pad = "\t" * (indent + 1)
        end = "\t" * indent
        return "{\n" + "".join(
            f"{pad}{k if re.fullmatch(r'[A-Za-z0-9_./$-]+', k) else quoted(k)} = {render(v, indent + 1)};\n"
            for k, v in value.items()
        ) + f"{end}}}"
    return str(value)

file_refs = {}
for name, path, kind in [
    ("ios-app", "iOSApp/BrowserApp.swift", "sourcecode.swift"),
    ("shared-model", "Shared/PairingPayload.swift", "sourcecode.swift"),
    ("shared-tls", "Shared/PinnedSession.swift", "sourcecode.swift"),
    ("shared-source-version", "Shared/NearviewSourceVersion.swift", "sourcecode.swift"),
    ("shared-device", "Shared/DevicePairing.swift", "sourcecode.swift"),
    ("shared-video-index", "Shared/VideoCatalog.swift", "sourcecode.swift"),
    ("ios-memory-buffer", "iOSApp/PlaybackMemoryBuffer.swift", "sourcecode.swift"),
    ("ios-diagnostics", "iOSApp/PlaybackDiagnostics.swift", "sourcecode.swift"),
    ("ios-vlc-player", "iOSApp/PinnedVLCPlayer.swift", "sourcecode.swift"),
    ("ios-vlc-ui", "iOSApp/PinnedVLCPlayerUI.swift", "sourcecode.swift"),
    ("ios-vlc-framework", "Vendor/MobileVLCKit.xcframework", "wrapper.xcframework"),
    ("ios-discovery", "iOSApp/PeerDiscovery.swift", "sourcecode.swift"),
    ("ios-scanner", "iOSApp/Scanner/PairingScanner.swift", "sourcecode.swift"),
    ("mac-service", "MacApp/DufsService.swift", "sourcecode.swift"),
    ("mac-index", "MacApp/VideoIndex.swift", "sourcecode.swift"),
    ("mac-registry", "MacApp/DeviceRegistry.swift", "sourcecode.swift"),
    ("mac-identity", "MacApp/ServerIdentity.swift", "sourcecode.swift"),
    ("mac-gateway", "MacApp/PairingGateway.swift", "sourcecode.swift"),
    ("mac-app", "MacApp/MacApp.swift", "sourcecode.swift"),
    ("dufs", "Resources/dufs/dufs", "compiled.mach-o.executable"),
    ("third-party", "ThirdParty", "folder"),
    ("ios-assets", "iOSApp/Assets.xcassets", "folder.assetcatalog"),
    ("mac-assets", "MacApp/Assets.xcassets", "folder.assetcatalog"),
    ("ios-info", "BuildSupport/Info-iOS.plist", "text.plist.xml"),
    ("mac-info", "BuildSupport/Info-Mac.plist", "text.plist.xml"),
    ("ios-entitlements", "BuildSupport/iOS.entitlements", "text.plist.entitlements"),
    ("mac-entitlements", "BuildSupport/Mac.entitlements", "text.plist.entitlements"),
    ("dufs-entitlements", "BuildSupport/Dufs.entitlements", "text.plist.entitlements"),
]:
    file_refs[name] = add(name, "PBXFileReference", lastKnownFileType=kind, path=path, sourceTree="SOURCE_ROOT")

file_refs["dufs-helper"] = add("dufs-helper", "PBXFileReference", lastKnownFileType="compiled.mach-o.executable", path="dufs-helper", sourceTree="BUILT_PRODUCTS_DIR")

products = {}
for platform, name in [("ios", "Nearview-iOS.app"), ("mac", "Nearview-Mac.app")]:
    products[platform] = add(f"product-{platform}", "PBXFileReference", explicitFileType="wrapper.application", includeInIndex=False, path=name, sourceTree="BUILT_PRODUCTS_DIR")

build_files = {}
for name, ref in [
    ("ios-app", "ios-app"), ("ios-model", "shared-model"), ("ios-tls", "shared-tls"),
    ("ios-source-version", "shared-source-version"), ("ios-memory-buffer", "ios-memory-buffer"), ("ios-diagnostics", "ios-diagnostics"),
    ("ios-vlc-player", "ios-vlc-player"), ("ios-vlc-ui", "ios-vlc-ui"),
    ("ios-scanner", "ios-scanner"), ("ios-discovery", "ios-discovery"),
    ("mac-app", "mac-app"), ("mac-model", "shared-model"), ("mac-tls", "shared-tls"),
    ("mac-source-version", "shared-source-version"),
    ("mac-service", "mac-service"), ("mac-index", "mac-index"),
    ("mac-registry", "mac-registry"), ("mac-identity", "mac-identity"),
    ("mac-gateway", "mac-gateway"),
]:
    build_files[name] = add(f"build-{name}", "PBXBuildFile", fileRef=file_refs[ref])

for platform in ("ios", "mac"):
    build_files[f"{platform}-device"] = add(f"build-{platform}-device", "PBXBuildFile", fileRef=file_refs["shared-device"])
    build_files[f"{platform}-video-index"] = add(f"build-{platform}-video-index", "PBXBuildFile", fileRef=file_refs["shared-video-index"])
    build_files[f"{platform}-assets"] = add(f"build-{platform}-assets", "PBXBuildFile", fileRef=file_refs[f"{platform}-assets"])
build_files["ios-vlc-link"] = add("build-ios-vlc-link", "PBXBuildFile", fileRef=file_refs["ios-vlc-framework"], settings={"ATTRIBUTES": ["Link"]})
build_files["ios-vlc-embed"] = add("build-ios-vlc-embed", "PBXBuildFile", fileRef=file_refs["ios-vlc-framework"], settings={"ATTRIBUTES": ["CodeSignOnCopy", "RemoveHeadersOnCopy"]})
build_files["dufs-copy"] = add("build-dufs-copy", "PBXBuildFile", fileRef=file_refs["dufs-helper"])
build_files["ios-third-party"] = add("build-ios-third-party", "PBXBuildFile", fileRef=file_refs["third-party"])
build_files["mac-third-party"] = add("build-mac-third-party", "PBXBuildFile", fileRef=file_refs["third-party"])

product_group = add("group-products", "PBXGroup", children=list(products.values()), name="Products", sourceTree="<group>")
ios_group = add("group-ios", "PBXGroup", children=[file_refs[x] for x in ("ios-app", "ios-memory-buffer", "ios-diagnostics", "ios-vlc-player", "ios-vlc-ui", "ios-vlc-framework", "ios-scanner", "ios-discovery", "ios-info", "ios-entitlements", "ios-assets")], name="iOS", sourceTree="<group>")
mac_group = add("group-mac", "PBXGroup", children=[file_refs[x] for x in ("mac-app", "mac-service", "mac-index", "mac-registry", "mac-identity", "mac-gateway", "mac-info", "mac-entitlements", "dufs-entitlements", "mac-assets")], name="Mac", sourceTree="<group>")
shared_group = add("group-shared", "PBXGroup", children=[file_refs["shared-model"], file_refs["shared-tls"], file_refs["shared-source-version"], file_refs["shared-video-index"], file_refs["shared-device"]], name="Shared", sourceTree="<group>")
resource_group = add("group-resources", "PBXGroup", children=[file_refs["dufs"], file_refs["third-party"]], name="Resources", sourceTree="<group>")
main_group = add("group-main", "PBXGroup", children=[ios_group, mac_group, shared_group, resource_group, product_group], sourceTree="SOURCE_ROOT")

def phase(key, isa, files, **extra):
    return add(key, isa, buildActionMask=2147483647, files=files, runOnlyForDeploymentPostprocessing=0, **extra)

ios_sources = phase("phase-ios-sources", "PBXSourcesBuildPhase", [build_files[x] for x in ("ios-app", "ios-model", "ios-tls", "ios-source-version", "ios-memory-buffer", "ios-diagnostics", "ios-vlc-player", "ios-vlc-ui", "ios-scanner", "ios-video-index", "ios-device", "ios-discovery")])
mac_sources = phase("phase-mac-sources", "PBXSourcesBuildPhase", [build_files[x] for x in ("mac-app", "mac-model", "mac-tls", "mac-source-version", "mac-service", "mac-index", "mac-video-index", "mac-device", "mac-registry", "mac-identity", "mac-gateway")])
ios_frameworks = phase("phase-ios-frameworks", "PBXFrameworksBuildPhase", [build_files["ios-vlc-link"]])
mac_frameworks = phase("phase-mac-frameworks", "PBXFrameworksBuildPhase", [])
ios_resources = phase("phase-ios-resources", "PBXResourcesBuildPhase", [build_files["ios-assets"], build_files["ios-third-party"]])
mac_resources = phase("phase-mac-resources", "PBXResourcesBuildPhase", [build_files["mac-assets"], build_files["mac-third-party"]])
ios_vlc_embed = phase("phase-ios-vlc-embed", "PBXCopyFilesBuildPhase", [build_files["ios-vlc-embed"]], dstPath="", dstSubfolderSpec=10, name="Embed Frameworks")
dufs_prepare = phase("phase-dufs-prepare", "PBXShellScriptBuildPhase", [],
                    inputPaths=["$(PROJECT_DIR)/Resources/dufs/dufs", "$(PROJECT_DIR)/BuildSupport/Dufs.entitlements"],
                    outputPaths=["$(BUILT_PRODUCTS_DIR)/dufs-helper"], name="Prepare sandboxed dufs helper",
                    shellPath="/bin/sh",
                    shellScript='''set -eu
helper="$BUILT_PRODUCTS_DIR/dufs-helper"
cp "$PROJECT_DIR/Resources/dufs/dufs" "$helper"
/usr/bin/codesign --force --sign - --identifier app.nearview.mac.dufs --options runtime --entitlements "$PROJECT_DIR/BuildSupport/Dufs.entitlements" "$helper"
''')
dufs_copy = phase("phase-dufs-copy", "PBXCopyFilesBuildPhase", [build_files["dufs-copy"]], dstPath="", dstSubfolderSpec=6, name="Copy dufs to MacOS")

def build_config(key, settings, config_name):
    return add(key, "XCBuildConfiguration", buildSettings=settings, name=config_name)

common = {"ALWAYS_SEARCH_USER_PATHS": False, "CLANG_ENABLE_MODULES": True, "SWIFT_VERSION": "6.0", "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon"}
project_debug = build_config("project-debug", common, "Debug")
project_release = build_config("project-release", common, "Release")

ios_settings = {
    "CODE_SIGN_ENTITLEMENTS": "BuildSupport/iOS.entitlements",
    "CODE_SIGN_STYLE": "Automatic",
    "CURRENT_PROJECT_VERSION": "5",
    "MARKETING_VERSION": "0.3.0",
    "GENERATE_INFOPLIST_FILE": True,
    "FRAMEWORK_SEARCH_PATHS[sdk=iphoneos*]": "$(inherited) $(PROJECT_DIR)/Vendor/MobileVLCKit.xcframework/ios-arm64",
    "FRAMEWORK_SEARCH_PATHS[sdk=iphonesimulator*]": "$(inherited) $(PROJECT_DIR)/Vendor/MobileVLCKit.xcframework/ios-arm64-simulator",
    "INFOPLIST_FILE": "BuildSupport/Info-iOS.plist",
    "IPHONEOS_DEPLOYMENT_TARGET": "17.0",
    "PRODUCT_BUNDLE_IDENTIFIER": "app.nearview.ios",
    "PRODUCT_NAME": "$(TARGET_NAME)",
    "SDKROOT": "iphoneos",
    "SUPPORTED_PLATFORMS": "iphoneos iphonesimulator",
    "SWIFT_VERSION": "6.0",
    "TARGETED_DEVICE_FAMILY": "1,2",
}
mac_settings = {
    "CODE_SIGN_ENTITLEMENTS": "BuildSupport/Mac.entitlements",
    "CODE_SIGN_STYLE": "Automatic",
    "CURRENT_PROJECT_VERSION": "5",
    "MARKETING_VERSION": "0.3.0",
    "ENABLE_APP_SANDBOX": True,
    "GENERATE_INFOPLIST_FILE": True,
    "INFOPLIST_FILE": "BuildSupport/Info-Mac.plist",
    "ARCHS": "arm64",
    "SUPPORTED_PLATFORMS": "macosx",
    "MACOSX_DEPLOYMENT_TARGET": "14.0",
    "PRODUCT_BUNDLE_IDENTIFIER": "app.nearview.mac",
    "PRODUCT_NAME": "$(TARGET_NAME)",
    "SDKROOT": "macosx",
    "SWIFT_VERSION": "6.0",
}
configs = {}
for platform, settings in [("ios", ios_settings), ("mac", mac_settings)]:
    configs[platform] = [build_config(f"{platform}-debug", settings, "Debug"), build_config(f"{platform}-release", settings, "Release")]
project_config_list = add("config-list-project", "XCConfigurationList", buildConfigurations=[project_debug, project_release], defaultConfigurationIsVisible=False, defaultConfigurationName="Debug")
platform_lists = {platform: add(f"config-list-{platform}", "XCConfigurationList", buildConfigurations=values, defaultConfigurationIsVisible=False, defaultConfigurationName="Debug") for platform, values in configs.items()}

targets = {}
for platform, name, phases in [
    ("ios", "Nearview iOS", [ios_sources, ios_frameworks, ios_resources, ios_vlc_embed]),
    ("mac", "Nearview Mac", [mac_sources, mac_frameworks, mac_resources, dufs_prepare, dufs_copy]),
]:
    targets[platform] = add(f"target-{platform}", "PBXNativeTarget", buildConfigurationList=platform_lists[platform], buildPhases=phases, buildRules=[], dependencies=[], name=name, productName="Nearview-iOS" if platform == "ios" else "Nearview-Mac", productReference=products[platform], productType="com.apple.product-type.application")

project = add("project", "PBXProject", attributes={"BuildIndependentTargetsInParallel": True, "LastUpgradeCheck": 2720, "TargetAttributes": {targets[x]: {"CreatedOnToolsVersion": "27.2"} for x in ("ios", "mac")}}, buildConfigurationList=project_config_list, compatibilityVersion="Xcode 14.0", developmentRegion="en", knownRegions=["en", "Base", "zh_CN"], mainGroup=main_group, productRefGroup=product_group, projectDirPath="", projectRoot="", targets=list(targets.values()))

output = ["// !$*UTF8*$!", "{", "\tarchiveVersion = 1;", "\tclasses = {};", "\tobjectVersion = 56;", "\tobjects = {"]
for key, value in objects.items():
    output.append(f"\t\t{key} = {render(value, 2)};")
output.extend(["\t};", f"\trootObject = {project};", "}"])
(PROJECT / "project.pbxproj").write_text("\n".join(output) + "\n")
print(f"Generated Xcode project with {len(objects)} objects")
