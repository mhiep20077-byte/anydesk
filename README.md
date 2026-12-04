# AnyDeskHelper — iOS Jailbreak Tweak (Logos / Objective-C)

Thanh công cụ nổi (`UIWindow`) cho ứng dụng **AnyDesk iOS** (`com.philandro.anydesk` / `com.anydesk.anydesk`), hỗ trợ:
- Kéo thả tự do, tự hít sát mép trái/phải (tôn trọng Safe Area / Tai thỏ / Dynamic Island), xoay dọc/ngang tự động, thu gọn thành nút tròn `44×44` bán trong suốt.
- **Cuộn lên / Cuộn xuống (`▲ Cuộn` / `▼ Cuộn`)**: hỗ trợ bấm từng nấc lẫn **nhấn giữ liên tục**, có nút đảo chiều `⇅` (Natural vs Classic wheel).
- **Phím tắt nhanh**: `Ctrl+C`, `Ctrl+V`, `Ctrl+X`, `Ctrl+Z`, `Ctrl+A`, `Esc`, `Tab`, `Enter`, kèm nút chuyển nhanh **`⌃ Win` ↔ `⌘ Mac`** khi điều khiển máy macOS từ xa.
- **Tích hợp sẵn nút `🔍` Runtime Inspector**: dump toàn bộ view hierarchy, gesture recognizer (target + action), `UIKeyCommand` và danh sách class AnyDesk liên quan input ra `os_log` để kiểm tra/tinh chỉnh trên từng phiên bản AnyDesk cụ thể.

---

## 1. Cấu trúc thư mục

```text
anydesk-ios-tweak/
├── Makefile              # Theos Makefile (arm64 + arm64e, hỗ trợ rootless & rootful)
├── control               # Metadata gói .deb
├── AnyDeskHelper.plist   # Filter MobileSubstrate / ElleKit (Mode = Any)
├── Tweak.xm              # Toàn bộ source Logos / Objective-C (ARC)
└── README.md             # Hướng dẫn build, xem log và tìm hook riêng theo phiên bản
```

---

## 2. Cách build & cài trên Dopamine RootHide (Sileo / Filza)

### Cách A: Tự build miễn phí bằng GitHub Actions (khuyên dùng nếu đang dùng Windows, không cần Mac/WSL2)
1. Push thư mục `anydesk-ios-tweak` lên 1 repo GitHub mới (Public hay Private đều được).
2. Vào tab **Actions** -> chọn workflow **Build AnyDeskHelper (Dopamine RootHide + Dylib)** -> bấm **Run workflow** (hoặc tự chạy ngay khi push).
3. Tải artifact **`AnyDeskHelper-RootHide`** về: bên trong có sẵn file **`.deb` chuẩn RootHide (`iphoneos-arm64e`)** và file **`AnyDeskHelper-roothide.dylib`**.
4. Chuyển file `.deb` sang iPhone -> mở bằng **Filza** hoặc **Sileo** -> **Install** (không cần dùng RootHide Patcher).

### Cách B: Build cục bộ bằng RootHide Theos (macOS / WSL2 Ubuntu)
```bash
# Cài roothide/theos (chỉ làm 1 lần)
bash -c "$(curl -fsSL https://raw.githubusercontent.com/roothide/theos/master/bin/install-theos)"
git clone --depth 1 https://github.com/theos/sdks.git ~/theos/sdks

# Build bản Dopamine RootHide (.deb cài thẳng Sileo/Filza)
cd anydesk-ios-tweak
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide

# (Tùy chọn) Build Rootless hoặc Rootful:
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless
make clean package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=
```

### Lưu ý bắt buộc trên Dopamine RootHide
- Mở **RootHide Manager** -> **App List** (Blacklist) -> đảm bảo **AnyDesk KHÔNG bị bật ẩn Jailbreak (Unchecked)**. Nếu bật ẩn JB cho AnyDesk, Dopamine RootHide sẽ chặn toàn bộ tweak không cho inject vào AnyDesk.
- Sau khi cài `.deb` trong Sileo/Filza -> vuốt tắt hẳn AnyDesk (force close) rồi mở lại là thanh nổi tự hiện.

---

## 3. Cách kiểm tra log khi AnyDesk khởi chạy

Tweak sử dụng `os_log` với subsystem `com.n3on.anydeskhelper` và category `tweak` (`%{public}@` không bị ẩn `<private>`).

### Cách 1: Xem trên macOS / Linux (cắm cáp USB — dùng `libimobiledevice`)
```bash
idevicesyslog | grep -iE "AnyDeskHelper|com.n3on.anydeskhelper"
```

### Cách 2: Xem trên macOS Console.app
1. Mở **Console.app**, chọn iPhone ở cột trái, bấm **Start**.
2. Gõ vào ô tìm kiếm: `subsystem:com.n3on.anydeskhelper`.
3. Mở AnyDesk -> sẽ thấy ngay dòng:
   ```text
   [CTOR] AnyDeskHelper loaded in bundle=com.philandro.anydesk process=AnyDesk pid=...
   [INIT] ADFloatingWindow attached on scene=UIWindowScene
   ```

### Cách 3: Xem trực tiếp qua SSH trên iPhone (nếu cài `oslog` / `socat`)
```bash
ssh root@<IP_IPHONE> "oslog --predicate 'subsystem == \"com.n3on.anydeskhelper\"'"
```

