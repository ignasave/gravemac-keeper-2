#!/bin/zsh
# GraveMac Keeper 2: run the Windows build of Graveyard Keeper 2 on macOS
# via Wine + Apple D3DMetal (Game Porting Toolkit). Bring your own Steam copy.
# usage: gk2.sh setup | import | run | app | steam-setup | steam-patch | steam
set -euo pipefail

APPID=4358690 DEPOT=4358691
HERE="${0:A:h}"
export WINEPREFIX="${GK2_PREFIX:-$HOME/Games/gk2-prefix}"
export WINEESYNC=1 WINEMSYNC=1 WINEDEBUG=-all
WINE="/Applications/Game Porting Toolkit.app/Contents/Resources/wine/bin/wine64"
GPTK_WINE="${WINE:h:h}"
# Windows Steam crashes on GPTK's Wine 7.7; use the copy made by steam-patch if there is one
PATCHED_WINE="$WINEPREFIX/wine-patched"
[[ -x "$PATCHED_WINE/bin/wine64" ]] && WINE="$PATCHED_WINE/bin/wine64"
GAME="$WINEPREFIX/drive_c/GK2"
DEPOT_DIR="$HOME/Library/Application Support/Steam/Steam.AppBundle/Steam/Contents/MacOS/steamapps/content/app_$APPID/depot_$DEPOT"
STEAM='C:\Program Files (x86)\Steam\steam.exe'
# occlusion detection misfires under Wine and leaves the Steam window frozen
STEAM_FLAGS=(-cef-disable-gpu-compositing -cef-disable-occlusion)
APP="$HOME/Applications/Graveyard Keeper 2.app"

# Wine is x86_64; macOS updates can remove Rosetta ("bad CPU type in executable")
rosetta() { arch -x86_64 /usr/bin/true 2>/dev/null || softwareupdate --install-rosetta --agree-to-license; }

