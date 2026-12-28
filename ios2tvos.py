#!/usr/bin/env python3
"""Convert decrypted iOS arm64 IPAs to tvOS with compatibility shims."""

import argparse
import os
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = os.path.dirname(os.path.abspath(__file__))
SHIMS = os.path.join(ROOT, "shims")


def run(cmd, check=True):
    return subprocess.run(cmd, check=check, text=True, errors="replace", capture_output=True)


def is_macho(path):
    if not os.path.isfile(path) or os.path.islink(path):
        return False
    r = run(["file", "-b", path], check=False)
    return "Mach-O" in r.stdout


def check_decrypted(path):
    r = run(["otool", "-l", path], check=False)
    if "cryptid 1" in r.stdout:
        raise RuntimeError(f"Encrypted FairPlay binary (cryptid 1): {path}")


def patch_macho_tvos(path, min_tvos="13.0", sdk="16.4"):
    tmp = path + ".tvos_tmp"
    r = run(["xcrun", "vtool", "-set-build-version", "tvos", min_tvos, sdk, "-replace", "-output", tmp, path], check=False)
    if r.returncode == 0 and os.path.isfile(tmp):
        os.replace(tmp, path)
    elif os.path.exists(tmp):
        os.remove(tmp)


def needs_legacy_metal_compat(machos):
    for p in machos:
        r = run(["nm", "-u", p], check=False)
        if "MTLBlitPassDescriptor" in r.stdout or "MTLComputePassDescriptor" in r.stdout:
            return True
    return False


def needs_corehaptics_stub(machos):
    for p in machos:
        r = run(["otool", "-L", p], check=False)
        if "CoreHaptics.framework/CoreHaptics" in r.stdout:
            return True
    return False


def needs_uikit_compat(machos):
    for p in machos:
        r = run(["nm", "-u", p], check=False)
        if "UIPointer" in r.stdout:
            return True
    return False


def needs_iad_stub(machos):
    for p in machos:
        r = run(["otool", "-L", p], check=False)
        if "iAd.framework/iAd" in r.stdout:
            return True
    return False


def needs_steam_compat(machos):
    """Detect Steamworks imports without relying on one Steamworks.NET version."""
    steam_symbols = re.compile(
        r"SteamAPI_(?:RestartAppIfNecessary|Init|SteamRemoteStorage(?:_v[0-9]+)?|"
        r"ISteamRemoteStorage_[A-Za-z0-9_]+)"
    )
    for p in machos:
        r_nm = run(["nm", "-u", p], check=False)
        if steam_symbols.search(r_nm.stdout):
            return True
        r_ot = run(["otool", "-L", p], check=False)
        if re.search(r"(?:lib)?steam_api(?:\.dylib)?", r_ot.stdout, re.IGNORECASE):
            return True
    return False


def ensure_frameworks_rpath(bin_path):
    r = run(["otool", "-l", bin_path], check=False)
    if "@executable_path/Frameworks" not in r.stdout:
        run(["install_name_tool", "-add_rpath", "@executable_path/Frameworks", bin_path], check=False)


def compile_empty_stub(frameworks_dir, name, min_tvos):
    fw_dir = os.path.join(frameworks_dir, f"{name}.framework")
    os.makedirs(fw_dir, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".m", mode="w", delete=False) as tf:
        tf.write("#import <Foundation/Foundation.h>\n__attribute__((constructor)) static void _stub(void) {}\n")
        src = tf.name
    try:
        run(_tvos_clang_prefix(min_tvos) + [
            "-dynamiclib", "-fobjc-arc", "-install_name", f"@rpath/{name}.framework/{name}",
            "-framework", "Foundation", src, "-o", os.path.join(fw_dir, name),
        ])
    finally:
        if os.path.exists(src):
            os.remove(src)


def needs_auth_compat(machos):
    auth_markers = ("ASWebAuthenticationSession", "SFAuthenticationSession", "WKWebView")
    fw_markers = ("AuthenticationServices.framework", "SafariServices.framework", "WebKit.framework")
    for p in machos:
        r_nm = run(["nm", "-u", p], check=False)
        if any(m in r_nm.stdout for m in auth_markers):
            return True
        r_ot = run(["otool", "-L", p], check=False)
        if any(m in r_ot.stdout for m in fw_markers):
            return True
    return False


