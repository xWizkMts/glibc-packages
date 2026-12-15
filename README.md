# Glibc packages for WizkTerm

Bộ recipe glibc cho WizkTerm, fork từ [termux/glibc-packages](https://github.com/termux/glibc-packages).

- Recipe: `gpkg/`
- Script build: lấy từ [xWizkMts/wizk-packages](https://github.com/xWizkMts/wizk-packages) qua `get-build-package.sh`, sau đó áp các patch trong `.github/patches/`
- Repo phát hành: <https://wizk-repo-glibc.chuong.qzz.io/wizkterm-glibc> (Cloudflare R2)

## Cài đặt

```
mkdir -p "$PREFIX/etc/apt/sources.list.d" "$PREFIX/etc/apt/trusted.gpg.d"

curl -fsSL https://wizk-repo-glibc.chuong.qzz.io/keys/wizkterm.gpg \
  -o "$PREFIX/etc/apt/trusted.gpg.d/wizkterm.gpg"

echo "deb [signed-by=$PREFIX/etc/apt/trusted.gpg.d/wizkterm.gpg] https://wizk-repo-glibc.chuong.qzz.io/wizkterm-glibc glibc stable" \
  > "$PREFIX/etc/apt/sources.list.d/wizkterm-glibc.list"

pkg update
```

Gói glibc có hậu tố `-glibc` (ví dụ `coreutils-glibc`); riêng `glibc`, `glibc32` và `glibc-runner` giữ nguyên tên.

## Build và phát hành

Workflow `Build gpkg` build kiến trúc `aarch64` bằng image CGCT rồi publish lên R2:

- Push thay đổi trong `gpkg/` lên `main`: build các gói thay đổi và publish.
- `workflow_dispatch`: truyền danh sách gói cần build; bật `seed` khi repo còn trống để build không kiểm tra dependency.

Khi sửa recipe, giữ nguyên các patch trong `.github/patches/` để script build lấy từ wizk-packages dùng đúng prefix của WizkTerm.
