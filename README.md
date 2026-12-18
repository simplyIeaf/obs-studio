<p align="center">
  <img width="128" alt="OBS Studio logo" src="https://github.com/simplyIeaf/obs-studio/blob/main/frontend/android/res/drawable/obs_icon.png">
</p>

<h1 align="center">OBS Studio</h1>

<p align="center">
  <a href="https://github.com/simplyIeaf/obs-studio/releases"><img src="https://img.shields.io/badge/Mobile-Android%2FiOS-3DDC84?logo=android&logoColor=white" alt="Download"></a>
  <a href="https://discord.com/invite/hRyxKWR6BY"><img src="https://img.shields.io/badge/Discord-join-5865F2?logo=discord&logoColor=white" alt="Join"></a>
</p>

> This is an Android/iOS port of [OBS Studio](https://github.com/obsproject/obs-studio), make sure to check out the original repository and the project is **experimental**, so expect bugs and make sure to make to report them [here](https://github.com/simplyIeaf/obs-studio/issues)

## What is OBS Studio?

OBS Studio is software designed for capturing, compositing, encoding,
recording, and streaming video content, efficiently. It's distributed under the GNU General Public License v2 (or any later version), see the accompanying COPYING file for more details.

## Building

> [!NOTE]
> Make sure you have a copy of the repository on your computer

| Target | Where you can build it |
| --- | --- |
| Android | Linux (x86_64), or Windows 10/11 inside WSL2 with Ubuntu 24.04 (on macOS, run an Ubuntu 24.04 x86_64 virtual machine or container) |
| iOS | macOS only, with Xcode installed (Windows and Linux can't build it) |

### Android

**1. Install the tools**

```bash
sudo apt-get update
sudo apt-get install -y build-essential cmake ninja-build nasm pkg-config git curl zip unzip python3 pipx openjdk-17-jdk
pipx install aqtinstall
```

**2. Install the Android tools**

Download the "Command line tools only" package from https://developer.android.com/studio#command-line-tools-only and unpack it so that `sdkmanager` ends up at `$HOME/android-sdk/cmdline-tools/latest/bin/sdkmanager`, then:

```bash
export ANDROID_HOME=$HOME/android-sdk
yes | $ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager --licenses
$ANDROID_HOME/cmdline-tools/latest/bin/sdkmanager "ndk;27.2.12479018" "platforms;android-35" "build-tools;35.0.0"
export ANDROID_SDK_ROOT=$ANDROID_HOME
export ANDROID_NDK_HOME=$ANDROID_HOME/ndk/27.2.12479018
```

**3. Install Qt 6.9.3**

```bash
aqt install-qt linux desktop 6.9.3 linux_gcc_64 -O $HOME/Qt
aqt install-qt all_os android 6.9.3 android_arm64_v8a -O $HOME/Qt
aqt install-qt all_os android 6.9.3 android_armv7 -O $HOME/Qt
aqt install-qt all_os android 6.9.3 android_x86_64 -O $HOME/Qt
aqt install-qt all_os android 6.9.3 android_x86 -O $HOME/Qt
```

**4. Build every architecture**

```bash
export QT_HOST_PATH=$HOME/Qt/6.9.3/gcc_64

build_abi() {
  export QT_ANDROID=$HOME/Qt/6.9.3/$2
  bash .github/scripts/android/build-deps.sh "$1"
  bash .github/scripts/android/build-extra-deps.sh "$1"
  bash .github/scripts/android/build-apk.sh "$1"
}

build_abi arm64-v8a android_arm64_v8a
build_abi armeabi-v7a android_armv7
build_abi x86_64 android_x86_64
build_abi x86 android_x86
```

**5. Merge them into one .APK**

```bash
export QT_ANDROID=$HOME/Qt/6.9.3/android_arm64_v8a
bash .github/scripts/android/package-apk.sh
```
The APK is signed with the debug keystore in `keystores/debug.keystore`. To sign with your own key, set `ANDROID_KEYSTORE`, `ANDROID_KEY_ALIAS` and `ANDROID_KEYSTORE_PASSWORD` before step 5.

### iOS

**1. Install the tools**

```bash
sudo xcode-select -s /Applications/Xcode_16.4.app
xcodebuild -version
brew install cmake ninja nasm pkg-config pipx
pipx install aqtinstall
```

Adjust the Xcode path if yours is named differently.

**2. Install Qt 6.9.3**

```bash
aqt install-qt mac desktop 6.9.3 clang_64 -O $HOME/Qt
aqt install-qt mac ios 6.9.3 -O $HOME/Qt
```

**3. Build**

```bash
export QT_HOST_PATH=$HOME/Qt/6.9.3/macos
export QT_IOS=$HOME/Qt/6.9.3/ios

bash .github/scripts/ios/build-deps.sh
bash .github/scripts/ios/build-extra-deps.sh
bash .github/scripts/ios/build-ipa.sh
```

### Options

- `OBS_VERSION` sets the version number and the file name, for example `OBS_VERSION=33.1.0 bash .github/scripts/ios/build-ipa.sh`. It defaults to `33.0.0`. Use the same value for every Android script.
- The scripts keep their work in `android-deps`, `android-deps-extra`, `ios-deps` and `ios-deps-extra` inside the repository. Delete a folder to force a clean rebuild of those dependencies.

Official Links
-----------

- Official Website: https://obsproject.com

- Help/Documentation/Guides: https://github.com/obsproject/obs-studio/wiki

- Forums: https://obsproject.com/forum/

- Developer/API Documentation: https://obsproject.com/docs

- Donating/backing/sponsoring: https://obsproject.com/contribute

- Bug Tracker: https://github.com/simplyIeaf/obs-studio/issues

Contributing
------------

- If you would like to help fund or sponsor the official OBS Studio project, you can do so
  via [Patreon](https://www.patreon.com/obsproject), [OpenCollective](https://opencollective.com/obsproject), or [PayPal](https://www.paypal.me/obsproject).  See our [contribute page](https://obsproject.com/contribute) for more information.

- If you wish to contribute code to the project, please make sure to
  read the coding and commit guidelines [here](https://github.com/simplyIeaf/obs-studio/blob/master/CONTRIBUTING.md)

- Code for the project follows the code style guidelines, located
  [here](https://github.com/simplyIeaf/obs-studio/blob/master/CODESTYLE.md)

- Developer/API documentation can be found [here](https://obsproject.com/docs)

- If you wish to contribute translations, you can do so by submitting a pull request [here](https://github.com/simplyIeaf/obs-studio/pulls)

- Contributors to OBS Studio and related repositories are expected to
  follow our Code of Conduct, which can be read [here](https://github.com/simplyIeaf/obs-studio/blob/master/COC.rst)

SAST Tools
----------

[PVS-Studio](https://pvs-studio.com/pvs-studio/?utm_source=website&utm_medium=github&utm_campaign=open_source) - static analyzer for C, C++, C#, and Java code.
