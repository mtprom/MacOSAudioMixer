#!/usr/bin/env python3
"""Writes SoundMixer.xcodeproj (app + Control Center widget extension) without XcodeGen."""
import hashlib, os, sys

ROOT = sys.argv[1]

def oid(name):
    return hashlib.md5(name.encode()).hexdigest()[:24].upper()

def q(s):
    s = str(s)
    if s and all(c.isalnum() or c in "._/" for c in s) and not s.startswith("$"):
        return s
    return '"' + s.replace("\\", "\\\\").replace('"', '\\"') + '"'

def listdir(rel):
    return sorted(f for f in os.listdir(os.path.join(ROOT, rel)) if f.endswith(".swift"))

APP_SRC = [("Sources/App", f) for f in listdir("Sources/App")]
CTL_SRC = [("Sources/Control", f) for f in listdir("Sources/Control")]
SHARED = [("Sources/Shared", f) for f in listdir("Sources/Shared")]

objs = {}  # id -> (isa, dict)
def add(id_, isa, **props):
    objs[id_] = (isa, props)
    return id_

# File references
fileref = {}
for d, f in APP_SRC + CTL_SRC + SHARED:
    fileref[(d, f)] = add(oid("ref:" + d + f), "PBXFileReference",
                          lastKnownFileType="sourcecode.swift", path=f, sourceTree="<group>")
plist_app = add(oid("ref:plist_app"), "PBXFileReference", lastKnownFileType="text.plist.xml",
                path="SoundMixer-Info.plist", sourceTree="<group>")
plist_ctl = add(oid("ref:plist_ctl"), "PBXFileReference", lastKnownFileType="text.plist.xml",
                path="SoundMixerControl-Info.plist", sourceTree="<group>")
ent_ctl = add(oid("ref:ent_ctl"), "PBXFileReference", lastKnownFileType="text.plist.entitlements",
              path="SoundMixerControl.entitlements", sourceTree="<group>")
prod_app = add(oid("ref:prod_app"), "PBXFileReference", explicitFileType="wrapper.application",
               includeInIndex="0", path="SoundMixer.app", sourceTree="BUILT_PRODUCTS_DIR")
prod_ctl = add(oid("ref:prod_ctl"), "PBXFileReference", explicitFileType='"wrapper.app-extension"',
               includeInIndex="0", path="SoundMixerControl.appex", sourceTree="BUILT_PRODUCTS_DIR")

# Groups
def group(name, children, path=None):
    props = dict(children=children, sourceTree="<group>")
    if path: props["path"] = path
    else: props["name"] = name
    return add(oid("grp:" + name), "PBXGroup", **props)

g_app = group("App", [fileref[k] for k in APP_SRC], path="App")
g_ctl = group("Control", [fileref[k] for k in CTL_SRC], path="Control")
g_sh = group("Shared", [fileref[k] for k in SHARED], path="Shared")
g_src = group("Sources", [g_app, g_ctl, g_sh], path="Sources")
g_gen = group("Generated", [plist_app, plist_ctl, ent_ctl], path="Generated")
g_prod = group("Products", [prod_app, prod_ctl])
g_main = add(oid("grp:main"), "PBXGroup", children=[g_src, g_gen, g_prod], sourceTree="<group>")

# Build files + phases
def sources_phase(target, refs):
    files = [add(oid(f"bf:{target}:{r}"), "PBXBuildFile", fileRef=r) for r in refs]
    return add(oid(f"phase:src:{target}"), "PBXSourcesBuildPhase",
               buildActionMask="2147483647", files=files, runOnlyForDeploymentPostprocessing="0")

def empty_phase(target, isa):
    return add(oid(f"phase:{isa}:{target}"), isa, buildActionMask="2147483647", files=[],
               runOnlyForDeploymentPostprocessing="0")

app_src = sources_phase("app", [fileref[k] for k in APP_SRC + SHARED])
ctl_src = sources_phase("ctl", [fileref[k] for k in CTL_SRC + SHARED])
embed_bf = add(oid("bf:embed"), "PBXBuildFile", fileRef=prod_ctl,
               settings="{ATTRIBUTES = (RemoveHeadersOnCopy, ); }")