def _tvos_clang_prefix(min_tvos):
    r = run(["xcrun", "--sdk", "appletvos", "--show-sdk-path"], check=False)
    if r.returncode == 0 and r.stdout.strip():
        return ["xcrun", "--sdk", "appletvos", "clang", "-arch", "arm64", f"-mtvos-version-min={min_tvos}"]
    fallback_sdk = os.environ.get("TVOS_SDK", "/Users/daniel/Documents/jsab-port/tvos-sdk/AppleTVOS12.4.sdk")
    return ["/usr/bin/clang", "-target", "arm64-apple-tvos12.0", "-isysroot", fallback_sdk]

def compile_shim(frameworks_dir, name, src_files, min_tvos, reexport_fw=None, extra_frameworks=()):
    if isinstance(src_files, str):
        src_files = [src_files]
    fw_dir = os.path.join(frameworks_dir, f"{name}.framework")
    os.makedirs(fw_dir, exist_ok=True)
    cmd = _tvos_clang_prefix(min_tvos) + [
        "-dynamiclib", "-fobjc-arc", "-Wno-deprecated-declarations",
        "-install_name", f"@rpath/{name}.framework/{name}",
    ]
    if reexport_fw:
        cmd.append(f"-Wl,-reexport_framework,{reexport_fw}")
    for fw in extra_frameworks:
        cmd.extend(["-framework", fw])
    for sf in src_files:
        cmd.append(os.path.join(SHIMS, sf))
    cmd.extend(["-o", os.path.join(fw_dir, name)])
    run(cmd)


def build_shims(frameworks_dir, min_tvos="13.0", use_uikit=True, use_corehaptics=False, use_metal=False, use_auth=False, use_iad=False, use_steam=False, extra_stubs=()):
    cf_sources = ["cf_compat.m", "keyboard_compat.m", "haptics_bridge.m"]
    if use_auth:
        cf_sources.append("auth_compat.m")
    if use_steam:
        cf_sources.append("steam_compat.m")
    compile_shim(
        frameworks_dir, "CoreFoundationCompat", cf_sources, min_tvos,
        reexport_fw="CoreFoundation",
        extra_frameworks=("Foundation", "UIKit", "Security", "QuartzCore", "CoreGraphics", "AudioToolbox"),
    )
    compile_shim(
        frameworks_dir, "GameControllerCompat", "gc_compat.m", min_tvos,
        reexport_fw="GameController",
        extra_frameworks=("Foundation", "GameController"),
    )
    if use_uikit:
        compile_shim(
            frameworks_dir, "UIKitCompat", "uikit_compat.m", min_tvos,
            reexport_fw="UIKit",
            extra_frameworks=("Foundation",),
        )
    if use_corehaptics:
        compile_shim(
            frameworks_dir, "CoreHaptics", "corehaptics_stub.m", min_tvos,
            extra_frameworks=("Foundation",),
        )
    if use_metal:
        compile_shim(
            frameworks_dir, "MetalCompat", "metal_compat.m", min_tvos,
            reexport_fw="Metal",
            extra_frameworks=("Foundation",),
        )
    if use_iad:
        compile_empty_stub(frameworks_dir, "iAd", min_tvos)
    for fw in extra_stubs:
        if fw.endswith(".dylib"):
            compile_empty_dylib_stub(frameworks_dir, fw, min_tvos)
        elif fw == "CallKit":
            compile_shim(frameworks_dir, "CallKit", "callkit_stub.m", min_tvos, extra_frameworks=("Foundation",))
        else:
            compile_empty_stub(frameworks_dir, fw, min_tvos)


IOS_ONLY_FRAMEWORKS = (
    "QuickLook", "SafariServices", "EventKitUI", "PDFKit", "PassKit",
    "Social", "CallKit", "MetricKit", "ActivityKit", "MarketplaceKit",
    "VisionKit", "WidgetKit", "DeclaredAgeRange",
)

IOS_ONLY_SWIFT_DYLIBS = (
    "libswiftCallKit.dylib",
    "libswiftPhotosUI.dylib",
)


def compile_empty_dylib_stub(frameworks_dir, dylib_name, min_tvos):
    os.makedirs(frameworks_dir, exist_ok=True)
    with tempfile.NamedTemporaryFile(suffix=".m", mode="w", delete=False) as tf:
        tf.write("#import <Foundation/Foundation.h>\n__attribute__((constructor)) static void _stub(void) {}\n")
        src = tf.name
    try:
        run(_tvos_clang_prefix(min_tvos) + [
            "-dynamiclib", "-fobjc-arc", "-install_name", f"@rpath/{dylib_name}",
            "-framework", "Foundation", src, "-o", os.path.join(frameworks_dir, dylib_name),
        ])
    finally:
        if os.path.exists(src):
            os.remove(src)


