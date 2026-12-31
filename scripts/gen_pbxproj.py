#!/usr/bin/env python3
"""生成 PacketLens.xcodeproj/project.pbxproj

手写 pbxproj 容易 UUID 对不上，这里用确定性哈希生成，重复运行结果一致。
"""

import hashlib
import os

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def uid(key: str) -> str:
    return hashlib.md5(key.encode()).hexdigest()[:24].upper()


SHARED = [
    "DER.swift",
    "CertificateFactory.swift",
    "FlowModels.swift",
    "FlowStore.swift",
]

APP = [
    "PacketLensApp.swift",
    "TunnelController.swift",
    "AppModel.swift",
    "Views/RootView.swift",
    "Views/FlowListView.swift",
    "Views/FlowDetailView.swift",
    "Views/CertificateView.swift",
    "Views/SettingsView.swift",
]

TUNNEL = [
    "PacketTunnelProvider.swift",
    "MITMProxy.swift",
    "HTTPSession.swift",
    "HTTPParser.swift",
]

APP_RES = ["PacketLens/Info.plist", "PacketLens/PacketLens.entitlements"]
TUNNEL_RES = ["PacketTunnel/Info.plist", "PacketTunnel/PacketTunnel.entitlements"]

APP_TARGET = uid("target:PacketLens")
TUNNEL_TARGET = uid("target:PacketTunnel")
PROJECT = uid("project:PacketLens")
MAIN_GROUP = uid("group:main")
PRODUCTS_GROUP = uid("group:products")
APP_GROUP = uid("group:app")
TUNNEL_GROUP = uid("group:tunnel")
SHARED_GROUP = uid("group:shared")
VIEWS_GROUP = uid("group:views")

APP_PRODUCT = uid("product:PacketLens.app")
TUNNEL_PRODUCT = uid("product:PacketTunnel.appex")

APP_PROXY = uid("proxy:tunnel")
APP_DEP = uid("dep:tunnel")
EMBED_PHASE = uid("phase:embed")

lines = []
w = lines.append


def file_ref(path: str, kind: str) -> str:
    return uid("fileref:" + path)


def build_file(path: str, target: str) -> str:
    return uid("build:" + target + ":" + path)


# ---------------------------------------------------------------- header
w("// !$*UTF8*$!")
w("{")
w("\tarchiveVersion = 1;")
w("\tclasses = {")
w("\t};")
w("\tobjectVersion = 54;")
w("\tobjects = {")
w("")

# ---------------------------------------------------------------- build files
w("/* Begin PBXBuildFile section */")
for path in SHARED:
    for target, name in ((APP_TARGET, "PacketLens"), (TUNNEL_TARGET, "PacketTunnel")):
        w(f"\t\t{build_file(path, target)} /* {os.path.basename(path)} in Sources */ = "
          f"{{isa = PBXBuildFile; fileRef = {file_ref(path, 'swift')} /* {os.path.basename(path)} */; }};")
for path in APP:
    w(f"\t\t{build_file(path, APP_TARGET)} /* {os.path.basename(path)} in Sources */ = "
      f"{{isa = PBXBuildFile; fileRef = {file_ref(path, 'swift')} /* {os.path.basename(path)} */; }};")
for path in TUNNEL:
    w(f"\t\t{build_file(path, TUNNEL_TARGET)} /* {os.path.basename(path)} in Sources */ = "
      f"{{isa = PBXBuildFile; fileRef = {file_ref(path, 'swift')} /* {os.path.basename(path)} */; }};")

w(f"\t\t{uid('build:embed:appex')} /* PacketTunnel.appex in Embed App Extensions */ = "
  f"{{isa = PBXBuildFile; fileRef = {TUNNEL_PRODUCT} /* PacketTunnel.appex */; "
  f"settings = {{ATTRIBUTES = (RemoveHeadersOnCopy, ); }}; }};")