---

## 4. Cơ chế gửi sự kiện Chuột / Bàn phím & Cách tìm class/method riêng của AnyDesk

AnyDesk iOS kết hợp lớp UI UIKit/Objective-C ở ngoài và core C++ (engine truyền hình ảnh + input) ở bên trong. Tweak đã cài sẵn cơ chế **3 tầng tự động**:

1. **Cuộn chuột (Mouse Wheel):**
   - **Tầng 1 (Direct Selector):** Nếu bạn điền tên selector vào `kADCustomScrollSelector` trong `Tweak.xm`, tweak gọi thẳng vào method đó.
   - **Tầng 2 (2-Finger `UIPanGestureRecognizer` Proxy — chạy mặc định):** Tự tìm `UIPanGestureRecognizer` 2 ngón đang gắn trên canvas remote của AnyDesk (hoặc bắt được ngay qua `%hook UIPanGestureRecognizer`), đọc `(target, action)` từ ivar `_targets` và bơm `ADHScrollPanProxy` (`Began -> Changed -> Ended`) y hệt thao tác lướt 2 ngón tay để cuộn chuột máy tính từ xa.
   - **Tầng 3 (Fallback):** Tự cuộn `UIScrollView` đang hiển thị hoặc gửi phím mũi tên `Up / Down`.

2. **Phím tắt (`Ctrl+C`, `Ctrl+V`, `Ctrl+Z`, ...):**
   - **Tầng 1 (Direct Selector):** Gọi `kADCustomKeySelector` nếu đã cấu hình.
   - **Tầng 2 (`UIKeyCommand`):** Quét responder chain của AnyDesk xem có `UIKeyCommand` trùng `input + modifierFlags` không để kích hoạt trực tiếp.
   - **Tầng 3 (Hardware Keyboard `UIPress` + `UIKey`):** Tạo `ADHPressProxy` + `ADHKeyProxy` (chứa `UIKeyboardHIDUsage` và `UIKeyModifierControl` / `UIKeyModifierCommand`) rồi gửi cặp `pressesBegan:withEvent:` -> 45ms -> `pressesEnded:withEvent:` vào `firstResponder` / remote canvas responder của AnyDesk.

### Nếu phiên bản AnyDesk mới đóng gói logic input riêng — cách tìm chính xác class/method:

#### Cách nhanh nhất (có sẵn trong tweak — không cần tool ngoài):
1. Kết nối vào một máy tính từ xa trên AnyDesk.
2. Mở rộng thanh nổi -> bấm nút **`🔍`**.
3. Xem output trong `idevicesyslog` / Console: tweak in sẵn:
   - `TopVC`, `FirstResp`, `Canvas` (class name thật)
   - Toàn bộ `UIGestureRecognizer` gắn trên canvas kèm `TargetClass.selectorName:`
   - Toàn bộ `UIKeyCommand` đã đăng ký
   - Danh sách các class Objective-C trong binary AnyDesk có chứa `Input`, `Key`, `Mouse`, `Scroll`, `Canvas`, `Session`, `Touch`, `Remote`.

#### Dùng `dsdump` / `class-dump` (trên binary AnyDesk đã giải mã):
```bash
# Dump header Objective-C của AnyDesk (ưu tiên dsdump trên arm64/Swift+ObjC)
dsdump --objc --verbose /path/to/AnyDesk.app/AnyDesk > anydesk_headers.txt
grep -iE "wheel|scroll|keyboard|keyEvent|mouse|pan|input|session" anydesk_headers.txt
```

#### Dùng `Cycript` (gắn live vào tiến trình đang chạy trên iPhone):
```bash
cycript -p AnyDesk
# Xem cây view hiện tại
cy# UIApp.keyWindow.recursiveDescription().toString()
# Liệt kê method của view/controller đang quản lý màn hình remote
cy# function printMethods(cls) { var c = new new Type("I"); var m = class_copyMethodList(cls, c); var out = []; for (var i = 0; i < *c; i++) out.push(sel_getName(method_getName(m[i]))); return out; }
cy# printMethods(UIApp.keyWindow.rootViewController.presentedViewController.class)
```

#### Dùng `LLDB` (gắn breakpoint trực tiếp khi bạn tự cuộn 2 ngón hoặc bấm phím trong AnyDesk):
```bash
# Trên iPhone
debugserver *:1234 -a AnyDesk

# Trên máy Mac / PC chạy lldb
lldb
(lldb) process connect connect://<IP_IPHONE>:1234
# Đặt breakpoint theo tên hàm nghi vấn để xem đúng tham số AnyDesk truyền khi cuộn / gửi phím
(lldb) rb scroll|wheel|mouse|keyEvent -s AnyDesk
(lldb) continue
# Khi breakpoint dừng lại, in đối tượng nhận (x0), selector (x1) và tham số (x2, x3):
(lldb) po $x0
(lldb) p (char *)sel_getName($x1)
(lldb) bt
```

Sau khi tìm được đúng selector nội bộ (ví dụ `-[ADRemoteSessionViewController sendMouseWheel:]`), chỉ cần điền vào đầu file `Tweak.xm`:
```objc
static NSString *const kADCustomScrollSelector = @"sendMouseWheel:";
static NSString *const kADCustomKeySelector    = @"sendKeyCode:modifiers:pressed:";
```
rồi `make clean package install` lại là xong.
