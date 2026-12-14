#!/usr/bin/env bash
set -euo pipefail

image='eclipse-temurin:17-jdk@sha256:0a05b81b23c4695bbf6bfcd057feb642db27709891e77b97eedfd564800b4ffe'
bridge=cyt_maven
job=$(mktemp -d)
mkdir -p audit result "$job"/{input,sdk,state,source}
cp cloud-settings.gradle runtime.init.gradle "$job/input/"
test ! -S "$job/input/docker.sock"
printf '%s\n' '2f5ec507aae734af0b435f09bb4bb1a922ac5d8b963ac4c9d35e82ae5f2d7756  source.tar.gz' | sha256sum -c -
tar -xzf source.tar.gz -C "$job/source"
cp "$job/input/cloud-settings.gradle" "$job/source/source/launcher/settings.gradle"

get() {
  local url=$1 target=$2 algorithm=$3 expected=$4
  curl --proto '=https' -fLsS --max-time 150 --retry 2 "$url" -o "$target"
  printf '%s  %s\n' "$expected" "$target" | "${algorithm}sum" -c -
}
get 'https://downloads.gradle.org/distributions/gradle-8.9-bin.zip' "$job/gradle.zip" sha256 \
  d725d707bfabd4dfdc958c624003b3c80accc03f7037b5122c4b1d0ef15cecab
get 'https://dl.google.com/android/repository/platform-34-ext7_r03.zip' "$job/platform.zip" sha1 \
  1f2e9478d6a7601425ceaa553311dc43191f103d
get 'https://dl.google.com/android/repository/build-tools_r34-linux.zip' "$job/build-tools.zip" sha1 \
  d6d58e0c6925a9e4d9a541e84cd1f405c2f9d2a9
unzip -q "$job/gradle.zip" -d "$job/input"
mkdir -p "$job/sdk/platforms" "$job/sdk/build-tools"
for part in platform build-tools; do
  mkdir "$job/$part"
  unzip -q "$job/$part.zip" -d "$job/$part"
done
python3 - "$job" <<'PY'
from pathlib import Path
import shutil
import sys
root = Path(sys.argv[1])
platform, = (root / "platform").glob("*/android.jar")
tools, = (root / "build-tools").glob("*/apksigner")
shutil.move(platform.parent, root / "sdk/platforms/android-34")
shutil.move(tools.parent, root / "sdk/build-tools/34.0.0")
PY
docker pull --platform linux/amd64 "$image"
printf '%s\n' "$image" > audit/image.txt
cp "$job/source/source/launcher/settings.gradle" audit/settings.gradle
docker network create --internal --subnet 172.30.247.0/24 --gateway 172.30.247.1 \
  -o com.docker.network.bridge.name="$bridge" cyt-locked-maven
cleanup() {
  if [[ -n ${mirror_pid:-} ]]; then kill "$mirror_pid" 2>/dev/null || true; fi
  sudo iptables -D INPUT -i "$bridge" -j CYT_ONLY_MAVEN 2>/dev/null || true
  sudo iptables -F CYT_ONLY_MAVEN 2>/dev/null || true
  sudo iptables -X CYT_ONLY_MAVEN 2>/dev/null || true
  docker network rm cyt-locked-maven >/dev/null 2>&1 || true
}
trap cleanup EXIT
sudo iptables -N CYT_ONLY_MAVEN
sudo iptables -A CYT_ONLY_MAVEN -d 172.30.247.1 -p tcp --dport 18765 -j ACCEPT
sudo iptables -A CYT_ONLY_MAVEN -j DROP
sudo iptables -I INPUT 1 -i "$bridge" -j CYT_ONLY_MAVEN
python3 mirror.py 172.30.247.1 "$PWD/audit/verified-downloads.tsv" > "$job/mirror.log" 2>&1 &
mirror_pid=$!
for attempt in {1..10}; do
  if curl --max-time 2 -fsS http://172.30.247.1:18765/google/com/android/tools/build/gradle/8.5.2/gradle-8.5.2.pom -o /dev/null; then break; fi
  sleep 1
done
kill -0 "$mirror_pid"

run_gradle() {
  local net=$1
  shift
  docker run --rm --pull never --platform linux/amd64 --network "$net" --read-only \
    --cap-drop ALL --security-opt no-new-privileges --pids-limit 384 --cpus 2 \
    --user "$(id -u):$(id -g)" --tmpfs /tmp:rw,exec,nosuid,nodev,size=1g \
    --mount "type=bind,src=$job/input,dst=/input,readonly" \
    --mount "type=bind,src=$job/sdk,dst=/sdk,readonly" \
    --mount "type=bind,src=$job/source,dst=/project" \
    --mount "type=bind,src=$job/state,dst=/state" \
    --workdir /project/source/launcher -e ANDROID_HOME=/sdk -e HOME=/state \
    -e GRADLE_USER_HOME=/state/cache -e ANDROID_USER_HOME=/state/android \
    -e JAVA_TOOL_OPTIONS=-Duser.home=/state --entrypoint /bin/sh "$image" -ec '
      test ! -S /var/run/docker.sock
      if test "$1" = offline; then
        shift
        test "$(ls /sys/class/net)" = lo
      else
        shift
        awk "NR>1 && \$2==\"00000000\" {exit 1}" /proc/net/route
      fi
      exec /input/gradle-8.9/bin/gradle --no-daemon --max-workers=2 --console=plain \
        -I /input/runtime.init.gradle "$@"
    ' docker-run "$@"
}
if ! run_gradle cyt-locked-maven resolve --write-verification-metadata sha256 \
  :app:printRuntimeCoordinates :app:lintRelease :app:assembleRelease; then
  cp "$job/mirror.log" audit/maven-errors.log
  exit 1
fi
kill "$mirror_pid"
mirror_pid=
project="$job/source/source/launcher"
cp "$project/gradle/verification-metadata.xml" audit/
cp "$job/state/runtime-coordinates.txt" audit/
python3 osv-audit.py audit
run_gradle none offline --offline --dependency-verification strict \
  :app:clean :app:lintRelease :app:assembleRelease
apk="$project/app/build/outputs/apk/release/app-release.apk"
tools="$job/sdk/build-tools/34.0.0"
"$tools/apksigner" verify --verbose --print-certs "$apk" > audit/signature.txt
"$tools/aapt" dump badging "$apk" > audit/badging.txt
"$tools/aapt" dump permissions "$apk" > audit/permissions.txt
"$tools/aapt" dump xmltree "$apk" AndroidManifest.xml > audit/manifest.txt
unzip -Z1 "$apk" > audit/apk-files.txt
grep -q "^package: name='com.gathin.tvhome' versionCode='16' versionName='3.7'" audit/badging.txt
grep -q "^sdkVersion:'26'$" audit/badging.txt
if grep -Eq 'android.permission.INTERNET|application-debuggable' audit/permissions.txt audit/badging.txt; then exit 1; fi
if grep -Eq '^lib/.+\.so$' audit/apk-files.txt && ! grep -q '^lib/armeabi-v7a/' audit/apk-files.txt; then exit 1; fi
cp "$apk" result/CleanYourTV-3.7.apk
(cd result && sha256sum CleanYourTV-3.7.apk > APK.sha256)
