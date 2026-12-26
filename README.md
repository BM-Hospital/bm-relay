# BM Relay

Ứng dụng desktop cho các coding agent, viết bằng Zig trên
[myzig](../../projects/myzig): giao diện native vẽ bằng GPU, không dùng
webview. Chạy được mọi agent hỗ trợ [ACP](https://agentclientprotocol.com):
Claude Code, Codex, Gemini CLI, OpenCode, pi hoặc agent của riêng bạn.

![BM Relay](docs/screenshot.png)

## Chạy thử

Cần Zig 0.17.0 và myzig tại `D:\projects\myzig`.

```sh
zig build run                          # mở ứng dụng
zig build run -- <thư-mục> -p "..."    # mở trên một thư mục, gửi prompt đầu
zig build test                         # chạy test
myzig build                            # bản release kèm icon và bộ cài
```

## Cài đặt

Chạy `BM Relay Setup <version> x86_64.exe` (hoặc giải nén bản
portable). Bộ cài chưa ký số: SmartScreen hỏi thì chọn More info → Run anyway.
Máy cần có:

- Node.js, cho các agent chạy bằng `npx`
- CLI của agent đã đăng nhập một lần (bảng dưới)
- git, cho bảng thay đổi và khôi phục file theo lượt

## Agent

Cấu hình trong Settings → Agents. Mặc định:

| Agent | Lệnh | Đăng nhập bằng |
|---|---|---|
| Claude Code | `npx -y @agentclientprotocol/claude-agent-acp` | `claude` |
| Codex | `npx -y @agentclientprotocol/codex-acp` | `codex login` |
| Gemini CLI | `gemini --experimental-acp` | `gemini` |
| pi | `npx -y pi-acp` | `pi auth` |
| OpenCode | `opencode acp` | `opencode auth` |

Thử không cần tài khoản: thêm agent giả `node tools/mock-acp.mjs`.
`BM_RELAY_STATE=<file>` chạy với file state khác (mặc định
`%APPDATA%\bm-relay\state.json`).

## Tính năng

- Sidebar thư mục và session, trang Home, tab History đọc lại session cũ
  của agent (kể cả từ CLI)
- Câu trả lời Markdown stream trực tiếp, code tô màu, work log, kế hoạch,
  subagent
- Phê duyệt có diff xem trước; Retry, Edit, Copy cho từng prompt
- Composer: `@` chọn file, `/` skill và lệnh, hàng đợi prompt; đính kèm
  nhiều file bằng nút +, kéo thả từ Explorer hoặc Ctrl+V file đã copy (ảnh
  gửi kèm, file khác gửi dạng `resource_link` để agent tự đọc)
- Chọn model, chế độ phân quyền, mức suy nghĩ, context đã dùng
- Chuyển nhánh git; bảng thay đổi (diff, stage, discard)
- Khôi phục file về trước bất kỳ lượt nào, kể cả sau khi đóng app: "Restore
  files to before this" dưới lượt đó liệt kê file sẽ đổi (file bạn sửa sau
  agent được đánh dấu), và có Undo. Chỉ với thư mục là gốc một repo git; giữ
  30 ngày trong `refs/bm-relay/`, không hiện trong `git log`, không đụng tới
  phần đã stage. File trên 20 MB và file git bỏ qua thì không khôi phục;
  repo có filter riêng trong `.git/config` (như git-crypt) thì không có
  tính năng này
- Command palette (Ctrl+K), chia đôi màn hình, lưu trữ và xóa session
- Chuột phải session: mở thư mục dự án, hoặc mở Explorer tại file lịch sử
  của session (Claude Code, Codex)
- Lịch sử dài mở nhanh (chỉ vẽ phần đang hiện); cuộn lên thì có nút ↓ về
  tin mới nhất
- Bấm vào ảnh (trong prompt, câu trả lời, ô soạn) để xem ảnh lớn
- Crash thì báo lỗi và ghi `crash.log` cạnh file state, lần mở sau báo lại
- Settings → Storage: dọn session cũ của Claude Code, Codex, OpenCode
- Giao diện sáng/tối, màu nhấn, cỡ chữ; MCP server, skill, mức sử dụng
- Diff gập các đoạn không đổi; đọc file và tìm kiếm không cần hỏi (tắt được
  trong Settings → Behaviour); "Always allow" cho sửa file, xóa, lệnh, web
- Hiệu ứng tuyết trên ô soạn (đổi màu hoặc tắt trong Settings)
- Đổi sang agent khác trong menu model giữa chừng: session mới trên agent đó
  mang theo hội thoại (prompt, câu trả lời, mỗi lệnh một dòng; giữ các lượt
  mới nhất, khoảng 12k token), gửi kèm tin nhắn đầu; bấm × để bỏ
