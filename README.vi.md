<h1 align="center">NEP</h1>

<p align="center">
  Bộ nhớ như con người cho AI agent và ứng dụng chat.<br>
  Gói gọn trong 1 tệp chạy native thuần <a href="https://github.com/rul-lang/rul">Rul</a> — nhanh, ưu tiên cục bộ và mã nguồn mở.
</p>

<p align="center">
  <a href="#bắt-đầu-nhanh">Bắt đầu nhanh</a> ·
  <a href="#kết-nối-ai-agent-mcp--hooks">MCP &amp; Hooks</a> ·
  <a href="#http-api--cli">HTTP API</a> ·
  <a href="#hiệu-năng-thực-đo">Hiệu năng</a> ·
  <a href="https://github.com/creditbird/nep/releases/latest">Tải xuống</a>
</p>

<p align="center">
  <a href="https://github.com/creditbird/nep/releases/latest"><img src="https://img.shields.io/github/v/release/creditbird/nep" alt="Release"></a>
  <a href="https://github.com/creditbird/nep/actions/workflows/ci.yml"><img src="https://github.com/creditbird/nep/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <img src="https://img.shields.io/badge/Rul-v1.3.3%2B_Pure_.rul-0f766e.svg" alt="Pure Rul">
  <a href="LICENSE-MIT"><img src="https://img.shields.io/badge/License-MIT_OR_Apache--2.0-blue.svg" alt="License: MIT OR Apache-2.0"></a>
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>Tiếng Việt</strong>
</p>

---

## Giới thiệu

NEP cung cấp bộ nhớ dài hạn cho trợ lý AI và bot chăm sóc khách hàng — phản hồi nhanh, nhớ lịch sử chính xác và giữ toàn bộ dữ liệu ngay trên máy của bạn.

Toàn bộ hệ thống gói gọn trong một tệp nhị phân native khoảng `700 kB` (`nepd`) chạy trên một tệp SQLite (`WAL` + `FTS5`) duy nhất — không cần Docker, không cần graph database và **không gọi LLM** khi truy vấn ký ức.

## Vì sao chọn NEP

Các giải pháp bộ nhớ cho AI hiện nay thường rơi vào 3 nhóm:

- **Dịch vụ bộ nhớ đám mây**: dễ bắt đầu nhưng đẩy dữ liệu khách hàng ra ngoài và cộng thêm độ trễ mạng ở mỗi lượt hỏi.
- **Hệ thống đồ thị + vector cồng kềnh**: Neo4j, Qdrant, nhiều worker Python và gọi LLM ở mỗi lần đọc — khó vận hành và tốn chi phí.
- **SQLite hoặc ghi chú Markdown thuần**: gọn nhẹ nhưng thiếu tìm kiếm lai (từ khóa + vector), lịch sử thay đổi theo thời gian, cơ chế phai mờ ký ức và rào chắn an toàn.

**NEP là mảnh ghép còn thiếu**: một tệp nhị phân native siêu nhẹ trên SQLite — đọc ngữ cảnh dưới `1 ms`, truy xuất lai 0-LLM, giữ trọn lịch sử lưỡng thời gian, tích hợp sẵn cả HTTP REST và MCP.

## Tính năng cốt lõi

- **Bộ nhớ 3 tầng**: Tóm tắt hồ sơ nóng đọc `O(1)` (Tầng 0), tri thức chuẩn chỉ-đọc đồng bộ từ Markdown qua SHA-256 (Tầng 1) và sự thật nguyên tử lưỡng thời gian kèm đồ thị 1-hop (Tầng 2).
- **Truy xuất lai 0-LLM**: Định tuyến truy vấn Byte-DFA, tìm kiếm toàn văn SQLite FTS5 (hỗ trợ đầy đủ tiếng Việt có dấu/không dấu kể cả `đ`/`Đ -> d`), quét vector SIMD (`f32` / `Sq8` / `f64`), trộn RRF (`k=60`), tăng cường Hebbian (trần `1.15` cho `episodic`/`working`), học phản hồi EMA và phai mờ theo tầng (`episodic`/`working` neo theo `created_at`; giữ nguyên độ bền cho `core`/`preference`).
- **Đường ghi thông minh & bất đồng bộ**: Hàng đợi gom tin nhắn vụn (30 giây / 6 tin), trích xuất 3-trong-1 chỉ gọi 1 lần LLM (OpenAI-compatible / Gemini), nhúng vector qua Ollama/OpenAI/Gemini (tự hạ cấp về FTS5 khi offline) và luồng ghi SQLite WAL chuyên biệt (`0% SQLITE_BUSY`).
- **Rào chắn an toàn tích hợp sẵn**: Chặn PII, số thẻ tín dụng (Luhn), API key và JWT trước khi lưu; thoát ký tự và bọc kết quả bằng thẻ XML chỉ-dữ-liệu để chống prompt injection.
- **HTTP, MCP, CLI Hooks & C-ABI**: REST API, MCP qua `stdio` & Streamable HTTP (`POST /mcp`), bộ hook có sẵn cho Agent ([`plugins/nep/`](plugins/nep/)), pool đa khách hàng (multi-tenant), tùy chọn Qdrant và thư viện chia sẻ C-ABI (`libnep_core`).