w(f"\t\t{uid('build:assets')} /* Assets.xcassets in Resources */ = "
  f"{{isa = PBXBuildFile; fileRef = {uid('fileref:assets')} /* Assets.xcassets */; }};")
w("/* End PBXBuildFile section */")
w("")

# ---------------------------------------------------------------- file refs
w("/* Begin PBXFileReference section */")
for path in SHARED + APP + TUNNEL:
    w(f"\t\t{file_ref(path, 'swift')} /* {os.path.basename(path)} */ = "
      f"{{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {os.path.basename(path)}; sourceTree = \"<group>\"; }};")

w(f"\t\t{file_ref('PacketLens/Info.plist', 'plist')} /* Info.plist */ = "
  f"{{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = \"<group>\"; }};")
w(f"\t\t{file_ref('PacketLens/PacketLens.entitlements', 'ent')} /* PacketLens.entitlements */ = "
  f"{{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = PacketLens.entitlements; sourceTree = \"<group>\"; }};")
w(f"\t\t{file_ref('PacketTunnel/Info.plist', 'plist')} /* Info.plist */ = "
  f"{{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = \"<group>\"; }};")
w(f"\t\t{file_ref('PacketTunnel/PacketTunnel.entitlements', 'ent')} /* PacketTunnel.entitlements */ = "
  f"{{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = PacketTunnel.entitlements; sourceTree = \"<group>\"; }};")

w(f"\t\t{APP_PRODUCT} /* PacketLens.app */ = "
  f"{{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = PacketLens.app; sourceTree = BUILT_PRODUCTS_DIR; }};")
w(f"\t\t{TUNNEL_PRODUCT} /* PacketTunnel.appex */ = "
  f"{{isa = PBXFileReference; explicitFileType = \"wrapper.app-extension\"; includeInIndex = 0; path = PacketTunnel.appex; sourceTree = BUILT_PRODUCTS_DIR; }};")
w(f"\t\t{uid('fileref:assets')} /* Assets.xcassets */ = "
  f"{{isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; sourceTree = \"<group>\"; }};")
w("/* End PBXFileReference section */")
w("")

# ---------------------------------------------------------------- groups
w("/* Begin PBXGroup section */")

# main
w(f"\t\t{MAIN_GROUP} = {{")
w("\t\t\tisa = PBXGroup;")
w("\t\t\tchildren = (")
w(f"\t\t\t\t{APP_GROUP} /* PacketLens */,")
w(f"\t\t\t\t{TUNNEL_GROUP} /* PacketTunnel */,")
w(f"\t\t\t\t{SHARED_GROUP} /* Shared */,")
w(f"\t\t\t\t{PRODUCTS_GROUP} /* Products */,")
w("\t\t\t);")
w("\t\t\tsourceTree = \"<group>\";")
w("\t\t};")

# app group
w(f"\t\t{APP_GROUP} /* PacketLens */ = {{")
w("\t\t\tisa = PBXGroup;")
w("\t\t\tchildren = (")
w(f"\t\t\t\t{file_ref('PacketLensApp.swift', 'swift')} /* PacketLensApp.swift */,")
w(f"\t\t\t\t{file_ref('TunnelController.swift', 'swift')} /* TunnelController.swift */,")
w(f"\t\t\t\t{file_ref('AppModel.swift', 'swift')} /* AppModel.swift */,")
w(f"\t\t\t\t{VIEWS_GROUP} /* Views */,")
w(f"\t\t\t\t{uid('fileref:assets')} /* Assets.xcassets */,")
w(f"\t\t\t\t{file_ref('PacketLens/Info.plist', 'plist')} /* Info.plist */,")
w(f"\t\t\t\t{file_ref('PacketLens/PacketLens.entitlements', 'ent')} /* PacketLens.entitlements */,")
w("\t\t\t);")
w("\t\t\tpath = PacketLens;")
w("\t\t\tsourceTree = \"<group>\";")
w("\t\t};")

