#!/usr/bin/env bash
# Build and sign the ARM64 release as a split APK set (master, arm64-v8a, xxhdpi, ko),
# from any working directory. Native code is built in Docker with the CI's pinned tools.
set -euo pipefail
cd -- "$(dirname -- "$0")"
root=$PWD
die() { echo "오류: $*" >&2; exit 1; }
step() { echo; echo "==> $*"; }

BUNDLETOOL_VERSION=1.18.3
BUNDLETOOL_SHA256=a099cfa1543f55593bc2ed16a70a7c67fe54b1747bb7301f37fdfd6d91028e29

# Versions come from the CI workflows, so there is nothing to keep in sync here.
pin() {
    local value
    value=$(sed -nE "s/^ *(- )?$2: *\"?([^\" ,]+).*/\2/p" ".github/workflows/$1" | head -n 1)
    [[ -n "$value" ]] || die "$1에서 $2 버전을 찾을 수 없음"
    echo "$value"
}
rust=$(pin flutter-build.yml RUST_VERSION)
cargo_ndk=$(pin flutter-build.yml CARGO_NDK_VERSION)
flutter_version=$(pin flutter-build.yml ANDROID_FLUTTER_VERSION)
vcpkg_commit=$(pin flutter-build.yml VCPKG_COMMIT_ID)
cargo_expand=$(pin bridge.yml CARGO_EXPAND_VERSION)
frb=$(pin bridge.yml FLUTTER_RUST_BRIDGE_VERSION)
bridge_flutter=$(pin bridge.yml flutter-version)
version=$(sed -nE 's/^version: *([^+ ]+).*/\1/p' flutter/pubspec.yaml)

