#!/usr/bin/env bash
# Build vscode-gradle's gradle-language-server (used by gradle_ls for Groovy
# build.gradle files). Run by lazy.nvim from the plugin directory.
# The Gradle build needs JDK 17 or 21; find one on macOS or Linux.
set -euo pipefail

java_major() {
  "$1/bin/java" -version 2>&1 | sed -n 's/.* version "\([0-9][0-9]*\).*/\1/p' | head -1
}

candidates=()
[ -n "${JAVA_HOME:-}" ] && candidates+=("$JAVA_HOME")
if [ -x /usr/libexec/java_home ]; then # macOS
  for v in 21 17; do
    h=$(/usr/libexec/java_home -v "$v" 2>/dev/null || true)
    [ -n "$h" ] && candidates+=("$h")
  done
fi
candidates+=(
  /opt/homebrew/opt/openjdk@21/libexec/openjdk.jdk/Contents/Home
  /opt/homebrew/opt/openjdk@17/libexec/openjdk.jdk/Contents/Home
)
for dir in /usr/lib/jvm/java-21-* /usr/lib/jvm/java-17-* \
           "$HOME"/.sdkman/candidates/java/21* "$HOME"/.sdkman/candidates/java/17*; do
  [ -d "$dir" ] && candidates+=("$dir")
done

JAVA_HOME=""
for home in "${candidates[@]}"; do
  [ -x "$home/bin/java" ] || continue
  case "$(java_major "$home")" in
    21 | 17) JAVA_HOME=$home; break ;;
  esac
done

if [ -z "$JAVA_HOME" ]; then
  echo "vscode-gradle needs JDK 21 or 17 to build (e.g. 'brew install openjdk@21' or your distro's java-21-openjdk)" >&2
  exit 1
fi

echo "Building gradle-language-server with $JAVA_HOME"
export JAVA_HOME
./gradlew :gradle-language-server:installDist
