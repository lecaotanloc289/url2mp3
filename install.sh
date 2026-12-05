#!/bin/sh
# url2mp3 installer for macOS and Linux: the app, the command-line tool, or both.
#
#   curl -fsSL https://raw.githubusercontent.com/lecaotanloc289/url2mp3/master/install.sh | sh
#   curl -fsSL https://raw.githubusercontent.com/lecaotanloc289/url2mp3/master/install.sh | sh -s -- --cli
#
# Without --app / --cli / --all it asks (Linux has no app yet, so there it installs the CLI).
# The CLI also gets what it needs on PATH: yt-dlp (replaced if too old for YouTube), deno and
# ffmpeg, from Homebrew on macOS, from the package manager or static builds on Linux.
# Every download is checked against its publisher's SHA-256 list. Windows: install.ps1.
set -eu

REPO=lecaotanloc289/url2mp3

usage() {
	cat <<'EOF'
url2mp3 installer (macOS, Linux)

  sh install.sh [--app | --cli | --all] [options]

  --app             the app (macOS)
  --cli             the url2mp3 terminal command, with yt-dlp, deno and ffmpeg
  --all             both
  --version vX.Y.Z  a given release instead of the latest
  --bin-dir DIR     where the CLI and the tools it downloads go (default ~/.local/bin)
  --no-deps         don't install yt-dlp, deno or ffmpeg
  --no-modify-path  don't add the bin dir to the shell's startup file
  -h, --help        this help

Environment: URL2MP3_VERSION, URL2MP3_BIN_DIR, URL2MP3_LANG=vi|en.
EOF
}

# ---------------------------------------------------------------------------------------------
# Output, in Vietnamese or English

VI=0
detect_lang() {
	case ${URL2MP3_LANG:-} in
	vi*) VI=1; return ;;
	en*) return ;;
	esac
	loc=${LC_ALL:-${LC_MESSAGES:-${LANG:-}}}
	case $loc in vi*) VI=1; return ;; esac
	if [ "$(uname -s)" = Darwin ]; then
		case $(defaults read -g AppleLanguages 2>/dev/null | sed -n 2p) in *\"vi*) VI=1 ;; esac
	fi
}

B='' Y='' E='' G='' R=''
if [ -t 2 ] && [ -z "${NO_COLOR:-}" ]; then
	B=$(printf '\033[1;34m') Y=$(printf '\033[1;33m') E=$(printf '\033[1;31m')
	G=$(printf '\033[1;32m') R=$(printf '\033[0m')
fi

t() { if [ "$VI" = 1 ]; then printf '%s' "$1"; else printf '%s' "$2"; fi; }
info() { printf '%s==>%s %s\n' "$B" "$R" "$(t "$1" "$2")" >&2; }
ok() { printf '%s ✓%s %s\n' "$G" "$R" "$(t "$1" "$2")" >&2; }
warn() { printf '%s !%s %s\n' "$Y" "$R" "$(t "$1" "$2")" >&2; }
die() {
	printf '%s ✗%s %s\n' "$E" "$R" "$(t "$1" "$2")" >&2
	exit 1
}

has() { command -v "$1" >/dev/null 2>&1; }
# A terminal to ask on, even when this script arrives on stdin through `curl | sh`.
can_ask() { [ -t 2 ] && (: </dev/tty) 2>/dev/null; }

# ---------------------------------------------------------------------------------------------
# Downloads and checksums

TMP=''
MOUNT=''
cleanup() {
	if [ -n "$MOUNT" ]; then hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true; fi
	if [ -n "$TMP" ]; then rm -rf "$TMP"; fi
}

fetch() { # URL FILE
	if has curl; then
		if [ -t 2 ]; then
			curl -fL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 --progress-bar -o "$2" "$1"
		else
			curl -fsSL --proto '=https' --proto-redir '=https' --tlsv1.2 --retry 3 -o "$2" "$1"
		fi
	else
		wget -q --https-only -O "$2" "$1"
	fi
}

