#!/usr/bin/env python3
"""Generate MyDataPond.xcodeproj/project.pbxproj with consistent UUIDs.

Version bump rule: MARKETING_VERSION / CURRENT_PROJECT_VERSION below, the
generated project.pbxproj, and the CFBundleShortVersionString /
CFBundleVersion literals in MyDataPond/Info.plist move together.
"""
import os
import re
import uuid

MARKETING_VERSION = "1.0"
CURRENT_PROJECT_VERSION = "3"

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "MyDataPond.xcodeproj", "project.pbxproj")


def uid(name):
    # Deterministic so regenerating the project keeps every ID (and the
    # scheme's BlueprintIdentifier) stable.
    return uuid.uuid5(uuid.NAMESPACE_URL, "mydatapond-pbxproj:" + name).hex[:24].upper()


ids = {}


def I(name):
    if name not in ids:
        ids[name] = uid(name)
    return ids[name]


sources = [
    "MyDataPond/MyDataPondApp.swift",
    "MyDataPond/Services/DriveStore.swift",
    "MyDataPond/Services/ManagedIndexStore.swift",
    "MyDataPond/Services/FileOperations.swift",
    "MyDataPond/Services/PhotosService.swift",
    "MyDataPond/Views/HomeView.swift",
    "MyDataPond/Views/ManagedFilesView.swift",
    "MyDataPond/Views/ManagedSettingsView.swift",
    "MyDataPond/Views/FolderBrowserView.swift",
    "MyDataPond/Views/MovePickerView.swift",
    "MyDataPond/Views/PhotosView.swift",
    "MyDataPond/Views/Pickers.swift",
]
resources = [
    "MyDataPond/Assets.xcassets",
]
other_files = [
    "MyDataPond/Info.plist",
]

for f in sources + resources + other_files:
    I("fileref:" + f)
for g in ["main", "MyDataPond", "Services", "Views", "Products"]:
    I("group:" + g)
for n in ["buildfile:" + s for s in sources] + ["buildfile:" + r for r in resources]:
    I(n)
for n in ["PBXProject", "PBXNativeTarget", "SourcesPhase", "ResourcesPhase",
          "FrameworksPhase", "TargetConfigList", "ProjectConfigList",
          "TargetDebug", "TargetRelease", "ProjectDebug", "ProjectRelease",
          "SwiftPackageRef", "SwiftPackageDep", "SwiftPackageBuildFile",
          "fileref:app"]:
    I(n)


def fileref(path, ftype, name=None):
    nm = name or os.path.basename(path)
    return (f'\t\t{I("fileref:" + path)} /* {nm} */ = {{isa = PBXFileReference; '
            f'lastKnownFileType = {ftype}; path = "{nm}"; sourceTree = "<group>"; }};')


L = []
A = L.append

A('// !$*UTF8*$!')
A('{')
A('\tarchiveVersion = 1;')
A('\tclasses = {')
A('\t};')
A('\tobjectVersion = 77;')
A('\tobjects = {')

# PBXBuildFile
A('')
A('/* Begin PBXBuildFile section */')
for s in sources:
    A(f'\t\t{I("buildfile:" + s)} /* {os.path.basename(s)} in Sources */ = {{isa = PBXBuildFile; fileRef = {I("fileref:" + s)} /* {os.path.basename(s)} */; }};')
for r in resources:
    A(f'\t\t{I("buildfile:" + r)} /* {os.path.basename(r)} in Resources */ = {{isa = PBXBuildFile; fileRef = {I("fileref:" + r)} /* {os.path.basename(r)} */; }};')
A(f'\t\t{I("SwiftPackageBuildFile")} /* PondCore in Frameworks */ = {{isa = PBXBuildFile; productRef = {I("SwiftPackageDep")} /* PondCore */; }};')
A('/* End PBXBuildFile section */')

# PBXFileReference
A('')
A('/* Begin PBXFileReference section */')
for s in sources:
    A(fileref(s, "sourcecode.swift"))
A(fileref("MyDataPond/Assets.xcassets", "folder.assetcatalog", "Assets.xcassets"))
A(fileref("MyDataPond/Info.plist", "text.plist.xml", "Info.plist"))
A(f'\t\t{I("fileref:app")} /* MyDataPond.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = "MyDataPond.app"; sourceTree = BUILT_PRODUCTS_DIR; }};')
A('/* End PBXFileReference section */')

