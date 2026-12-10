# Model distribution

Cloudflare Workers Free accepts agreement to the exact bundled license revision and returns Hugging Face's expiring CDN URL. The gated repository remains the source of the three pinned archives. This Worker stores no models and does not proxy archive bytes. It uses no R2, database, or paid service.

Production: `https://walavideo-model-distribution.oh1210.workers.dev`

## Deployment

Use the locked dependencies (`npm ci`) and run `npm test`. Authenticate with the official CLI using `wrangler login --scopes account:read workers_scripts:write --use-keyring`, then deploy with the account selected explicitly. Wrangler adds Background Access for credential refresh. Do not request unrelated default scopes. Keyring mode encrypts the credential file with a key in macOS Keychain; preserve that encrypted configuration outside disposable temporary storage for continued administration.

On the current Mac, the dedicated encrypted administrator configuration lives at `~/Library/Application Support/walavideo-model-distribution/cloudflare`. Set `XDG_CONFIG_HOME` to that directory and `WRANGLER_SEND_METRICS=false` for subsequent CLI operations. Do not copy credentials into this repository. The production account is selected with `CLOUDFLARE_ACCOUNT_ID`; it is not an authentication secret.

Keep the Hugging Face repository gated. Create a dedicated fine-grained token with read permission **only** for `ni10jp/walavideo-sfx-coreai`. The owner must enter it directly into the production Worker's `HF_READ_TOKEN` **secret**, using the dashboard or the interactive `wrangler secret put HF_READ_TOKEN` prompt. Never use the existing write token, a plaintext variable, a command-line argument containing the value, source code, or chat. Do not enable preview access to the secret.

The native app's `WALAVIDEO_MODEL_DISTRIBUTION_URL` points to the verified production origin. Its bundled `walavideo-sfx-distribution.json` must match this service's `distribution.json`. Updating legal texts or archives requires updating both manifests; the terms revision is the SHA-256 of document texts joined with NUL separators.

## Contract and controls

- `GET /terms` returns the exact license and notice copies without authentication.
- `POST /downloads` requires JSON containing `accepted: true`, the current `termsRevision`, and one allowed archive name. The body is limited to 1,024 bytes. Other file operations are unavailable.
- The Worker makes a single authenticated HEAD request to the fixed repository/revision, with redirects disabled. It requires the pinned upstream size and SHA-256 and an HTTPS signed URL on the exact CDN allowlist. The credential is never returned or forwarded to a redirect destination.
- Responses use `no-store`; errors have empty bodies. The Worker does not log credentials, request bodies, upstream errors, or signed URLs. Invocation query strings are redacted in Workers Logs.
- A service-wide rate limiter allows 100 requests per 60 seconds per Cloudflare location. It is approximate and is not a global quota. Workers Free's daily request limit also applies. A missing binding, secret, upstream mismatch, or unexpected CDN rejects the download.
- The app sends no account token or cookies, rejects redirects, checks the CDN host and expiry, and verifies the pinned archive size and SHA-256 before extraction. Installation uses a temporary directory; incomplete extraction does not count as installed.

Agreement is an anonymous assertion, not identity verification. A person can submit the public agreement request themselves. A returned CDN URL is a bearer capability usable by its holder until Hugging Face's expiry; it is not single-use. Do not claim that this mechanism proves who read the terms or prevents copying after download.

## Verification and operations

The Node tests exercise consent rejection, pinned requests, malformed upstream metadata/URLs, bounded bodies, cross-site rejection, throttling, and empty errors. Also verify production status codes without printing a granted URL or downloading model bytes: terms 200, missing agreement 403, direct file URL 404, and accepted request with no secret 503.

For a live grant check after secret registration, inspect only the status, allowed host, and expiry in memory; do not print or save its URL. Stop public grants by removing the dedicated Worker secret or revoking its dedicated Hugging Face token. Keep the repository gate enabled. Changing a CDN host requires checking Hugging Face's actual response and updating both allowlists explicitly.

On 2026-10-24 the owner registered `HF_READ_TOKEN` as `secret_text`. The created token's permissions page confirmed only the selected model repository's read permission, with other permissions unchecked. All three production grants returned 200 with approximately one hour of validity; anonymous CDN HEAD requests returned 200 and the pinned byte counts. An altered CDN signature returned 403. Missing consent and a wrong terms revision returned 403; an unknown archive returned 404. The product's actual Swift download client also accepted the live grant and verified the CDN HEAD status and size. Credentials and signed URLs were not printed or saved.

The distribution changes were then integrated into the main working checkout while preserving unrelated work. The arm64 app build, five distribution tests, six existing sound-effect tests, and the complete 40-locale catalog validation passed. After the owner accepted the native terms sheet, the app downloaded, verified, and installed all three archives. Starting medium did not repeat consent after small. Both installed model variants loaded through the product's Core AI code and produced one second of finite, nonzero stereo output at 44.1 kHz. No incomplete extraction directories remained. This is an installation and inference smoke test, not a new sound-quality comparison. The owner's explicit visual approval of the terms sheet remains separate from these checks.