latest_tag() {
	if has curl; then
		u=$(curl -fsSLI --proto '=https' -o /dev/null -w '%{url_effective}' \
			"https://github.com/$REPO/releases/latest") || return 1
		tag=${u##*/}
	else
		tag=$(wget -qO- "https://api.github.com/repos/$REPO/releases/latest" |
			sed -n 's/.*"tag_name": *"\([^"]*\)".*/\1/p' | head -n 1)
	fi
	case $tag in v[0-9]*) printf '%s' "$tag" ;; *) return 1 ;; esac
}

sha256() {
	if has sha256sum; then
		sha256sum "$1" | cut -d ' ' -f 1
	elif has shasum; then
		shasum -a 256 "$1" | cut -d ' ' -f 1
	else
		openssl dgst -sha256 -r "$1" | cut -d ' ' -f 1
	fi
}

# verify FILE NAME SUMS → 0 matches, 1 differs, 2 NAME isn't listed in SUMS.
verify() {
	want=$(awk -v n="$2" '{ f = $2; sub(/^\*/, "", f) } f == n { print tolower($1); exit }' "$3" 2>/dev/null)
	[ -n "$want" ] || return 2
	[ "$(sha256 "$1")" = "$want" ]
}

# A third-party download: it must be listed and match.
verify_strict() { # FILE NAME SUMS
	if verify "$1" "$2" "$3"; then return 0; fi
	die "$2: checksum không khớp, đã dừng" "$2: checksum mismatch, stopping"
}

# One of url2mp3's own release files, checked against the SHA-256 GitHub recorded when it was
# uploaded (the release API's "digest"), else the release's SHA256SUMS, which can lag behind a
# file uploaded again. Neither reachable (API rate limit, old release): HTTPS alone vouches for it.
verify_own() { # FILE NAME
	for sums in "$TMP/DIGESTS" "$TMP/SHA256SUMS"; do
		st=0
		verify "$1" "$2" "$sums" || st=$?
		case $st in
		0) return 0 ;;
		1) die "$2: checksum không khớp, đã dừng" "$2: checksum mismatch, stopping" ;;
		esac
	done
	warn "Không có checksum cho $2, chỉ dựa vào HTTPS" "No checksum for $2: trusting HTTPS alone"
}

# The release API's asset digests, as a sums file. The JSON is split at commas rather than parsed:
# asset names hold none, and "digest" appears only in assets.
release_digests() {
	api="https://api.github.com/repos/$REPO/releases/tags/$TAG"
	if has curl; then
		curl -fsSL --proto '=https' "$api" 2>/dev/null
	else
		wget -qO- "$api" 2>/dev/null
	fi | tr ',' '\n' | awk -F '"' '
		/^[[:space:]]*"name":/ { n = $4 }
		/^[[:space:]]*"digest": *"sha256:/ { sub(/^sha256:/, "", $4); print tolower($4) "  " n }'
}

unzip_to() { # ZIP DIR
	mkdir -p "$2"
	if has unzip; then
		unzip -oq "$1" -d "$2"
	elif has bsdtar; then
		bsdtar -xf "$1" -C "$2"
	elif has python3; then
		python3 -I -m zipfile -e "$1" "$2"
	else
		return 1
	fi
}

# Puts an executable into the bin dir: copied next to it, then renamed over the old one, so a
# copy that's running keeps working.
PUT=0
put() { # SRC NAME
	cp "$1" "$BIN_DIR/.$2.new"
	chmod 755 "$BIN_DIR/.$2.new"
	mv -f "$BIN_DIR/.$2.new" "$BIN_DIR/$2"
	PUT=1
}

# ---------------------------------------------------------------------------------------------
# Platform and choice

OS='' ARCH='' LIBC=gnu
detect_platform() {
	OS=$(uname -s)
	ARCH=$(uname -m)
	case $ARCH in
	x86_64 | amd64) ARCH=x86_64 ;;
	arm64 | aarch64) ARCH=aarch64 ;;
	esac
	case $OS in
	Darwin)
		# A shell under Rosetta reports x86_64 on an Apple Silicon Mac.
		if [ "$ARCH" = x86_64 ] && [ "$(sysctl -n sysctl.proc_translated 2>/dev/null)" = 1 ]; then
			ARCH=aarch64
		fi
		;;
	Linux)
		if ldd --version 2>&1 | grep -qi musl || ls /lib/ld-musl-* >/dev/null 2>&1; then LIBC=musl; fi
		;;
	*) die "Hệ điều hành $OS chưa được hỗ trợ. Windows: dùng install.ps1" \
		"$OS isn't supported. On Windows use install.ps1" ;;
	esac
}