# views group
w(f"\t\t{VIEWS_GROUP} /* Views */ = {{")
w("\t\t\tisa = PBXGroup;")
w("\t\t\tchildren = (")
for path in APP:
    if path.startswith("Views/"):
        w(f"\t\t\t\t{file_ref(path, 'swift')} /* {os.path.basename(path)} */,")
w("\t\t\t);")
w("\t\t\tpath = Views;")
w("\t\t\tsourceTree = \"<group>\";")
w("\t\t};")

# tunnel group
w(f"\t\t{TUNNEL_GROUP} /* PacketTunnel */ = {{")
w("\t\t\tisa = PBXGroup;")
w("\t\t\tchildren = (")
for path in TUNNEL:
    w(f"\t\t\t\t{file_ref(path, 'swift')} /* {os.path.basename(path)} */,")
w(f"\t\t\t\t{file_ref('PacketTunnel/Info.plist', 'plist')} /* Info.plist */,")
w(f"\t\t\t\t{file_ref('PacketTunnel/PacketTunnel.entitlements', 'ent')} /* PacketTunnel.entitlements */,")
w("\t\t\t);")
w("\t\t\tpath = PacketTunnel;")
w("\t\t\tsourceTree = \"<group>\";")
w("\t\t};")

# shared group
w(f"\t\t{SHARED_GROUP} /* Shared */ = {{")
w("\t\t\tisa = PBXGroup;")
w("\t\t\tchildren = (")
for path in SHARED:
    w(f"\t\t\t\t{file_ref(path, 'swift')} /* {os.path.basename(path)} */,")
w("\t\t\t);")
w("\t\t\tpath = Shared;")
w("\t\t\tsourceTree = \"<group>\";")
w("\t\t};")

# products
w(f"\t\t{PRODUCTS_GROUP} /* Products */ = {{")
w("\t\t\tisa = PBXGroup;")
w("\t\t\tchildren = (")
w(f"\t\t\t\t{APP_PRODUCT} /* PacketLens.app */,")
w(f"\t\t\t\t{TUNNEL_PRODUCT} /* PacketTunnel.appex */,")
w("\t\t\t);")
w("\t\t\tname = Products;")
w("\t\t\tsourceTree = \"<group>\";")
w("\t\t};")
w("/* End PBXGroup section */")
w("")