source flutter/android/env.sh
[[ -d "$ANDROID_NDK_HOME" ]] || die "Android NDK 필요: $ANDROID_HOME/ndk"
tools="$ANDROID_HOME/build-tools/36.0.0"
[[ -x "$tools/apksigner" ]] || die "Android SDK Build Tools 36.0.0 필요: $tools"
if [[ -n ${JAVA_HOME:-} ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi
for cmd in java keytool cargo curl unzip git docker flutter; do
    command -v "$cmd" >/dev/null || die "$cmd 필요"
done
docker info >/dev/null 2>&1 || die "Docker 데몬에 접근할 수 없음"
[[ "$(flutter --version 2>/dev/null)" == *"Flutter $flutter_version "* ]] \
    || die "Flutter $flutter_version 필요 (mise install)"
[[ -f libs/hbb_common/Cargo.toml ]] || die "서브모듈 필요: git submodule update --init --recursive"

# Check signing first: a bad key should not surface after a long build.
[[ -s keys/.env ]] || die "서명 설정 파일 필요: keys/.env"
unset JKS_PATH JKS_PASSWORD JKS_ALIAS
source keys/.env
export -n JKS_PATH JKS_PASSWORD JKS_ALIAS
[[ -f "${JKS_PATH:-}" ]] || die "keys/.env의 JKS_PATH 확인 필요"
[[ -n "${JKS_PASSWORD:-}" ]] || die "keys/.env의 JKS_PASSWORD 확인 필요"
entries=$(JKS_PASSWORD="$JKS_PASSWORD" LC_ALL=C keytool -list -rfc \
    -keystore "$JKS_PATH" -storepass:env JKS_PASSWORD 2>/dev/null) \
    || die "키스토어를 열 수 없음. JKS_PATH와 JKS_PASSWORD 확인 필요"
if [[ -z "${JKS_ALIAS:-}" ]]; then
    JKS_ALIAS=$(sed -n 's/^Alias name: //p' <<<"$entries")
    [[ -n "$JKS_ALIAS" && "$JKS_ALIAS" != *$'\n'* ]] \
        || die "키가 하나가 아님. keys/.env에 JKS_ALIAS 지정 필요"
fi

cache="$root/build/android"
mkdir -p "$cache/home" "$cache/cargo"
tmp=$(mktemp -d "$root/build/apks.XXXXXXXX")
key_properties=
cleanup() {
    # `flutter pub get` rewrites the quoting in the lockfile even with --enforce-lockfile.
    if [[ -f "$tmp/pubspec.lock" ]]; then cp "$tmp/pubspec.lock" flutter/pubspec.lock; fi
    if [[ -n "$key_properties" ]]; then rm -f "$key_properties"; fi
    rm -rf "$tmp"
}
trap cleanup EXIT

step "빌드 이미지 준비"
image=rustdesk-android-build
docker build -t "$image" \
    --build-arg RUST="$rust" --build-arg CARGO_NDK="$cargo_ndk" \
    --build-arg CARGO_EXPAND="$cargo_expand" --build-arg FRB="$frb" \
    --build-arg FLUTTER="$bridge_flutter" - <<'DOCKERFILE'
FROM ubuntu:24.04
RUN apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    autoconf automake ca-certificates clang cmake curl g++ g++-multilib gcc-multilib git \
    libclang-dev libssl-dev libtool libva-dev linux-libc-dev llvm-dev make nasm ninja-build patch perl \
    pkg-config python3 tar unzip xz-utils zip \
    && rm -rf /var/lib/apt/lists/*
RUN git config --system --add safe.directory '*'
ENV RUSTUP_HOME=/opt/rustup PATH=/opt/cargo/bin:/opt/flutter/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
ARG RUST
RUN curl -fsSL https://sh.rustup.rs | CARGO_HOME=/opt/cargo sh -s -- -y --no-modify-path \
    --profile minimal -c rustfmt -t aarch64-linux-android --default-toolchain "$RUST"
ARG CARGO_NDK
ARG CARGO_EXPAND
ARG FRB
RUN export CARGO_HOME=/opt/cargo \
    && cargo install cargo-ndk --version "$CARGO_NDK" --locked \
    && cargo install cargo-expand --version "$CARGO_EXPAND" --locked \
    && cargo install flutter_rust_bridge_codegen --version "$FRB" --features uuid --locked \
    && rm -rf /opt/cargo/registry
ARG FLUTTER
RUN git clone --depth 1 -b "$FLUTTER" https://github.com/flutter/flutter /opt/flutter \
    && flutter --disable-analytics && flutter --version && chmod -R a+rwX /opt/flutter
DOCKERFILE

# Runs inside the container.
native() {
    set -euo pipefail
    local inputs stamp work
    if [[ ! -x "$VCPKG_ROOT/vcpkg" || "$(git -C "$VCPKG_ROOT" rev-parse HEAD)" != "$VCPKG_COMMIT" ]]; then
        [[ -d "$VCPKG_ROOT/.git" ]] || git clone https://github.com/microsoft/vcpkg "$VCPKG_ROOT"
        git -C "$VCPKG_ROOT" cat-file -e "$VCPKG_COMMIT^{commit}" 2>/dev/null \
            || git -C "$VCPKG_ROOT" fetch origin
        git -C "$VCPKG_ROOT" checkout -q "$VCPKG_COMMIT"
        "$VCPKG_ROOT/bootstrap-vcpkg.sh" -disableMetrics
    fi
    flutter/build_android_deps.sh arm64-v8a

    # The generator needs an older Flutter and a changed pubspec, so it works on a copy.
    stamp="$CACHE/bridge.sha256"
    inputs=$(sha256sum src/flutter_ffi.rs flutter/pubspec.{yaml,lock} .github/workflows/bridge.yml \
        .github/patches/flutter_3.22_bridge_pubspec.lock.diff)
    if [[ ! -f src/bridge_generated.rs || ! -f src/bridge_generated.io.rs \
        || ! -f flutter/lib/generated_bridge.dart || ! -f flutter/lib/generated_bridge.freezed.dart \
        || "$(cat "$stamp" 2>/dev/null)" != "$inputs" ]]; then
        work=$(mktemp -d)
        tar -c --exclude=./.git --exclude=./build --exclude=./target --exclude=./keys \
            --exclude=./flutter/build --exclude=./flutter/.dart_tool . | tar -x -C "$work"
        (
            cd "$work"
            sed -i 's/extended_text: 14.0.0/extended_text: 13.0.0/' flutter/pubspec.yaml
            patch -p1 < .github/patches/flutter_3.22_bridge_pubspec.lock.diff
            (cd flutter && flutter pub get --enforce-lockfile)
            flutter_rust_bridge_codegen --rust-input ./src/flutter_ffi.rs \
                --dart-output ./flutter/lib/generated_bridge.dart \
                --llvm-path "$(llvm-config --prefix)"
        )
        cp "$work"/src/bridge_generated{,.io}.rs src/
        cp "$work"/flutter/lib/generated_bridge{,.freezed}.dart flutter/lib/
        echo "$inputs" > "$stamp"
    fi

    bash -e flutter/ndk_arm64.sh
}

step "네이티브 라이브러리 빌드 (첫 실행은 오래 걸림)"
docker run --rm --init --user "$(id -u):$(id -g)" \
    -v "$root:$root" -v "$ANDROID_NDK_HOME:$ANDROID_NDK_HOME:ro" -w "$root" \
    -e HOME="$cache/home" -e CARGO_HOME="$cache/cargo" -e CACHE="$cache" \
    -e VCPKG_ROOT="$cache/vcpkg" -e VCPKG_COMMIT="$vcpkg_commit" -e VCPKG_DISABLE_METRICS=1 \
    -e ANDROID_NDK_HOME="$ANDROID_NDK_HOME" -e ANDROID_NDK_ROOT="$ANDROID_NDK_HOME" \
    "$image" bash -c "$(declare -f native); native"

llvm="$ANDROID_NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64"
jni=flutter/android/app/src/main/jniLibs/arm64-v8a
mkdir -p "$jni"
cp target/aarch64-linux-android/release/liblibrustdesk.so "$jni/librustdesk.so"
cp "$llvm/sysroot/usr/lib/aarch64-linux-android/libc++_shared.so" "$jni/"
"$llvm/bin/llvm-strip" "$jni"/*.so

step "App Bundle 빌드"
cp flutter/pubspec.lock "$tmp/pubspec.lock"
# Gradle cannot finish the bundle without a key. Keep an existing file; otherwise
# write one for this build only.
if [[ ! -e flutter/android/key.properties ]]; then
    key_properties=flutter/android/key.properties
    (
        umask 077
        esc() { printf '%s' "${1//\\/\\\\}"; }
        {
            echo "storeFile=$(esc "$(realpath "$JKS_PATH")")"
            echo "storePassword=$(esc "$JKS_PASSWORD")"
            echo "keyAlias=$(esc "$JKS_ALIAS")"
            echo "keyPassword=$(esc "$JKS_PASSWORD")"
        } > "$key_properties"
    )
fi
(
    cd flutter
    # Same heap as CI; the 1 GiB in gradle.properties is too small for AGP 8.
    export GRADLE_OPTS="${GRADLE_OPTS:-} -Dorg.gradle.jvmargs=-Xmx2g"
    flutter pub get --enforce-lockfile
    flutter build appbundle --release --target-platform android-arm64
)
aab=flutter/build/app/outputs/bundle/release/app-release.aab
[[ -f "$aab" ]] || die "AAB 확인 필요: $aab"

step "분할 APK 생성 및 서명"
bundletool="$cache/bundletool-$BUNDLETOOL_VERSION.jar"
if ! sha256sum --status -c - <<<"$BUNDLETOOL_SHA256  $bundletool" 2>/dev/null; then
    curl -fL --retry 3 -o "$tmp/bundletool.jar" \
        "https://github.com/google/bundletool/releases/download/$BUNDLETOOL_VERSION/bundletool-all-$BUNDLETOOL_VERSION.jar"
    sha256sum --status -c - <<<"$BUNDLETOOL_SHA256  $tmp/bundletool.jar" || die "bundletool 체크섬 불일치"
    mv -f "$tmp/bundletool.jar" "$bundletool"
fi
# 480 dpi is xxhdpi.
cat > "$tmp/device.json" <<'JSON'
{"supportedAbis": ["arm64-v8a"], "supportedLocales": ["ko"], "screenDensity": 480, "sdkVersion": 36}
JSON
# mktemp -d is 0700, so only this user can read the password file.
printf '%s' "$JKS_PASSWORD" > "$tmp/password"
java -jar "$bundletool" build-apks --bundle="$aab" --output="$tmp/out.apks" \
    --device-spec="$tmp/device.json" --aapt2="$tools/aapt2" \
    --ks="$JKS_PATH" --ks-key-alias="$JKS_ALIAS" \
    --ks-pass="file:$tmp/password" --key-pass="file:$tmp/password"
rm -f "$tmp/password"

unzip -q "$tmp/out.apks" -d "$tmp/apks"
shopt -s nullglob
apks=("$tmp"/apks/splits/*.apk)
names=$(for apk in "${apks[@]}"; do basename "$apk" .apk; done | sed -E 's/_[0-9]+$//' | sort | xargs)
[[ "$names" == "base-arm64_v8a base-ko base-master base-xxhdpi" ]] || die "분할 APK 구성이 다름: $names"
for apk in "${apks[@]}"; do "$tools/apksigner" verify "$apk"; done
libs=$(for apk in "${apks[@]}"; do unzip -Z1 "$apk"; done | grep '^lib/' | sort)
for lib in librustdesk libc++_shared libflutter libapp; do
    grep -qxF "lib/arm64-v8a/$lib.so" <<<"$libs" || die "$lib.so 누락"
done

out="build/rustdesk-$version-arm64-xxhdpi-ko.apks"
mv -f "$tmp/out.apks" "$out"
echo "APKS: $root/$out ($(du -h "$out" | cut -f1))"
(cd "$tmp/apks/splits" && du -h -- *.apk)
echo "설치: java -jar $bundletool install-apks --apks=$root/$out"