choose() {
	if [ -z "$WHAT" ] && [ "$OS" = Linux ]; then
		WHAT=cli
		info "Linux chưa có bản app, cài lệnh terminal url2mp3." \
			"There's no Linux app yet: installing the url2mp3 terminal command."
	fi
	if [ -z "$WHAT" ]; then
		if can_ask; then
			{
				t "Cài gì?" "What should be installed?"; echo
				t "  1) App url2mp3 (cửa sổ; đã kèm sẵn ffmpeg, tự tải yt-dlp)" \
					"  1) The url2mp3 app (a window; ships ffmpeg, fetches yt-dlp itself)"; echo
				t "  2) Lệnh terminal url2mp3 (CLI), kèm yt-dlp, deno, ffmpeg" \
					"  2) The url2mp3 terminal command (CLI), with yt-dlp, deno, ffmpeg"; echo
				t "  3) Cả hai" "  3) Both"; echo
				t "Chọn [1]: " "Choice [1]: "
			} >&2
			read -r ans </dev/tty || ans=''
			case ${ans:-1} in
			1) WHAT=app ;;
			2) WHAT=cli ;;
			3) WHAT=all ;;
			*) die "Lựa chọn không hợp lệ: $ans" "Not a choice: $ans" ;;
			esac
		else
			WHAT=cli
			info "Không có terminal để hỏi: cài CLI (dùng --app hoặc --all để cài app)." \
				"No terminal to ask on: installing the CLI (pass --app or --all for the app)."
		fi
	fi
	if [ "$OS" = Linux ] && [ "$WHAT" != cli ]; then
		[ "$WHAT" = app ] && die "Chưa có app cho Linux. Lệnh terminal: thêm --cli" \
			"There's no Linux app yet. For the terminal command pass --cli"
		warn "Chưa có app cho Linux, chỉ cài CLI." "There's no Linux app yet: installing the CLI only."
		WHAT=cli
	fi
}

# ---------------------------------------------------------------------------------------------
# The app (macOS)

install_app_mac() {
	case $ARCH in aarch64) a=aarch64 ;; *) a=x64 ;; esac
	name="url2mp3_${VERSION}_$a.dmg"
	info "Tải $name" "Downloading $name"
	fetch "$BASE/$name" "$TMP/$name" || die "Không tải được $BASE/$name" "Couldn't download $BASE/$name"
	verify_own "$TMP/$name" "$name"

	MOUNT="$TMP/dmg"
	mkdir -p "$MOUNT"
	hdiutil attach -nobrowse -readonly -noautoopen -mountpoint "$MOUNT" "$TMP/$name" >/dev/null ||
		die "Không mở được $name" "Couldn't open $name"
	src=$(find "$MOUNT" -maxdepth 1 -name '*.app' | head -n 1)
	[ -n "$src" ] || die "Không thấy app trong $name" "No app inside $name"

	dest=/Applications
	if [ ! -w "$dest" ]; then
		dest="$HOME/Applications"
		mkdir -p "$dest"
	fi
	app="$dest/url2mp3.app"
	if pgrep -f "$app/Contents/MacOS/" >/dev/null 2>&1; then
		info "Đóng url2mp3 đang chạy để cập nhật" "Quitting the running url2mp3 to update it"
		osascript -e 'quit app "url2mp3"' >/dev/null 2>&1 || true
		sleep 2
	fi
	rm -rf "$app"
	ditto "$src" "$app"
	hdiutil detach "$MOUNT" -quiet >/dev/null 2>&1 || true
	MOUNT=''
	# The app isn't code-signed: without the quarantine flag Gatekeeper doesn't stop it.
	xattr -dr com.apple.quarantine "$app" 2>/dev/null || true
	ok "App: $app" "App: $app"
	DONE_APP=$app
}

# ---------------------------------------------------------------------------------------------
# The CLI

