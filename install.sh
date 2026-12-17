#!/bin/bash
# Installs ChatGPT Lite, or updates it to the latest release:
#   curl -fsSL https://raw.githubusercontent.com/yufei-zhou/chatgpt-lite/main/install.sh | bash
set -euo pipefail

REPO="yufei-zhou/chatgpt-lite"
NAME="ChatGPT Lite"
ASSET="ChatGPT-Lite.zip"
# Every release is signed with this certificate. A download signed any other way is refused, and because the
# signature never changes, macOS keeps the Input Monitoring permission across updates.
REQUIREMENT='identifier "local.nano.ChatGPTLite" and certificate leaf = H"7b929abdbae42f2f2a63141dee5e4b223c127742"'

fail() { echo "$1" >&2; exit 1; }
os=$(sw_vers -productVersion)
[ "${os%%.*}" -ge 26 ] || fail "ChatGPT Lite 需要 macOS 26 或更新版本。"

# An installed copy is updated where it is; a new one goes to /Applications, or ~/Applications without write access.
if [ -n "${INSTALL_DIR:-}" ]; then
  DIR="$INSTALL_DIR"
elif [ -d "$HOME/Applications/$NAME.app" ] || [ ! -w /Applications ]; then
  DIR="$HOME/Applications"
else
  DIR="/Applications"
fi
mkdir -p "$DIR"
TARGET="$DIR/$NAME.app"

# /releases/latest redirects to the newest release's tag.
latest_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")
tag="${latest_url##*/}"
version="${tag#v}"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "找不到可用的版本。"

installed=""
if [ -d "$TARGET" ]; then
  installed=$(defaults read "$TARGET/Contents/Info" CFBundleShortVersionString 2>/dev/null || true)
fi
if [ "$installed" = "$version" ]; then
  echo "ChatGPT Lite 已是最新版本（${version}）。"
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo "正在下载 ChatGPT Lite ${version}…"
curl -fsSL -o "$tmp/$ASSET" "https://github.com/$REPO/releases/download/$tag/$ASSET"
ditto -x -k "$tmp/$ASSET" "$tmp"
codesign --verify --deep --strict -R="$REQUIREMENT" "$tmp/$NAME.app" 2>/dev/null || fail "签名校验失败，已取消安装。"

# Only the copy being replaced is quit, and normally, so that it saves the open chat and draft first.
running() { pgrep -f "^$TARGET/Contents/MacOS/" >/dev/null; }
if running; then
  osascript -e 'tell application id "local.nano.ChatGPTLite" to quit' >/dev/null 2>&1 || true
  for _ in $(seq 1 40); do running || break; sleep 0.25; done
  running && fail "ChatGPT Lite 没有退出，请稍后再试。"
fi
rm -rf "$TARGET"
ditto "$tmp/$NAME.app" "$TARGET"
# curl doesn't mark downloads as quarantined, but clear it in case anything did.
xattr -dr com.apple.quarantine "$TARGET" 2>/dev/null || true

if [ -n "$installed" ]; then
  echo "已从 ${installed} 更新到 ${version}。"
  echo "更新后如果要求输入电脑密码来读取钥匙串，输入后请点「始终允许」。"
else
  echo "已安装 ChatGPT Lite ${version} 到 ${DIR}。"
  echo "在弹出的窗口里粘贴 API Key 并回车；按 ⌘, 打开设置，可以换快捷键（默认是 F18）。"
fi
if [ "${NO_LAUNCH:-}" != 1 ]; then
  open "$TARGET"
  # The app starts without a window; opening it again shows the panel, which a first-time user needs to see.
  if [ -z "$installed" ]; then sleep 2; open "$TARGET"; fi
fi