# ---------------------------------------------------------------- copy files phase
w("/* Begin PBXCopyFilesBuildPhase section */")
w(f"\t\t{EMBED_PHASE} /* Embed App Extensions */ = {{")
w("\t\t\tisa = PBXCopyFilesBuildPhase;")
w("\t\t\tbuildActionMask = 2147483647;")
w("\t\t\tdstPath = \"\";")
w("\t\t\tdstSubfolderSpec = 13;")
w("\t\t\tfiles = (")
w(f"\t\t\t\t{uid('build:embed:appex')} /* PacketTunnel.appex in Embed App Extensions */,")
w("\t\t\t);")
w("\t\t\tname = \"Embed App Extensions\";")
w("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
w("\t\t};")
w("/* End PBXCopyFilesBuildPhase section */")
w("")

# ---------------------------------------------------------------- frameworks phases
w("/* Begin PBXFrameworksBuildPhase section */")
for target, name in ((APP_TARGET, "PacketLens"), (TUNNEL_TARGET, "PacketTunnel")):
    w(f"\t\t{uid('frameworks:' + name)} /* Frameworks */ = {{")
    w("\t\t\tisa = PBXFrameworksBuildPhase;")
    w("\t\t\tbuildActionMask = 2147483647;")
    w("\t\t\tfiles = (")
    w("\t\t\t);")
    w("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    w("\t\t};")
w("/* End PBXFrameworksBuildPhase section */")
w("")

# ---------------------------------------------------------------- resources phases
w("/* Begin PBXResourcesBuildPhase section */")
for target, name in ((APP_TARGET, "PacketLens"), (TUNNEL_TARGET, "PacketTunnel")):
    w(f"\t\t{uid('resources:' + name)} /* Resources */ = {{")
    w("\t\t\tisa = PBXResourcesBuildPhase;")
    w("\t\t\tbuildActionMask = 2147483647;")
    w("\t\t\tfiles = (")
    if target == APP_TARGET:
        w(f"\t\t\t\t{uid('build:assets')} /* Assets.xcassets in Resources */,")
    w("\t\t\t);")
    w("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
    w("\t\t};")
w("/* End PBXResourcesBuildPhase section */")
w("")

# ---------------------------------------------------------------- sources phases
w("/* Begin PBXSourcesBuildPhase section */")

w(f"\t\t{uid('sources:PacketLens')} /* Sources */ = {{")
w("\t\t\tisa = PBXSourcesBuildPhase;")
w("\t\t\tbuildActionMask = 2147483647;")
w("\t\t\tfiles = (")
for path in SHARED + APP:
    w(f"\t\t\t\t{build_file(path, APP_TARGET)} /* {os.path.basename(path)} in Sources */,")
w("\t\t\t);")
w("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
w("\t\t};")

w(f"\t\t{uid('sources:PacketTunnel')} /* Sources */ = {{")
w("\t\t\tisa = PBXSourcesBuildPhase;")
w("\t\t\tbuildActionMask = 2147483647;")
w("\t\t\tfiles = (")
for path in SHARED + TUNNEL:
    w(f"\t\t\t\t{build_file(path, TUNNEL_TARGET)} /* {os.path.basename(path)} in Sources */,")
w("\t\t\t);")
w("\t\t\trunOnlyForDeploymentPostprocessing = 0;")
w("\t\t};")
w("/* End PBXSourcesBuildPhase section */")
w("")

# ---------------------------------------------------------------- target dependency
w("/* Begin PBXContainerItemProxy section */")
w(f"\t\t{APP_PROXY} /* PBXContainerItemProxy */ = {{")
w("\t\t\tisa = PBXContainerItemProxy;")
w(f"\t\t\tcontainerPortal = {PROJECT} /* Project object */;")
w("\t\t\tproxyType = 1;")
w(f"\t\t\tremoteGlobalIDString = {TUNNEL_TARGET};")
w("\t\t\tremoteInfo = PacketTunnel;")
w("\t\t};")
w("/* End PBXContainerItemProxy section */")
w("")

w("/* Begin PBXTargetDependency section */")
w(f"\t\t{APP_DEP} /* PBXTargetDependency */ = {{")
w("\t\t\tisa = PBXTargetDependency;")
w(f"\t\t\ttarget = {TUNNEL_TARGET} /* PacketTunnel */;")
w(f"\t\t\ttargetProxy = {APP_PROXY} /* PBXContainerItemProxy */;")
w("\t\t};")
w("/* End PBXTargetDependency section */")
w("")

# ---------------------------------------------------------------- native targets
w("/* Begin PBXNativeTarget section */")

w(f"\t\t{APP_TARGET} /* PacketLens */ = {{")
w("\t\t\tisa = PBXNativeTarget;")
w(f"\t\t\tbuildConfigurationList = {uid('cfglist:PacketLens')} /* Build configuration list for PBXNativeTarget \"PacketLens\" */;")
w("\t\t\tbuildPhases = (")
w(f"\t\t\t\t{uid('sources:PacketLens')} /* Sources */,")
w(f"\t\t\t\t{uid('frameworks:PacketLens')} /* Frameworks */,")
w(f"\t\t\t\t{uid('resources:PacketLens')} /* Resources */,")
w(f"\t\t\t\t{EMBED_PHASE} /* Embed App Extensions */,")
w("\t\t\t);")
w("\t\t\tbuildRules = (")
w("\t\t\t);")
w("\t\t\tdependencies = (")
w(f"\t\t\t\t{APP_DEP} /* PBXTargetDependency */,")
w("\t\t\t);")
w("\t\t\tname = PacketLens;")
w("\t\t\tproductName = PacketLens;")
w(f"\t\t\tproductReference = {APP_PRODUCT} /* PacketLens.app */;")
w("\t\t\tproductType = \"com.apple.product-type.application\";")
w("\t\t};")

w(f"\t\t{TUNNEL_TARGET} /* PacketTunnel */ = {{")
w("\t\t\tisa = PBXNativeTarget;")
w(f"\t\t\tbuildConfigurationList = {uid('cfglist:PacketTunnel')} /* Build configuration list for PBXNativeTarget \"PacketTunnel\" */;")
w("\t\t\tbuildPhases = (")
w(f"\t\t\t\t{uid('sources:PacketTunnel')} /* Sources */,")
w(f"\t\t\t\t{uid('frameworks:PacketTunnel')} /* Frameworks */,")
w(f"\t\t\t\t{uid('resources:PacketTunnel')} /* Resources */,")
w("\t\t\t);")
w("\t\t\tbuildRules = (")
w("\t\t\t);")
w("\t\t\tdependencies = (")
w("\t\t\t);")
w("\t\t\tname = PacketTunnel;")
w("\t\t\tproductName = PacketTunnel;")
w(f"\t\t\tproductReference = {TUNNEL_PRODUCT} /* PacketTunnel.appex */;")
w("\t\t\tproductType = \"com.apple.product-type.app-extension\";")
w("\t\t};")
w("/* End PBXNativeTarget section */")
w("")

# ---------------------------------------------------------------- project
w("/* Begin PBXProject section */")
w(f"\t\t{PROJECT} /* Project object */ = {{")
w("\t\t\tisa = PBXProject;")
w("\t\t\tattributes = {")
w("\t\t\t\tBuildIndependentTargetsInParallel = 1;")
w("\t\t\t\tLastSwiftUpdateCheck = 1400;")
w("\t\t\t\tLastUpgradeCheck = 1400;")
w("\t\t\t\tTargetAttributes = {")
w(f"\t\t\t\t\t{APP_TARGET} = {{")
w("\t\t\t\t\t\tCreatedOnToolsVersion = 14.0;")
w("\t\t\t\t\t};")
w(f"\t\t\t\t\t{TUNNEL_TARGET} = {{")
w("\t\t\t\t\t\tCreatedOnToolsVersion = 14.0;")
w("\t\t\t\t\t};")
w("\t\t\t\t};")
w("\t\t\t};")
w(f"\t\t\tbuildConfigurationList = {uid('cfglist:project')} /* Build configuration list for PBXProject \"PacketLens\" */;")
w("\t\t\tcompatibilityVersion = \"Xcode 13.0\";")
w("\t\t\tdevelopmentRegion = zh_CN;")
w("\t\t\thasScannedForEncodings = 0;")
w("\t\t\tknownRegions = (")
w("\t\t\t\tzh_CN,")
w("\t\t\t\ten,")
w("\t\t\t\tBase,")
w("\t\t\t);")
w(f"\t\t\tmainGroup = {MAIN_GROUP};")
w(f"\t\t\tproductRefGroup = {PRODUCTS_GROUP} /* Products */;")
w("\t\t\tprojectDirPath = \"\";")
w("\t\t\tprojectRoot = \"\";")
w("\t\t\ttargets = (")
w(f"\t\t\t\t{APP_TARGET} /* PacketLens */,")
w(f"\t\t\t\t{TUNNEL_TARGET} /* PacketTunnel */,")
w("\t\t\t);")
w("\t\t};")
w("/* End PBXProject section */")
w("")

# ---------------------------------------------------------------- build configs
COMMON = {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "CLANG_ANALYZER_NONNULL": "YES",
    "CLANG_ENABLE_MODULES": "YES",
    "CLANG_ENABLE_OBJC_ARC": "YES",
    "CLANG_WARN_BOOL_CONVERSION": "YES",
    "CLANG_WARN_DOCUMENTATION_COMMENTS": "NO",
    "CLANG_WARN_UNREACHABLE_CODE": "YES",
    "COPY_PHASE_STRIP": "NO",
    "ENABLE_STRICT_OBJC_MSGSEND": "YES",
    "GCC_C_LANGUAGE_STANDARD": "gnu11",
    "GCC_NO_COMMON_BLOCKS": "YES",
    "IPHONEOS_DEPLOYMENT_TARGET": "15.0",
    "MTL_FAST_MATH": "YES",
    "SDKROOT": "iphoneos",
    "SWIFT_VERSION": "5.0",
    "TARGETED_DEVICE_FAMILY": "\"1,2\"",
    "CODE_SIGN_IDENTITY": "\"\"",
    "CODE_SIGNING_REQUIRED": "NO",
    "CODE_SIGNING_ALLOWED": "NO",
}

w("/* Begin XCBuildConfiguration section */")

for scope, name, extra in (
    ("project", "Debug", {
        "DEBUG_INFORMATION_FORMAT": "dwarf",
        "ENABLE_TESTABILITY": "YES",
        "GCC_OPTIMIZATION_LEVEL": "0",
        "GCC_PREPROCESSOR_DEFINITIONS": "(\"DEBUG=1\", \"$(inherited)\", )",
        "ONLY_ACTIVE_ARCH": "YES",
        "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG",
        "SWIFT_OPTIMIZATION_LEVEL": "\"-Onone\"",
    }),
    ("project", "Release", {
        "DEBUG_INFORMATION_FORMAT": "\"dwarf-with-dsym\"",
        "ENABLE_NS_ASSERTIONS": "NO",
        "SWIFT_COMPILATION_MODE": "wholemodule",
        "VALIDATE_PRODUCT": "YES",
    }),
):
    cfg = dict(COMMON)
    cfg.update(extra)
    w(f"\t\t{uid('cfg:' + scope + ':' + name)} /* {name} */ = {{")
    w("\t\t\tisa = XCBuildConfiguration;")
    w("\t\t\tbuildSettings = {")
    for k, v in cfg.items():
        w(f"\t\t\t\t{k} = {v};")
    w("\t\t\t};")
    w(f"\t\t\tname = {name};")
    w("\t\t};")

for target, bundle_id, ent, plist, extra in (
    (APP_TARGET, "com.zaka.packetlens", "PacketLens/PacketLens.entitlements",
     "PacketLens/Info.plist",
     {
         "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
         "CURRENT_PROJECT_VERSION": "1",
         "ENABLE_PREVIEWS": "YES",
         "INFOPLIST_FILE": "PacketLens/Info.plist",
         "LD_RUNPATH_SEARCH_PATHS": "(\"$(inherited)\", \"@executable_path/Frameworks\", )",
         "MARKETING_VERSION": "1.0.0",
         "PRODUCT_BUNDLE_IDENTIFIER": "com.zaka.packetlens",
         "PRODUCT_NAME": "\"$(TARGET_NAME)\"",
         "CODE_SIGN_ENTITLEMENTS": "PacketLens/PacketLens.entitlements",
     }),
    (TUNNEL_TARGET, "com.zaka.packetlens.tunnel", "PacketTunnel/PacketTunnel.entitlements",
     "PacketTunnel/Info.plist",
     {
         "APPLICATION_EXTENSION_API_ONLY": "YES",
         "CURRENT_PROJECT_VERSION": "1",
         "INFOPLIST_FILE": "PacketTunnel/Info.plist",
         "LD_RUNPATH_SEARCH_PATHS": "(\"$(inherited)\", \"@executable_path/Frameworks\", \"@executable_path/../../Frameworks\", )",
         "MARKETING_VERSION": "1.0.0",
         "PRODUCT_BUNDLE_IDENTIFIER": "com.zaka.packetlens.tunnel",
         "PRODUCT_NAME": "\"$(TARGET_NAME)\"",
         "SKIP_INSTALL": "YES",
         "CODE_SIGN_ENTITLEMENTS": "PacketTunnel/PacketTunnel.entitlements",
     }),
):
    tname = "PacketLens" if target == APP_TARGET else "PacketTunnel"
    for name in ("Debug", "Release"):
        w(f"\t\t{uid('cfg:' + tname + ':' + name)} /* {name} */ = {{")
        w("\t\t\tisa = XCBuildConfiguration;")
        w("\t\t\tbuildSettings = {")
        for k, v in extra.items():
            w(f"\t\t\t\t{k} = {v};")
        w("\t\t\t};")
        w(f"\t\t\tname = {name};")
        w("\t\t};")

w("/* End XCBuildConfiguration section */")
w("")

# ---------------------------------------------------------------- config lists
w("/* Begin XCConfigurationList section */")

for key, label, c1, c2 in (
    (uid("cfglist:project"), "PBXProject \"PacketLens\"", uid("cfg:project:Debug"), uid("cfg:project:Release")),
    (uid("cfglist:PacketLens"), "PBXNativeTarget \"PacketLens\"", uid("cfg:PacketLens:Debug"), uid("cfg:PacketLens:Release")),
    (uid("cfglist:PacketTunnel"), "PBXNativeTarget \"PacketTunnel\"", uid("cfg:PacketTunnel:Debug"), uid("cfg:PacketTunnel:Release")),
):
    w(f"\t\t{key} /* Build configuration list for {label} */ = {{")
    w("\t\t\tisa = XCConfigurationList;")
    w("\t\t\tbuildConfigurations = (")
    w(f"\t\t\t\t{c1} /* Debug */,")
    w(f"\t\t\t\t{c2} /* Release */,")
    w("\t\t\t);")
    w("\t\t\tdefaultConfigurationIsVisible = 0;")
    w("\t\t\tdefaultConfigurationName = Release;")
    w("\t\t};")

w("/* End XCConfigurationList section */")
w("")
w("\t};")
w(f"\trootObject = {PROJECT} /* Project object */;")
w("}")

target_dir = os.path.join(ROOT, "PacketLens.xcodeproj")
os.makedirs(target_dir, exist_ok=True)
out_path = os.path.join(target_dir, "project.pbxproj")
with open(out_path, "w", encoding="utf-8") as f:
    f.write("\n".join(lines) + "\n")

print(f"wrote {out_path} ({len(lines)} lines)")

# ---------------------------------------------------------------- scheme
scheme_dir = os.path.join(ROOT, "PacketLens.xcodeproj", "xcshareddata", "xcschemes")
os.makedirs(scheme_dir, exist_ok=True)
scheme_path = os.path.join(scheme_dir, "PacketLens.xcscheme")
scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "1400"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{APP_TARGET}"
               BuildableName = "PacketLens.app"
               BlueprintName = "PacketLens"
               ReferencedContainer = "container:PacketLens.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      shouldUseLaunchSchemeArgsEnv = "YES">
      <Testables>
      </Testables>
   </TestAction>
   <LaunchAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      launchStyle = "0"
      useCustomWorkingDirectory = "NO"
      ignoresPersistentStateOnLaunch = "NO"
      debugDocumentVersioning = "YES"
      debugServiceExtension = "internal"
      allowLocationSimulation = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{APP_TARGET}"
            BuildableName = "PacketLens.app"
            BlueprintName = "PacketLens"
            ReferencedContainer = "container:PacketLens.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction
      buildConfiguration = "Release"
      shouldUseLaunchSchemeArgsEnv = "YES"
      savedToolIdentifier = ""
      useCustomWorkingDirectory = "NO"
      debugDocumentVersioning = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{APP_TARGET}"
            BuildableName = "PacketLens.app"
            BlueprintName = "PacketLens"
            ReferencedContainer = "container:PacketLens.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction
      buildConfiguration = "Debug">
   </AnalyzeAction>
   <ArchiveAction
      buildConfiguration = "Release"
      revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
'''
with open(scheme_path, "w", encoding="utf-8") as f:
    f.write(scheme)
print(f"wrote {scheme_path}")
