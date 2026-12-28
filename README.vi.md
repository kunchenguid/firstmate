<h1 align="center">firstmate</h1>
<p align="center">
  <a
    href="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
    ><img
      alt="Nền tảng"
      src="https://img.shields.io/badge/platform-macOS%20%7C%20Linux-blue?style=flat-square"
  /></a>
  <a href="https://x.com/kunchenguid"
    ><img
      alt="X"
      src="https://img.shields.io/badge/X-@kunchenguid-black?style=flat-square"
  /></a>
  <a href="https://discord.gg/Wsy2NpnZDu"
    ><img
      alt="Discord"
      src="https://img.shields.io/discord/1439901831038763092?style=flat-square&label=discord"
  /></a>
</p>

<h3 align="center">Trao đổi với một tác nhân. Bàn giao cùng cả đội.</h3>

<p align="center"><a href="README.md">English</a> · <a href="README.ar.md">العربية</a> · <a href="README.de.md">Deutsch</a> · <a href="README.es.md">Español</a> · <a href="README.fr.md">Français</a> · <a href="README.ja.md">日本語</a><br /><a href="README.ko.md">한국어</a> · <a href="README.pt-BR.md">Português (Brasil)</a> · <a href="README.ru.md">Русский</a> · <strong>Tiếng Việt</strong> · <a href="README.zh-CN.md">简体中文</a> · <a href="README.zh-Hant.md">繁體中文</a></p>

<p align="center">
  <img alt="firstmate - trao đổi với một tác nhân và bàn giao cùng cả đội" src="assets/banner.png" width="100%" />
</p>

Hãy nói với một tác nhân việc bạn muốn làm.
Tác nhân đó điều phối cả đội cho bạn, mỗi thành viên làm việc trong một cây làm việc Git riêng, sạch, rồi gửi lại các pull request sẵn sàng để bạn xem xét.

Hoạt động với Claude Code, Grok, Pi, Oh My Pi, Codex, OpenCode, Cursor và Antigravity trên macOS và Linux.

## Bắt đầu

```sh
git clone https://github.com/kunchenguid/firstmate && cd firstmate && claude
```

Bạn cần Git, GitHub CLI đã đăng nhập (`gh auth login`) và một trong các tác nhân ở trên.
Thuyền phó kiểm tra các yêu cầu còn lại và đề nghị cài đặt những gì còn thiếu khi bạn đồng ý.

