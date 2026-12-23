# Authentication

## Token Model (ABS 2.33.1)

ABS supports access + refresh token pairs. Both are fully implemented:

- **Access token** — 1 hour expiry (configurable via `ACCESS_TOKEN_EXPIRY` env var on ABS server)
- **Refresh token** — 30 days expiry (configurable via `REFRESH_TOKEN_EXPIRY` env var on ABS server)

The old non-expiring `user.token` was removed in ABS 3.0.0: tokens without `type: "access"`
and `exp` are rejected, and `token`/`isOldToken` are gone from user responses. ABS now
points integrations at API keys; abs-cli keeps using the access/refresh pair.

## HTTP Headers

All requests include a `User-Agent: abs-cli/{version}` header. Some ABS
deployments behind reverse proxies (e.g. Cosmos) reject requests without a
User-Agent, returning 403. Added in v0.1.1.

## Auth Flow

1. **Login:** `POST /login` with `X-Return-Tokens: true` header — response includes
   `user.accessToken` (1h) and `user.refreshToken` (30d) in the JSON body
2. **Pre-request check:** Before every API call, decode the JWT payload (base64, no
   crypto needed) and check the `exp` claim. If the access token expires within 60
   seconds, proactively refresh before making the request.
3. **Proactive refresh:** `POST /auth/refresh` with `X-Refresh-Token: <refreshToken>`
   header — receive new `accessToken` + `refreshToken` pair, save to config, proceed
4. **Fallback:** If a request still returns 401 (e.g., server-side revocation), attempt
   one refresh and retry. If refresh also fails, report the error.
5. **Re-login:** After 30 days of inactivity (refresh token expired) —
   `Error: Session expired. Run: abs-cli login`

This is transparent to the user. They run `abs-cli login` once and the CLI handles
token refresh automatically. The 30-day window covers the "weeks between sessions"
usage pattern for agent workflows.

## Auth Commands

| Command | Description |
|---------|-------------|
| `abs-cli login` | Prompts for server URL, username, password. Stores tokens + server. |
| `abs-cli login --server https://...` | Server via flag, prompts for credentials only. |

## ABS Source Reference

The auth implementation is in `server/auth/TokenManager.js`:
- `generateTempAccessToken()` — creates access tokens with `exp` claim
- `generateRefreshToken()` — creates refresh tokens with 30d expiry
- `handleRefreshToken()` — validates refresh token, rotates both tokens
- `jwtAuthCheck()` — validates JWTs, checks expiration, handles old tokens

Login route is in `server/Auth.js`:
- `POST /login` — accepts `X-Return-Tokens: true` header for API clients
- `POST /auth/refresh` — accepts `X-Refresh-Token` header for non-cookie clients

## Server-side notes

- **Refresh-token grace period.** ABS 2.35 added 60 seconds of server-side
  grace on the previous refresh token after a successful rotation (new
  `lastRefreshToken` / `lastRefreshTokenExpiresAt` columns on the session
  row, written by `rotateTokensForSession`; `POST /auth/refresh` accepts
  either the current or the prior refresh token within the window). This
  guards against a race between two concurrent refresh callers each issuing
  a fresh token. ABS 2.36 widened the window to 10 minutes and made it
  configurable (`TokenManager.RefreshTokenGracePeriod`,
  `REFRESH_TOKEN_GRACE_PERIOD` env var). abs-cli is single-process and never
  issues concurrent refreshes, so the grace period is transparent — no CLI
  behavior change. Request and response shapes are unchanged.

- **v2.36 bearer-token type check.** A refresh token is rejected when
  presented as a `Bearer` credential
  (`TokenManager.isBearerAccessTokenPayload` gates both the passport JWT
  strategy and socket auth, rejecting payloads with `type === 'refresh'`).
  abs-cli sends only its access token as `Bearer` and presents the refresh
  token exclusively via the `X-Refresh-Token` header on
  `POST /auth/refresh` — no change needed.

- **Diagnostic logging.** Run any command with `--debug` (or set
  `ABS_DEBUG=1`) to emit token-refresh decisions to stderr. See
  README "Logging" for full details.