install_cli() {
	mkdir -p "$BIN_DIR" || die "Không tạo được $BIN_DIR" "Couldn't create $BIN_DIR"
	asset=''
	case $OS-$ARCH-$LIBC in
	Darwin-aarch64-*) asset=url2mp3-cli-aarch64-apple-darwin.tar.gz ;;
	Darwin-x86_64-*) asset=url2mp3-cli-x86_64-apple-darwin.tar.gz ;;
	Linux-x86_64-gnu) asset=url2mp3-cli-x86_64-unknown-linux-gnu.tar.gz ;;
	esac

	if [ -n "$asset" ]; then
		info "Tải $asset" "Downloading $asset"
		if fetch "$BASE/$asset" "$TMP/$asset"; then
			verify_own "$TMP/$asset" "$asset"
			mkdir -p "$TMP/cli"
			tar -xzf "$TMP/$asset" -C "$TMP/cli"
			if "$TMP/cli/url2mp3" --version >/dev/null 2>&1; then
				put "$TMP/cli/url2mp3" url2mp3
				ok "$("$BIN_DIR/url2mp3" --version) → $BIN_DIR/url2mp3" \
					"$("$BIN_DIR/url2mp3" --version) → $BIN_DIR/url2mp3"
				return
			fi
			warn "Bản dựng sẵn không chạy được trên máy này (glibc cũ?)" \
				"The prebuilt binary doesn't run here (an older glibc?)"
		else
			warn "Bản $VERSION không có $asset" "Release $VERSION has no $asset"
		fi
	fi
	build_cli
}

build_cli() {
	has cargo || die "Không có bản CLI dựng sẵn cho $OS $ARCH. Cài Rust (https://rustup.rs) rồi chạy lại để tự build." \
		"No prebuilt CLI for $OS $ARCH. Install Rust (https://rustup.rs) and run this again to build it."
	info "Build từ mã nguồn bằng cargo (vài phút)…" "Building from source with cargo (a few minutes)…"
	cargo install --locked --git "https://github.com/$REPO" --tag "$TAG" --root "$TMP/cargo" url2mp3 \
		</dev/null || die "cargo install lỗi" "cargo install failed"
	put "$TMP/cargo/bin/url2mp3" url2mp3
	ok "$("$BIN_DIR/url2mp3" --version) → $BIN_DIR/url2mp3" "$("$BIN_DIR/url2mp3" --version) → $BIN_DIR/url2mp3"
}

# --- What the CLI runs: yt-dlp, deno, ffmpeg -------------------------------------------------

BREW=''
brew_install() { # FORMULA
	info "brew install $1" "brew install $1"
	"$BREW" install "$1" </dev/null || return 1
	ok "$1 (Homebrew)" "$1 (Homebrew)"
}

# yt-dlp versions are dates (2025.11.12). YouTube changes often enough that one more than three
# months old usually fails, and distribution packages lag far behind.
ytdlp_fresh() { # VERSION
	y=${1%%.*} rest=${1#*.}
	m=${rest%%.*}
	m=${m#0}
	case $y$m in *[!0-9]* | '') return 1 ;; esac
	now=$(date +%Y)
	now_m=$(date +%m)
	now_m=${now_m#0}
	[ $((now * 12 + now_m - y * 12 - m)) -le 3 ]
}

dep_ytdlp() {
	if has yt-dlp; then
		v=$(yt-dlp --version 2>/dev/null || true)
		if ytdlp_fresh "$v"; then
			ok "yt-dlp $v ($(command -v yt-dlp))" "yt-dlp $v ($(command -v yt-dlp))"
			return
		fi
		old=$(command -v yt-dlp)
		warn "yt-dlp ${v:-?} ở $old quá cũ cho YouTube, cài bản mới" \
			"yt-dlp ${v:-?} at $old is too old for YouTube: installing a current one"
		if [ -n "$BREW" ] && [ "$old" = "$("$BREW" --prefix)/bin/yt-dlp" ]; then
			"$BREW" upgrade yt-dlp </dev/null && return
		fi
	elif [ -n "$BREW" ]; then
		brew_install yt-dlp && return
	fi

	case $OS-$ARCH-$LIBC in
	Darwin-*) n=yt-dlp_macos ;;
	Linux-x86_64-gnu) n=yt-dlp_linux ;;
	Linux-aarch64-gnu) n=yt-dlp_linux_aarch64 ;;
	Linux-x86_64-musl) n=yt-dlp_musllinux ;;
	Linux-aarch64-musl) n=yt-dlp_musllinux_aarch64 ;;
	*)
		warn "Không có yt-dlp dựng sẵn cho máy này: cài bằng pipx install yt-dlp" \
			"No prebuilt yt-dlp for this machine: install it with pipx install yt-dlp"
		return
		;;
	esac
	base=https://github.com/yt-dlp/yt-dlp/releases/latest/download
	info "Tải yt-dlp ($n)" "Downloading yt-dlp ($n)"
	{ fetch "$base/SHA2-256SUMS" "$TMP/ytdlp.sums" && fetch "$base/$n" "$TMP/$n"; } ||
		die "Không tải được yt-dlp" "Couldn't download yt-dlp"
	verify_strict "$TMP/$n" "$n" "$TMP/ytdlp.sums"
	put "$TMP/$n" yt-dlp
	ok "yt-dlp $("$BIN_DIR/yt-dlp" --version 2>/dev/null) → $BIN_DIR/yt-dlp" \
		"yt-dlp $("$BIN_DIR/yt-dlp" --version 2>/dev/null) → $BIN_DIR/yt-dlp"
}