embed_phase = add(oid("phase:embed"), "PBXCopyFilesBuildPhase", buildActionMask="2147483647",
                  dstPath='""', dstSubfolderSpec="13", files=[embed_bf],
                  name='"Embed Foundation Extensions"', runOnlyForDeploymentPostprocessing="0")

# Build settings
COMMON = {
    "ALWAYS_SEARCH_USER_PATHS": "NO", "CLANG_ENABLE_MODULES": "YES", "CLANG_ENABLE_OBJC_ARC": "YES",
    "COPY_PHASE_STRIP": "NO", "ENABLE_STRICT_OBJC_MSGSEND": "YES", "GCC_C_LANGUAGE_STANDARD": "gnu17",
    "MACOSX_DEPLOYMENT_TARGET": "26.0", "SDKROOT": "macosx", "SWIFT_VERSION": "5.0",
    "ARCHS": "arm64", "CODE_SIGN_STYLE": "Automatic", "ENABLE_USER_SCRIPT_SANDBOXING": "YES",
    "MARKETING_VERSION": "1.0", "CURRENT_PROJECT_VERSION": "1",
}
DEBUG = dict(COMMON, **{"DEBUG_INFORMATION_FORMAT": "dwarf", "ONLY_ACTIVE_ARCH": "YES",
                       "SWIFT_OPTIMIZATION_LEVEL": '"-Onone"', "ENABLE_TESTABILITY": "YES",
                       "GCC_OPTIMIZATION_LEVEL": "0", "SWIFT_ACTIVE_COMPILATION_CONDITIONS": "DEBUG"})
RELEASE = dict(COMMON, **{"DEBUG_INFORMATION_FORMAT": '"dwarf-with-dsym"', "SWIFT_OPTIMIZATION_LEVEL": '"-O"',
                         "SWIFT_COMPILATION_MODE": "wholemodule", "ENABLE_NS_ASSERTIONS": "NO"})
APP = {
    "PRODUCT_BUNDLE_IDENTIFIER": "com.local.SoundMixer", "PRODUCT_NAME": "SoundMixer",
    "INFOPLIST_FILE": "Generated/SoundMixer-Info.plist", "GENERATE_INFOPLIST_FILE": "NO",
    "ENABLE_APP_SANDBOX": "NO", "ENABLE_HARDENED_RUNTIME": "NO", "COMBINE_HIDPI_IMAGES": "YES",
    "LD_RUNPATH_SEARCH_PATHS": '"$(inherited) @executable_path/../Frameworks"',
}
CTL = {
    "PRODUCT_BUNDLE_IDENTIFIER": "com.local.SoundMixer.Control", "PRODUCT_NAME": "SoundMixerControl",
    "INFOPLIST_FILE": "Generated/SoundMixerControl-Info.plist", "GENERATE_INFOPLIST_FILE": "NO",
    "CODE_SIGN_ENTITLEMENTS": "Generated/SoundMixerControl.entitlements",
    "ENABLE_APP_SANDBOX": "YES", "SKIP_INSTALL": "YES",
    "LD_RUNPATH_SEARCH_PATHS": '"$(inherited) @executable_path/../Frameworks @executable_path/../../../../Frameworks"',
}

def config_list(prefix, debug, release):
    d = add(oid(f"cfg:{prefix}:Debug"), "XCBuildConfiguration", buildSettings=debug, name="Debug")
    r = add(oid(f"cfg:{prefix}:Release"), "XCBuildConfiguration", buildSettings=release, name="Release")
    return add(oid(f"cfglist:{prefix}"), "XCConfigurationList", buildConfigurations=[d, r],
               defaultConfigurationIsVisible="0", defaultConfigurationName="Release")

proj_cfg = config_list("project", DEBUG, RELEASE)
app_cfg = config_list("app", dict(APP, SWIFT_ACTIVE_COMPILATION_CONDITIONS='"$(inherited) DEBUG SOUNDMIXER_APP"'),
                      dict(APP, SWIFT_ACTIVE_COMPILATION_CONDITIONS='"$(inherited) SOUNDMIXER_APP"'))
