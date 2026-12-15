#!/usr/bin/env bash
# Dựng lại APT repository glibc trên Cloudflare R2: mirror bucket về máy, thêm
# .deb mới, sinh metadata, ký Release rồi đồng bộ ngược lại bucket.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

REPO_NAME="wizkterm-glibc"
DISTRIBUTION="glibc"
COMPONENT="stable"

DEB_DIR=""
WORK_DIR=""
BUCKET="${R2_BUCKET:-wizk-repo-glibc}"
ARCH="aarch64"
GPG_KEY_ID="${GPG_KEY_ID:-}"
PUBLIC_URL="${R2_PUBLIC_URL:-https://wizk-repo-glibc.chuong.qzz.io}"
DRY_RUN=0

usage() {
  cat <<'USAGE'
Cách dùng: publish-repo.sh --debs <thư mục .deb> --work <thư mục làm việc> [tuỳ chọn]

  --debs     Thư mục chứa các file .deb và built_gpkg_packages.txt
  --work     Thư mục nháp, sẽ được mirror từ bucket rồi đồng bộ ngược lại
  --bucket   Tên bucket R2 (mặc định $R2_BUCKET hoặc wizk-repo-glibc)
  --arch     Kiến trúc cần publish (mặc định aarch64)
  --url      URL công khai của bucket, dùng cho trang index
  --dry-run  Chỉ dựng metadata ở địa phương, không upload

Biến môi trường:
  R2_ACCESS_KEY_ID      Access key ID của R2
  R2_SECRET_ACCESS_KEY  Secret access key của R2
  R2_ENDPOINT           Endpoint S3 của R2, dạng https://<account>.r2.cloudflarestorage.com
  GPG_PASSPHRASE        Passphrase của khoá ký, dùng với --pinentry-mode loopback
  GPG_KEY_ID            Key ID dùng để ký Release
USAGE
}

while [ $# -gt 0 ]; do
  case "$1" in
    --debs) DEB_DIR="${2:-}"; shift 2 ;;
    --work) WORK_DIR="${2:-}"; shift 2 ;;
    --bucket) BUCKET="${2:-}"; shift 2 ;;
    --arch) ARCH="${2:-}"; shift 2 ;;
    --url) PUBLIC_URL="${2:-}"; shift 2 ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Tham số không hợp lệ: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ -z "$DEB_DIR" ] || [ -z "$WORK_DIR" ]; then
  echo "Thiếu tham số bắt buộc" >&2
  usage >&2
  exit 2
fi

if [ ! -d "$DEB_DIR" ]; then
  echo "Không tìm thấy thư mục .deb: $DEB_DIR" >&2
  exit 1
fi

for tool in dpkg-deb apt-ftparchive gpg gzip bzip2; do
  command -v "$tool" >/dev/null || { echo "Thiếu công cụ: $tool" >&2; exit 1; }
done

# Cấu hình rclone qua biến môi trường để không cần file cấu hình trên runner
setup_rclone_remote() {
  for var in R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_ENDPOINT; do
    if [ -z "${!var:-}" ]; then
      echo "Thiếu biến môi trường $var" >&2
      exit 1
    fi
  done

  export RCLONE_CONFIG_R2_TYPE=s3
  export RCLONE_CONFIG_R2_PROVIDER=Cloudflare
  export RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID"
  export RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY"
  export RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT"
  export RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true
}

