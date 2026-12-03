#!/bin/bash
# 魔法密码探针（独立编译版）
#
# 为什么不走 probe.sh：probe.sh 会把全部 Sources 一起 swiftc 编译，语音模块
# Sources/Tools/SpeechModelStore.swift 依赖 SPM 模块 TranscribeCpp，直接 swiftc
# 会因为找不到模块/链接不到 CTranscribe 而失败（既有问题，与魔法密码无关）。
# 这里只挑本工具真正依赖的源文件，编译快、不受语音模块影响。
set -euo pipefail
cd "$(dirname "$0")/../.."
WORK=/tmp/macq-pwdprobe
rm -rf "$WORK" && mkdir -p "$WORK"
cp Scripts/uidbg/probe-password.swift "$WORK/main.swift"
xcrun swiftc -o "$WORK/probe" \
  Sources/Language.swift \
  Sources/Tools/SystemPermissions.swift \
  Sources/Tools/PasswordVault.swift \
  Sources/Tools/PasswordStore.swift \
  Sources/Tools/PasswordAutoType.swift \
  "$WORK/main.swift"
"$WORK/probe"
