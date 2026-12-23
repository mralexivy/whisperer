#!/usr/bin/env python3
"""Idempotently configures the WhispererIOS target in Whisperer.xcodeproj.

1. Shared engine files: WhispererIOSSupport/shared-engine.txt lists paths
   relative to Whisperer/. They become members of the WhispererIOS target via
   a PBXFileSystemSynchronizedBuildFileExceptionSet on the Whisperer root group
   whose target is WhispererIOS. For a target that does not own the group, an
   exception set is an INCLUSION list, so nothing else in Whisperer/ (and no
   file added there later) can leak into the iOS build. The macOS target is
   untouched.
2. iOS-only build settings on every WhispererIOS build configuration.

Run after editing shared-engine.txt:  python3 scripts/ios/configure-ios-target.py
"""
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
PBX = ROOT / "Whisperer.xcodeproj" / "project.pbxproj"
ALLOW = ROOT / "WhispererIOSSupport" / "shared-engine.txt"

IOS_TARGET_ID = "56B0747A30B5ED0E00951207"
EXC_ID = "AABB00112F00000000000002"
WHISPERER_GROUP_ID = "1038D4812F26382700490030"
IOS_CONFIGS = ["56B0749730B5ED1000951207", "56B0749830B5ED1000951207",
               "56B0749930B5ED1000951207", "56B0749A30B5ED1000951207"]

SETTINGS = {
    "SDKROOT": "iphoneos",
    "SUPPORTED_PLATFORMS": '"iphoneos iphonesimulator"',
    "SUPPORTS_MACCATALYST": "NO",
    "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD": "NO",
    "SUPPORTS_XR_DESIGNED_FOR_IPHONE_IPAD": "NO",
    "TARGETED_DEVICE_FAMILY": '"1,2"',
    "IPHONEOS_DEPLOYMENT_TARGET": "26.0",
    "PRODUCT_BUNDLE_IDENTIFIER": "com.ivy.whisperer",
    "MARKETING_VERSION": "1.0",
    "ENABLE_APP_SANDBOX": "NO",
    "INFOPLIST_FILE": "WhispererIOSSupport/Info.plist",
    "CODE_SIGN_ENTITLEMENTS": "WhispererIOSSupport/WhispererIOS.entitlements",
    "SWIFT_OBJC_BRIDGING_HEADER": "WhispererIOSSupport/WhispererIOS-Bridging-Header.h",
    "HEADER_SEARCH_PATHS": '"$(SRCROOT)/whisper.cpp/include $(SRCROOT)/whisper.cpp/ggml/include $(SRCROOT)/Whisperer/Core"',
    '"LIBRARY_SEARCH_PATHS[sdk=iphoneos*]"': '"$(SRCROOT)/whisper.cpp/build-ios/device"',
    '"LIBRARY_SEARCH_PATHS[sdk=iphonesimulator*]"': '"$(SRCROOT)/whisper.cpp/build-ios/simulator"',
    '"EXCLUDED_ARCHS[sdk=iphonesimulator*]"': "x86_64",
    "OTHER_LDFLAGS": '"-lwhispercpp -lc++ -framework Metal -framework MetalKit -framework Accelerate"',
    "INFOPLIST_KEY_CFBundleDisplayName": "Whisperer",
    "INFOPLIST_KEY_LSApplicationCategoryType": '"public.app-category.productivity"',
}
SHARE_CONFIGS = ["56B0CAD430B5EEFC00951207", "56B0CAD530B5EEFC00951207",
                 "56B0CAD630B5EEFC00951207", "56B0CAD730B5EEFC00951207"]
SHARE_SETTINGS = {
    "IPHONEOS_DEPLOYMENT_TARGET": "26.0",
    "PRODUCT_BUNDLE_IDENTIFIER": "com.ivy.whisperer.share",
    "MARKETING_VERSION": "1.0",
    "CODE_SIGN_ENTITLEMENTS": "WhispererIOSSupport/WhispererShare.entitlements",
    "TARGETED_DEVICE_FAMILY": '"1,2"',
    "INFOPLIST_KEY_CFBundleDisplayName": "Whisperer",
}

TEST_CONFIGS = ["56B0749B30B5ED1000951207", "56B0749C30B5ED1000951207",
                "56B0749D30B5ED1000951207", "56B0749E30B5ED1000951207"]
UITEST_CONFIGS = ["56B0749F30B5ED1000951207", "56B074A030B5ED1000951207",
                  "56B074A130B5ED1000951207", "56B074A230B5ED1000951207"]