# Chép một file .deb vào pool theo layout pool/<component>/<chữ cái>/<gói>/
# Trả về 1 nếu bỏ qua vì pool đã có bản mới hơn.
copy_deb_to_pool() {
  local deb="$1"
  local pkg_name pool_dir target new_version existing existing_version

  pkg_name="$(dpkg-deb -f "$deb" Package)"

  # Ký tự đầu của tên gói làm thư mục phân vùng; ký tự lạ gom vào "misc"
  local partition="${pkg_name:0:1}"
  [[ "$partition" =~ ^[a-z0-9]$ ]] || partition="misc"

  pool_dir="$WORK_DIR/$REPO_NAME/pool/$COMPONENT/$partition/$pkg_name"
  mkdir -p "$pool_dir"
  target="$pool_dir/$(basename "$deb")"
  new_version="$(dpkg-deb -f "$deb" Version)"

  # Trùng tên với bản đã publish: nội dung khác nghĩa là build lại cùng
  # version. Ghi nhận để upload không bị cache immutable giữ bản cũ.
  if [ -f "$target" ] && ! cmp -s "$deb" "$target"; then
    overwritten_debs+=("$REPO_NAME/pool/$COMPONENT/$partition/$pkg_name/$(basename "$deb")")
  fi

  # Bỏ bản cũ của cùng gói để pool chỉ giữ một version. Nếu pool đã có bản
  # mới hơn (hai run publish chạy lệch thứ tự) thì bỏ qua bản đang chép vào,
  # tránh hạ cấp gói trên repo.
  for existing in "$pool_dir"/*.deb; do
    [ -f "$existing" ] || continue
    [ "$(basename "$existing")" = "$(basename "$deb")" ] && continue
    existing_version="$(dpkg-deb -f "$existing" Version)"
    if dpkg --compare-versions "$existing_version" gt "$new_version"; then
      echo "    Bỏ qua $(basename "$deb"): pool đã có $(basename "$existing") mới hơn"
      skipped_newer=$((skipped_newer + 1))
      return 1
    fi
    rm -f "$existing"
  done

  cp -f "$deb" "$pool_dir/"
  pkg_count=$((pkg_count + 1))
  return 0
}

pkg_count=0
skipped_newer=0
overwritten_debs=()

if [ "$DRY_RUN" -eq 0 ]; then
  setup_rclone_remote

  echo "==> Mirror bucket r2:$BUCKET về $WORK_DIR"
  mkdir -p "$WORK_DIR"
  # Bucket là nguồn duy nhất: kéo toàn bộ pool + metadata về trước khi sửa
  rclone sync "r2:$BUCKET" "$WORK_DIR" --checksum --fast-list --stats-one-line
else
  echo "==> Chế độ dry-run: bỏ qua mirror bucket"
fi

echo "==> Sao chép .deb vào pool"
manifest="$DEB_DIR/built_gpkg_packages.txt"
if [ ! -f "$manifest" ]; then
  echo "Không có $(basename "$manifest") trong $DEB_DIR" >&2
  exit 1
fi

while read -r pkg; do
  [ -n "$pkg" ] || continue

  # Mỗi gói có thể sinh ra gói chính, gói -static và biến thể -glibc.
  for pattern in "${pkg}_*.deb" "${pkg}-static_*.deb" "${pkg}-glibc_*.deb" "${pkg}-glibc-static_*.deb"; do
    for deb in "$DEB_DIR"/$pattern; do
      [ -f "$deb" ] || continue

      deb_arch="$(dpkg-deb -f "$deb" Architecture)"
      # Gói platform-independent khai báo Architecture: all nhưng vẫn thuộc
      # binary-$ARCH của repo, nên phải nhận cả hai giá trị.
      if [ "$deb_arch" != "$ARCH" ] && [ "$deb_arch" != "all" ]; then
        echo "    Bỏ qua $(basename "$deb"): kiến trúc $deb_arch khác $ARCH"
        continue
      fi

      copy_deb_to_pool "$deb" || continue
    done
  done
done < "$manifest"

if [ "$pkg_count" -eq 0 ]; then
  if [ "$skipped_newer" -gt 0 ]; then
    echo "==> Không có gì để publish: $skipped_newer gói đã có bản mới hơn trong pool"
    exit 0
  fi
  echo "Không có gói nào được thêm vào pool" >&2
  exit 1
fi

echo "==> Sinh metadata"
repo_dir="$WORK_DIR/$REPO_NAME"

if [ ! -d "$repo_dir/pool/$COMPONENT" ]; then
  echo "Không có pool cho $REPO_NAME" >&2
  exit 1
fi

binary_dir="$repo_dir/dists/$DISTRIBUTION/$COMPONENT/binary-$ARCH"
mkdir -p "$binary_dir"

# apt-ftparchive tính Filename theo đường dẫn truyền vào, nên phải đứng ở
# gốc repo để ra dạng "pool/<component>/..."
(
  cd "$repo_dir"
  apt-ftparchive packages "pool/$COMPONENT" > "dists/$DISTRIBUTION/$COMPONENT/binary-$ARCH/Packages"
  apt-ftparchive contents "pool/$COMPONENT" > "dists/$DISTRIBUTION/Contents-$ARCH"
)

# Mọi .deb trong pool phải xuất hiện trong Packages; thiếu nghĩa là file hỏng,
# khi đó metadata sẽ sai và phải dừng ngay.
pool_deb_count="$(find "$repo_dir/pool/$COMPONENT" -name '*.deb' | wc -l | tr -d ' ')"
indexed_count="$(grep -c '^Package: ' "$binary_dir/Packages" || true)"
if [ "$pool_deb_count" != "$indexed_count" ]; then
  echo "LỖI: $REPO_NAME có $pool_deb_count file .deb nhưng Packages chỉ có $indexed_count mục" >&2
  echo "      Kiểm tra lại tính toàn vẹn của file .deb" >&2
  exit 1
fi

gzip -9 -c "$binary_dir/Packages" > "$binary_dir/Packages.gz"
bzip2 -9 -c "$binary_dir/Packages" > "$binary_dir/Packages.bz2"
gzip -9 -c "$repo_dir/dists/$DISTRIBUTION/Contents-$ARCH" > "$repo_dir/dists/$DISTRIBUTION/Contents-$ARCH.gz"

dist_dir="$repo_dir/dists/$DISTRIBUTION"
(
  cd "$dist_dir"
  apt-ftparchive \
    -o APT::FTPArchive::Release::Origin="WizkTerm" \
    -o APT::FTPArchive::Release::Label="$REPO_NAME" \
    -o APT::FTPArchive::Release::Suite="$DISTRIBUTION" \
    -o APT::FTPArchive::Release::Codename="$DISTRIBUTION" \
    -o APT::FTPArchive::Release::Architectures="$ARCH" \
    -o APT::FTPArchive::Release::Components="$COMPONENT" \
    -o APT::FTPArchive::Release::Description="$REPO_NAME APT repository" \
    release . > Release.new
  mv Release.new Release
)

# Ký Release thành InRelease và Release.gpg
sign_args=(--batch --yes --armor --detach-sign --output "$dist_dir/Release.gpg")
clear_args=(--batch --yes --clearsign --output "$dist_dir/InRelease")
if [ -n "${GPG_PASSPHRASE:-}" ]; then
  sign_args+=(--pinentry-mode loopback --passphrase "$GPG_PASSPHRASE")
  clear_args+=(--pinentry-mode loopback --passphrase "$GPG_PASSPHRASE")
fi
if [ -n "$GPG_KEY_ID" ]; then
  sign_args+=(--local-user "$GPG_KEY_ID")
  clear_args+=(--local-user "$GPG_KEY_ID")
fi

gpg "${sign_args[@]}" "$dist_dir/Release"
gpg "${clear_args[@]}" "$dist_dir/Release"

echo "    OK: $REPO_NAME ($DISTRIBUTION/$COMPONENT, $pkg_count gói mới)"

# Khoá công khai phải nằm trong bucket để client tải về cài đặt
mkdir -p "$WORK_DIR/keys"
cp -f "$REPO_ROOT/apt-keys/wizkterm.gpg" "$WORK_DIR/keys/wizkterm.gpg"

echo "==> Dựng trang index"
bash "$SCRIPT_DIR/apt-repo-index.sh" "$WORK_DIR" "$PUBLIC_URL" "$ARCH"

if [ "$DRY_RUN" -eq 1 ]; then
  echo "==> Dry-run: đã dựng $WORK_DIR, không upload"
  du -sh "$WORK_DIR"
  exit 0
fi

# Kiểm tra chữ ký và checksum trước khi đẩy lên bucket để bản hỏng không lên sóng
echo "==> Xác thực repository"
bash "$SCRIPT_DIR/verify-apt-repo.sh" "$WORK_DIR"

# Đẩy .deb trước, metadata sau: nếu metadata lên trước thì trong lúc upload
# client có thể đọc Packages trỏ tới file .deb chưa tồn tại.
#
# .deb bị build lại cùng version phải đi trước: URL không đổi nên cần ghi đè
# kèm Cache-Control revalidate, nếu không CDN và client vẫn giữ bản cũ.
# Đi trước sync để sync thấy nội dung đã trùng và bỏ qua, tránh upload 2 lần.
if [ "${#overwritten_debs[@]}" -gt 0 ]; then
  echo "==> Ghi đè ${#overwritten_debs[@]} gói trùng tên (build lại cùng version)"
  printf '    %s\n' "${overwritten_debs[@]}"
  overwrite_list="$(mktemp)"
  printf '%s\n' "${overwritten_debs[@]}" > "$overwrite_list"
  rclone copy "$WORK_DIR" "r2:$BUCKET" \
    --files-from "$overwrite_list" \
    --checksum --fast-list --stats-one-line --transfers 16 \
    --header-upload "Cache-Control: no-cache, max-age=0, must-revalidate"
  rm -f "$overwrite_list"
fi

echo "==> Đồng bộ pool lên r2:$BUCKET"
# .deb có version trong tên nên gần như không đổi nội dung: cache vĩnh viễn.
# sync xoá luôn file cũ không còn trong thư mục làm việc, nhờ vậy pool
# không giữ lại bản .deb đã bị thay thế. Index và khoá được đẩy riêng bên dưới
# để không bị cache lâu.
rclone sync "$WORK_DIR" "r2:$BUCKET" --exclude '**/dists/**' --exclude 'index.html' --exclude 'keys/**' \
  --checksum --fast-list --stats-one-line --transfers 16 \
  --header-upload "Cache-Control: public, max-age=31536000, immutable"

echo "==> Đồng bộ metadata lên r2:$BUCKET"
# Cloudflare cache theo phần mở rộng (.gz, .bz2) tới 4 giờ nếu object không
# khai báo Cache-Control, khiến client thấy InRelease mới nhưng Packages cũ.
# Metadata phải luôn revalidate để mỗi lần publish là thấy ngay.
rclone sync "$WORK_DIR/$REPO_NAME/dists" "r2:$BUCKET/$REPO_NAME/dists" \
  --checksum --fast-list --stats-one-line --transfers 16 \
  --header-upload "Cache-Control: no-cache, max-age=0, must-revalidate"

echo "==> Đẩy khoá và trang index"
rclone copy "$WORK_DIR/keys" "r2:$BUCKET/keys" \
  --checksum --stats-one-line \
  --header-upload "Cache-Control: no-cache, max-age=0, must-revalidate"
rclone copyto "$WORK_DIR/index.html" "r2:$BUCKET/index.html" \
  --stats-one-line \
  --header-upload "Cache-Control: no-cache, max-age=0, must-revalidate"

echo "==> Hoàn tất, đã thêm $pkg_count gói"
