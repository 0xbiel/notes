#!/bin/zsh
# Build the Apple silicon installer.
set -eu
prototype_root="${0:A:h:h}"
cd "$prototype_root"
export CLANG_MODULE_CACHE_PATH="$prototype_root/.build/module-cache"
export SWIFTPM_MODULECACHE_OVERRIDE="$prototype_root/.build/module-cache"
notes_sdk_version="$(xcrun --sdk macosx --show-sdk-version)"
if (( $# > 1 )) || [[ "${1:-arm64}" != arm64 ]]; then
  print -u2 "Usage: zsh scripts/build-dmg.sh [arm64]"
  exit 1
fi
python3 scripts/release_version.py
swift build --build-system native --disable-sandbox -c release --arch arm64 --scratch-path .build-dmg-arm64 --cache-path .build/cache --config-path .build/config --security-path .build/security --product Notes -Xlinker -platform_version -Xlinker macos -Xlinker 14.0 -Xlinker "$notes_sdk_version"
products="$(swift build --build-system native -c release --arch arm64 --scratch-path .build-dmg-arm64 --show-bin-path)"
dmg_python="$prototype_root/.build/dmg-tools/bin/python"
if [[ ! -x "$dmg_python" ]]; then
  python3 -m venv "$prototype_root/.build/dmg-tools"
fi
if ! "$dmg_python" -c 'from importlib.metadata import version; assert version("dmgbuild") == "1.6.7"' 2>/dev/null; then
  "$dmg_python" -m pip install 'dmgbuild==1.6.7'
fi
"$dmg_python" - "$products" <<'PY'
from pathlib import Path
import plistlib,shutil,tempfile,subprocess,sys,time
import dmgbuild
from dmgbuild.core import DMGError
sys.path.insert(0, str(Path.cwd()/'scripts'))
from release_version import metadata
release_metadata=metadata()
products=Path(sys.argv[1])
root=Path.cwd()
output=root/'build'
output.mkdir(exist_ok=True)
with tempfile.TemporaryDirectory(prefix='.palladium-installer-', dir=output) as staging:
    stage=Path(staging)
    payload=stage/'payload'
    app=payload/'Palladium.app'
    executable=app/'Contents/MacOS/Notes'
    executable.parent.mkdir(parents=True)
    shutil.copyfile(products/'Notes',executable);executable.chmod(0o755)
    shutil.copytree(root/'Resources', app/'Contents/Resources', dirs_exist_ok=True, ignore=shutil.ignore_patterns('Branding'))
    for bundle in products.glob('*.bundle'):
        shutil.copytree(bundle, app/'Contents/Resources'/bundle.name, dirs_exist_ok=True)
    shutil.copyfile(root/'Resources/Branding/Palladium.icns', app/'Contents/Resources/Palladium.icns')
    shutil.copyfile(root/'Resources/Branding/PalladiumMark.png', app/'Contents/Resources/PalladiumMark.png')
    version=release_metadata['release']
    # No PrototypeWorkspace: an installed app creates its workspace in Application Support.
    info={"CFBundleExecutable":"Notes","CFBundleIdentifier":"local.biel.DerechoReplayPrototype","CFBundleName":"Palladium","CFBundleDisplayName":"Palladium","CFBundleIconFile":"Palladium.icns","CFBundlePackageType":"APPL","CFBundleShortVersionString":release_metadata["version"],"CFBundleVersion":release_metadata["build"],"LSMinimumSystemVersion":"14.0","NSHighResolutionCapable":True,"NSMicrophoneUsageDescription":"Dictar en el cuadro de mensaje únicamente cuando pulses el micrófono. El modelo local funciona en este Mac; la opción API envía audio a OpenAI."}
    (app/'Contents/Info.plist').write_bytes(plistlib.dumps(info))
    for file in app.rglob('*'):
        if file.is_file(): file.chmod(file.stat().st_mode | 0o200)
    subprocess.run(['xattr','-cr',str(app)],check=True)
    subprocess.run(['codesign','--force','--sign','-','--timestamp=none',str(app)],check=True)
    subprocess.run(['codesign','--verify','--deep','--strict',str(app)],check=True)
    if subprocess.check_output(['lipo','-archs',str(executable)], text=True).strip() != 'arm64':
        raise SystemExit('The installer payload must contain an arm64 executable.')

    branding=root/'Resources/Branding'
    background=stage/'Background.png'
    subprocess.run(['xcrun','swift',str(root/'scripts/installer-background.swift'),
                    str(branding/'PalladiumWordmark.png'),str(background)],check=True)
    settings={
        'files': [str(app)],
        'symlinks': {'Applications': '/Applications'},
        'icon': str(branding/'Palladium.icns'),
        'background': str(background),
        'window_rect': ((180, 160), (640, 360)),
        'icon_locations': {'Palladium.app': (168, 198), 'Applications': (472, 198)},
        'icon_size': 100,
        'text_size': 13,
        'show_icon_preview': False,
        'format': 'UDZO',
    }
    installer=output/f'Palladium-{version}-arm64.dmg'
    for attempt, delay in enumerate((0, 2, 5), start=1):
        time.sleep(delay)
        with tempfile.TemporaryDirectory(dir=stage) as attempt_dir:
            candidate=Path(attempt_dir)/installer.name
            try:
                dmgbuild.build_dmg(str(candidate), 'Install Palladium', settings=settings)
            except (DMGError, plistlib.InvalidFileException) as error:
                print(f'DMG build attempt {attempt}/3 failed: {error}', file=sys.stderr)
                if attempt == 3:
                    raise
                continue
            subprocess.run(['hdiutil','verify',str(candidate)],check=True)
            candidate.replace(installer)
            break
    print(installer)
PY