# PBXFrameworksBuildPhase
A('')
A('/* Begin PBXFrameworksBuildPhase section */')
A(f'\t\t{I("FrameworksPhase")} /* Frameworks */ = {{')
A('\t\t\tisa = PBXFrameworksBuildPhase;')
A('\t\t\tbuildActionMask = 2147483647;')
A('\t\t\tfiles = (')
A(f'\t\t\t\t{I("SwiftPackageBuildFile")} /* PondCore in Frameworks */,')
A('\t\t\t);')
A('\t\t\trunOnlyForDeploymentPostprocessing = 0;')
A('\t\t};')
A('/* End PBXFrameworksBuildPhase section */')

# PBXGroup
A('')
A('/* Begin PBXGroup section */')
A(f'\t\t{I("group:main")} /* main */ = {{')
A('\t\t\tisa = PBXGroup;')
A('\t\t\tchildren = (')
A(f'\t\t\t\t{I("group:MyDataPond")} /* MyDataPond */,')
A(f'\t\t\t\t{I("group:Products")} /* Products */,')
A('\t\t\t);')
A('\t\t\tsourceTree = "<group>";')
A('\t\t};')
A(f'\t\t{I("group:MyDataPond")} /* MyDataPond */ = {{')
A('\t\t\tisa = PBXGroup;')
A('\t\t\tchildren = (')
A(f'\t\t\t\t{I("fileref:MyDataPond/MyDataPondApp.swift")} /* MyDataPondApp.swift */,')
A(f'\t\t\t\t{I("group:Services")} /* Services */,')
A(f'\t\t\t\t{I("group:Views")} /* Views */,')
A(f'\t\t\t\t{I("fileref:MyDataPond/Assets.xcassets")} /* Assets.xcassets */,')
A(f'\t\t\t\t{I("fileref:MyDataPond/Info.plist")} /* Info.plist */,')
A('\t\t\t);')
A('\t\t\tpath = MyDataPond;')
A('\t\t\tsourceTree = "<group>";')
A('\t\t};')
for group, marker in [("Services", "/Services/"), ("Views", "/Views/")]:
    A(f'\t\t{I("group:" + group)} /* {group} */ = {{')
    A('\t\t\tisa = PBXGroup;')
    A('\t\t\tchildren = (')
    for s in sources:
        if marker in s:
            A(f'\t\t\t\t{I("fileref:" + s)} /* {os.path.basename(s)} */,')
    A('\t\t\t);')
    A(f'\t\t\tpath = {group};')
    A('\t\t\tsourceTree = "<group>";')
    A('\t\t};')
A(f'\t\t{I("group:Products")} /* Products */ = {{')
A('\t\t\tisa = PBXGroup;')
A('\t\t\tchildren = (')
A(f'\t\t\t\t{I("fileref:app")} /* MyDataPond.app */,')
A('\t\t\t);')
A('\t\t\tname = Products;')
A('\t\t\tsourceTree = "<group>";')
A('\t\t};')
A('/* End PBXGroup section */')

# PBXNativeTarget
A('')
A('/* Begin PBXNativeTarget section */')
A(f'\t\t{I("PBXNativeTarget")} /* MyDataPond */ = {{')
A('\t\t\tisa = PBXNativeTarget;')
A(f'\t\t\tbuildConfigurationList = {I("TargetConfigList")} /* Build configuration list for PBXNativeTarget "MyDataPond" */;')
A('\t\t\tbuildPhases = (')
A(f'\t\t\t\t{I("SourcesPhase")} /* Sources */,')
A(f'\t\t\t\t{I("FrameworksPhase")} /* Frameworks */,')
A(f'\t\t\t\t{I("ResourcesPhase")} /* Resources */,')
A('\t\t\t);')
A('\t\t\tbuildRules = (')
A('\t\t\t);')
A('\t\t\tdependencies = (')
A('\t\t\t);')
A('\t\t\tname = MyDataPond;')
A('\t\t\tpackageProductDependencies = (')
A(f'\t\t\t\t{I("SwiftPackageDep")} /* PondCore */,')
A('\t\t\t);')
A('\t\t\tproductName = MyDataPond;')
A(f'\t\t\tproductReference = {I("fileref:app")} /* MyDataPond.app */;')
A('\t\t\tproductType = "com.apple.product-type.application";')
A('\t\t};')
A('/* End PBXNativeTarget section */')