## Bắt đầu nhanh

### 1. Tải bản dựng sẵn

Tải từ [GitHub Releases](https://github.com/creditbird/nep/releases/latest) (kèm mã kiểm tra `SHA256SUMS`):

| Nền tảng | Tệp nhị phân | Mức kiểm chứng |
| :--- | :--- | :--- |
| Linux `x86_64` (CPU có AVX) | `nepd-x86_64` | Kiểm thử CI + E2E đầy đủ |
| Linux `aarch64` | `nepd-aarch64` | Kiểm đầy đủ bằng CI + E2E (runner arm64 thật) |
| macOS Apple Silicon | — (tự build từ mã nguồn) | CI chỉ build + smoke test; hỗ trợ một phần ([#25](https://github.com/creditbird/nep/issues/25)) |
| Windows `x86_64` (CPU có AVX) | `nepd-x86_64-windows.exe` | CI kiểm smoke và tính năng; cần ba tệp DLL, xem [Windows](#windows-x86_64) |
| Thư viện C-ABI (Linux `x86_64`) | `libnep_core.so` + `nep_core.h` | 86/86 bài kiểm tra C-ABI |

Yêu cầu máy có sẵn `libsqlite3` và `libssl`/`libcrypto` (OpenSSL 3).

Hoặc cài bằng script: tự chọn bản Linux đúng CPU, đối chiếu với `SHA256SUMS`, cài `nepd` vào `~/.local/bin` (`NEP_INSTALL_DIR`) và tạo liên kết `nep`:

```bash
curl -fsSL https://raw.githubusercontent.com/creditbird/nep/main/scripts/install.sh | bash
```

### 2. Chạy server

```bash
chmod +x nepd-x86_64
./nepd-x86_64 serve --db ./nep.db --listen 127.0.0.1:8080
```

### 3. Lưu, truy xuất và lấy ngữ cảnh tức thì

```bash
# Lưu ký ức mới (trả 202 Accepted)
curl -sS -X POST http://127.0.0.1:8080/v1/ingest \
  -H 'Content-Type: application/json' \
  -d '{
    "entity_id": "cust_01",
    "session_id": "s1",
    "raw_content": "Giao hàng về Quận 7, TP.HCM nhé.",
    "updated_entity_summary": "Khách hàng nhận hàng tại Quận 7, TP.HCM.",
    "facts": [{ "action": "ADD", "fact_text": "Địa chỉ giao hàng tại Quận 7, TP.HCM", "tier": "core" }]
  }'

# Lấy ngữ cảnh đầu phiên tức thì (Tầng 0 + ký ức cốt lõi, < 1 ms)
curl -sS http://127.0.0.1:8080/v1/context/cust_01

# Truy xuất lai 0-LLM (khớp cả tiếng Việt không dấu, trả kết quả + khối XML an toàn)
curl -sS -X POST http://127.0.0.1:8080/v1/recall \
  -H 'Content-Type: application/json' \
  -d '{ "entity_id": "cust_01", "query": "dia chi giao hang quan 7" }'
```

## Kết nối AI Agent (MCP & Hooks)

### MCP Server (`stdio` hoặc Streamable HTTP)

Khai báo trong cấu hình MCP của Claude Code, Cursor hoặc Antigravity CLI:

```json
{
  "mcpServers": {
    "nep": {
      "command": "nepd",
      "args": ["mcp", "--db", "~/.local/share/nep/memory.db"]
    }
  }
}
```

Hoặc kết nối qua Streamable HTTP tại `http://127.0.0.1:8080/mcp` khi đang chạy `nepd serve`.

| Công cụ MCP | Chức năng |
| :--- | :--- |
| `memory_get_context_bundle` | Lấy tóm tắt nóng và các ký ức cốt lõi dạng XML đã thoát ký tự. |
| `memory_recall` | Truy xuất lai (FTS5 + vector + đồ thị 1-hop + phai mờ); hỗ trợ hỏi lịch sử quá khứ. |
| `memory_save` | Lưu lượt hội thoại hoặc sự thật nguyên tử; tự chặn PII/secret trước khi ghi. Cách xử lý `content` tùy cấu hình LLM (xem dưới). |
| `memory_record_feedback` | Cập nhật điểm tin cậy EMA từ phản hồi đúng/sai. |
| `memory_invalidate_fact` | Đóng hiệu lực ký ức cũ mà vẫn bảo toàn lịch sử đối chiếu. |
| `memory_list_entities` | Liệt kê các entity kèm số ký ức còn hiệu lực, phân bố theo tầng và lần cập nhật cuối. |
| `memory_sync_canonical` | Đồng bộ tăng dần (SHA-256) thư mục Markdown chuẩn đã cấu hình. |
| `memory_flush` | Xả các phiên đang chờ debounce và trả thống kê trích xuất, lọc PII. |

**Khi lưu `content` không kèm `facts`** (`memory_save`, `POST /mcp`, `POST /v1/ingest`, `nepd hook on-stop --server`):

- **Có cấu hình LLM** (`--llm-provider`): lượt hội thoại được lưu bền vào cơ sở dữ liệu và xếp hàng trích xuất bất đồng bộ; các lượt đang chờ được giữ qua lần khởi động lại và tự thử lại khi LLM lỗi tạm thời.
- **Không có LLM**: văn bản được lưu thành sự thật `episodic` gắn với episode và truy xuất được ngay khi lời gọi trả về. Tới 8192 byte là một sự thật; dài hơn thì tách tại chỗ xuống dòng hoặc khoảng trắng nếu có (không cắt bỏ gì); quá 131072 byte bị từ chối với `413`. Gửi lại nội dung giống hệt không tạo ký ức hoạt động thứ hai.

### CLI Lifecycle Hooks

Plugin dựng sẵn nằm tại [`plugins/nep/`](plugins/nep/). Các lệnh hook đọc JSON qua `stdin`, làm việc thẳng với tệp SQLite cục bộ (không cần bật daemon nền) và luôn in JSON hợp lệ ra `stdout`:

- `nepd hook session-start` — nạp `<entity_memory_context>` ngay đầu phiên.
- `nepd hook pre-invocation` — bơm `<recalled_memories>` liên quan cho đúng lượt hỏi hiện tại (không làm phình ngữ cảnh).
- `nepd hook on-stop` — ghi nhận lượt hội thoại vừa kết thúc qua bộ lọc PII.

Mặc định hook in JSON kiểu Antigravity (`agy`). Claude Code cần `--format claude`, Codex cần `--format codex` (hoặc `NEP_HOOK_FORMAT`). `nepd connect claude-code` tự ghi `--format claude`; chạy lại lệnh này để nâng cấp hook cũ còn thiếu.

## HTTP API & CLI

| Endpoint / Lệnh | Chức năng |
| :--- | :--- |
| `GET /health` | Kiểm tra trạng thái sống và cơ sở dữ liệu. |
| `GET /v1/context/{entity_id}` | Tóm tắt nóng Tầng 0 + ký ức `core` (`< 1 ms`). |
| `POST /v1/recall` | Truy xuất lai theo bộ định tuyến Byte-DFA + cạnh 1-hop + XML (`< 10 ms`). |
| `POST /v1/ingest` | Ghi `episodes`, sự thật `ADD`/`SUPERSEDE` và xếp hàng trích xuất bất đồng bộ (`202`, `< 2 ms`). |
| `POST /v1/flush` | Xả ngay các phiên đang chờ trong hàng đợi debounce và trả thống kê trích xuất. |
| `POST /v1/feedback` | Cập nhật `feedback_weight` theo công thức EMA (`alpha = 0.30` tường minh / `0.15` ngầm định). |
| `POST /v1/invalidate` | Gắn `valid_until` cho ký ức hết hiệu lực mà không xóa lịch sử. |
| `POST /mcp` | Cổng MCP Streamable HTTP (dùng chung 8 công cụ với `nepd mcp`). |
| `nepd sync-canonical --dir <path> --db <path>` | Đồng bộ một chiều file Markdown quy định/bảng giá vào Tầng 1 chỉ-đọc theo SHA-256. |
| `nepd init [--db <path>]` | Tạo cơ sở dữ liệu và dò Ollama cục bộ. |
| `nepd connect <claude-code\|codex\|cursor\|agy\|openmausbot\|--all> [--dry-run]` | Thêm NEP vào cấu hình MCP và hook của agent. |
| `nepd status` | Dung lượng DB, entity, phân bố theo tầng và tình trạng daemon. |
| `nepd doctor` | Kiểm tra DB, quyền tệp, thư viện hệ thống, `PATH` và daemon. |
| `nepd recall <entity_id> <query> [--limit N] [--json]` | Tìm ký ức của một entity ngay trên terminal. |
| `nepd save <entity_id> <text> [--tier <tier>] [--session <id>]` | Lưu một ký ức, sau khi kiểm PII. |
| `nepd export [--out <file>]` | Xuất tóm tắt, ký ức và cạnh ra JSON. |
| `nepd import <file> [--format nep\|agentmemory] [--entity <id>] [--pii-allow-ids <file>] [--dry-run]` | Nhập tệp JSON xuất từ NEP hoặc `agentmemory`. |

**Tìm xuyên entity**: truyền `entity_id` `"*"` cho `POST /v1/recall`, MCP `memory_recall` hoặc `nepd recall` (hoặc `--all-entities`) để tìm trong mọi entity của tenant hiện tại. Mỗi kết quả mang `entity_id` thật (trong JSON và nhãn XML), cạnh đồ thị lấy theo đúng entity đó, không bao giờ vượt ranh giới tenant. `"*"` chỉ dùng để tìm; các thao tác ghi từ chối với lỗi `entity_id_star_is_recall_only`. Số đo độ trễ: [`benchmarks/RECALL_ALL_ENTITIES.md`](benchmarks/RECALL_ALL_ENTITIES.md).

**Entity mặc định & ghim chặt entity (`--force-entity` / `NEP_FORCE_ENTITY`)**: đặt `NEP_DEFAULT_ENTITY` để chọn entity dự phòng khi client MCP bỏ trống `entity_id` (hành xử đồng nhất trên cả HTTP `POST /mcp` lẫn stdio `nepd mcp`). Với triển khai bộ nhớ dùng chung cần khóa chặt mọi client vào một entity duy nhất, truyền `--force-entity <id>` (ưu tiên hơn `NEP_FORCE_ENTITY`) cho `nepd serve` hoặc `nepd mcp`, hoặc đặt `NEP_FORCE_ENTITY=<id>` cho lệnh CLI và hook. Giá trị được kiểm tra chặt (`[A-Za-z0-9._-]`, 1–256 byte; từ chối chuỗi rỗng, `.`, `..`, dấu phân cách đường dẫn hoặc `*`): `serve`, `mcp` và các lệnh CLI một lần dừng fail-closed với mã thoát `2`, còn `nepd hook` cảnh báo ra stderr và trả `{}` với mã thoát `0` mà không đọc/ghi entity nào. Khi bật, mọi `entity_id` client gửi lên hoặc bỏ trống — kể cả `"*"` / `--all-entities` — đều bị ghi đè fail-closed về đúng entity đã ghim trên MCP/REST (`memory_save`, `memory_recall`, `memory_get_context_bundle`, `memory_record_feedback`, `memory_invalidate_fact`, `memory_flush`, và `memory_list_entities` chỉ trả entity đã ghim hoặc `[]`), lệnh CLI một lần (`recall`, `save`, `export`, `import`, `status`) và `nepd hook` (`session-start`, `pre-invocation`, `pre-compact`, `on-stop`).

**Số kết quả**: `top_k` (HTTP), `limit` (MCP) và `--limit` (CLI) nhận 1–100, mặc định 8. Không có embedder thì trả tối đa **30** kết quả (số ứng viên full-text), có embedder thì tối đa **60** (thêm 30 ứng viên chỉ khớp vector). `nepd recall` chỉ tìm full-text nên tối đa là 30.

Chạy `nepd --help` để xem toàn bộ cờ dòng lệnh và biến môi trường.

`nepd import` đọc mỗi tệp tối đa 512 KiB; tệp xuất lớn hơn cần chia thành nhiều tệp. Session của `agentmemory` được lưu thành một episode kèm một ký ức `episodic`, nên `recall` tìm lại được.

`--format agentmemory --pii-allow-ids <file>` cho các bản ghi đã duyệt đi qua luật PII: mỗi dòng một `id` nguồn (`[A-Za-z0-9._:-]`, file tối đa 64 KiB), chỉ khớp chính xác, đếm riêng là `pii_allowed`. Bản ghi không có `id` dạng chuỗi thì không duyệt được. **Cảnh báo:** nội dung đã duyệt được lưu nguyên văn và `recall` thấy được. Chỉ dùng sau khi đã xem từng bản; secret thật phải được thay bằng `[REDACTED]` trong file nguồn trước khi đưa id vào danh sách. Một id đã duyệt áp dụng cho cả memory, lesson và session có cùng id đó. Nội dung từ 32.000 byte trở lên bị báo `too_long`. Bản đã bị thay thế và bản thay nó, nếu trùng entity, nội dung và giây tạo, chỉ phân biệt được khi nằm trong cùng một file: nhập bằng hai lệnh riêng thì bản cũ có thể đóng mất bản hiện hành. Hãy để hai bản trong một file (nhập file như vậy cũng sửa được database đã lỡ đóng).

<details>
<summary><strong>Trích xuất LLM tự động, nhúng vector cục bộ &amp; chế độ đa khách hàng (Multi-Tenant)</strong></summary>

```bash
# Đồng bộ thư mục chính sách/SOP Markdown chỉ-đọc (Tầng 1)
nepd sync-canonical --dir ./policies --db ./data/nep.db

# Chạy đa khách hàng + trích xuất LLM 1-lần + nhúng vector bằng Ollama cục bộ
NEP_LLM_API_KEY="$OPENAI_API_KEY" nepd serve \
  --data-dir ./data/tenants \
  --tenant-pool-size 16 \
  --listen 127.0.0.1:8080 \
  --debounce-ms 30000 --debounce-max-msgs 6 \
  --llm-provider openai --llm-url https://api.openai.com/v1/chat/completions --llm-model gpt-4o-mini \
  --embed-provider ollama --embed-url http://127.0.0.1:11434/api/embed --embed-model nomic-embed-text --embed-codec f32
```

- **Nhà cung cấp hỗ trợ**: LLM hỗ trợ `openai` (tương thích OpenAI) và `gemini`; Embedding hỗ trợ `ollama`, `openai`, `gemini` với `--embed-codec f32|sq8|f64`.
- **Sq8 fast-scan phải bật thủ công**: mặc định recall quét thường vì fast-scan chưa cho thấy tăng tốc ổn định; bật fast-scan bằng `--sq8-fast-scan-threshold <n>` hoặc `NEP_SQ8_FAST_SCAN_THRESHOLD` (`0` = tắt).
- **Đa khách hàng (Multi-tenant)**: Truyền `--data-dir <dir>` (`NEP_DATA_DIR`) và định tuyến theo header `X-Tenant-Id` hoặc trường `tenant_id` (`^[A-Za-z0-9_-]{1,64}$`). Chế độ đơn tệp `--db` vẫn là mặc định.
- **Lưu ý hệ thống tệp Btrfs trên Linux**: Chạy `chattr +C ./data` trước khi tạo DB SQLite WAL để tránh tăng đột biến độ trễ ghi do Copy-on-Write.

</details>

<details>
<summary><strong>Chống treo (Circuit Breaker), Qdrant tùy chọn &amp; quy tắc bảo mật Hook</strong></summary>

- **Deadline & Circuit Breaker cho Embedder**: `--recall-embed-deadline-ms` (mặc định `800`) giới hạn thời gian chờ nhúng truy vấn; lỗi/timeout đầu tiên sẽ mở cầu dao (`--breaker-cooldown-ms`, mặc định `30000`, tăng dần tối đa `8x`) để `recall` hạ cấp tức thì về SQLite FTS5, không làm nghẽn kết nối.
- **Kiểm tra khóa & chống SSRF**: `NEP_LLM_API_KEY`, `NEP_EMBED_API_KEY`, `NEP_QDRANT_API_KEY` từ chối ký tự `\r`/`\n` ngay lúc khởi động (mã thoát `2`) và được xóa trắng khỏi bộ đệm gửi ngay sau khi dùng. Chặn các dải metadata đám mây (`169.254.0.0/16`, `0.0.0.0/8`, `fe80::/10`, `::`).
- **Tùy chọn Qdrant REST**: Bật khi truyền đủ `--qdrant-url` (`NEP_QDRANT_URL`) và `--qdrant-collection` (`NEP_QDRANT_COLLECTION`, kèm `NEP_QDRANT_API_KEY` và `--qdrant-timeout-ms 2000`). SQLite vẫn là nguồn chân lý; khi Qdrant lỗi sẽ tự hạ cấp về quét cục bộ. *(Chỉ đồng bộ các ký ức ghi sau khi bật Qdrant; cần tạo sẵn collection đúng số chiều và độ đo cosine.)*
- **Quy tắc đường dẫn cho `on-stop`**: Từ chối `..`, byte NUL, tệp không phải regular file, tệp `> 256 MiB` và thư mục cha là symlink dưới `$HOME` (chỉ đọc tối đa 3 MiB cuối khi `NO_TOOL_CALL`).

</details>

<details>
<summary><strong>Nhúng trực tiếp qua thư viện chia sẻ C-ABI (<code>libnep_core.so</code> + <code>nep_core.h</code>)</strong></summary>

Biên dịch lõi `CAP_NONE` thành thư viện chia sẻ `RLFX v1` (`9` region tĩnh, `53.9 kB`):

```bash
./scripts/build.sh shared
```

Xuất 9 hàm trả về `rul_abi_result_t` (bắt lỗi biên fail-closed `-1..-4` và `70`, không làm sập tiến trình chủ):
`nep_normalize_vi`, `nep_route_query`, `nep_check_pii`, `nep_check_luhn`, `nep_assign_vec_ranks`, `nep_score_final`, `nep_cosine_blob`, `nep_ema_update`, `nep_check_valid_window`.

</details>

## Hiệu năng thực đo

Đo bằng nhị phân `nepd 0.2.1` `x86_64` do CI dựng (Rul `1.3.1`, `570.2 kB` = 570.224 byte, `54 / 64` region tĩnh của Rul) trên Intel Core i7-1195G7 @ 2.90 GHz (8 luồng, 23 GiB RAM, Linux 7.3.8). Máy không rảnh (tải trung bình 1 phút `7`–`11`). Mỗi giá trị là trung vị của 5 lần chạy trọn bộ E2E (mỗi lượt: 100 request context, 50 recall, 50 ingest, mỗi hook chạy 120 lần), riêng dòng `on-stop` đo bằng một script riêng chạy 120 lượt. `VmRSS` trung vị của server sau các bài test HTTP là `49.240 kB` (khoảng `48 MiB`); một đợt đo khác gồm 3 lượt cho `54.028`–`55.348 kB`.

| Tác vụ | p50 | p95 | Ghi chú |
| :--- | ---: | ---: | :--- |
| `GET /v1/context/{entity_id}` | `0.24 ms` | `0.41 ms` | Đọc `O(1)` tóm tắt nóng Tầng 0 + ký ức cốt lõi |
| `POST /v1/recall` (500 ký ức, tìm kiếm lai) | `2.87 ms` | `4.43 ms` | 0 LLM calls; `1.2 ms` khi cầu dao embedder mở (mỗi lượt đo một lần) |
| `POST /v1/ingest` | `0.46 ms` | `0.80 ms` | `202 Accepted`; `0% SQLITE_BUSY` dưới tải hỗn hợp 12 luồng |
| `nepd hook session-start` (khởi động lạnh, có DB) | `6.04 ms` | `8.07 ms` | Gồm toàn bộ `fork` + `exec` + đọc SQLite (120 lượt) |
| `nepd hook pre-invocation` (khởi động lạnh, có DB) | `6.76 ms` | `7.95 ms` | Gồm toàn bộ `fork` + `exec` + truy xuất lai (120 lượt) |
| `nepd hook on-stop` (khởi động lạnh, 2 bước) | `6.19 ms` | `8.88 ms` | Gồm toàn bộ `fork` + `exec` + lọc PII + ghi SQLite |

Kiểm chứng tự động: `24/24` kiểm tra tĩnh `O(N)`, `111/111` kiểm thử song song `Tier 0 == Native AOT` khớp từng bit, `86/86` bài kiểm tra C-ABI và bộ E2E HTTP/MCP/Hook đầy đủ.

### Truy xuất LongMemEval-S (`n = 470`, chi phí API `$0`)

Đo chất lượng truy xuất cấp phiên trực tiếp trên máy với [LongMemEval-S](benchmarks/LONGMEMEVAL.md) (470 câu hỏi có đáp án, 22.419 phiên hội thoại, embedding `Xenova/all-MiniLM-L6-v2` chạy ONNX cục bộ, dùng chung bộ vector cho mọi cấu hình):

| Cấu hình | R@5 | R@10 | R@20 | NDCG@10 | MRR | Peak RSS |
| :--- | ---: | ---: | ---: | ---: | ---: | ---: |
| `nep-fts5` (không embedder, 0 LLM) | `94.9%` | `98.5%` | `99.4%` | `88.7%` | `89.9%` | `97.7 MB` |
| `nep-hybrid-f32` (nhúng mọi chunk) | **`97.2%`** | **`98.7%`** | **`99.6%`** | **`90.2%`** | **`90.7%`** | `123.1 MB` |
| `nep-hybrid-sq8` (scalar, mặc định) | **`97.2%`** | **`98.7%`** | **`99.6%`** | **`90.2%`** | `90.6%` | `113.3 MB` |
| `nep-hybrid-sq8-fast-scan` (ép bật fast-scan) | **`97.2%`** | **`98.7%`** | **`99.6%`** | **`90.2%`** | **`90.7%`** | `112.7 MB` |
| `nep-hybrid-f32-first-chunk` (512 ký tự đầu, so ngang) | `96.6%` | `97.9%` | **`99.6%`** | `88.5%` | `89.7%` | `117.9 MB` |
| `agentmemory-bm25` (`v0.9.16`, in-process) | `88.3%` | `95.1%` | `98.5%` | `74.1%` | `72.5%` | `244.6 MB` |
| `agentmemory-hybrid` (`v0.9.16`, in-process) | `95.3%` | `98.5%` | `99.4%` | `88.1%` | `88.2%` | `290.6 MB` |

Xem đầy đủ phương pháp đo, phân tách 6 nhóm câu hỏi, thống kê lọc PII (`1.24%` chunk bị từ chối), độ trễ/dung lượng DB và lệnh chạy lại tại [`benchmarks/LONGMEMEVAL.md`](benchmarks/LONGMEMEVAL.md). *(Đo bằng `nepd v0.1.0` (`b950c92`), chưa đo lại cho bản này. Chỉ đo recall truy xuất, không phải độ chính xác QA đầu-cuối có LLM. Mọi dòng là trung vị của 5 lần chạy. Peak RSS không cùng cách đo: dòng NEP chỉ tính tiến trình server `nepd`, dòng `agentmemory` tính cả tiến trình harness Bun, gồm runtime và dữ liệu câu hỏi. Sq8 fast-scan mặc định tắt (`NEP_SQ8_FAST_SCAN_THRESHOLD=0`): QA đo thấy p50 chậm hơn `~11–25%`; benchmark này không thấy chênh lệch độ trễ ổn định. Xem trang benchmark.)*

## Tự biên dịch từ mã nguồn

**Yêu cầu**: [Rul](https://github.com/rul-lang/rul/releases) `v1.3.3+`, thư mục `stdlib/` của Rul (`RUL_STDLIB`), [`rul-ext`](https://github.com/rul-lang/rul-ext) (`RUL_EXT`), [`enzy`](https://github.com/creditbird/enzy) `v0.1.1+` (`RUL_ENZY`), SQLite 3 (`libsqlite3`) và OpenSSL 3 (`libssl`, `libcrypto`).

```bash
export RUL_STDLIB=/path/to/rul/stdlib
export RUL_EXT=/path/to/rul-ext
export RUL_ENZY=/path/to/enzy

./scripts/build.sh          # check -> test-core (Tier 0 == AOT) -> build/nepd
./scripts/build.sh e2e      # chạy bộ kiểm thử tích hợp HTTP, MCP, hook & hiệu năng
./scripts/build.sh all      # kiểm tra, build 4 nền tảng & thư viện chia sẻ C-ABI
```

**macOS (Apple Silicon)**: chạy `./scripts/build.sh build` trên máy Mac sẽ build biến thể macOS của `src/` (do `scripts/darwin_overlay.sh` sinh ra), dùng OpenSSL 3 từ Homebrew (`openssl@3`). Chưa phát hành binary macOS. Trên runner `macos-latest`, CI chỉ kiểm việc build và `tests/smoke_portable.sh`: `--version`, lưu và gọi lại, `sync-canonical` với 400 tệp và một symlink trỏ ra ngoài, và `serve --data-dir` ghi, đọc cơ sở dữ liệu của một tenant. Các kết nối đi ra ngoài (trích xuất bằng LLM, embedding, Qdrant và bước CLI dò server đang chạy) chưa được chuyển sang macOS ([#25](https://github.com/creditbird/nep/issues/25)).

Đích macOS của `build.sh all` chỉ để kiểm tra biên dịch: CI không chạy tệp biên dịch chéo này.

### Windows x86_64

Từ bản 0.3.2, [GitHub Releases](https://github.com/creditbird/nep/releases/latest) có kèm `nepd-x86_64-windows.exe`. Tệp chưa được ký số, nên hãy đối chiếu mã băm (`Get-FileHash` trong PowerShell) với `SHA256SUMS`. Để tự build, chạy `./scripts/build.sh cross` trên Linux: lệnh này xuất `build/nepd-x86_64-windows.exe` từ biến thể Windows của `src/` (xem `scripts/windows_overlay.sh`).

**DLL.** `nepd` cần ba tệp DLL x64 không có sẵn trên Windows: `sqlite3.dll`, `libcrypto-3-x64.dll` và `libssl-3-x64.dll` (OpenSSL 3). Đặt chúng cạnh tệp thực thi hoặc trong một thư mục thuộc `PATH`. Lấy `sqlite3.dll` từ [sqlite.org](https://www.sqlite.org/download.html) ("Precompiled Binaries for Windows") và cặp OpenSSL từ bản [OpenSSL 3 cho Windows](https://github.com/openssl/openssl/wiki/Binaries). Git for Windows cũng đi kèm cặp DLL này trong `mingw64\bin`.

**TLS.** Với các địa chỉ `https`, truyền `--ca-file <pem>` (`NEP_CA_FILE`) kèm tệp chứng chỉ CA. Chỉ cấu hình này được kiểm thử; DLL OpenSSL không tự đọc kho chứng chỉ hệ thống của Windows.

**Đã kiểm thử trên `windows-latest`** (`tests/smoke_portable.sh` và `tests/windows_e2e.py`):

| Tính năng | Chạy trên CI Windows |
| :--- | :--- |
| `--version`, `init`, `save`, `recall`, `sync-canonical`, `serve --data-dir` | Có |
| `hook session-start` (DB cục bộ), `hook on-stop --server` | Có |
| `hook pre-invocation`, `hook pre-compact` | Chưa |
| `mcp` qua stdio | Có (qua pipe); console tương tác chưa kiểm thử |
| `connect claude-code`, `connect --all --dry-run` | Có; bản thân các phần mềm agent chưa được khởi chạy |
| `status`, `doctor` | Có chạy; đầu ra của `doctor` chưa kiểm chi tiết |
| Trích xuất LLM và embedding qua TLS và HTTP thường | Có, với server kiểm thử cục bộ kèm `--ca-file` |
| Nhà cung cấp LLM/embedding công khai, `gemini`, Qdrant | Chưa |

**Khác biệt so với Linux:**

- Mọi symlink và junction nằm dưới thư mục `sync-canonical` đều bị từ chối, kể cả liên kết trỏ vào bên trong thư mục đó. Thư mục được kiểm tra trước rồi mới duyệt, nên không chống được tiến trình khác tráo thư mục giữa hai bước.
- Tệp không được đặt quyền `0600`: Windows không có chế độ này, tệp kế thừa danh sách quyền truy cập của thư mục chứa nó. Hãy đặt cơ sở dữ liệu trong thư mục hồ sơ người dùng (`USERPROFILE`).
- Không có tín hiệu dừng POSIX. Đóng hoặc dừng tiến trình sẽ kết thúc ngay; lượt hội thoại đang chờ trong cửa sổ debounce vẫn được lưu trong SQLite và xử lý lại sau khi khởi động.
- Hiện chỉ `sync-canonical` đặt locale UTF-8; đường dẫn phi-ASCII truyền cho các lệnh khác (`--db`, `--data-dir`, `--out` hoặc `USERPROFILE`) phụ thuộc code page của Windows nếu chưa bật UTF-8 toàn hệ thống.

## Đóng góp & Bảo mật

- Xem [CONTRIBUTING.md](CONTRIBUTING.md) và [Quy tắc ứng xử](CODE_OF_CONDUCT.md) trước khi mở Pull Request.
- Hỏi đáp hoặc đề xuất tính năng tại [GitHub Discussions](https://github.com/creditbird/nep/discussions), xem lịch sử thay đổi tại [CHANGELOG.md](CHANGELOG.md).
- Báo cáo lỗ hổng bảo mật riêng tư theo hướng dẫn tại [SECURITY.md](SECURITY.md).

## Giấy phép

Phát hành theo giấy phép kép [Apache License, Version 2.0](LICENSE-APACHE) hoặc [MIT License](LICENSE-MIT), tùy chọn theo nhu cầu sử dụng. Xem thêm [NOTICE](NOTICE).