def detect_ios_only_swift_dylibs(machos):
    found = []
    for dylib in IOS_ONLY_SWIFT_DYLIBS:
        if any(dylib in run(["otool", "-L", m], check=False).stdout for m in machos):
            found.append(dylib)
    return found


def detect_ios_only_frameworks(machos):
    found = []
    for fw in IOS_ONLY_FRAMEWORKS:
        marker = f"{fw}.framework/{fw}"
        if any(marker in run(["otool", "-L", m], check=False).stdout for m in machos):
            found.append(fw)
    return found


def rewrite_deps(bin_path, use_uikit=True, use_corehaptics=False, use_metal=False, use_iad=False, extra_stubs=()):
    changes = [
        ("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation",
         "@rpath/CoreFoundationCompat.framework/CoreFoundationCompat"),
        ("/System/Library/Frameworks/GameController.framework/GameController",
         "@rpath/GameControllerCompat.framework/GameControllerCompat"),
    ]
    if use_uikit:
        changes.append((
            "/System/Library/Frameworks/UIKit.framework/UIKit",
            "@rpath/UIKitCompat.framework/UIKitCompat",
        ))
    if use_corehaptics:
        changes.append((
            "/System/Library/Frameworks/CoreHaptics.framework/CoreHaptics",
            "@rpath/CoreHaptics.framework/CoreHaptics",
        ))
    if use_metal:
        changes.append((
            "/System/Library/Frameworks/Metal.framework/Metal",
            "@rpath/MetalCompat.framework/MetalCompat",
        ))
    if use_iad:
        changes.append((
            "/System/Library/Frameworks/iAd.framework/iAd",
            "@rpath/iAd.framework/iAd",
        ))
    for fw in extra_stubs:
        if fw.endswith(".dylib"):
            changes.append((
                f"/usr/lib/swift/{fw}",
                f"@rpath/{fw}",
            ))
        else:
            changes.append((
                f"/System/Library/Frameworks/{fw}.framework/{fw}",
                f"@rpath/{fw}.framework/{fw}",
            ))
    for old, new in changes:
        run(["install_name_tool", "-change", old, new, bin_path], check=False)
    ensure_frameworks_rpath(bin_path)


def patch_info_plist(plist_path, min_tvos="13.0", steam_save_dir=None):
    with open(plist_path, "rb") as f:
        d = plistlib.load(f)
    d["UIDeviceFamily"] = [3]
    d["CFBundleSupportedPlatforms"] = ["AppleTVOS"]
    d["MinimumOSVersion"] = min_tvos
    d["UIRequiresFullScreen"] = True
    d.pop("UIRequiredDeviceCapabilities", None)
    if steam_save_dir:
        if not os.path.isabs(steam_save_dir):
            raise ValueError("--steam-save-dir must be an absolute path on the Apple TV")
        d["SHIMSteamSaveDirectory"] = steam_save_dir
    else:
        d.pop("SHIMSteamSaveDirectory", None)
    with open(plist_path, "wb") as f:
        plistlib.dump(d, f)
    return d.get("CFBundleIdentifier", "")


