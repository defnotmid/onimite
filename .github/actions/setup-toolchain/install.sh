#!/usr/bin/env bash
# Installs the onimite toolchain on a CI runner. Called by action.yml, one
# subcommand per cached piece:
#
#   install.sh odin    Odin release + the vendor C libraries that ship as source
#                      (Box2D's is fetched from GitHub on Linux)
#   install.sh lua     Lua static library built from source (macOS)
#   install.sh env     exports ODIN_ROOT, PATH and the linker flags
#
# Inputs (environment): TOOLS_DIR, ODIN_VERSION, LUA_VERSION, LUA_SHA256. Also runnable locally with GITHUB_ENV / GITHUB_PATH pointed at
# scratch files.
set -euo pipefail

: "${TOOLS_DIR:?}"
os=$(uname -s)
case "$os" in
	Linux) platform=linux ;;
	Darwin) platform=macos ;;
	MINGW* | MSYS* | CYGWIN*) platform=windows ;;
	*) echo "unsupported OS: $os" >&2; exit 1 ;;
esac
case "$(uname -m)" in
	arm64 | aarch64) arch=arm64 ;;
	*) arch=amd64 ;;
esac
odin_dir="$TOOLS_DIR/odin"
lua_dir="$TOOLS_DIR/lua"
# Matches Odin's default -minimum-os-version, so every static library links
# without version-mismatch warnings (a release builds for macOS 15, above it).
if [ "$platform" = macos ]; then
	export MACOSX_DEPLOYMENT_TARGET=11.0
fi
jobs=$(getconf _NPROCESSORS_ONLN 2>/dev/null || echo 4)

# Moves the contents of an archive's single top-level directory into $2.
extract_into() {
	local archive="$1" dest="$2" tmp
	tmp=$(mktemp -d)
	case "$archive" in
		*.zip) 7z x -y -bd -o"$tmp" "$archive" >/dev/null ;;
		*) tar -xzf "$archive" -C "$tmp" ;;
	esac
	mkdir -p "$dest"
	local top=("$tmp"/*)
	if [ "${#top[@]}" -eq 1 ] && [ -d "${top[0]}" ]; then
		cp -R "${top[0]}"/. "$dest"/
	else
		cp -R "$tmp"/. "$dest"/
	fi
	rm -rf "${tmp:?}"
}

install_odin() {
	: "${ODIN_VERSION:?}"
	local ext=tar.gz
	[ "$platform" = windows ] && ext=zip
	local asset="odin-$platform-$arch-$ODIN_VERSION.$ext"
	local dl
	dl=$(mktemp -d)
	echo "Downloading $asset"
	curl -fsSL --retry 3 -o "$dl/$asset" "https://github.com/odin-lang/Odin/releases/download/$ODIN_VERSION/$asset"
	rm -rf "${odin_dir:?}"
	extract_into "$dl/$asset" "$odin_dir"
	rm -rf "${dl:?}"

	# vendor:box2d ships as C source on Linux; the macOS and Windows releases
	# have it prebuilt. ODIN_ROOT must point here: the script otherwise builds
	# into whatever ODIN_ROOT the environment already has.
	if [ "$platform" = linux ]; then
		export ODIN_ROOT="$odin_dir"
		# Fetches Box2D's source and builds it with cc; its trailing WASM
		# build fails without a WASM toolchain, which the script tolerates.
		bash "$odin_dir/vendor/box2d/build_box2d.sh"
	fi
	"$odin_dir/odin" version
}

# vendor:lua/5.4 links `system:lua5.4` on macOS. A static liblua5.4.a alone in
# its directory makes -llua5.4 pick it, so the binary carries Lua and needs
# no Homebrew keg at run time.
install_lua() {
	: "${LUA_VERSION:?}" "${LUA_SHA256:?}"
	local src
	src=$(mktemp -d)
	curl -fsSL --retry 3 -o "$src/lua.tar.gz" "https://www.lua.org/ftp/lua-$LUA_VERSION.tar.gz"
	echo "$LUA_SHA256  $src/lua.tar.gz" | shasum -a 256 -c -
	tar -xzf "$src/lua.tar.gz" -C "$src"
	make -C "$src/lua-$LUA_VERSION/src" liblua.a \
		SYSCFLAGS="-DLUA_USE_MACOSX -mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET" >/dev/null
	rm -rf "${lua_dir:?}"
	mkdir -p "$lua_dir/lib"
	cp "$src/lua-$LUA_VERSION/src/liblua.a" "$lua_dir/lib/liblua5.4.a"
	rm -rf "${src:?}"
}

# Exports for later steps:
#   ODIN_ROOT, PATH       the pinned Odin
#   ONIMITE_LDFLAGS       -extra-linker-flags for a release link (search paths only)
#   ONIMITE_TEST_LDFLAGS  the same, for tests
export_env() {
	local root="$odin_dir" ldflags="" testflags=""
	case "$platform" in
		linux) ;;
		macos)
			ldflags="-L$lua_dir/lib"
			testflags="$ldflags"
			;;
		windows)
			# Odin ships lua54.dll; tests find it on PATH.
			root=$(cygpath -w "$odin_dir")
			cygpath -w "$odin_dir/vendor/lua/5.4/windows" >>"$GITHUB_PATH"
			;;
	esac
	if [ "$platform" = windows ]; then
		cygpath -w "$odin_dir" >>"$GITHUB_PATH"
	else
		echo "$odin_dir" >>"$GITHUB_PATH"
	fi
	if [ "$platform" = macos ]; then
		# Odin links through `clang` with -L/usr/local/lib, -L/opt/homebrew/lib
		# and -L/opt/local/lib ahead of -extra-linker-flags, so a Mac with
		# Homebrew's Lua would link it instead of the pinned one
		# (seen on a developer Mac). This clang drops the three paths. Added
		# last to GITHUB_PATH, it comes first on PATH.
		mkdir -p "$TOOLS_DIR/bin"
		cat >"$TOOLS_DIR/bin/clang" <<'WRAP'
#!/bin/sh
for a; do
	shift
	case "$a" in
	-L/usr/local/lib | -L/opt/homebrew/lib | -L/opt/local/lib) ;;
	*) set -- "$@" "$a" ;;
	esac
done
exec /usr/bin/clang "$@"
WRAP
		chmod +x "$TOOLS_DIR/bin/clang"
		echo "$TOOLS_DIR/bin" >>"$GITHUB_PATH"
	fi
	{
		echo "ODIN_ROOT=$root"
		echo "ONIMITE_LDFLAGS=$ldflags"
		echo "ONIMITE_TEST_LDFLAGS=$testflags"
		if [ "$platform" = macos ]; then
			echo "MACOSX_DEPLOYMENT_TARGET=$MACOSX_DEPLOYMENT_TARGET"
		fi
	} >>"$GITHUB_ENV"
}

case "${1:-}" in
	odin) install_odin ;;
	lua) install_lua ;;
	env) export_env ;;
	*) echo "usage: $0 odin|lua|env" >&2; exit 2 ;;
esac