# PBXProject
A('')
A('/* Begin PBXProject section */')
A(f'\t\t{I("PBXProject")} /* Project object */ = {{')
A('\t\t\tisa = PBXProject;')
A('\t\t\tattributes = {')
A('\t\t\t\tBuildIndependentTargetsInParallel = 1;')
A('\t\t\t\tLastUpgradeCheck = 1700;')
A('\t\t\t};')
A(f'\t\t\tbuildConfigurationList = {I("ProjectConfigList")} /* Build configuration list for PBXProject "MyDataPond" */;')
A('\t\t\tcompatibilityVersion = "Xcode 16.0";')
A('\t\t\tdevelopmentRegion = en;')
A('\t\t\thasScannedForEncodings = 0;')
A('\t\t\tknownRegions = (')
A('\t\t\t\ten,')
A('\t\t\t);')
A(f'\t\t\tmainGroup = {I("group:main")};')
A('\t\t\tpackageReferences = (')
A(f'\t\t\t\t{I("SwiftPackageRef")} /* PondCore */,')
A('\t\t\t);')
A(f'\t\t\tproductRefGroup = {I("group:Products")} /* Products */;')
A('\t\t\tprojectDirPath = "";')
A('\t\t\tprojectRoot = "";')
A('\t\t\ttargets = (')
A(f'\t\t\t\t{I("PBXNativeTarget")} /* MyDataPond */,')
A('\t\t\t);')
A('\t\t};')
A('/* End PBXProject section */')

# PBXResourcesBuildPhase / PBXSourcesBuildPhase
A('')
A('/* Begin PBXResourcesBuildPhase section */')
A(f'\t\t{I("ResourcesPhase")} /* Resources */ = {{')
A('\t\t\tisa = PBXResourcesBuildPhase;')
A('\t\t\tbuildActionMask = 2147483647;')
A('\t\t\tfiles = (')
for r in resources:
    A(f'\t\t\t\t{I("buildfile:" + r)} /* {os.path.basename(r)} in Resources */,')
A('\t\t\t);')
A('\t\t\trunOnlyForDeploymentPostprocessing = 0;')
A('\t\t};')
A('/* End PBXResourcesBuildPhase section */')
A('')
A('/* Begin PBXSourcesBuildPhase section */')
A(f'\t\t{I("SourcesPhase")} /* Sources */ = {{')
A('\t\t\tisa = PBXSourcesBuildPhase;')
A('\t\t\tbuildActionMask = 2147483647;')
A('\t\t\tfiles = (')
for s in sources:
    A(f'\t\t\t\t{I("buildfile:" + s)} /* {os.path.basename(s)} in Sources */,')
A('\t\t\t);')
A('\t\t\trunOnlyForDeploymentPostprocessing = 0;')
A('\t\t};')
A('/* End PBXSourcesBuildPhase section */')


# XCBuildConfiguration
def config(name, settings):
    A(f'\t\t{I(name)} /* {"Debug" if "Debug" in name else "Release"} */ = {{')
    A('\t\t\tisa = XCBuildConfiguration;')
    A('\t\t\tbuildSettings = {')
    for k, v in settings.items():
        A(f'\t\t\t\t{k} = {v};')
    A('\t\t\t};')
    A(f'\t\t\tname = {"Debug" if "Debug" in name else "Release"};')
    A('\t\t};')


A('')
A('/* Begin XCBuildConfiguration section */')
common_target = {
    "ASSETCATALOG_COMPILER_APPICON_NAME": "AppIcon",
    "CODE_SIGN_STYLE": "Automatic",
    "CURRENT_PROJECT_VERSION": CURRENT_PROJECT_VERSION,
    "DEVELOPMENT_TEAM": '""',
    "GENERATE_INFOPLIST_FILE": "NO",
    "INFOPLIST_FILE": "MyDataPond/Info.plist",
    "IPHONEOS_DEPLOYMENT_TARGET": "17.0",
    "MARKETING_VERSION": MARKETING_VERSION,
    "PRODUCT_BUNDLE_IDENTIFIER": "com.yuericlin.mydatapond",
    "PRODUCT_NAME": '"$(TARGET_NAME)"',
    "SWIFT_EMIT_LOC_STRINGS": "YES",
    "SWIFT_VERSION": "6.0",
    "TARGETED_DEVICE_FAMILY": '"1,2"',
}
config("TargetDebug", dict(common_target))
config("TargetRelease", dict(common_target))
config("ProjectDebug", {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "CLANG_ENABLE_MODULES": "YES",
    "COPY_PHASE_STRIP": "NO",
    "DEBUG_INFORMATION_FORMAT": "dwarf",
    "ENABLE_STRICT_OBJC_MSGSEND": "YES",
    "GCC_C_LANGUAGE_STANDARD": "gnu11",
    "MTL_ENABLE_DEBUG_INFO": "INCLUDE_SOURCE",
    "ONLY_ACTIVE_ARCH": "YES",
    "SDKROOT": "iphoneos",
})
config("ProjectRelease", {
    "ALWAYS_SEARCH_USER_PATHS": "NO",
    "CLANG_ENABLE_MODULES": "YES",
    "COPY_PHASE_STRIP": "NO",
    "DEBUG_INFORMATION_FORMAT": '"dwarf-with-dsym"',
    "ENABLE_NS_ASSERTIONS": "NO",
    "GCC_C_LANGUAGE_STANDARD": "gnu11",
    "MTL_ENABLE_DEBUG_INFO": "NO",
    "SDKROOT": "iphoneos",
    "VALIDATE_PRODUCT": "YES",
})
A('/* End XCBuildConfiguration section */')