dep_deno() {
	if has deno; then
		ok "$(deno --version 2>/dev/null | head -n 1) ($(command -v deno))" \
			"$(deno --version 2>/dev/null | head -n 1) ($(command -v deno))"
		return
	fi
	if [ -n "$BREW" ]; then brew_install deno && return; fi
	case $OS-$LIBC in
	Darwin-*) triple=$ARCH-apple-darwin ;;
	Linux-gnu) triple=$ARCH-unknown-linux-gnu ;;
	*)
		warn "deno không có bản cho musl: tải YouTube có thể lỗi (yt-dlp cần deno để giải chữ ký)" \
			"deno has no musl build: YouTube may fail (yt-dlp needs deno for its signature challenge)"
		return
		;;
	esac
	n="deno-$triple.zip"
	base=https://github.com/denoland/deno/releases/latest/download
	info "Tải deno ($n)" "Downloading deno ($n)"
	{ fetch "$base/$n.sha256sum" "$TMP/deno.sums" && fetch "$base/$n" "$TMP/$n"; } ||
		die "Không tải được deno" "Couldn't download deno"
	verify_strict "$TMP/$n" "$n" "$TMP/deno.sums"
	unzip_to "$TMP/$n" "$TMP/deno" || die "Cần unzip để giải nén deno" "unzip is needed to unpack deno"
	put "$TMP/deno/deno" deno
	ok "$("$BIN_DIR/deno" --version | head -n 1) → $BIN_DIR/deno" \
		"$("$BIN_DIR/deno" --version | head -n 1) → $BIN_DIR/deno"
}

dep_ffmpeg() {
	if has ffmpeg; then
		ok "ffmpeg ($(command -v ffmpeg))" "ffmpeg ($(command -v ffmpeg))"
		return
	fi
	if [ "$OS" = Darwin ]; then
		if [ -n "$BREW" ]; then brew_install ffmpeg && return; fi
		warn "Chưa có ffmpeg. Cài Homebrew (https://brew.sh) rồi: brew install ffmpeg" \
			"ffmpeg is missing. Install Homebrew (https://brew.sh), then: brew install ffmpeg"
		return
	fi
	pm_ffmpeg && has ffmpeg && {
		ok "ffmpeg ($(command -v ffmpeg))" "ffmpeg ($(command -v ffmpeg))"
		return
	}
	static_ffmpeg
}

# ffmpeg from the distribution, if we may run it as root (sudo asks on the terminal).
pm_ffmpeg() {
	sudo=''
	if [ "$(id -u)" != 0 ]; then
		has sudo || return 1
		if ! sudo -n true 2>/dev/null; then
			can_ask || return 1
			info "Cài ffmpeg bằng trình quản lý gói, sudo sẽ hỏi mật khẩu" \
				"Installing ffmpeg with the package manager: sudo will ask for your password"
		fi
		sudo=sudo
	fi
	if has apt-get; then
		$sudo apt-get install -y -q ffmpeg </dev/null ||
			{ $sudo apt-get update -q </dev/null && $sudo apt-get install -y -q ffmpeg </dev/null; }
	elif has dnf; then
		$sudo dnf install -y ffmpeg </dev/null || $sudo dnf install -y ffmpeg-free </dev/null
	elif has pacman; then
		$sudo pacman -S --needed --noconfirm ffmpeg </dev/null
	elif has zypper; then
		$sudo zypper --non-interactive install ffmpeg </dev/null
	elif has apk; then
		$sudo apk add ffmpeg </dev/null
	else
		return 1
	fi
}