# Match the game's saved resolution and vsync to the main display on every launch
# (the game keeps its settings as JSON in the registry). Opt out: GK2_AUTO_RES=0
fit_screen() {
  local key='HKCU\Software\Lazy Bear Games\Graveyard Keeper 2' val=settings_h1277500064
  local w h hz div old new
  read -r w h hz < <(osascript -l JavaScript -e 'ObjC.import("AppKit")
    const s = $.NSScreen.screens.objectAtIndex(0)
    ;[s.frame.size.width, s.frame.size.height, s.maximumFramesPerSecond].join(" ")') || return 1
  [[ "$w $h $hz" == <1->\ <1->\ <1-> ]] || return 1
  div=$(( (hz + 30) / 60 )); (( div < 1 )) && div=1   # aim for ~60 fps
  old=$("$WINE" reg query "$key" /v $val 2>/dev/null | tr -d '\r' | awk '$2 == "REG_BINARY" { print $3 }')
  [[ -n "$old" ]] || return 0   # first run: the game has no settings yet
  new=$(xxd -r -p <<< "$old" | tr -d '\0' | LC_ALL=C sed -E \
    -e "s/(\"resolutionConfig\":\{\"width\":)[0-9]+(,\"height\":)[0-9]+/\1$w\2$h/" \
    -e "s/(\"vsyncFrameDivider\":)[0-9]+/\1$div/" | tr -d '\n' | xxd -p | tr -d '\n')00
  [[ ${#new} -gt 100 ]] || return 1
  [[ "${new:u}" == "${old:u}" ]] && return 0
  "$WINE" reg add "$key" /v $val /t REG_BINARY /d "$new" /f >/dev/null 2>&1 || return 1
  echo "Display: ${w}x${h} @ ${hz} Hz, vsync divider $div"
}

case "${1:-run}" in
  setup)
    rosetta
    brew trust gcenx/wine 2>/dev/null || true   # only on newer Homebrew
    brew install --cask gcenx/wine/game-porting-toolkit
    mkdir -p "$WINEPREFIX"
    "$WINE" wineboot -i
    "$0" app
    echo "Next: in Mac Steam run 'steam://open/console', type: download_depot $APPID $DEPOT"
    echo "      when it says 'Depot download complete', run: $0 import"
    ;;
  import)
    # moves the depot (1.5 GB, same disk) instead of copying; re-run after each game update
    [[ -d "$DEPOT_DIR" ]] || { echo "No download at: $DEPOT_DIR" >&2; exit 1; }
    mkdir -p "$GAME"
    rsync -a --remove-source-files "$DEPOT_DIR/" "$GAME/"
    rm -rf "$DEPOT_DIR"
    echo $APPID > "$GAME/steam_appid.txt"
    echo "Imported. Open $APP"
    ;;
  run)
    [[ -f "$GAME/GraveyardKeeper2.exe" ]] || { echo "Game not imported, see: $0 import" >&2; exit 1; }
    rosetta
    # optional Windows Steam (cloud saves/achievements); game runs without it
    if [[ -f "$WINEPREFIX/drive_c/Program Files (x86)/Steam/steam.exe" ]] && ! pgrep -qf 'Steam\\steam.exe'; then
      "$WINE" "$STEAM" $STEAM_FLAGS -silent & sleep 15
    fi
    [[ "${GK2_AUTO_RES:-1}" == 0 ]] || fit_screen || echo "Could not adjust the resolution, using the saved one" >&2
    cd "$GAME" && exec "$WINE" GraveyardKeeper2.exe
    ;;
  app)
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
    cp "$0" "$APP/Contents/MacOS/gk2.sh"
    [[ -f "$HERE/assets/icon.icns" ]] && cp "$HERE/assets/icon.icns" "$APP/Contents/Resources/icon.icns"
    printf '#!/bin/zsh\nexec "${0:h}/gk2.sh" run\n' > "$APP/Contents/MacOS/launch"
    chmod +x "$APP/Contents/MacOS/"*
    cat > "$APP/Contents/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleName</key><string>Graveyard Keeper 2</string>
  <key>CFBundleIdentifier</key><string>local.gravemac-keeper-2</string>
  <key>CFBundleExecutable</key><string>launch</string>
  <key>CFBundleIconFile</key><string>icon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF
    touch "$APP"   # make Finder pick up the new icon
    ;;
  steam-setup)
    curl -fL -o "$WINEPREFIX/drive_c/SteamSetup.exe" \
      https://cdn.cloudflare.steamstatic.com/client/installer/SteamSetup.exe
    "$WINE" 'C:\SteamSetup.exe' /S
    ;;
  steam-patch)
    # patched copy of GPTK's Wine inside the prefix; the one in /Applications is not touched
    [[ -d "$HERE/patches" ]] || { echo "Run this from the cloned repo" >&2; exit 1; }
    if pgrep -qf "$PATCHED_WINE/bin/"; then echo "Quit the game and Windows Steam first" >&2; exit 1; fi
    TMP="$PATCHED_WINE.tmp"
    rm -rf "$TMP"
    mkdir -p "$WINEPREFIX"
    cp -cR "$GPTK_WINE" "$TMP" 2>/dev/null || { rm -rf "$TMP"; cp -R "$GPTK_WINE" "$TMP"; }
    python3 "$HERE/patches/patch-wine.py" "$TMP"
    UNIX="$TMP/lib/wine/x86_64-unix"
    clang -arch x86_64 -O2 -dynamiclib -install_name @loader_path/nsishim.dylib -Wl,-reexport-lSystem \
      -o "$UNIX/nsishim.dylib" "$HERE/patches/nsishim.c"
    install_name_tool -change /usr/lib/libSystem.B.dylib @loader_path/nsishim.dylib "$UNIX/nsiproxy.so" 2>/dev/null
    codesign -f -s - "$UNIX/nsishim.dylib" "$UNIX/nsiproxy.so" 2>/dev/null
    rm -rf "$PATCHED_WINE"
    mv "$TMP" "$PATCHED_WINE"
    echo "Patched Wine ready. Next: $0 steam"
    ;;
  steam) exec "$WINE" "$STEAM" $STEAM_FLAGS ;;
  *) echo "usage: $0 setup|import|run|app|steam-setup|steam-patch|steam" >&2; exit 1 ;;
esac
