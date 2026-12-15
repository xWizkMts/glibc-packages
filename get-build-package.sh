#!/bin/bash
# Cài bộ script build từ wizk-packages (mang sẵn cấu hình com.wizkterm) rồi áp
# các patch riêng cho glibc. gpkg/ và repo.json của fork được giữ nguyên.
set -euo pipefail

BRANCH="master"
SRC_URL="https://github.com/xWizkMts/wizk-packages.git"
SRC_DIR="wizk-packages"

git clone --depth 1 -b "$BRANCH" --single-branch "$SRC_URL" "$SRC_DIR"

for i in build-package.sh clean.sh packages x11-packages root-packages scripts ndk-patches; do
	rm -fr "./$i"
	cp -r "./$SRC_DIR/$i" ./
done

rm -fr "$SRC_DIR"

# CGCT biên dịch cứng prefix com.termux, fork cần prefix thật của WizkTerm.
patch -p1 --batch --forward < .github/patches/0001-cgct-app-prefix.patch