# XCConfigurationList
A('')
A('/* Begin XCConfigurationList section */')
for listname, cfgs in [("TargetConfigList", ["TargetDebug", "TargetRelease"]),
                       ("ProjectConfigList", ["ProjectDebug", "ProjectRelease"])]:
    kind = "NativeTarget" if "Target" in listname else "Project"
    A(f'\t\t{I(listname)} /* Build configuration list for PBX{kind} "MyDataPond" */ = {{')
    A('\t\t\tisa = XCConfigurationList;')
    A('\t\t\tbuildConfigurations = (')
    for c in cfgs:
        A(f'\t\t\t\t{I(c)} /* {"Debug" if "Debug" in c else "Release"} */,')
    A('\t\t\t);')
    A('\t\t\tdefaultConfigurationIsVisible = 0;')
    A('\t\t\tdefaultConfigurationName = Release;')
    A('\t\t};')
A('/* End XCConfigurationList section */')

# Local Swift package
A('')
A('/* Begin XCLocalSwiftPackageReference section */')
A(f'\t\t{I("SwiftPackageRef")} /* PondCore */ = {{')
A('\t\t\tisa = XCLocalSwiftPackageReference;')
# relativePath is relative to the project directory (the folder containing
# .xcodeproj), so the package at the repo root is "PondCore".
A('\t\t\trelativePath = PondCore;')
A('\t\t};')
A('/* End XCLocalSwiftPackageReference section */')
A('')
A('/* Begin XCSwiftPackageProductDependency section */')
A(f'\t\t{I("SwiftPackageDep")} /* PondCore */ = {{')
A('\t\t\tisa = XCSwiftPackageProductDependency;')
A(f'\t\t\tpackage = {I("SwiftPackageRef")} /* PondCore */;')
A('\t\t\tproductName = PondCore;')
A('\t\t};')
A('/* End XCSwiftPackageProductDependency section */')

A('\t};')
A(f'\trootObject = {I("PBXProject")} /* Project object */;')
A('}')

os.makedirs(os.path.dirname(OUT), exist_ok=True)
with open(OUT, "w") as f:
    f.write("\n".join(L) + "\n")
print("wrote", OUT)

# sanity: every referenced id is defined, every listed file exists
text = open(OUT).read()
defined = set(re.findall(r"^\t\t([0-9A-F]{24}) /\*", text, re.M))
used = set(re.findall(r"= ([0-9A-F]{24})(?: /\*|;)", text))
used |= set(re.findall(r"\t\t\t\t([0-9A-F]{24}) /\*", text))
missing = used - defined
print("defined:", len(defined), "missing refs:", len(missing), missing if missing else "")
for f in sources + resources + other_files:
    if not os.path.exists(os.path.join(ROOT, f)):
        print("MISSING FILE:", f)

# keep the shared scheme pointing at the (deterministic) target id
scheme_path = os.path.join(
    ROOT, "MyDataPond.xcodeproj", "xcshareddata", "xcschemes", "MyDataPond.xcscheme"
)
if os.path.exists(scheme_path):
    scheme = open(scheme_path).read()
    new_target = I("PBXNativeTarget")
    scheme2 = re.sub(
        r'BlueprintIdentifier\s*=\s*"[0-9A-F]{24}"',
        f'BlueprintIdentifier = "{new_target}"',
        scheme,
    )
    open(scheme_path, "w").write(scheme2)
    print("scheme BlueprintIdentifier ->", new_target)