- Hết quota (Claude Code "You've hit your limit · resets 3pm", Codex "try
  again in 2 hours"): nút "Continue after reset" gửi "continue" một giây sau
  giờ reset; nút + có "Send in 30 minutes / 1 hour / 3 hours / tomorrow at
  9:00" để hẹn giờ gửi bản nháp. Đang có lượt chạy thì tin hẹn vào hàng đợi.
  Đóng app thì tin hẹn vẫn còn; tin đã lỡ giờ hiện "Missed…" chờ bạn bấm
  Send now, không tự gửi
- Mỗi session giữ bản nháp riêng, đóng app mở lại vẫn còn (trong
  `state-drafts.json` cạnh file state). Ảnh dán vào thì không lưu
- Git app tự chạy (trạng thái, diff…) không chạy chương trình do
  `.git/config` của repo chỉ định (fsmonitor, filter, external diff, hook);
  việc bạn bấm (stage, đổi nhánh, fetch) thì vẫn dùng như trong terminal
- Fork: nút nhánh dưới câu trả lời mở session mới mang hội thoại đến đó;
  trên prompt cũ, "Edit in a new session" đưa prompt vào ô soạn của session
  mới, session gốc giữ nguyên
- ↑/↓ trong ô soạn trống gọi lại prompt đã gửi; Ctrl+1–9 mở session thứ N
  của thư mục, Ctrl+Shift+[ / ] session trước/sau; Ctrl+J tới session đang
  cần bạn (chờ trả lời, rồi bị lỗi, rồi vừa xong); chuột phải session →
  "Copy as Markdown" chép cả hội thoại
- Máy không tự ngủ khi agent đang làm hoặc có tin hẹn giờ gửi; tắt được ở
  Settings → Behaviour
- Settings → Running agents: agent nào đang chạy, của session nào, bao nhiêu
  tiến trình, CPU, RAM; Stop tắt agent mà giữ lịch sử, tin nhắn sau tự bật
  lại. Tắt được agent chạy sẵn cho session kế tiếp ("Keep one agent ready")
- Session không xem tới 10 phút thì agent của nó tự tắt để trả RAM; mở lại là
  nối tiếp. Session có lệnh, subagent hay hẹn giờ chạy nền thì giữ nguyên
- Settings → Prompts: lưu prompt hay dùng, gõ `/tên` trong ô soạn để chèn;
  giới hạn được theo thư mục hoặc agent. Nút + → "Save as a prompt…" lưu
  bản nháp đang soạn

## Super Agent

Sidebar có hai tab: **Chat** là các session như trên, **Super Agent** là
các lead session. Lead là một agent được giao việc cho các agent khác trên
máy: Claude Code, Codex, Gemini, OpenCode, fx và các bot.

Cách dùng: mở tab Super Agent (hoặc **Lead** cạnh một agent trong
Agents & bots), rồi viết yêu cầu như giao cho trưởng nhóm. Nên nói rõ ai
làm việc gì, việc nào song song, việc nào "sau khi … xong", việc nào chỉ
đọc, và xong thì tự merge hay chờ bạn duyệt. Ví dụ:

```
1. Codex sửa bug login: sai 3 lần bị khoá vĩnh viễn, đúng ra chỉ 15 phút.
2. Sau khi Codex xong, Reviewer review nhánh đó và chạy test (chỉ đọc).
3. Review ổn thì merge, có lỗi thì gửi lại Codex sửa.
```

- Mỗi task là một session riêng, nằm dưới lead trong sidebar. Dải task
  trên ô soạn cho biết ai đang làm gì; bấm vào bước trong timeline để xem
  task bên phải. Task xin quyền thì card hiện ngay trong session lead.
- Giao việc xong lead kết thúc lượt, không ngồi chờ: task nào xong thì báo
  cáo tự gửi về và lead làm tiếp. Trong lúc đó vẫn chat với lead được. Task
  bạn tự tắt thì không đánh thức lead, chỉ được kể kèm ở tin nhắn sau của
  bạn. Lead tự chạy quá 10 lượt liên tiếp mà bạn không nhắn gì thì app hỏi
  trước khi cho chạy tiếp.
- Task có thể sửa file chạy trong **git worktree riêng**, trên nhánh
  `relay/t<N>-…`, từ commit gần nhất (thay đổi chưa commit không có trong
  đó). Xong thì app commit phần còn lại, đếm file đổi (+/−) và gửi kèm
  báo cáo cho lead. **Merge** đưa nhánh vào thư mục, **Discard** bỏ đi.
- Tối đa 3 task chạy cùng lúc; task có thể giao tiếp một cấp nữa. Task
  được lưu qua lần khởi động lại.
- Settings → Behaviour: cho task trong worktree chạy không cần hỏi (mặc
  định tắt), thời gian tối đa một task (mặc định 30 phút, không tính lúc
  chờ bạn duyệt).

Bên dưới, app chạy một MCP server cục bộ (127.0.0.1, token riêng cho mỗi
lead) với các tool `list_agents`, `delegate` (`after`, `isolate`), `wait`,
`message`, `read_report`, `stop_task`, `merge_task`, `discard_task`. Agent hỗ trợ MCP qua
HTTP kết nối thẳng; agent khác chạy `bm-relay --mcp-bridge <port>` làm cầu
nối stdio.

**Agents & bots**: xem agent nào đã cài và đăng nhập, mở chat hoặc lead
session với nó. Bot là một agent kèm vai trò riêng (tên, chỉ dẫn, thư mục,
có được làm lead không), ví dụ Reviewer chỉ review không sửa; lead gọi bot
theo tên.

## Cấu trúc

| Thư mục | Nội dung |
|---|---|
| `src/acp/` | Tiến trình agent, JSON-RPC, giao thức ACP |
| `src/model/` | Transcript của session, đọc tool call |
| `src/host/` | git, state, skill, bộ chọn file, tác vụ nền, MCP relay (`relay.zig`) |
| `src/app/` | `App`: agent, session, lượt, bản nháp, giao task (`orchestra.zig`) |
| `src/views/` | Giao diện: sidebar, home, transcript, composer, settings… |
| `src/design/` | Design token, control dùng chung, icon ([Lucide](https://lucide.dev)) |