Để dùng một tác nhân khác, hãy khởi chạy trong cùng thư mục: `grok --trust`, `pi` hoặc `omp`.
Pi sẽ hỏi một lần bạn có tin cậy thư mục hay không; hãy đồng ý.
Codex, OpenCode, Cursor và Antigravity đều có [lưu ý thiết lập riêng](docs/configuration.md#recommended-harnesses).

Hoặc giao việc thiết lập cho một tác nhân bạn đang dùng:

```text
Hãy sao chép https://github.com/kunchenguid/firstmate, kiểm tra xem Git và
gh đã được cài đặt và gh đã đăng nhập chưa, rồi cho tôi biết lệnh để khởi
chạy bạn trong thư mục đó.
```

## Tại sao

Chạy một tác nhân lập trình thì đơn giản.
Nhưng khi muốn làm ba việc cùng lúc, bạn phải đổi qua lại giữa các thẻ, trông chừng các phiên, sao chép ngữ cảnh giữa các kho mã và nhớ xem kiểm thử đã lỗi ở cửa sổ dòng lệnh nào.

firstmate đảo ngược cách làm đó.
Bạn trao đổi với thuyền phó, còn thuyền phó lo việc điều phối.

## Bạn nhận được gì

- **Một cuộc trò chuyện** - thuyền phó phân công, theo dõi công việc đến cùng và chỉ hỏi khi thực sự cần bạn quyết định.
- **Một đội có thể quan sát** - mỗi thành viên làm việc trong cửa sổ tmux hoặc thẻ Herdr riêng, và bạn có thể can thiệp bất cứ lúc nào.
- **Công việc không chồng chéo** - mỗi nhiệm vụ có cây làm việc [treehouse](https://github.com/kunchenguid/treehouse) riêng, nên các việc chạy song song trong cùng kho mã vẫn tách biệt.
- **Câu trả lời lẫn mã nguồn** - yêu cầu khảo sát, lập kế hoạch hay kiểm tra và nhận báo cáo bằng văn bản.
- **Chờ không tốn token** - một tập lệnh theo dõi đội và chỉ đánh thức thuyền phó khi có việc cần xử lý.
- **Tiếp tục sau khi khởi động lại** - toàn bộ trạng thái nằm trên đĩa và phiên sau tiếp tục từ đó.

## Phạm vi truy cập

- Thuyền phó đọc các dự án của bạn; các thành viên thực hiện thay đổi trong cây làm việc riêng.
- Công cụ không hợp nhất pull request khi chưa được bạn cho phép, trừ khi bạn bật `+yolo` cho dự án đó.
- Theo mặc định, mọi thứ chạy trên máy của bạn với các tác nhân và gói thuê bao bạn đã có.

Không cần cài ứng dụng: kho mã này chính là sản phẩm, một thư mục chứa hướng dẫn, kỹ năng và tập lệnh để tác nhân của bạn làm theo.

## Cách hoạt động

```
        bạn (thuyền trưởng)
                 │  yêu cầu, quyết định, «hợp nhất đi»
                 ▼
           ┌───────────┐
           │ firstmate │
           └─────┬─────┘
     ┌───────────┴───────────┐
     ▼           ▼           ▼
thành viên  thành viên  thành viên   mỗi người một cửa sổ và một cây làm việc
     │           │           │
     ▼           ▼           ▼
pull request, hợp nhất cục bộ hoặc báo cáo bằng văn bản
```

Tài liệu [kiến trúc](docs/architecture.md) trình bày về giám sát, cây làm việc, chế độ dự án, các thuyền phó cấp hai và Relay.

## Kỹ năng

| Lệnh | Kết quả |
| --- | --- |
| `/ahoy` | Tóm tắt việc đã xảy ra và hướng dẫn bạn xử lý các quyết định còn mở |
| `/bearings` | Tóm tắt ngắn tình trạng các việc đang làm |
| `/afk` | Để đội tiếp tục làm việc khi bạn vắng mặt |
| `/quiet` | Không đưa cập nhật thường lệ vào cuộc trò chuyện trong lúc bạn vẫn ở đó |
| `/stow` | Lưu những gì phiên đã học trước khi bạn đặt lại phiên |
| `/lavish-url <url>` | Biến một trang web thành bản xem để bạn ghi chú cho đội |
| `/updatefirstmate` | Cập nhật firstmate và các thuyền phó cấp hai |

Codex dùng `$` thay cho `/`.
[Tất cả tùy chọn](docs/configuration.md#built-in-skills).

## Tài liệu

- [Cấu hình](docs/configuration.md), [thuyền phó cấp hai từ xa](docs/remote-secondmates.md), [Calm](docs/calm.md), [giọng nói](docs/voice-relay.md), [cảnh báo](docs/wedge-alarm.md), [cảnh báo mức sử dụng](docs/usage-warner.md) và [nhật ký hoạt động](docs/fleet-ledger.md)
- Môi trường chạy của đội: mặc định là [tmux](docs/tmux-backend.md), có [Herdr](docs/herdr-backend.md) và các lựa chọn thử nghiệm [Zellij](docs/zellij-backend.md), [Orca](docs/orca-backend.md), [Paradev](docs/paradev-backend.md), [cmux](docs/cmux-backend.md), [Paseo](docs/paseo-backend.md), [Rex](docs/rex-backend.md), [T3 Code](docs/t3code-backend.md), [tern](docs/tern-backend.md) và [hc](docs/hc-backend.md)
- Dành cho người bảo trì: [từng trang và đối tượng đọc](docs/documentation-audiences.md)

## Đóng góp

Chúng tôi hoan nghênh các đóng góp: [CONTRIBUTING.md](CONTRIBUTING.md) hướng dẫn quy trình và cách kiểm thử.

## Giấy phép

[MIT](LICENSE)

## Lịch sử sao

<a href="https://www.star-history.com/?repos=kunchenguid%2Ffirstmate&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
   <img alt="Biểu đồ lịch sử sao" src="https://api.star-history.com/chart?repos=kunchenguid/firstmate&type=date&legend=top-left" />
 </picture>
</a>
