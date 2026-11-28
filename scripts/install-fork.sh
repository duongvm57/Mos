#!/bin/bash
# Cài bản Mos từ GitHub Release mới nhất của fork duongvm57/Mos
# (bản 4.2.1 + hỗ trợ nút bên hông cho chuột Bluetooth chỉ khai báo 3 nút).
#
# Cách dùng:  bash scripts/install-fork.sh
# Yêu cầu:    gh đã đăng nhập (gh auth login)
set -euo pipefail

REPO="duongvm57/Mos"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

echo "==> Tải bản release mới nhất từ $REPO"
gh release download -R "$REPO" -p "Mos.zip" -D "$WORK"
ditto -x -k "$WORK/Mos.zip" "$WORK"

echo "==> Thoát Mos đang chạy"
osascript -e 'quit app "Mos"' 2>/dev/null || true
sleep 2
pkill -x Mos 2>/dev/null || true

echo "==> Cài vào /Applications/Mos.app"
rm -rf /Applications/Mos.app
ditto "$WORK/Mos.app" /Applications/Mos.app
xattr -dr com.apple.quarantine /Applications/Mos.app 2>/dev/null || true

# Bản build ad-hoc có chữ ký mới mỗi lần build, quyền cũ không còn hiệu lực.
echo "==> Đặt lại quyền Accessibility và Input Monitoring của Mos"
tccutil reset Accessibility com.caldis.Mos >/dev/null || true
tccutil reset ListenEvent com.caldis.Mos >/dev/null || true

open /Applications/Mos.app
cat <<'EOF'

Xong. Còn một bước thủ công:
  System Settings → Privacy & Security → bật Mos trong cả
  "Accessibility" và "Input Monitoring" (nếu không tự hiện thì bấm + để thêm).
Mos sẽ tự nhận nút bên hông khi quyền được bật.
Lưu ý: KHÔNG bấm cập nhật trong Mos, bản chính thức sẽ ghi đè bản này.
EOF