ctl_cfg = config_list("ctl", dict(CTL), dict(CTL))

PROJECT_ID = oid("project")
ctl_target_id = oid("target:ctl")
proxy = add(oid("proxy:ctl"), "PBXContainerItemProxy", containerPortal=PROJECT_ID, proxyType="1",
            remoteGlobalIDString=ctl_target_id, remoteInfo="SoundMixerControl")
dep = add(oid("dep:ctl"), "PBXTargetDependency", target=ctl_target_id, targetProxy=proxy)

add(ctl_target_id, "PBXNativeTarget", buildConfigurationList=ctl_cfg,
    buildPhases=[ctl_src, empty_phase("ctl", "PBXFrameworksBuildPhase"), empty_phase("ctl", "PBXResourcesBuildPhase")],
    buildRules=[], dependencies=[], name="SoundMixerControl", productName="SoundMixerControl",
    productReference=prod_ctl, productType='"com.apple.product-type.app-extension"')
app_target_id = add(oid("target:app"), "PBXNativeTarget", buildConfigurationList=app_cfg,
    buildPhases=[app_src, empty_phase("app", "PBXFrameworksBuildPhase"), empty_phase("app", "PBXResourcesBuildPhase"), embed_phase],
    buildRules=[], dependencies=[dep], name="SoundMixer", productName="SoundMixer",
    productReference=prod_app, productType='"com.apple.product-type.application"')

add(PROJECT_ID, "PBXProject",
    attributes="{BuildIndependentTargetsInParallel = 1; LastSwiftUpdateCheck = 2600; LastUpgradeCheck = 2600; }",
    buildConfigurationList=proj_cfg, compatibilityVersion='"Xcode 14.0"', developmentRegion="en",
    hasScannedForEncodings="0", knownRegions=["en", "Base"], mainGroup=g_main, productRefGroup=g_prod,
    projectDirPath='""', projectRoot='""', targets=[app_target_id, ctl_target_id])

# Serialize
RAW = {"settings", "attributes", "productType", "explicitFileType", "name", "dstPath",
       "compatibilityVersion", "projectDirPath", "projectRoot"}
def val(k, v, indent):
    pad = "\t" * indent
    if isinstance(v, list):
        inner = "".join(f"{pad}\t{q(x) if not (isinstance(x, str) and len(x) == 24 and x.isalnum() and x.isupper()) else x},\n" for x in v)
        return "(\n" + inner + pad + ")"
    if isinstance(v, dict):
        inner = "".join(f"{pad}\t{k2} = {v2 if (isinstance(v2, str) and v2.startswith(chr(34))) else q(v2)};\n" for k2, v2 in sorted(v.items()))
        return "{\n" + inner + pad + "}"
    if k in RAW and (v.startswith('"') or v.startswith("{")):
        return v
    return q(v)

out = ["// !$*UTF8*$!", "{", "\tarchiveVersion = 1;", "\tclasses = {", "\t};", "\tobjectVersion = 77;", "\tobjects = {"]
for isa in sorted({i for i, _ in objs.values()}):
    out.append(f"\n/* Begin {isa} section */")
    for id_, (isa2, props) in sorted(objs.items()):
        if isa2 != isa: continue
        lines = [f"\t\t{id_} = {{", f"\t\t\tisa = {isa};"]
        for k, v in sorted(props.items()):
            lines.append(f"\t\t\t{k} = {val(k, v, 3)};")
        lines.append("\t\t};")
        out.extend(lines)
    out.append(f"/* End {isa} section */")
out += ["\t};", f"\trootObject = {PROJECT_ID};", "}", ""]

proj = os.path.join(ROOT, "SoundMixer.xcodeproj")
os.makedirs(os.path.join(proj, "xcshareddata", "xcschemes"), exist_ok=True)
open(os.path.join(proj, "project.pbxproj"), "w").write("\n".join(out))

