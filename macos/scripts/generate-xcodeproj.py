#!/usr/bin/env python3
"""Deterministically generate macos/Steer.xcodeproj and AppIcon asset catalog for Steer NE."""

from __future__ import annotations

import hashlib
import json
from pathlib import Path
import shutil
import subprocess

MACOS_DIR = Path(__file__).resolve().parents[1]
PROJECT_DIR = MACOS_DIR / "Steer.xcodeproj"
SCHEMES_DIR = PROJECT_DIR / "xcshareddata" / "xcschemes"
ASSETS_DIR = MACOS_DIR / "SteerApp" / "Assets.xcassets"
APPICON_DIR = ASSETS_DIR / "AppIcon.appiconset"

DEFAULT_VERSION = "0.16.0"
APP_BUNDLE_ID = "$(STEER_APP_ID)"
TUNNEL_BUNDLE_ID = "$(STEER_TUNNEL_ID)"
SOURCE_DEFAULTS = json.loads((MACOS_DIR.parent / "go/internal/sources/defaults.json").read_text())


def pbx_id(key: str) -> str:
    return hashlib.sha1(f"steer.pbx:{key}".encode("utf-8")).hexdigest()[:24].upper()


def generate_appicon() -> None:
    source_icon = MACOS_DIR / "SteerAppIcon.png"
    if not source_icon.is_file():
        raise FileNotFoundError(f"Missing required icon source: {source_icon}")

    APPICON_DIR.mkdir(parents=True, exist_ok=True)
    (ASSETS_DIR / "Contents.json").write_text(
        json.dumps({"info": {"author": "xcode", "version": 1}}, indent=2) + "\n",
        encoding="utf-8",
    )
    specs = [
        (16, "16x16", "1x", "icon_16x16.png"),
        (32, "16x16", "2x", "icon_16x16@2x.png"),
        (32, "32x32", "1x", "icon_32x32.png"),
        (64, "32x32", "2x", "icon_32x32@2x.png"),
        (128, "128x128", "1x", "icon_128x128.png"),
        (256, "128x128", "2x", "icon_128x128@2x.png"),
        (256, "256x256", "1x", "icon_256x256.png"),
        (512, "256x256", "2x", "icon_256x256@2x.png"),
        (512, "512x512", "1x", "icon_512x512.png"),
        (1024, "512x512", "2x", "icon_512x512@2x.png"),
    ]
    src_mtime = source_icon.stat().st_mtime
    sips = shutil.which("sips")
    images = []
    for px, size_str, scale, filename in specs:
        out_file = APPICON_DIR / filename
        if not out_file.exists() or (sips is not None and src_mtime > out_file.stat().st_mtime):
            if sips is None:
                raise RuntimeError("sips is required on macOS to regenerate missing or outdated AppIcon PNGs")
            subprocess.run(
                [sips, "--resampleHeightWidth", str(px), str(px), str(source_icon), "--out", str(out_file)],
                check=True,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
            )
        images.append({"filename": filename, "idiom": "mac", "scale": scale, "size": size_str})
    (APPICON_DIR / "Contents.json").write_text(
        json.dumps({"images": images, "info": {"author": "xcode", "version": 1}}, indent=2) + "\n",
        encoding="utf-8",
    )


