# Host OpenWalkthrough on Cloudflare

One HTTPS address serves the browser viewer at `/`, the shared library at `/api/v1/scans`, and read-only MCP at `/mcp`. The Worker uses a private R2 bucket for the scan index and uploaded files. The GUI and its synthetic demo room are public. Listing or reading a shared scan requires a token. The owner can issue a separate read-only token for viewing and MCP.

The iPhone records and reconstructs each room locally. From a saved visit, the owner can upload its floor plan, textured model, measured mesh and selected note text. Devices see the files that have reached the same server. A separate Docker installation holds a separate library. To move a walkthrough between them, download the selected files and upload them to the destination.

## Try the Worker locally

Use Node.js 24 or later. From the repository root, run the following commands.

```sh
npm --prefix viewer ci
npm --prefix viewer run build
cd cloudflare
npm ci
```

Generate development tokens in a private directory outside the checkout. These shell commands require OpenSSL and create a separate file for each test setup.

```sh
settings=$(mktemp -d)
(umask 077
  printf 'WALKTHROUGH_TOKEN=' > "$settings/local.env"
  openssl rand -hex 32 >> "$settings/local.env"
  printf 'WALKTHROUGH_READ_TOKEN=' >> "$settings/local.env"
  openssl rand -hex 32 >> "$settings/local.env"
)
npm run dev -- --env-file "$settings/local.env" --persist-to "$settings/state"
```

Open the loopback URL printed by Wrangler. Choose **Shared library** and enter the write token from your private file. For a first test, choose **Open files**, select the sample floor plan from the repository's `viewer/public/example/` directory, then choose **Upload to library**. Local R2 data survives a restart with the same `--persist-to` directory. `--local` keeps this test on your computer.

To run the HTTP and MCP regressions, use a second terminal in `cloudflare/`, set `settings` to the same private directory, and use the port printed by Wrangler. These tests add synthetic walkthroughs to the local library.

```sh
export WALKTHROUGH_TEST_URL=http://127.0.0.1:8787
node --env-file="$settings/local.env" test-library.mjs
node --env-file="$settings/local.env" test-mcp.mjs
```

## Deploy to your Cloudflare account

Choose an account with Workers and R2 enabled. Configure Wrangler for that account. Use a bucket dedicated to this library with public bucket access disabled. The default Worker and bucket names are in `wrangler.jsonc`. Update both the configuration and the corresponding command if you choose your own names.

1. From `cloudflare/`, run `npx wrangler r2 bucket create openwalkthrough-library` once, or bind an existing dedicated bucket.
2. Put a new `WALKTHROUGH_TOKEN` and an optional, distinct `WALKTHROUGH_READ_TOKEN` in a private credentials file outside the checkout. Generate a fresh 32-byte random value for each, as in the local example. Store them in your password manager. These are application credentials. Your devices never need a Cloudflare management token.
3. Compile and check the bundle with `npx wrangler deploy --dry-run`. Deploy the Worker, viewer assets and secrets together with `npm run deploy -- --secrets-file /absolute/private/path/worker.env`. Read the HTTPS address from the result.
4. Open that address in a browser. **Shared library** prompts for a token. Upload a synthetic floor plan and confirm you can open it from a second device. A clean library initially has zero shared scans.

To connect iPhone build 18, enter the HTTPS origin and write token under **Settings → Sharing server**, then choose **Check connection** and **Save connection**. From the saved visit, use **Files → Share to server → Review upload → Upload**. In the desktop viewer use **Connect to server**, enter the same origin, open the server and enter a token. Android can open that address with its **Server** button. A compatible MCP client uses the same origin followed by `/mcp` with a bearer token. AI photo review has its own connection.

## File sizes and persistence

This Worker accepts one file per request, up to 95 MiB (99,614,720 bytes). It streams larger uploads to R2 in parts, verifies a SHA-256 digest, and supports byte-range downloads. The Go/Docker server accepts up to 4 GiB per file by default. Choose that deployment for larger exports. MCP returns files up to 4 MiB on either backend.

The R2 bucket stores both the index and immutable content under `openwalkthrough/v1/`. Preserve the full prefix when backing up the library. A successful replacement keeps the preceding content object, so allow for older revisions in storage estimates. Cloudflare meters Worker and R2 usage in the account that owns the deployment.