# A static build (BtbN/FFmpeg-Builds) into the bin dir, without root.
static_ffmpeg() {
	case $ARCH in
	x86_64) n=ffmpeg-master-latest-linux64-gpl ;;
	aarch64) n=ffmpeg-master-latest-linuxarm64-gpl ;;
	*)
		warn "Chưa có ffmpeg: cài bằng trình quản lý gói của máy" "ffmpeg is missing: install it with your package manager"
		return
		;;
	esac
	base=https://github.com/BtbN/FFmpeg-Builds/releases/download/latest
	info "Tải ffmpeg bản tĩnh ($n, ~65 MB)" "Downloading a static ffmpeg ($n, ~65 MB)"
	{ fetch "$base/checksums.sha256" "$TMP/ffmpeg.sums" && fetch "$base/$n.tar.xz" "$TMP/$n.tar.xz"; } ||
		die "Không tải được ffmpeg" "Couldn't download ffmpeg"
	verify_strict "$TMP/$n.tar.xz" "$n.tar.xz" "$TMP/ffmpeg.sums"
	tar -xJf "$TMP/$n.tar.xz" -C "$TMP" "$n/bin/ffmpeg" "$n/bin/ffprobe" ||
		die "Không giải nén được ffmpeg (cần xz)" "Couldn't unpack ffmpeg (xz is needed)"
	put "$TMP/$n/bin/ffmpeg" ffmpeg
	put "$TMP/$n/bin/ffprobe" ffprobe
	ok "ffmpeg → $BIN_DIR/ffmpeg" "ffmpeg → $BIN_DIR/ffmpeg"
}

install_deps() {
	if [ "$OS" = Darwin ]; then
		BREW=$(command -v brew 2>/dev/null || true)
		for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
			if [ -z "$BREW" ] && [ -x "$b" ]; then BREW=$b; fi
		done
	fi
	# What the user will have once the bin dir is on PATH.
	PATH="$BIN_DIR:$PATH"
	export PATH
	dep_ytdlp
	dep_deno
	dep_ffmpeg
	# Something earlier on PATH (an old distribution yt-dlp) would win over what we put here.
	for p in yt-dlp deno ffmpeg; do
		if [ -x "$BIN_DIR/$p" ] && [ "$(PATH=$ORIG_PATH command -v $p)" != "$BIN_DIR/$p" ] &&
			case ":$ORIG_PATH:" in *":$BIN_DIR:"*) true ;; *) false ;; esac; then
			warn "$(PATH=$ORIG_PATH command -v $p) đứng trước $BIN_DIR/$p trong PATH: hãy đưa $BIN_DIR lên đầu PATH" \
				"$(PATH=$ORIG_PATH command -v $p) comes before $BIN_DIR/$p on PATH: put $BIN_DIR first"
		fi
	done
}

# ---------------------------------------------------------------------------------------------
# PATH

