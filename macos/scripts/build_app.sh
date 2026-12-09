#!/bin/bash
# voicekey.app をビルドする（SPM リリースビルド → .app バンドル組み立て → 証明書署名）
#
# 使い方:
#   ./scripts/build_app.sh
# 出力:
#   dist/voicekey.app
set -euo pipefail

cd "$(dirname "$0")/.."

# EmbeddedKeys.generated.swift（git 管理外）が無いとコンパイルできないため、
# 未生成なら personal 版（isPersonal=true・キーなし）を自動生成する。
# 引数なしのスタブ（isPersonal=false）にすると、新しい作業フォルダで作ったアプリに
# 旧製品版のアカウント画面・ログイン手順が出てしまう（2026-12-08 に常用アプリで実際に起きた）。
# いま使う・配るのは personal 版だけなので、既定をそちらに揃える。
if [[ ! -f Sources/Voicekey/Config/EmbeddedKeys.generated.swift ]]; then
    ./scripts/generate_embedded_keys.sh --personal
fi

echo "==> swift build (release)"
swift build -c release

APP="dist/voicekey.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

cp .build/release/voicekey "$APP/Contents/MacOS/voicekey"
cp Resources/Info.plist "$APP/Contents/Info.plist"
cp Resources/AppIcon.icns "$APP/Contents/Resources/"
# アプリ内（設定サイドバー・オンボーディング）で外観別に出すアイコン
cp Resources/AppIconLight.png Resources/AppIconDark.png "$APP/Contents/Resources/"

# macOS 26 以降で外観（ライト=ボーン／ダーク=カーボン）に追従するアイコンと
# アクセント色を Assets.car にまとめる。actool が無い環境では icns だけで従来どおり動く
# （Info.plist の CFBundleIconFile が icns を指しているため）。
if xcrun --find actool >/dev/null 2>&1; then
    echo "==> actool (AppIcon.icon + AccentColor)"
    ACTOOL_OUT="$(mktemp -d)"
    xcrun actool Resources/Assets.xcassets Resources/AppIcon.icon \
        --compile "$ACTOOL_OUT" \
        --platform macosx \
        --minimum-deployment-target 14.0 \
        --app-icon AppIcon \
        --accent-color AccentColor \
        --output-partial-info-plist "$ACTOOL_OUT/partial.plist" \
        --output-format human-readable-text
    # actool は自前の AppIcon.icns も出すが、icns は手元のもの（Resources/AppIcon.icns）を正とするので Assets.car だけ使う
    cp "$ACTOOL_OUT/Assets.car" "$APP/Contents/Resources/"
    rm -rf "$ACTOOL_OUT"
else
    echo "==> actool が無いため Assets.car を省略（icns のみ）"
fi

# Sparkle.framework を同梱する。SPM の手組みバンドルでは Xcode と違い自動埋め込み
# されないため、xcframework から自分でコピーして rpath を通す
SPARKLE_FW=".build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
if [[ -d "$SPARKLE_FW" ]]; then
    mkdir -p "$APP/Contents/Frameworks"
    cp -R "$SPARKLE_FW" "$APP/Contents/Frameworks/"
    # 既に同じ rpath があると install_name_tool が失敗するので無視する
    install_name_tool -add_rpath "@executable_path/../Frameworks" \
        "$APP/Contents/MacOS/voicekey" 2>/dev/null || true
else
    echo "エラー: Sparkle.framework が見つかりません（swift package resolve を実行してください）" >&2
    exit 1
fi

# 署名: VOICEKEY_SIGN_IDENTITY があればそれを使う（配布ビルドが Developer ID 等を指定する用）。
# 無ければ Apple 発行の Apple Development 証明書を優先する。
# 自己署名証明書は再ビルドごとに Keychain ACL の cdhash が変わるため使わない。
APPLE_DEVELOPMENT_IDENTITY="${VOICEKEY_SIGN_IDENTITY:-$(
    security find-identity -v -p codesigning 2>/dev/null \
        | sed -n 's/^[[:space:]]*[0-9]*) [A-F0-9]* "\(Apple Development:.*\)"$/\1/p' \
        | head -n 1
)}"

if [[ -n "$APPLE_DEVELOPMENT_IDENTITY" ]]; then
    echo "==> codesign ($APPLE_DEVELOPMENT_IDENTITY)"
    codesign --force --sign "$APPLE_DEVELOPMENT_IDENTITY" --identifier com.voicekey.app "$APP"
else
    echo "==> codesign (ad-hoc) ※証明書未登録のため毎ビルドで権限再付与が必要"
    codesign --force --sign - --identifier com.voicekey.app "$APP"
fi

# 作業用の写し（git worktree）で作ったときは、本体フォルダの dist にも同じアプリを置く。
# Spotlight・Dock から起動されるのは本体フォルダの写しだけ（.claude/worktrees の中は検索に出ない）なので、
# 置かないと、本人がアプリを起動し直したときに本体フォルダに残った古い版が立ち上がる
# （2026-12-10 に 1 か月前の v2.3.0 が起動した）。
COMMON_GIT_DIR="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
MAIN_MACOS="${COMMON_GIT_DIR%/.git}/macos"
if [[ "$COMMON_GIT_DIR" == */.git && -d "$MAIN_MACOS" && "$MAIN_MACOS" != "$(pwd -P)" ]]; then
    MAIN_APP="$MAIN_MACOS/dist/voicekey.app"
    echo "==> 本体フォルダにも配置: $MAIN_APP"
    mkdir -p "$MAIN_MACOS/dist"
    rm -rf "$MAIN_APP"
    ditto "$APP" "$MAIN_APP"
fi

echo "==> 完了: $APP"
echo "    open $APP で起動できます"
