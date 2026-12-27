#!/usr/bin/env bash
set -euo pipefail

project_dir=$(cd "$(dirname "$0")" && pwd)
export THEOS=${THEOS:-"$HOME/theos"}
export IDEVICE_SOURCE=${IDEVICE_SOURCE:-"$HOME/.local/share/ipados-gpu-mvp/idevice-source"}
export PATH="$HOME/.cargo/bin:$THEOS/host-tools/usr/bin:$PATH"

local_tools="${XDG_DATA_HOME:-$HOME/.local/share}/ipados-gpu-mvp"
clang_root="$local_tools/llvm20/root/usr"
lld_root="$local_tools/llvm23/root/usr"
local_clang="$clang_root/lib/llvm-20/bin/clang"
local_linker="$lld_root/lib/llvm-23/bin/ld64.lld"
if [[ -d "$THEOS/sdks/iPhoneOS27.0.sdk" && -x "$local_clang" && -x "$local_linker" ]]; then
    IOS_SDK_VERSION=${IOS_SDK_VERSION:-27.0}
    if [[ "$IOS_SDK_VERSION" == 27.* ]]; then
        IOS_CLANG=${IOS_CLANG:-"$local_clang"}
        IOS_LINKER=${IOS_LINKER:-"$local_linker"}
        export LD_LIBRARY_PATH="$lld_root/lib/x86_64-linux-gnu:$clang_root/lib/x86_64-linux-gnu${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
    fi
fi
export IOS_SDK_VERSION=${IOS_SDK_VERSION:-16.5}
export SDKROOT="$THEOS/sdks/iPhoneOS$IOS_SDK_VERSION.sdk"
test -d "$SDKROOT"
toolchain="$THEOS/toolchain/linux/iphone/bin"
rust_sdk="$THEOS/sdks/iPhoneOS16.5.sdk"
if [[ ! -d "$rust_sdk" ]]; then rust_sdk="$SDKROOT"; fi
compiler_options=()
if [[ -n "${IOS_CLANG:-}" ]]; then
    compiler_options+=("TARGET_CC=$IOS_CLANG" "TARGET_LD=$IOS_CLANG")
fi
if [[ -n "${IOS_LINKER:-}" ]]; then
    compiler_options+=("ADDITIONAL_LDFLAGS=-fuse-ld=lld --ld-path=$IOS_LINKER")
fi
export IPHONEOS_DEPLOYMENT_TARGET=17.0
export CARGO_TARGET_AARCH64_APPLE_IOS_LINKER="$toolchain/clang"
export CC_aarch64_apple_ios="$toolchain/clang"
export AR_aarch64_apple_ios="$toolchain/llvm-ar"
export CFLAGS_aarch64_apple_ios="-isysroot $rust_sdk"
export CARGO_PROFILE_RELEASE_OPT_LEVEL=1
export CARGO_PROFILE_RELEASE_LTO=false

if [[ ! -d "$IDEVICE_SOURCE/.git" ]]; then
    mkdir -p "$(dirname "$IDEVICE_SOURCE")"
    git clone --depth 1 --branch v0.1.68 https://github.com/jkcoxson/idevice.git "$IDEVICE_SOURCE"
fi
if [[ $(git -C "$IDEVICE_SOURCE" rev-parse HEAD) != d32c8189c51c2789496b0768039419c3705498c3 ]]; then
    echo "IDEVICE_SOURCE must point to an idevice v0.1.68 checkout." >&2
    exit 1
fi

install_source() {
    if ! cmp -s -- "$1" "$2"; then install -m 0644 "$1" "$2"; fi
}
install_source "$project_dir/idevice_gpu_mvp.rs" "$IDEVICE_SOURCE/ffi/src/dvt/gpu_mvp.rs"
install_source "$project_dir/frame_rate.rs" "$IDEVICE_SOURCE/ffi/src/dvt/frame_rate.rs"
install_source "$project_dir/monitor_extras.rs" "$IDEVICE_SOURCE/ffi/src/dvt/monitor_extras.rs"
install_source "$project_dir/idevice_tunnel_mvp.rs" "$IDEVICE_SOURCE/ffi/src/gpu_tunnel_mvp.rs"
if ! git -C "$IDEVICE_SOURCE" apply --reverse --check "$project_dir/idevice-dtx-archive-data.patch" 2>/dev/null; then
    if ! git -C "$IDEVICE_SOURCE" apply --reverse --check "$project_dir/idevice-dtx-binary.patch" 2>/dev/null; then
        git -C "$IDEVICE_SOURCE" apply "$project_dir/idevice-dtx-binary.patch"
    fi
    git -C "$IDEVICE_SOURCE" apply "$project_dir/idevice-dtx-archive-data.patch"
fi
if ! git -C "$IDEVICE_SOURCE" apply --reverse --check "$project_dir/idevice-dtx-sysmontap-channel.patch" 2>/dev/null; then
    git -C "$IDEVICE_SOURCE" apply "$project_dir/idevice-dtx-sysmontap-channel.patch"
fi
if ! git -C "$IDEVICE_SOURCE" apply --reverse --check "$project_dir/idevice-dtx-owned-channel.patch" 2>/dev/null; then
    git -C "$IDEVICE_SOURCE" apply "$project_dir/idevice-dtx-owned-channel.patch"
fi
if ! grep -Fxq 'mod gpu_mvp;' "$IDEVICE_SOURCE/ffi/src/dvt/mod.rs"; then
    printf '\nmod gpu_mvp;\n' >> "$IDEVICE_SOURCE/ffi/src/dvt/mod.rs"
fi
if ! grep -Fxq 'include!("gpu_tunnel_mvp.rs");' "$IDEVICE_SOURCE/ffi/src/tunnel_provider.rs"; then
    printf '\ninclude!("gpu_tunnel_mvp.rs");\n' >> "$IDEVICE_SOURCE/ffi/src/tunnel_provider.rs"
fi

(
    cd "$IDEVICE_SOURCE"
    cargo build --locked --target aarch64-apple-ios --release -p idevice-ffi \
        --no-default-features --features ring,tunnel_tcp_stack,dvt,diagnostics_relay,device_info,sysmontap
)

build_dir=$(mktemp -d /tmp/ipados-gpu-probe.XXXXXX)
trap 'rm -rf -- "$build_dir"' EXIT
cp -R "$project_dir/Makefile" "$project_dir/control" "$project_dir/main.m" \
    "$project_dir/LocalDevice.h" "$project_dir/LocalDevice.m" "$project_dir/Dashboard.h" "$project_dir/Dashboard.m" \
    "$project_dir/Telemetry.h" "$project_dir/Telemetry.m" "$project_dir/Localization.h" \
    "$project_dir/MonitorPiP.h" "$project_dir/MonitorPiP.m" "$project_dir/Processes.h" "$project_dir/Processes.m" "$project_dir/Resources" "$build_dir/"
install -D -m 0644 "$IDEVICE_SOURCE/LICENSE.txt" "$build_dir/Resources/Licenses/idevice.txt"
install -m 0644 "$project_dir/LICENSE" "$build_dir/Resources/Licenses/Device-Monitor.txt"
install -m 0644 "$project_dir/THIRD_PARTY_NOTICES.md" "$build_dir/Resources/Licenses/Third-Party-Notices.md"
(
    cd "$build_dir"
    make package FINALPACKAGE=1 "${compiler_options[@]}"
)
package=( "$build_dir"/packages/*.ipa )
unzip -t "${package[0]}"
mkdir -p "$project_dir/packages"
cp -- "${package[0]}" "$project_dir/packages/"
printf 'Created %s\n' "$project_dir/packages/${package[0]##*/}"
