#!/usr/bin/env bash
# Build and sign the ARM64 release as one installable APK with only xxhdpi and ko
# resources (plus the defaults), from any working directory.
# build-apks.sh does the build and checks; this repackages its App Bundle.
set -euo pipefail
cd -- "$(dirname -- "$0")"
die() { echo "오류: $*" >&2; exit 1; }

./build-apks.sh

source flutter/android/env.sh
tools="$ANDROID_HOME/build-tools/36.0.0"
if [[ -n ${JAVA_HOME:-} ]]; then export PATH="$JAVA_HOME/bin:$PATH"; fi
version=$(sed -nE 's/^version: *([^+ ]+).*/\1/p' flutter/pubspec.yaml)
bundletool="build/android/bundletool-$(sed -n 's/^BUNDLETOOL_VERSION=//p' build-apks.sh).jar"
aab=flutter/build/app/outputs/bundle/release/app-release.aab

tmp=$(mktemp -d build/apk.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT

echo; echo "==> 단일 APK 생성 및 서명"
java -jar "$bundletool" build-apks --mode=universal --bundle="$aab" \
    --output="$tmp/universal.apks" --aapt2="$tools/aapt2"
unzip -q "$tmp/universal.apks" universal.apk -d "$tmp"
# A universal APK has every density and language, so drop the others here.
"$tools/aapt2" optimize --target-densities xxhdpi -c ko \
    -o "$tmp/filtered.apk" "$tmp/universal.apk"
"$tools/zipalign" -P 16 4 "$tmp/filtered.apk" "$tmp/aligned.apk"
(
    unset JKS_PATH JKS_PASSWORD JKS_ALIAS
    source keys/.env
    export JKS_PASSWORD
    args=()
    if [[ -n "${JKS_ALIAS:-}" ]]; then args+=(--ks-key-alias "$JKS_ALIAS"); fi
    "$tools/apksigner" sign --ks "$JKS_PATH" --ks-pass env:JKS_PASSWORD \
        "${args[@]}" --out "$tmp/signed.apk" "$tmp/aligned.apk"
)
"$tools/apksigner" verify "$tmp/signed.apk"

badging=$("$tools/aapt2" dump badging "$tmp/signed.apk")
grep -qx "native-code: 'arm64-v8a'" <<<"$badging" || die "ABI가 arm64-v8a만이 아님"
locales=$(sed -n "s/^locales: //p" <<<"$badging")
[[ "$locales" == "'--_--' 'ko'" ]] || die "언어 구성이 다름: $locales"

out="build/rustdesk-$version-arm64-xxhdpi-ko.apk"
mv -f "$tmp/signed.apk" "$out"
echo "APK: $PWD/$out ($(du -h "$out" | cut -f1))"
echo "설치: adb install -r $PWD/$out"
