#!/usr/bin/env bash
set -euo pipefail

: "${ANDROID_SDK_ROOT:?ANDROID_SDK_ROOT is not set}"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
HANDOFF="${1:-$ROOT/handoff}"
VERSION="${OBS_VERSION:-$(sed -n 's/^version *= *"\(.*\)"/\1/p' "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)/version.toml" | head -n1)}"
VERSION="${VERSION:-1.0.0}"
OUTPUT="$ROOT/dist"
ABIS="arm64-v8a armeabi-v7a x86_64 x86"
SCRATCH="$ROOT/merge-scratch"

rm -rf "$SCRATCH"
mkdir -p "$SCRATCH" "$OUTPUT"

tar -C "$ROOT" -xf "$HANDOFF/project-arm64-v8a.tar"
PROJECT="$(find "$ROOT" -name obs-variant.txt -not -path "$SCRATCH/*" | head -n 1 | xargs dirname)"
test -f "$PROJECT/gradlew" || { echo "base gradle project not found" >&2; exit 1; }
RELATIVE="${PROJECT#$ROOT/}"
VARIANT="$(cat "$PROJECT/obs-variant.txt")"

for abi in $ABIS; do
	[ "$abi" = "arm64-v8a" ] && continue
	test -f "$HANDOFF/project-$abi.tar" || { echo "missing project-$abi.tar" >&2; exit 1; }
	dir="$SCRATCH/$abi"
	mkdir -p "$dir"
	tar -C "$dir" -xf "$HANDOFF/project-$abi.tar"
	other="$(find "$dir" -name obs-variant.txt | head -n 1 | xargs dirname)"
	test -d "$other/libs/$abi" || { echo "no libs for $abi" >&2; exit 1; }
	mkdir -p "$PROJECT/libs"
	rm -rf "$PROJECT/libs/$abi"
	cp -r "$other/libs/$abi" "$PROJECT/libs/$abi"
	python3 - "$PROJECT/res/values/libs.xml" "$other/res/values/libs.xml" <<'PY'
import re
import sys

base_path, other_path = sys.argv[1], sys.argv[2]
base = open(base_path, encoding="utf-8").read()
other = open(other_path, encoding="utf-8").read()

array = re.compile(r'(<array name="([^"]+)">)(.*?)(</array>)', re.S)
item = re.compile(r"<item>.*?</item>", re.S)

other_items = {m.group(2): item.findall(m.group(3)) for m in array.finditer(other)}


def merge(m):
    present = item.findall(m.group(3))
    extra = [i for i in other_items.get(m.group(2), []) if i not in present]
    if not extra:
        return m.group(0)
    indent = "        "
    body = m.group(3).rstrip()
    body += "".join("\n" + indent + i for i in extra) + "\n    "
    return m.group(1) + body + m.group(4)


open(base_path, "w", encoding="utf-8").write(array.sub(merge, base))
PY
done

ls "$PROJECT/libs"
for abi in $ABIS; do
	test -n "$(ls -A "$PROJECT/libs/$abi")" || { echo "libs/$abi is empty" >&2; exit 1; }
done

if grep -q '^qtTargetAbiList=' "$PROJECT/gradle.properties"; then
	sed -i "s|^qtTargetAbiList=.*|qtTargetAbiList=arm64-v8a,armeabi-v7a,x86_64,x86|" "$PROJECT/gradle.properties"
else
	echo "qtTargetAbiList=arm64-v8a,armeabi-v7a,x86_64,x86" >>"$PROJECT/gradle.properties"
fi

cd "$PROJECT"
for attempt in 1 2 3 4 5; do
	./gradlew --no-daemon "assemble$VARIANT" && break
	[ "$attempt" -lt 5 ] || exit 1
	sleep $((attempt * 60))
done

APK="$(find "$PROJECT/build/outputs/apk" -name '*.apk' -printf '%T@ %p\n' | sort -nr | head -n 1 | cut -d' ' -f2-)"
test -n "$APK" || { echo "no APK was produced" >&2; exit 1; }

TOOLS="$(find "$ANDROID_SDK_ROOT/build-tools" -mindepth 1 -maxdepth 1 -type d | sort -V | tail -n 1)"
FINAL="$OUTPUT/obs-studio-v$VERSION.apk"
ALIGNED="$SCRATCH/aligned.apk"
KEYSTORE="${ANDROID_KEYSTORE:-$ROOT/keystores/debug.keystore}"
KEY_ALIAS="${ANDROID_KEY_ALIAS:-androiddebugkey}"
export KEYSTORE_PASSWORD="${ANDROID_KEYSTORE_PASSWORD:-android}"

"$TOOLS/zipalign" -f -p 4 "$APK" "$ALIGNED"
"$TOOLS/apksigner" sign --ks "$KEYSTORE" --ks-key-alias "$KEY_ALIAS" --ks-pass env:KEYSTORE_PASSWORD \
	--key-pass env:KEYSTORE_PASSWORD --out "$FINAL" "$ALIGNED"
"$TOOLS/apksigner" verify "$FINAL"

CONTENTS="$(unzip -Z1 "$FINAL")"
for abi in $ABIS; do
	for entry in "lib/$abi/libobs-studio_$abi.so" "lib/$abi/libandroid-capture.so" "lib/$abi/libobs.so" \
		"lib/$abi/libobs-opengl.so" "lib/$abi/libavcodec.so"; do
		grep -Fqx "$entry" <<<"$CONTENTS" || { echo "APK is missing $entry" >&2; rm -f "$FINAL"; exit 1; }
	done
done
for entry in assets/obs/libobs/default.effect assets/obs/obs-studio/locale.ini; do
	grep -Fqx "$entry" <<<"$CONTENTS" || { echo "APK is missing $entry" >&2; rm -f "$FINAL"; exit 1; }
done

echo "$FINAL"
