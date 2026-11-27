#!/bin/zsh
# Builds A2M's phone-side touch helper into A2M/Resources/a2m-input.jar (a dex jar run with app_process).
# Needs a JDK (Android Studio's bundled one works) and the Android SDK's build-tools + a platform.
set -e
cd "$(dirname "$0")"
SDK=${ANDROID_HOME:-$HOME/Library/Android/sdk}
JAVA_HOME=${JAVA_HOME:-"/Applications/Android Studio.app/Contents/jbr/Contents/Home"}
export PATH="$JAVA_HOME/bin:$PATH"
BT=$(ls -d "$SDK"/build-tools/* | sort -V | tail -1)
PLATFORM=$(ls -d "$SDK"/platforms/android-* | sort -V | tail -1)
rm -rf out && mkdir -p out/classes out/dex
"$JAVA_HOME/bin/javac" --release 11 -cp "$PLATFORM/android.jar" -d out/classes src/com/a2m/*.java
"$BT/d8" --release --min-api 26 --lib "$PLATFORM/android.jar" --output out/dex out/classes/com/a2m/*.class
(cd out/dex && "$JAVA_HOME/bin/jar" cfM ../a2m-input.jar classes.dex)
cp out/a2m-input.jar ../A2M/Resources/a2m-input.jar
rm -rf out
echo "Built ../A2M/Resources/a2m-input.jar"
