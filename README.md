# HiDPI 1080 2.0

Ứng dụng thanh menu cho Mac Apple Silicon (macOS 14 trở lên, đã kiểm tra trên macOS 27.2.1).
Chọn màn ngoài trong **Hồ sơ màn hình**, chọn độ phân giải và tần số quét, rồi bật HiDPI.
Khả năng tạo mode 2x, tần số và DDC/CI phụ thuộc vào máy, màn và kết nối.

- **⌃⌥⌘H** so sánh 1x/2x. **⌃⌥⌘R** về 1x và tắt tự khôi phục.
- **Phòng thử độ nét**: xem đủ bốn mép, mẫu một pixel và chữ nhỏ. **M** bật/tắt mẫu chuyển động, **Esc** thoát. Mục đầu ra báo mode macOS; dùng OSD của màn để xác nhận tín hiệu vật lý.
- **Điều khiển màn (DDC/CI)**: đọc trước độ sáng, tương phản, âm lượng và đầu vào. Mục nào không phản hồi sẽ không cho ghi. Nếu không đọc được, kiểm tra DDC/CI trong OSD và thử kết nối trực tiếp.
- **Tần số nguồn HiDPI → Tự động**: 60 Hz khi chạy pin, khi pin yếu, khi macOS báo nhiệt cao hoặc khi bật Chế độ nguồn điện thấp. Nếu cắm sạc và không có giới hạn thì dùng 100 Hz.
- **Thiết lập và hồ sơ**: xuất/nhập tệp JSON. Hồ sơ nhập chỉ là mẫu; chọn **Thử hồ sơ** để kiểm tra trên màn hiện tại. Mode mới tự hoàn tác nếu không xác nhận.

## Build và phát hành

Mở [Releases](https://github.com/1yn3r/HiDPI1080/releases/latest) để tải DMG, rồi kéo **HiDPI 1080.app** vào **Applications**.

`sh build.sh` cài vào `~/Applications`. `sh release.sh` tạo DMG và ZIP trong `dist/`.
Các script cần Apple Command Line Tools và Internet trong lần tải m1ddc đầu tiên.
Helper m1ddc dùng giấy phép MIT, có thông báo bản quyền trong `Contents/Resources`.

Mặc định build được ký ad hoc để thử cục bộ. Để phát hành ngoài máy phát triển, dùng
`SIGN_IDENTITY='Developer ID Application: …' NOTARY_PROFILE='…' sh release.sh`
với chứng chỉ và cấu hình notarytool hợp lệ. App dùng API màn hình ảo không công khai;
cần kiểm tra tương thích sau các bản cập nhật lớn của macOS.

Trong bản cài có Developer ID, **Kiểm tra bản cập nhật đã ký** kiểm tra gói `.app` mới:
cùng định danh ứng dụng, cùng nhóm ký, chữ ký hợp lệ và phiên bản tăng. Sau khi xác nhận,
thoát app và thay gói thủ công. Bản ký ad hoc không dùng được bước kiểm tra này.