def ref(target_id, name, product):
    return (f'<BuildableReference BuildableIdentifier = "primary" BlueprintIdentifier = "{target_id}" '
            f'BuildableName = "{product}" BlueprintName = "{name}" ReferencedContainer = "container:SoundMixer.xcodeproj"></BuildableReference>')
scheme = f'''<?xml version="1.0" encoding="UTF-8"?>
<Scheme LastUpgradeVersion = "2600" version = "1.7">
   <BuildAction parallelizeBuildables = "YES" buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            {ref(app_target_id, "SoundMixer", "SoundMixer.app")}
         </BuildActionEntry>
         <BuildActionEntry buildForTesting = "YES" buildForRunning = "YES" buildForProfiling = "YES" buildForArchiving = "YES" buildForAnalyzing = "YES">
            {ref(ctl_target_id, "SoundMixerControl", "SoundMixerControl.appex")}
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <LaunchAction buildConfiguration = "Debug" selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB" selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB" launchStyle = "0" useCustomWorkingDirectory = "NO" ignoresPersistentStateOnLaunch = "NO" debugDocumentVersioning = "YES" debugServiceExtension = "internal" allowLocationSimulation = "YES">
      <BuildableProductRunnable runnableDebuggingMode = "0">
         {ref(app_target_id, "SoundMixer", "SoundMixer.app")}
      </BuildableProductRunnable>
   </LaunchAction>
   <ArchiveAction buildConfiguration = "Release" revealArchiveInOrganizer = "YES"></ArchiveAction>
</Scheme>
'''
open(os.path.join(proj, "xcshareddata", "xcschemes", "SoundMixer.xcscheme"), "w").write(scheme)

# Info.plists and entitlements
gen = os.path.join(ROOT, "Generated"); os.makedirs(gen, exist_ok=True)
HEAD = '<?xml version="1.0" encoding="UTF-8"?>\n<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">\n<plist version="1.0">\n<dict>\n'
BASE = '''\t<key>CFBundleDevelopmentRegion</key><string>$(DEVELOPMENT_LANGUAGE)</string>
\t<key>CFBundleExecutable</key><string>$(EXECUTABLE_NAME)</string>
\t<key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
\t<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
\t<key>CFBundleName</key><string>$(PRODUCT_NAME)</string>
\t<key>CFBundleDisplayName</key><string>Sound Mixer</string>
\t<key>CFBundleShortVersionString</key><string>$(MARKETING_VERSION)</string>
\t<key>CFBundleVersion</key><string>$(CURRENT_PROJECT_VERSION)</string>
\t<key>LSMinimumSystemVersion</key><string>$(MACOSX_DEPLOYMENT_TARGET)</string>
'''
open(os.path.join(gen, "SoundMixer-Info.plist"), "w").write(HEAD + BASE + '''\t<key>CFBundlePackageType</key><string>APPL</string>
\t<key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
\t<key>LSUIElement</key><true/>
\t<key>NSPrincipalClass</key><string>NSApplication</string>
\t<key>NSAudioCaptureUsageDescription</key><string>Sound Mixer needs to capture each app's audio so it can play it back at the volume you set.</string>
\t<key>CFBundleURLTypes</key>
\t<array><dict>
\t\t<key>CFBundleURLName</key><string>com.local.SoundMixer</string>
\t\t<key>CFBundleURLSchemes</key><array><string>soundmixer</string></array>
\t</dict></array>
</dict>
</plist>
''')
open(os.path.join(gen, "SoundMixerControl-Info.plist"), "w").write(HEAD + BASE + '''\t<key>CFBundlePackageType</key><string>XPC!</string>
\t<key>NSExtension</key>
\t<dict><key>NSExtensionPointIdentifier</key><string>com.apple.widgetkit-extension</string></dict>
</dict>
</plist>
''')
open(os.path.join(gen, "SoundMixerControl.entitlements"), "w").write(HEAD + '''\t<key>com.apple.security.app-sandbox</key><true/>
</dict>
</plist>
''')
print("wrote", proj)