def generate_pbxproj() -> None:
    app_sources = sorted(p.name for p in (MACOS_DIR / "SteerApp").glob("*.swift"))
    shared_sources = sorted(p.name for p in (MACOS_DIR / "SteerShared").glob("*.swift"))
    tunnel_sources = sorted(p.name for p in (MACOS_DIR / "SteerTunnel").glob("*.swift"))

    file_refs: list[str] = []
    build_files: list[str] = []
    app_source_build_ids: list[str] = []
    tunnel_source_build_ids: list[str] = []

    # Shared Swift sources compiled into both App and Tunnel targets (zero dylib needed)
    shared_ref_ids: list[str] = []
    for name in shared_sources:
        ref_id = pbx_id(f"fileref:SteerShared/{name}")
        shared_ref_ids.append(ref_id)
        file_refs.append(f'\t\t{ref_id} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = "<group>"; }};')

        bf_app = pbx_id(f"buildfile:app:SteerShared/{name}")
        app_source_build_ids.append(bf_app)
        build_files.append(f"\t\t{bf_app} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref_id} /* {name} */; }};")

        bf_tun = pbx_id(f"buildfile:tunnel:SteerShared/{name}")
        tunnel_source_build_ids.append(bf_tun)
        build_files.append(f"\t\t{bf_tun} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref_id} /* {name} */; }};")

    app_ref_ids: list[str] = []
    for name in app_sources:
        ref_id = pbx_id(f"fileref:SteerApp/{name}")
        app_ref_ids.append(ref_id)
        file_refs.append(f'\t\t{ref_id} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = "<group>"; }};')
        bf_app = pbx_id(f"buildfile:app:SteerApp/{name}")
        app_source_build_ids.append(bf_app)
        build_files.append(f"\t\t{bf_app} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref_id} /* {name} */; }};")

    tunnel_ref_ids: list[str] = []
    for name in tunnel_sources:
        ref_id = pbx_id(f"fileref:SteerTunnel/{name}")
        tunnel_ref_ids.append(ref_id)
        file_refs.append(f'\t\t{ref_id} /* {name} */ = {{isa = PBXFileReference; lastKnownFileType = sourcecode.swift; path = {name}; sourceTree = "<group>"; }};')
        bf_tun = pbx_id(f"buildfile:tunnel:SteerTunnel/{name}")
        tunnel_source_build_ids.append(bf_tun)
        build_files.append(f"\t\t{bf_tun} /* {name} in Sources */ = {{isa = PBXBuildFile; fileRef = {ref_id} /* {name} */; }};")

    app_info_ref = pbx_id("fileref:SteerApp/Info.plist")
    app_ent_ref = pbx_id("fileref:SteerApp/SteerApp.entitlements")
    assets_ref = pbx_id("fileref:SteerApp/Assets.xcassets")
    update_ref = pbx_id("fileref:scripts/update-steer.command")
    update_bf = pbx_id("buildfile:app:update-steer.command")
    uninstaller_ref = pbx_id("fileref:scripts/uninstall-embedded-payload.sh")
    tun_info_ref = pbx_id("fileref:SteerTunnel/Info.plist")
    tun_ent_ref = pbx_id("fileref:SteerTunnel/SteerTunnel.entitlements")
    libsteerne_ref = pbx_id("fileref:Build/SteerNECore/libsteerne.a")
    app_product_ref = pbx_id("product:Steer.app")
    tun_product_ref = pbx_id(f"product:{TUNNEL_BUNDLE_ID}.systemextension")

    file_refs.extend([
        f'\t\t{app_info_ref} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; }};',
        f'\t\t{app_ent_ref} /* SteerApp.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = SteerApp.entitlements; sourceTree = "<group>"; }};',
        f'\t\t{assets_ref} /* Assets.xcassets */ = {{isa = PBXFileReference; lastKnownFileType = folder.assetcatalog; path = Assets.xcassets; sourceTree = "<group>"; }};',
        f'\t\t{uninstaller_ref} /* uninstall-embedded-payload.sh */ = {{isa = PBXFileReference; lastKnownFileType = text.script.sh; name = "uninstall-embedded-payload.sh"; path = "scripts/uninstall-embedded-payload.sh"; sourceTree = "<group>"; }};',
        f'\t\t{update_ref} /* update-steer.command */ = {{isa = PBXFileReference; lastKnownFileType = text.script.sh; name = "update-steer.command"; path = "scripts/update-steer.command"; sourceTree = "<group>"; }};',
        f'\t\t{tun_info_ref} /* Info.plist */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.xml; path = Info.plist; sourceTree = "<group>"; }};',
        f'\t\t{tun_ent_ref} /* SteerTunnel.entitlements */ = {{isa = PBXFileReference; lastKnownFileType = text.plist.entitlements; path = SteerTunnel.entitlements; sourceTree = "<group>"; }};',
        f'\t\t{libsteerne_ref} /* libsteerne.a */ = {{isa = PBXFileReference; lastKnownFileType = archive.ar; name = libsteerne.a; path = Build/SteerNECore/libsteerne.a; sourceTree = "<group>"; }};',
        f'\t\t{app_product_ref} /* Steer.app */ = {{isa = PBXFileReference; explicitFileType = wrapper.application; includeInIndex = 0; path = Steer.app; sourceTree = BUILT_PRODUCTS_DIR; }};',
        f'\t\t{tun_product_ref} /* {TUNNEL_BUNDLE_ID}.systemextension */ = {{isa = PBXFileReference; explicitFileType = "wrapper.system-extension"; includeInIndex = 0; path = "{TUNNEL_BUNDLE_ID}.systemextension"; sourceTree = BUILT_PRODUCTS_DIR; }};',
    ])

    assets_bf = pbx_id("buildfile:app:Assets.xcassets")
    uninstaller_bf = pbx_id("buildfile:app:uninstall-embedded-payload.sh")
    lib_app_bf = pbx_id("buildfile:app:libsteerne.a")
    lib_tun_bf = pbx_id("buildfile:tunnel:libsteerne.a")
    build_files.extend([
        f"\t\t{assets_bf} /* Assets.xcassets in Resources */ = {{isa = PBXBuildFile; fileRef = {assets_ref} /* Assets.xcassets */; }};",
        f"\t\t{uninstaller_bf} /* uninstall-embedded-payload.sh in Resources */ = {{isa = PBXBuildFile; fileRef = {uninstaller_ref} /* uninstall-embedded-payload.sh */; }};",
        f"\t\t{update_bf} /* update-steer.command in Resources */ = {{isa = PBXBuildFile; fileRef = {update_ref} /* update-steer.command */; }};",
        f"\t\t{lib_app_bf} /* libsteerne.a in Frameworks */ = {{isa = PBXBuildFile; fileRef = {libsteerne_ref} /* libsteerne.a */; }};",
        f"\t\t{lib_tun_bf} /* libsteerne.a in Frameworks */ = {{isa = PBXBuildFile; fileRef = {libsteerne_ref} /* libsteerne.a */; }};",
    ])

    app_resource_bfs = [assets_bf, uninstaller_bf, update_bf]
    app_fw_bfs = [lib_app_bf]
    tun_fw_bfs = [lib_tun_bf]

    project_id = pbx_id("project:Steer")
    main_group_id = pbx_id("group:main")
    shared_group_id = pbx_id("group:SteerShared")
    app_group_id = pbx_id("group:SteerApp")
    tun_group_id = pbx_id("group:SteerTunnel")
    fw_group_id = pbx_id("group:Frameworks")
    prod_group_id = pbx_id("group:Products")

    app_target_id = pbx_id("target:Steer")
    tun_target_id = pbx_id("target:SteerTunnel")
    dep_id = pbx_id("dep:Steer->SteerTunnel")
    proxy_id = pbx_id("proxy:SteerTunnel")

    tun_go_script_id = pbx_id("phase:tunnel:go-build")
    app_sources_phase = pbx_id("phase:app:sources")
    app_fw_phase = pbx_id("phase:app:frameworks")
    app_res_phase = pbx_id("phase:app:resources")
    app_embed_phase = pbx_id("phase:app:embed")
    tun_sources_phase = pbx_id("phase:tunnel:sources")
    tun_fw_phase = pbx_id("phase:tunnel:frameworks")

    proj_cfg_list = pbx_id("cfglist:project")
    proj_dbg_cfg = pbx_id("cfg:project:Debug")
    proj_rel_cfg = pbx_id("cfg:project:Release")
    app_cfg_list = pbx_id("cfglist:app")
    app_dbg_cfg = pbx_id("cfg:app:Debug")
    app_rel_cfg = pbx_id("cfg:app:Release")
    tun_cfg_list = pbx_id("cfglist:tunnel")
    tun_dbg_cfg = pbx_id("cfg:tunnel:Debug")
    tun_rel_cfg = pbx_id("cfg:tunnel:Release")

    def fmt_list(items: list[str], indent: str = "\t\t\t\t") -> str:
        return "\n".join(f"{indent}{item}," for item in items)

    app_group_items = app_ref_ids + [app_info_ref, app_ent_ref, assets_ref]
    tun_group_items = tunnel_ref_ids + [tun_info_ref, tun_ent_ref]

    linked_frameworks = [
        "AppKit",
        "ApplicationServices",
        "CFNetwork",
        "CoreFoundation",
        "CoreGraphics",
        "CoreServices",
        "CoreText",
        "CryptoTokenKit",
        "Foundation",
        "IOKit",
        "LocalAuthentication",
        "Network",
        "NetworkExtension",
        "OpenDirectory",
        "Security",
        "SystemConfiguration",
        "UniformTypeIdentifiers",
    ]
    ldflags_items = [
        '"$(inherited)"',
        '"-lc++"',
        '"-lbsm"',
        '"-lpmenergy"',
        '"-lpmsample"',
        '"-lresolv"',
    ]
    for fw in linked_frameworks:
        ldflags_items.extend(['"-framework"', f'"{fw}"'])
    other_ldflags_block = fmt_list(ldflags_items, indent="\t\t\t\t\t")

    go_shell_script = r'"set -eu\nSTEER_VERSION=\"${STEER_VERSION:-$MARKETING_VERSION}\" \"$SRCROOT/scripts/build-ne-core.sh\"\n"'

    pbx = f"""// !$*UTF8*$!
{{
	archiveVersion = 1;
	classes = {{
	}};
	objectVersion = 56;
	objects = {{

/* Begin PBXBuildFile section */
{chr(10).join(build_files)}
/* End PBXBuildFile section */

/* Begin PBXContainerItemProxy section */
		{proxy_id} /* PBXContainerItemProxy */ = {{
			isa = PBXContainerItemProxy;
			containerPortal = {project_id} /* Project object */;
			proxyType = 1;
			remoteGlobalIDString = {tun_target_id};
			remoteInfo = SteerTunnel;
		}};
/* End PBXContainerItemProxy section */

/* Embed the actual product: PBXCopyFiles resolves file references before command-line overrides. */
		{app_embed_phase} /* Embed System Extensions */ = {{
			isa = PBXShellScriptBuildPhase;
			buildActionMask = 2147483647;
			inputPaths = ("$(BUILT_PRODUCTS_DIR)/$(STEER_TUNNEL_ID).systemextension",);
			outputPaths = ("$(TARGET_BUILD_DIR)/$(CONTENTS_FOLDER_PATH)/Library/SystemExtensions/$(STEER_TUNNEL_ID).systemextension",);
			name = "Embed System Extensions";
			runOnlyForDeploymentPostprocessing = 0;
			shellPath = /bin/sh;
			shellScript = "/usr/bin/ditto \\\"$SCRIPT_INPUT_FILE_0\\\" \\\"$SCRIPT_OUTPUT_FILE_0\\\"";
		}};

/* Begin PBXFileReference section */
{chr(10).join(file_refs)}
/* End PBXFileReference section */

/* Begin PBXFrameworksBuildPhase section */
		{app_fw_phase} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
{fmt_list(app_fw_bfs)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{tun_fw_phase} /* Frameworks */ = {{
			isa = PBXFrameworksBuildPhase;
			buildActionMask = 2147483647;
			files = (
{fmt_list(tun_fw_bfs)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXFrameworksBuildPhase section */

/* Begin PBXGroup section */
		{main_group_id} = {{
			isa = PBXGroup;
			children = (
				{shared_group_id} /* SteerShared */,
				{app_group_id} /* SteerApp */,
				{tun_group_id} /* SteerTunnel */,
				{uninstaller_ref} /* uninstall-embedded-payload.sh */,
				{update_ref} /* update-steer.command */,
				{fw_group_id} /* Frameworks */,
				{prod_group_id} /* Products */,
			);
			sourceTree = "<group>";
		}};
		{shared_group_id} /* SteerShared */ = {{
			isa = PBXGroup;
			children = (
{fmt_list(shared_ref_ids)}
			);
			path = SteerShared;
			sourceTree = "<group>";
		}};
		{app_group_id} /* SteerApp */ = {{
			isa = PBXGroup;
			children = (
{fmt_list(app_group_items)}
			);
			path = SteerApp;
			sourceTree = "<group>";
		}};
		{tun_group_id} /* SteerTunnel */ = {{
			isa = PBXGroup;
			children = (
{fmt_list(tun_group_items)}
			);
			path = SteerTunnel;
			sourceTree = "<group>";
		}};
		{fw_group_id} /* Frameworks */ = {{
			isa = PBXGroup;
			children = (
				{libsteerne_ref} /* libsteerne.a */,
			);
			name = Frameworks;
			sourceTree = "<group>";
		}};
		{prod_group_id} /* Products */ = {{
			isa = PBXGroup;
			children = (
				{app_product_ref} /* Steer.app */,
				{tun_product_ref} /* {TUNNEL_BUNDLE_ID}.systemextension */,
			);
			name = Products;
			sourceTree = "<group>";
		}};
/* End PBXGroup section */

/* Begin PBXNativeTarget section */
		{app_target_id} /* Steer */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {app_cfg_list} /* Build configuration list for PBXNativeTarget "Steer" */;
			buildPhases = (
				{app_sources_phase} /* Sources */,
				{app_fw_phase} /* Frameworks */,
				{app_res_phase} /* Resources */,
				{app_embed_phase} /* Embed System Extensions */,
			);
			buildRules = (
			);
			dependencies = (
				{dep_id} /* PBXTargetDependency */,
			);
			name = Steer;
			productName = Steer;
			productReference = {app_product_ref} /* Steer.app */;
			productType = "com.apple.product-type.application";
		}};
		{tun_target_id} /* SteerTunnel */ = {{
			isa = PBXNativeTarget;
			buildConfigurationList = {tun_cfg_list} /* Build configuration list for PBXNativeTarget "SteerTunnel" */;
			buildPhases = (
				{tun_go_script_id} /* Ensure libsteerne.a */,
				{tun_sources_phase} /* Sources */,
				{tun_fw_phase} /* Frameworks */,
			);
			buildRules = (
			);
			dependencies = (
			);
			name = SteerTunnel;
			productName = SteerTunnel;
			productReference = {tun_product_ref} /* {TUNNEL_BUNDLE_ID}.systemextension */;
			productType = "com.apple.product-type.system-extension";
		}};
/* End PBXNativeTarget section */

/* Begin PBXProject section */
		{project_id} /* Project object */ = {{
			isa = PBXProject;
			attributes = {{
				BuildIndependentTargetsInParallel = 1;
				LastSwiftUpdateCheck = 1600;
				LastUpgradeCheck = 1600;
				TargetAttributes = {{
					{app_target_id} = {{

						ProvisioningStyle = Automatic;
					}};
					{tun_target_id} = {{

						ProvisioningStyle = Automatic;
					}};
				}};
			}};
			buildConfigurationList = {proj_cfg_list} /* Build configuration list for PBXProject "Steer" */;
			compatibilityVersion = "Xcode 14.0";
			developmentRegion = zh_Hans;
			hasScannedForEncodings = 0;
			knownRegions = (
				en,
				zh_Hans,
				Base,
			);
			mainGroup = {main_group_id};
			productRefGroup = {prod_group_id} /* Products */;
			projectDirPath = "";
			projectRoot = "";
			targets = (
				{app_target_id} /* Steer */,
				{tun_target_id} /* SteerTunnel */,
			);
		}};
/* End PBXProject section */

/* Begin PBXResourcesBuildPhase section */
		{app_res_phase} /* Resources */ = {{
			isa = PBXResourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{fmt_list(app_resource_bfs)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXResourcesBuildPhase section */

/* Begin PBXShellScriptBuildPhase section */
		{tun_go_script_id} /* Ensure libsteerne.a */ = {{
			isa = PBXShellScriptBuildPhase;
			alwaysOutOfDate = 1;
			buildActionMask = 2147483647;
			files = (
			);
			inputFileListPaths = (
			);
			inputPaths = (
			);
			name = "Ensure libsteerne.a";
			outputFileListPaths = (
			);
			outputPaths = (
			);
			runOnlyForDeploymentPostprocessing = 0;
			shellPath = /bin/sh;
			shellScript = {go_shell_script};
		}};
/* End PBXShellScriptBuildPhase section */

/* Begin PBXSourcesBuildPhase section */
		{app_sources_phase} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{fmt_list(app_source_build_ids)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
		{tun_sources_phase} /* Sources */ = {{
			isa = PBXSourcesBuildPhase;
			buildActionMask = 2147483647;
			files = (
{fmt_list(tunnel_source_build_ids)}
			);
			runOnlyForDeploymentPostprocessing = 0;
		}};
/* End PBXSourcesBuildPhase section */

/* Begin PBXTargetDependency section */
		{dep_id} /* PBXTargetDependency */ = {{
			isa = PBXTargetDependency;
			target = {tun_target_id} /* SteerTunnel */;
			targetProxy = {proxy_id} /* PBXContainerItemProxy */;
		}};
/* End PBXTargetDependency section */

/* Begin XCBuildConfiguration section */
		{proj_dbg_cfg} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				ARCHS = arm64;
				CLANG_ENABLE_MODULES = YES;
				CODE_SIGN_STYLE = Automatic;
				REGISTER_APP_GROUPS = YES;
				COPY_PHASE_STRIP = NO;
				CURRENT_PROJECT_VERSION = 13;
				DEBUG_INFORMATION_FORMAT = dwarf;
				STEER_APP_ID = org.example.steer;
				STEER_TUNNEL_ID = "$(STEER_APP_ID).packet-tunnel";
				STEER_APP_GROUP = "group.$(STEER_APP_ID)";
				STEER_GEO_SOURCE = "{SOURCE_DEFAULTS['geo']}";
				STEER_NRO_SOURCE = "{SOURCE_DEFAULTS['nro']}";
				ENABLE_HARDENED_RUNTIME = YES;
				LIBRARY_SEARCH_PATHS = (
					"$(inherited)",
					"$(SRCROOT)/Build/SteerNECore",
				);
				MACOSX_DEPLOYMENT_TARGET = 13.0;
				MARKETING_VERSION = {DEFAULT_VERSION};
				ONLY_ACTIVE_ARCH = YES;
				OTHER_LDFLAGS = (
{other_ldflags_block}
				);
				SDKROOT = macosx;
				SWIFT_ACTIVE_COMPILATION_CONDITIONS = DEBUG;
				SWIFT_INCLUDE_PATHS = "$(SRCROOT)/Build/SteerNECore";
				SWIFT_OPTIMIZATION_LEVEL = "-Onone";
				SWIFT_VERSION = 5.0;
			}};
			name = Debug;
		}};
		{proj_rel_cfg} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ALWAYS_SEARCH_USER_PATHS = NO;
				ARCHS = arm64;
				CLANG_ENABLE_MODULES = YES;
				CODE_SIGN_STYLE = Automatic;
				REGISTER_APP_GROUPS = YES;
				COPY_PHASE_STRIP = NO;
				CURRENT_PROJECT_VERSION = 13;
				DEBUG_INFORMATION_FORMAT = "dwarf-with-dsym";
				STEER_APP_ID = org.example.steer;
				STEER_TUNNEL_ID = "$(STEER_APP_ID).packet-tunnel";
				STEER_APP_GROUP = "group.$(STEER_APP_ID)";
				STEER_GEO_SOURCE = "{SOURCE_DEFAULTS['geo']}";
				STEER_NRO_SOURCE = "{SOURCE_DEFAULTS['nro']}";
				ENABLE_HARDENED_RUNTIME = YES;
				LIBRARY_SEARCH_PATHS = (
					"$(inherited)",
					"$(SRCROOT)/Build/SteerNECore",
				);
				MACOSX_DEPLOYMENT_TARGET = 13.0;
				MARKETING_VERSION = {DEFAULT_VERSION};
				OTHER_LDFLAGS = (
{other_ldflags_block}
				);
				SDKROOT = macosx;
				SWIFT_COMPILATION_MODE = wholemodule;
				SWIFT_INCLUDE_PATHS = "$(SRCROOT)/Build/SteerNECore";
				SWIFT_OPTIMIZATION_LEVEL = "-O";
				SWIFT_VERSION = 5.0;
			}};
			name = Release;
		}};
		{app_dbg_cfg} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
				CODE_SIGN_ENTITLEMENTS = SteerApp/SteerApp.entitlements;
				COMBINE_HIDPI_IMAGES = YES;
				INFOPLIST_FILE = SteerApp/Info.plist;
				PRODUCT_BUNDLE_IDENTIFIER = "{APP_BUNDLE_ID}";
				PRODUCT_NAME = "$(TARGET_NAME)";
			}};
			name = Debug;
		}};
		{app_rel_cfg} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				ASSETCATALOG_COMPILER_APPICON_NAME = AppIcon;
				CODE_SIGN_ENTITLEMENTS = SteerApp/SteerApp.entitlements;
				COMBINE_HIDPI_IMAGES = YES;
				INFOPLIST_FILE = SteerApp/Info.plist;
				PRODUCT_BUNDLE_IDENTIFIER = "{APP_BUNDLE_ID}";
				PRODUCT_NAME = "$(TARGET_NAME)";
			}};
			name = Release;
		}};
		{tun_dbg_cfg} /* Debug */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				CODE_SIGN_ENTITLEMENTS = SteerTunnel/SteerTunnel.entitlements;
				INFOPLIST_FILE = SteerTunnel/Info.plist;
				PRODUCT_BUNDLE_IDENTIFIER = "{TUNNEL_BUNDLE_ID}";
				PRODUCT_NAME = "{TUNNEL_BUNDLE_ID}";
				PRODUCT_MODULE_NAME = SteerTunnel;
				SKIP_INSTALL = YES;
			}};
			name = Debug;
		}};
		{tun_rel_cfg} /* Release */ = {{
			isa = XCBuildConfiguration;
			buildSettings = {{
				CODE_SIGN_ENTITLEMENTS = SteerTunnel/SteerTunnel.entitlements;
				INFOPLIST_FILE = SteerTunnel/Info.plist;
				PRODUCT_BUNDLE_IDENTIFIER = "{TUNNEL_BUNDLE_ID}";
				PRODUCT_NAME = "{TUNNEL_BUNDLE_ID}";
				PRODUCT_MODULE_NAME = SteerTunnel;
				SKIP_INSTALL = YES;
			}};
			name = Release;
		}};
/* End XCBuildConfiguration section */

/* Begin XCConfigurationList section */
		{proj_cfg_list} /* Build configuration list for PBXProject "Steer" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{proj_dbg_cfg} /* Debug */,
				{proj_rel_cfg} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{app_cfg_list} /* Build configuration list for PBXNativeTarget "Steer" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{app_dbg_cfg} /* Debug */,
				{app_rel_cfg} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
		{tun_cfg_list} /* Build configuration list for PBXNativeTarget "SteerTunnel" */ = {{
			isa = XCConfigurationList;
			buildConfigurations = (
				{tun_dbg_cfg} /* Debug */,
				{tun_rel_cfg} /* Release */,
			);
			defaultConfigurationIsVisible = 0;
			defaultConfigurationName = Release;
		}};
/* End XCConfigurationList section */
	}};
	rootObject = {project_id} /* Project object */;
}}
"""

    PROJECT_DIR.mkdir(parents=True, exist_ok=True)
    SCHEMES_DIR.mkdir(parents=True, exist_ok=True)
    (PROJECT_DIR / "project.pbxproj").write_text(pbx, encoding="utf-8")

    scheme = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "1600"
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
               BlueprintIdentifier = "{app_target_id}"
               BuildableName = "Steer.app"
               BlueprintName = "Steer"
               ReferencedContainer = "container:Steer.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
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
            BlueprintIdentifier = "{app_target_id}"
            BuildableName = "Steer.app"
            BlueprintName = "Steer"
            ReferencedContainer = "container:Steer.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ArchiveAction
      buildConfiguration = "Release"
      revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
"""
    (SCHEMES_DIR / "Steer.xcscheme").write_text(scheme, encoding="utf-8")


if __name__ == "__main__":
    generate_appicon()
    generate_pbxproj()
    print(f"Generated {PROJECT_DIR}")