def main():
    ap = argparse.ArgumentParser(description="Convert decrypted iOS IPA to tvOS .app with compatibility shims")
    ap.add_argument("ipa", help="Path to decrypted .ipa")
    ap.add_argument("-o", "--output", help="Output .app directory or .ipa file (default: ./out/<AppName>.app)")
    ap.add_argument("--min-tvos", default="13.0", help="Minimum tvOS version (default: 13.0)")
    ap.add_argument("--steam-compat", action="store_true", help="Enable Steamworks compatibility even when imports are not detected")
    ap.add_argument("--no-steam-compat", action="store_true", help="Leave Steamworks behavior unchanged")
    ap.add_argument("--steam-save-dir", help="Absolute save directory on the Apple TV (default: app Application Support)")
    args = ap.parse_args()

    if args.steam_compat and args.no_steam_compat:
        ap.error("--steam-compat and --no-steam-compat cannot be used together")
    if args.no_steam_compat and args.steam_save_dir:
        ap.error("--steam-save-dir requires Steam compatibility")

    work = tempfile.mkdtemp(prefix="ios2tvos_")
    try:
        run(["unzip", "-q", "-o", args.ipa, "-d", work])
        payload = os.path.join(work, "Payload")
        apps = [f for f in os.listdir(payload) if f.endswith(".app")]
        if not apps:
            raise RuntimeError("No .app found inside Payload/")
        src_app = os.path.join(payload, apps[0])

        wants_ipa = bool(args.output and args.output.endswith(".ipa"))
        out_app = os.path.join(work, "out_payload", "Payload", apps[0]) if wants_ipa else (args.output or os.path.join(ROOT, "out", apps[0]))
        if os.path.exists(out_app):
            shutil.rmtree(out_app)
        os.makedirs(os.path.dirname(os.path.abspath(out_app)), exist_ok=True)
        shutil.copytree(src_app, out_app, symlinks=True)

        for junk in ("_CodeSignature", "embedded.mobileprovision", "SC_Info"):
            p = os.path.join(out_app, junk)
            if os.path.isdir(p):
                shutil.rmtree(p)
            elif os.path.exists(p):
                os.remove(p)

        fw_dir = os.path.join(out_app, "Frameworks")
        os.makedirs(fw_dir, exist_ok=True)

        machos = []
        for root_dir, _, files in os.walk(out_app):
            for fn in files:
                p = os.path.join(root_dir, fn)
                if is_macho(p):
                    check_decrypted(p)
                    machos.append(p)

        is_legacy_tvos = tuple(int(x) for x in args.min_tvos.split(".")[:2]) < (14, 0)
        extra_stubs = detect_ios_only_frameworks(machos) + detect_ios_only_swift_dylibs(machos)
        use_uikit = needs_uikit_compat(machos)
        use_corehaptics = is_legacy_tvos and needs_corehaptics_stub(machos)
        use_metal = is_legacy_tvos and needs_legacy_metal_compat(machos)
        use_auth = needs_auth_compat(machos)
        use_iad = needs_iad_stub(machos)
        steam_detected = needs_steam_compat(machos)
        use_steam = not args.no_steam_compat and (steam_detected or args.steam_compat or bool(args.steam_save_dir))
        bundle_id = patch_info_plist(
            os.path.join(out_app, "Info.plist"), args.min_tvos,
            steam_save_dir=args.steam_save_dir if use_steam else None,
        )

        for p in machos:
            patch_macho_tvos(p, args.min_tvos)
            rewrite_deps(
                p,
                use_uikit=use_uikit,
                use_corehaptics=use_corehaptics,
                use_metal=use_metal,
                use_iad=use_iad,
                extra_stubs=extra_stubs,
            )

        build_shims(
            fw_dir,
            args.min_tvos,
            use_uikit=use_uikit,
            use_corehaptics=use_corehaptics,
            use_metal=use_metal,
            use_auth=use_auth,
            use_iad=use_iad,
            use_steam=use_steam,
            extra_stubs=extra_stubs,
        )

        if wants_ipa:
            out_ipa = os.path.abspath(args.output)
            os.makedirs(os.path.dirname(out_ipa), exist_ok=True)
            if os.path.exists(out_ipa):
                os.remove(out_ipa)
            subprocess.run(["zip", "-r", "-y", "-1", "-q", out_ipa, "Payload"], cwd=os.path.join(work, "out_payload"), check=True)
            final_out = out_ipa
        else:
            final_out = out_app

        shims_enabled = ["CoreFoundationCompat(+Keyboard+Haptics+WebAuth)" if use_auth else "CoreFoundationCompat(+Keyboard+Haptics)", "GameControllerCompat"]
        if use_uikit:
            shims_enabled.append("UIKitCompat")
        if use_corehaptics:
            shims_enabled.append("CoreHaptics")
        if use_metal:
            shims_enabled.append("MetalCompat")
        if use_iad:
            shims_enabled.append("iAd")
        if use_steam:
            shims_enabled.append("SteamCompat(local saves)")
        print(f"Converted {apps[0]} ({bundle_id}) -> {final_out} ({len(machos)} Mach-O binaries patched, shims={','.join(shims_enabled)})")
    finally:
        shutil.rmtree(work, ignore_errors=True)


if __name__ == "__main__":
    main()