_PLATFORM = {
    "SDKROOT": "iphoneos",
    "SUPPORTED_PLATFORMS": '"iphoneos iphonesimulator"',
    "IPHONEOS_DEPLOYMENT_TARGET": "26.0",
    "TARGETED_DEVICE_FAMILY": '"1,2"',
    '"EXCLUDED_ARCHS[sdk=iphonesimulator*]"': "x86_64",
}
# @testable import of the app module re-imports its bridging header, so the test
# bundle needs the same C header search paths as the app.
TEST_SETTINGS = dict(_PLATFORM, HEADER_SEARCH_PATHS=SETTINGS["HEADER_SEARCH_PATHS"])
UITEST_SETTINGS = dict(_PLATFORM)
REMOVE_TEST = ["MACOSX_DEPLOYMENT_TARGET", "XROS_DEPLOYMENT_TARGET"]

# Keys the template set that do not apply to an iOS-only target.
REMOVE = ["MACOSX_DEPLOYMENT_TARGET", "XROS_DEPLOYMENT_TARGET",
          '"LD_RUNPATH_SEARCH_PATHS[sdk=macosx*]"', "ENABLE_USER_SELECTED_FILES",
          "REGISTER_APP_GROUPS"]


def main() -> int:
    text = PBX.read_text()
    files = [l.strip() for l in ALLOW.read_text().splitlines()
             if l.strip() and not l.strip().startswith("#")]
    missing = [f for f in files if not (ROOT / "Whisperer" / f).exists()]
    if missing:
        print("error: allowlisted files missing:\n  " + "\n  ".join(missing), file=sys.stderr)
        return 1

    def q(p: str) -> str:
        return p if re.fullmatch(r"[A-Za-z0-9_./]+", p) else f'"{p}"'

    body = "".join(f"\t\t\t\t{q(f)},\n" for f in sorted(files))
    block = (f'\t\t{EXC_ID} /* Exceptions for "Whisperer" folder in "WhispererIOS" target */ = {{\n'
             f"\t\t\tisa = PBXFileSystemSynchronizedBuildFileExceptionSet;\n"
             f"\t\t\tmembershipExceptions = (\n{body}\t\t\t);\n"
             f"\t\t\ttarget = {IOS_TARGET_ID} /* WhispererIOS */;\n\t\t}};\n")
    existing = re.compile(rf"\t\t{EXC_ID} /\*.*?\n\t\t}};\n", re.S)
    if existing.search(text):
        text = existing.sub(lambda _: block, text, count=1)
    else:
        marker = "/* End PBXFileSystemSynchronizedBuildFileExceptionSet section */"
        text = text.replace(marker, block + marker, 1)
        grp = re.compile(rf"(\t\t{WHISPERER_GROUP_ID} /\* Whisperer \*/ = \{{\n.*?exceptions = \(\n)", re.S)
        text, n = grp.subn(lambda m: m.group(1) + f'\t\t\t\t{EXC_ID} /* Exceptions for "Whisperer" folder in "WhispererIOS" target */,\n', text, count=1)
        assert n == 1, "Whisperer root group not found"

    for cid, settings in [(c, SETTINGS) for c in IOS_CONFIGS] + [(c, SHARE_SETTINGS) for c in SHARE_CONFIGS] \
            + [(c, TEST_SETTINGS) for c in TEST_CONFIGS] + [(c, UITEST_SETTINGS) for c in UITEST_CONFIGS]:
        pat = re.compile(rf"(\t\t{cid} /\* \w+ \*/ = \{{\n\t\t\tisa = XCBuildConfiguration;\n\t\t\tbuildSettings = \{{\n)(.*?)(\t\t\t\}};)", re.S)
        m = pat.search(text)
        assert m, f"config {cid} not found"
        # Group into whole entries: a multi-line value ("KEY = (" … ");") stays together.
        lines = []
        for l in m.group(2).splitlines(keepends=True):
            if lines and not lines[-1].rstrip().endswith(";"):
                lines[-1] += l
            else:
                lines.append(l)
        keys = set(settings) | (set(REMOVE) if settings is SETTINGS else set(REMOVE_TEST) if settings in (TEST_SETTINGS, UITEST_SETTINGS) else set())
        kept = [l for l in lines if l.strip().split(" = ")[0] not in keys]
        kept += [f"\t\t\t\t{k} = {v};\n" for k, v in settings.items()]
        kept.sort(key=lambda l: l.strip().strip('"').lower())
        text = text[:m.start(2)] + "".join(kept) + text[m.end(2):]

    # Hebrew and Russian string catalogs for the iOS app (the Mac app has no catalogs; the
    # extra regions are inert there).
    m = re.search(r"knownRegions = \(\n(.*?)\t\t\t\);", text, re.S)
    if m:
        have = set(re.findall(r"\w+", m.group(1)))
        add = "".join(f"\t\t\t\t{r},\n" for r in ("he", "ru") if r not in have)
        text = text[:m.end(1)] + add + text[m.end(1):]

    PBX.write_text(text)
    print(f"OK: {len(files)} shared files, {len(IOS_CONFIGS)} configs updated")
    return 0


if __name__ == "__main__":
    sys.exit(main())
