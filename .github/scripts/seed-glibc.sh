#!/bin/bash
# Cài glibc thật của repo vào prefix trước khi build chế độ -s.
#
# glibc tạm mà CGCT tải từ termux-pacman mang prefix com.termux, nên loader
# của nó không tìm được thư viện dưới prefix com.wizkterm của app. Chế độ -s
# không cài dependency từ repo, vì vậy phải cài sẵn glibc đúng prefix.
set -euo pipefail

repo_url="${1:?Cần URL repo, ví dụ https://wizk-repo-glibc.chuong.qzz.io/wizkterm-glibc}"
arch="${2:-aarch64}"
prefix="${3:-/data/data/com.wizkterm/files/usr/glibc}"

packages="$(curl -fsSL "$repo_url/dists/glibc/stable/binary-$arch/Packages")"
filename="$(awk '/^Package: glibc$/{found=1} found && /^Filename: /{print $2; exit}' <<< "$packages")"
if [ -z "$filename" ]; then
	echo "Không tìm thấy gói glibc trong Packages của $repo_url" >&2
	exit 1
fi

tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT
curl -fsSL -o "$tmpdir/glibc.deb" "$repo_url/$filename"
# Giải nén giống build system: bỏ qua entry "./" để không đổi metadata của /.
ar p "$tmpdir/glibc.deb" data.tar.xz | tar xJ --no-overwrite-dir --transform='s#^.$#data#' -C /
version="$(dpkg-deb -f "$tmpdir/glibc.deb" Version)"

# Đánh dấu để termux_install_temporary_glibc() không tải đè glibc com.termux.
mkdir -p /data/data/.built-packages
printf '%s\n' "$version" > /data/data/.built-packages/glibc
touch /data/data/.built-packages/glibc-temporary-for-cgct

case "$arch" in
	aarch64) loader="$prefix/lib/ld-linux-aarch64.so.1";;
	arm) loader="$prefix/lib/ld-linux-armhf.so.3";;
	x86_64) loader="$prefix/lib/ld-linux-x86-64.so.2";;
	i686) loader="$prefix/lib/ld-linux.so.2";;
	*) echo "Không hỗ trợ kiến trúc $arch" >&2; exit 1;;
esac
if [ ! -x "$loader" ]; then
	echo "Thiếu loader của glibc: $loader" >&2
	exit 1
fi
echo "Đã cài glibc $version từ $repo_url vào $prefix"
