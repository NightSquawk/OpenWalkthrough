# Self-host the library

One server owns a directory of scan manifests and file objects. Windows, macOS, Linux, Android and iPhone clients can read or upload individual artifacts through the same authenticated HTTP API. Installation is single-user. A second server process pointed at the same directory exits to avoid concurrent writers.

## Run locally

From the repository root, build the viewer with `npm --prefix viewer ci` and `npm --prefix viewer run build`. Build the server with Go 1.25 or newer. The following commands create a token outside the checkout and bind the server to loopback. Save the token in your password manager and pair the browser or companion with it.

```sh
install -d -m 700 "$HOME/.config/openwalkthrough"
(umask 077; set -C; openssl rand -hex 32 > "$HOME/.config/openwalkthrough/token")
export WALKTHROUGH_TOKEN_FILE="$HOME/.config/openwalkthrough/token"
go build -o openwalkthrough ./server
./openwalkthrough serve -data "$HOME/.local/share/openwalkthrough" -web ./viewer/dist
```

Open `http://127.0.0.1:8787`. For an API-only process, supply `-web ''`. `WALKTHROUGH_DATA`, `WALKTHROUGH_WEB`, `WALKTHROUGH_LISTEN` and `WALKTHROUGH_ORIGIN` supply defaults for these flags. Tokens must contain at least 24 non-whitespace characters. For a read-only credential, set `WALKTHROUGH_READ_TOKEN_FILE` to another randomly generated token file before starting the server. The read-only token can fetch the inventory and files and use MCP. Keep private data outside the web directory. To back up a consistent library, stop the process and copy the entire data directory. Restore that directory with the same ownership and start the service. Content objects are immutable, including older revisions superseded by conditional writes.

## Run with Docker Compose

Compose builds both the viewer and server. The library lives in the `library` named volume. Docker Compose uses a host bind mount for file-based secrets, so the service's UID 10001 must have permission to read the file. On Linux, one option is to grant that UID read access to the token file with `setfacl -m u:10001:r-- "$WALKTHROUGH_TOKEN_FILE"` and keep the parent directory private. Where POSIX ACLs are unavailable, create a separate read-only copy for the container with mode 0444 inside a mode-0700 directory. Do not commit that copy. The compose build context includes only source and dependency manifests.

```sh
export WALKTHROUGH_COMPOSE_TOKEN_FILE="$WALKTHROUGH_TOKEN_FILE"
docker compose up --build -d
```

For access from other devices, put a TLS reverse proxy in front of `127.0.0.1:8787`. Set `WALKTHROUGH_ORIGIN` to the full external origin, for example `https://walkthrough.example.org`, then restart the service. Forward the original `Host` (including any port) and `Authorization` headers to the upstream. Streaming uploads can reach 4 GiB per file by default. Set proxy upload/time limits to suit your own library. Clients on phones use the proxy origin. Loopback on a phone points to the phone itself.

## File API

Send `Authorization: Bearer <token>` with every `/api/` request. Viewer assets at `/` are public. Uploads use these explicit calls:

| Method | Path | Result |
|---|---|---|
| GET | `/api/v1/scans` | `{"scans":[{"id":"…","title":"…","files":[]}]}` |
| POST | `/api/v1/scans` | JSON `{"title":"Kitchen"}` with optional UUID `id`. Returns the scan and HTTP 201. Retrying the same ID/title returns 200. |
| GET | `/api/v1/scans/{id}` | Scan manifest with file `name`, `size`, and `sha256` |
| PUT | `/api/v1/scans/{id}/files/{name}` | Stream raw bytes. Returns file metadata, a quoted SHA-256 ETag and HTTP 201 or 200. |
| GET, HEAD | `/api/v1/scans/{id}/files/{name}` | Original bytes with ETag, range support and content type. |

Encode each flat filename as a single URL path component. The library preserves names and original file bytes. A successful retry with identical contents is safe. A different existing file returns 409. To replace intentionally, send `If-Match` with the current quoted ETag. A stale match or failed `If-None-Match: *` returns 412. A transfer interrupted before commit leaves the published file intact. Large GLBs and archives stream to disk and can be downloaded with byte ranges. A mobile client can retry a complete file with the same UUID and filename after losing connectivity.

## MCP for desktop and mobile clients

Both transports implement the same read-only MCP tools using the official Go SDK. `list_scans` returns scan IDs, titles and file counts. `get_scan` returns file metadata and `walkthrough://` URIs. The `resources/read` method returns a selected file up to 4 MiB. Use the viewer or the authenticated file API for larger artifacts. Reading a resource shares its contents with the connected client. Keep the URL and token in your MCP host's private configuration.

For a desktop MCP host that launches stdio servers, build the binary above and configure the absolute location of the executable and token file. With a separate read-only credential, point `WALKTHROUGH_TOKEN_FILE` in the client to the read-only token file.

```json
{
  "mcpServers": {
    "walkthrough": {
      "command": "/absolute/path/to/openwalkthrough",
      "args": ["mcp", "-server", "http://127.0.0.1:8787"],
      "env": {"WALKTHROUGH_TOKEN_FILE": "/absolute/path/to/private-token-file"}
    }
  }
}
```

For mobile or desktop hosts supporting authenticated Streamable HTTP, enter `https://walkthrough.example.org/mcp` as the URL and supply the token using the host's bearer-token field or secret header setting. This connects to your shared library even when the scanning phone sleeps. The service supports preconfigured bearer tokens. Clients requiring an interactive OAuth discovery flow need a host that can supply the token. The stdio adapter permits HTTPS and loopback HTTP, rejects redirects and sends credentials only to its configured library.

Run `go test -race ./server/...` to exercise concurrent uploads, data persistence, range requests and both transports with an SDK client and synthetic scan data.
