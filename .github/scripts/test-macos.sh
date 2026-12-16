#!/bin/sh
# Test the release backend without installing its package or touching the user's plugins.
set -eu
backend=$(mktemp -d)
trap 'rm -rf "$backend"' EXIT
(
    cd "$backend"
    version=6.2.6
    fetch() {
        curl -fsSL --retry 3 "https://github.com/radareorg/$1/releases/download/$version/$2" -o "$2"
        printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c -
    }
    pkg="radare2-arm64-$version.pkg"
    zip="r2ghidra-$version-darwin-arm-64.zip"
    fetch radare2 "$pkg" 422308973bc1eebe51e1f078e9907dd8c6fdd0858f3f995eacb2f25fdf7d0070
    fetch r2ghidra "$zip" 873c109e1b4b77021cbaef95fcc960ba83243957d522693412c2aeecc154a7f2
    pkgutil --expand-full "$pkg" r2
    unzip -q "$zip" 'plugins/*'

    # The package links /usr/local/lib. Scope the override to the r2 process.
    cat > adi-r2 <<'SH'
#!/bin/sh
base=$(dirname "$0")
export R2_PREFIX="$base/r2/Payload/usr/local"
export DYLD_LIBRARY_PATH="$R2_PREFIX/lib"
export R2_LIBR_PLUGINS="$base/plugins"
export SLEIGHHOME="$R2_LIBR_PLUGINS/r2ghidra_sleigh"
exec "$R2_PREFIX/bin/radare2" "$@"
SH
    chmod +x adi-r2
)
export ADI_R2="$backend/adi-r2"
"$ADI_R2" -v
make test
