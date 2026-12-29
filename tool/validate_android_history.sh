#!/usr/bin/env bash
# Exercise the actual Android SQLite classes without installing an app or
# opening the selected folder. Uses the Kotlin command-line distribution.
set -euo pipefail

if [[ $# != 1 || -z $1 ]]; then
    echo 'Usage: tool/validate_android_history.sh <android-serial>' >&2
    exit 2
fi
serial=$1
cd "$(dirname "$0")/.."
sdk=${ANDROID_SDK_ROOT:-${ANDROID_HOME:-}}
if [[ -z $sdk && -f android/local.properties ]]; then
    sdk=$(sed -n 's/^sdk.dir=//p' android/local.properties)
fi
android_jar="$sdk/platforms/android-36/android.jar"
d8="$sdk/build-tools/36.0.0/d8"
if [[ ! -f $android_jar || ! -x $d8 ]]; then
    echo 'Android SDK platform 36 and build tools 36.0.0 are required.' >&2
    exit 2
fi
if [[ -z ${KOTLIN_HOME:-} ]]; then
    compiler=$(command -v kotlinc) || {
        echo 'Set KOTLIN_HOME or add kotlinc to PATH.' >&2
        exit 2
    }
    KOTLIN_HOME=$(dirname "$(dirname "$(realpath "$compiler")")")
fi

src=android/app/src/main/kotlin/dev/opensourceglasses/even_g2_r1_poc
work=$(mktemp -d "${TMPDIR:-/tmp}/workbench-history.XXXXXXXX")
remote=
phone() { adb -s "$serial" "$@"; }
cleanup() {
    if [[ $remote =~ ^/data/local/tmp/wb-history\.[a-zA-Z0-9]+$ ]]; then
        phone shell "cd '$remote' && unlink history.jar && cd .. && rmdir '$remote'" || true
    fi
    for file in "$work/classes.jar" "$work/history.jar"; do
        if [[ -f $file ]]; then unlink "$file"; fi
    done
    rmdir "$work"
}
trap cleanup EXIT
"$KOTLIN_HOME/bin/kotlinc" -no-stdlib -jvm-target 17 \
    -classpath "$KOTLIN_HOME/lib/kotlin-stdlib.jar:$android_jar" \
    -d "$work/classes.jar" "$src/SharedDocumentIndex.kt" \
    "$src/SharedHistoryCache.kt" tool/validate_android_history.kt
"$d8" --min-api 27 --lib "$android_jar" --output "$work/history.jar" \
    "$work/classes.jar" "$KOTLIN_HOME/lib/kotlin-stdlib.jar"

remote=$(phone shell 'mktemp -d /data/local/tmp/wb-history.XXXXXXXX' | tr -d '\r')
[[ $remote =~ ^/data/local/tmp/wb-history\.[a-zA-Z0-9]+$ ]] || exit 1
phone push "$work/history.jar" "$remote/history.jar" >/dev/null
phone shell "cd '$remote' && chmod 444 history.jar && CLASSPATH='$remote/history.jar' \
    app_process /system/bin dev.opensourceglasses.even_g2_r1_poc.ValidateHistory '$remote'"