NEW_SHELL=0
ensure_path() {
	case ":$ORIG_PATH:" in *":$BIN_DIR:"*) return ;; esac
	case $BIN_DIR in
	"$HOME"/*) shown="\$HOME${BIN_DIR#"$HOME"}" ;;
	*) shown=$BIN_DIR ;;
	esac
	NEW_SHELL=1
	if [ "$MODIFY_PATH" != 1 ]; then
		warn "$BIN_DIR chưa nằm trong PATH" "$BIN_DIR isn't on PATH"
		return
	fi
	case $(basename "${SHELL:-sh}") in
	zsh)
		rc="${ZDOTDIR:-$HOME}/.zshrc"
		line="export PATH=\"$shown:\$PATH\""
		;;
	bash)
		if [ "$OS" = Darwin ]; then rc="$HOME/.bash_profile"; else rc="$HOME/.bashrc"; fi
		line="export PATH=\"$shown:\$PATH\""
		;;
	fish)
		rc="$HOME/.config/fish/conf.d/url2mp3.fish"
		line="fish_add_path -g \"$BIN_DIR\""
		mkdir -p "$(dirname "$rc")"
		;;
	*)
		rc="$HOME/.profile"
		line="export PATH=\"$shown:\$PATH\""
		;;
	esac
	if ! grep -qsF "$line" "$rc"; then
		printf '\n# Added by the url2mp3 installer\n%s\n' "$line" >>"$rc"
		ok "Thêm $BIN_DIR vào PATH trong $rc" "Added $BIN_DIR to PATH in $rc"
	fi
}

# ---------------------------------------------------------------------------------------------

main() {
	WHAT=''
	VERSION=${URL2MP3_VERSION:-}
	BIN_DIR=${URL2MP3_BIN_DIR:-$HOME/.local/bin}
	DEPS=1
	MODIFY_PATH=1
	DONE_APP=''
	ORIG_PATH=$PATH
	detect_lang

	while [ $# -gt 0 ]; do
		case $1 in
		--app) WHAT=app ;;
		--cli) WHAT=cli ;;
		--all | --both) WHAT=all ;;
		--version) [ $# -ge 2 ] || die "--version cần giá trị" "--version needs a value"; VERSION=$2; shift ;;
		--version=*) VERSION=${1#*=} ;;
		--bin-dir) [ $# -ge 2 ] || die "--bin-dir cần giá trị" "--bin-dir needs a value"; BIN_DIR=$2; shift ;;
		--bin-dir=*) BIN_DIR=${1#*=} ;;
		--no-deps) DEPS=0 ;;
		--no-modify-path) MODIFY_PATH=0 ;;
		-h | --help) usage; exit 0 ;;
		*) die "Tuỳ chọn lạ: $1 (xem --help)" "Unknown option: $1 (see --help)" ;;
		esac
		shift
	done
	case $BIN_DIR in /*) ;; *) BIN_DIR="$PWD/$BIN_DIR" ;; esac

	has curl || has wget || die "Cần curl hoặc wget" "curl or wget is needed"
	has tar || die "Cần tar" "tar is needed"
	detect_platform
	choose

	TMP=$(mktemp -d 2>/dev/null || mktemp -d -t url2mp3)
	trap cleanup EXIT
	trap 'exit 130' INT TERM

	TAG=$VERSION
	if [ -z "$TAG" ]; then
		TAG=$(latest_tag) || die "Không lấy được bản mới nhất từ GitHub" "Couldn't find the latest release on GitHub"
	fi
	case $TAG in v*) ;; *) TAG="v$TAG" ;; esac
	VERSION=${TAG#v}
	BASE="https://github.com/$REPO/releases/download/$TAG"
	info "url2mp3 $VERSION ($OS $ARCH)" "url2mp3 $VERSION ($OS $ARCH)"
	release_digests >"$TMP/DIGESTS" || :
	fetch "$BASE/SHA256SUMS" "$TMP/SHA256SUMS" 2>/dev/null || : >"$TMP/SHA256SUMS"

	case $WHAT in app | all) install_app_mac ;; esac
	if [ "$WHAT" != app ]; then
		install_cli
		if [ "$DEPS" = 1 ]; then install_deps; fi
	fi
	if [ "$PUT" = 1 ]; then ensure_path; fi

	echo >&2
	ok "Xong." "Done."
	if [ -n "$DONE_APP" ]; then
		info "Mở app: Launchpad, hoặc open -a url2mp3" "Open the app from Launchpad, or: open -a url2mp3"
	fi
	if [ "$WHAT" != app ]; then
		if [ "$NEW_SHELL" = 1 ]; then
			info "Mở terminal mới (hoặc chạy: export PATH=\"$BIN_DIR:\$PATH\") rồi thử:" \
				"Open a new terminal (or run: export PATH=\"$BIN_DIR:\$PATH\"), then try:"
		else
			info "Thử:" "Try:"
		fi
		printf '      url2mp3 "never gonna give you up"\n      url2mp3 --help\n' >&2
	fi
}

main "$@"
