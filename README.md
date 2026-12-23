# abs-cli

A command-line interface for [Audiobookshelf](https://www.audiobookshelf.org/). Built for agent-driven metadata management — pipe JSON in, get JSON out.

Native AOT binary. No runtime required. ~10 MB.

> **Note:** This tool was built using agentic software engineering (AI-assisted coding) and reviewed by a human. See the git history for details.

## Features

- **JSON-only output** — stdout is always valid JSON matching the ABS API, errors go to stderr
- **Native AOT** — single self-contained binary, no .NET runtime needed
- **Upload with collision protection** — upload audiobooks/ebooks, detect duplicate filenames, auto-prefix or manifest-rename
- **Metadata search** — query ABS-configured providers (Audible, Google Books, etc.) and apply results
- **Backup & restore** — safety-net backups before bulk operations
- **Config precedence** — CLI flags > environment variables > config file
- **Token management** — automatic JWT refresh, proactive expiry detection
- **Batch operations** — update or fetch multiple items in one call
- **Filtering & pagination** — base64 filter encoding, sort, page, limit (default 50)

## Installation

### Homebrew (macOS / Linux)

```bash
brew tap thomaslazar/abs-cli
brew install abs-cli
```

### Install script (macOS / Linux)

```bash
curl -fsSL https://raw.githubusercontent.com/thomaslazar/abs-cli/main/install.sh | bash
```

Installs to `~/.local/bin/abs-cli`. Override with environment variables:

```bash
# specific version
curl -fsSL https://raw.githubusercontent.com/thomaslazar/abs-cli/main/install.sh | ABS_CLI_VERSION=v0.3.0 bash

# custom directory
curl -fsSL https://raw.githubusercontent.com/thomaslazar/abs-cli/main/install.sh | ABS_CLI_INSTALL_DIR=/usr/local/bin bash
```

### Install script (Windows)

```powershell
irm https://raw.githubusercontent.com/thomaslazar/abs-cli/main/install.ps1 | iex
```

Installs to `%LOCALAPPDATA%\abs-cli\`. Override with environment variables:

```powershell
# specific version
$env:ABS_CLI_VERSION = "v0.3.0"; irm https://raw.githubusercontent.com/thomaslazar/abs-cli/main/install.ps1 | iex

# custom directory
$env:ABS_CLI_INSTALL_DIR = "C:\tools\abs-cli"; irm https://raw.githubusercontent.com/thomaslazar/abs-cli/main/install.ps1 | iex
```

### Deb package (Debian / Ubuntu)

Download from the [latest release](https://github.com/thomaslazar/abs-cli/releases/latest):

```bash
sudo dpkg -i abs-cli_0.3.0_amd64.deb
```

### Download a release

Grab the binary for your platform from the [latest release](https://github.com/thomaslazar/abs-cli/releases/latest):

| Platform | Binary |
|----------|--------|
| Linux x64 | `abs-cli-linux-x64` |
| Linux ARM64 | `abs-cli-linux-arm64` |
| macOS Apple Silicon | `abs-cli-osx-arm64` |
| macOS Intel | `abs-cli-osx-x64` |
| Windows x64 | `abs-cli-win-x64.exe` |
| Windows ARM64 | `abs-cli-win-arm64.exe` |

```bash
chmod +x abs-cli-linux-x64
mv abs-cli-linux-x64 ~/.local/bin/abs-cli
```

**macOS users:** The binaries are not signed or notarized. macOS Gatekeeper
will block them on first run. Remove the quarantine attribute to allow
execution:

```bash
sudo xattr -d com.apple.quarantine abs-cli-osx-arm64
```

### Build from source

Requires [.NET 10 SDK](https://dotnet.microsoft.com/download/dotnet/10.0).

```bash
dotnet publish src/AbsCli/AbsCli.csproj -c Release -r linux-x64 --self-contained true /p:PublishAot=true
# Binary at: src/AbsCli/bin/Release/net10.0/linux-x64/publish/abs-cli
```

## Quick start

```bash
# Authenticate
abs-cli login --server https://your-abs-server.com

# List libraries
abs-cli libraries list

# Set a default library
abs-cli config set defaultLibrary <library-id>

# List items
abs-cli items list

# Search
abs-cli search --query "Brandon Sanderson"

# Upload a book
abs-cli upload --title "The Hobbit" --author "J.R.R. Tolkien" --files hobbit.m4b --wait

# Search metadata providers
abs-cli metadata search --provider audible.de --title "The Hobbit" --author "Tolkien"

# Update metadata
echo '{"metadata":{"title":"New Title"}}' | abs-cli items update --id <item-id> --stdin

# Create a backup before bulk changes
abs-cli backup create
```

## Agent use cases

abs-cli is designed as a set of sharp primitives that AI agents compose into workflows. The CLI handles the ABS API; the agent handles the decisions.

### Upload and catalogue new books

Point an agent at a directory of audiobook or ebook files. The agent:

1. Inspects the local files (filenames, directory structure, embedded metadata)
2. Determines author, title, series, and sequence from what it finds
3. Creates a backup (`abs-cli backup create`) as a safety net
4. Uploads the files (`abs-cli upload --author "..." --title "..." --series "..." --sequence N --wait --files ...`)
5. Searches a metadata provider (`abs-cli metadata search --provider audible.de --title "..." --author "..."`)
6. Reviews the results, picks the best match (checking language, narrator, series info)
7. Applies the metadata (`abs-cli items update --id <id> --input <metadata.json>`)

For multi-part audiobooks with files split across directories (e.g. "Part 1-2", "Part 3"), the agent uses `--prefix-source-dir` to avoid filename collisions, or builds a `--files-manifest` for explicit per-file naming.

### Metadata cleanup on request

You notice a problem in your library — lots of audiobooks missing the language field, inconsistent series naming, books without covers. You tell the agent what to fix:

> "I noticed many audiobooks are missing the language field. Can you check my library, determine the correct language for each, and fix the metadata? Ask me if you're unsure about any."

The agent:

1. Creates a backup (`abs-cli backup create`)
2. Searches for affected items (`abs-cli search`, `abs-cli items list --limit 200` with pagination for broader checks)
3. For each affected item, inspects existing metadata (author name, title, description) to infer the language — or searches a provider to confirm (`abs-cli metadata search --provider audible.de --title "..."`)
4. Applies fixes it's confident about (`echo '{"metadata":{"language":"German"}}' | abs-cli items update --id <id> --stdin`)
5. Asks you about ambiguous cases — "This book has a German author but an English title, which language should I set?"

Same pattern works for any metadata issue: missing series assignments, inconsistent author naming, books without ASIN/ISBN, missing covers. You describe the problem, the agent investigates and fixes, escalating when unsure.

## Configuration

Config is stored at `~/.abs-cli/config.json`. Values resolve in this order:

1. **CLI flags** (`--server`, `--token`, `--library`)
2. **Environment variables** (`ABS_SERVER`, `ABS_TOKEN`, `ABS_LIBRARY`)
3. **Config file**

```bash
# View current config
abs-cli config get

# Set values
abs-cli config set server https://abs.example.com
abs-cli config set defaultLibrary <library-id>
```

## Commands

| Command | Description |
|---------|-------------|
| `login [--server <url>] [--username <u>] [--password <pw> \| --password-stdin]` | Authenticate and store tokens (flags fall back to interactive prompt) |
| `config get` | Show current configuration |
| `config set <key> <value>` | Set a configuration value (`server`, `defaultLibrary`) |
| `libraries list` | List all libraries |
| `libraries get --id <id>` | Get a single library |
| `libraries scan [--force]` | Trigger a library scan (admin, async) |
| `libraries create --name <n> --folder <path>... [--media-type] [--provider] [--icon]` | Create a library (admin; folders are server-side, created if missing) |
| `libraries update --id <id> [--name] [--media-type] [--provider] [--icon] [--display-order]` | Edit library fields (admin; folders not editable) |
| `libraries delete --id <id>` | Delete a library and ALL its contents (admin; destructive cascade) |
| `libraries reorder {--input <file> \| --stdin}` | Reorder libraries by display order (admin) |
| `items list` | List items (`--filter`, `--sort`, `--limit`, `--page`, `--desc`) |
| `items get --id <id> [--expanded] [--include progress,rssfeed,share,downloads]` | Get a single item (`--expanded` returns `libraryFiles[]`, `lastScan`, `scanVersion`; `--include` auto-implies `--expanded`) |
| `items update --id <id> {--input <file> \| --stdin}` | Update item metadata (JSON body from file or stdin; inline JSON no longer accepted) |
| `items batch-update` | Batch update items (`--input <file>` or `--stdin`) |
| `items batch-get` | Batch get items by ID (`--input <file>` or `--stdin`) |
| `items scan --id <id>` | Scan a single item (admin, sync) |
| `items cover set --id <id> [--url \| --file]` | Apply a cover image (requires update and upload) |
| `items cover link --id <id> --path <path>` | Use an image among the item's files as its cover (requires update) |
| `items cover get --id <id> --output <path>` | Download the cover image |
| `items cover remove --id <id>` | Remove the cover |
| `items file download --id <id> --ino <ino> --output <path\|->` | Download a single file of an item (requires download) |
| `items file delete --id <id> --ino <ino>` | Delete a single file from disk (requires delete — destructive) |
| `items file ffprobe --id <id> --ino <ino>` | Print raw ffprobe data for an audio file (admin) |
| `items chapters lookup --asin <asin> [--region <r>]` | Look up chapter timings on Audnexus by ASIN |
| `items chapters set --id <id> {--input <file> \| --stdin}` | Write chapters onto an item (DB + sidecar; does NOT touch audio file) |
| `items toggle-ebook-status --id <id> --ino <ino>` | Toggle which ebook file is primary on a multi-format item |
| `items encode-m4b start --id <id> [--codec \| --bitrate \| --channels]` | Merge multi-file audiobook into a single tagged `.m4b` (admin) |
| `items encode-m4b cancel --id <id>` | Cancel a pending encode-m4b task (admin) |
| `items embed-metadata --id <id> [--no-backup] [--force-embed-chapters] [--wait]` | Embed ABS metadata into the audio files via ffmpeg (admin) |
| `items batch-embed-metadata {--input <file> \| --stdin} [...]` | Batch variant of `items embed-metadata` (admin) |
| `items progress get --library-item <lid>` | Read your progress on a library item |
| `items progress set --library-item <lid> [flags]` | Set / mark finished / clear progress fields (typed flags; `--finished-at` requires `--is-finished true`) |
| `items progress remove --library-item <lid>` | Clear all progress for an item (both audio + ebook) |
| `items batch-update-progress {--input <file> \| --stdin}` | Bulk update progress from a JSON array |
| `items delete --id <id> [--hard]` | Delete an item (soft = DB only; `--hard` also removes files) |
| `items batch-delete {--input <file> \| --stdin} [--hard]` | Delete multiple items by ID |
| `me` | Show the currently authenticated user |
| `collections list [--library <id>] [--limit] [--page] [--include rssfeed]` | List collections in a library (paginated) |
| `collections get --id <id> [--include rssfeed]` | Get a single collection (expanded) |
| `collections create [--library <id>] --name <n> [--description <d>] {--input <file> \| --stdin}` | Create a collection (requires at least one book) |
| `collections update --id <id> [--name <n>] [--description <d>\|""]` | Edit name and/or description |
| `collections reorder --id <id> {--input <file> \| --stdin}` | Reorder existing books (does NOT add/remove) |
| `collections delete --id <id>` | Delete a collection |
| `collections add --id <id> --book <lid>` | Add a single book to a collection |
| `collections remove --id <id> --book <lid>` | Remove a single book from a collection |
| `collections batch-add --id <id> {--input <file> \| --stdin}` | Add multiple books (silently skips duplicates) |
| `collections batch-remove --id <id> {--input <file> \| --stdin}` | Remove multiple books (tolerates missing) |
| `playlists list [--library <id>] [--limit] [--page]` | List your playlists in a library (paginated; per-library) |
| `playlists get --id <id>` | Get a single playlist (expanded) |
| `playlists create [--library <id>] --name <n> [--description <d>] [{--input <file> \| --stdin}]` | Create a playlist (books optional — empty allowed) |
| `playlists update --id <id> [--name <n>] [--description <d>]` | Edit name and/or description (description cannot be cleared) |
| `playlists reorder --id <id> {--input <file> \| --stdin}` | Reorder existing items (full ordered list; does NOT add/remove) |
| `playlists delete --id <id>` | Delete a playlist |
| `playlists add --id <id> --book <lid>` | Add a single book (must be in the playlist's library) |
| `playlists remove --id <id> --book <lid>` | Remove a single book (emptying deletes the playlist) |
| `playlists batch-add --id <id> {--input <file> \| --stdin}` | Add multiple books (silently skips duplicates) |
| `playlists batch-remove --id <id> {--input <file> \| --stdin}` | Remove multiple books (emptying deletes the playlist) |
| `playlists create-from-collection --collection <id>` | Snapshot a collection into a new playlist (books only) |
| `series list` | List series (`--limit`, `--page`) |
| `series get --id <id>` | Get a single series |
| `series update --id <id> [--name <n>] [--description <d>\|""]` | Edit name and/or description (no merge-on-rename — see help) |
| `authors list` | List authors (paginated: `--limit`, `--page`, `--sort`, `--desc`) |
| `authors get --id <id>` | Get a single author |
| `authors match --id <id>` | Apply Audnexus author data (destructive — writes asin / imagePath / description) |
| `authors lookup --name <text>` | Read-only Audnexus probe by name |
| `authors update --id <id>` | Edit name / description / asin (surfaces ABS's auto-merge-on-rename) |
| `authors delete --id <id>` | Delete author and unlink from all books |
| `authors image set --id <id> --url <url>` | Apply an author image (URL only — ABS downloads) |
| `authors image get --id <id> --output <path>` | Download the author image |
| `authors image remove --id <id>` | Remove the author image |
| `narrators list` | List narrators in a library |
| `narrators rename <old-narrator> <new-narrator>` | Rename a narrator across a library (update; merges if new name exists) |
| `narrators delete <narrator>` | Remove a narrator from a library (update — not delete) |
| `tags list` | List all tags (admin; server-sorted) |
| `tags rename <old-tag> <new-tag>` | Rename a tag across all items (admin; merges if new name exists) |
| `tags delete <tag>` | Remove a tag from all items (admin) |
| `genres list` | List all genres (admin; unsorted) |
| `genres rename <old-genre> <new-genre>` | Rename a genre across all items (admin; merges if new name exists) |
| `genres delete <genre>` | Remove a genre from all items (admin) |
| `search --query <text>` | Search across a library |
| `upload` | Upload files to a library (`--title`, `--author`, `--series`, `--sequence`, `--wait`, `--files`, `--prefix-source-dir`, `--files-manifest`, `--overwrite`) |
| `backup create` | Create a server backup (admin) |
| `backup list` | List available backups (admin) |
| `backup apply --id <id>` | Restore from a backup (admin) |
| `backup download --id <id> --output <path>` | Download a backup file (admin) |
| `backup delete --id <id>` | Delete a backup (admin) |
| `backup upload --file <path>` | Upload a backup file (admin) |
| `cache purge-items` | Purge per-item cache backups: encode-m4b + embed-metadata --backup copies (admin) |
| `cache purge` | Purge all server cache: items + covers + images (admin) |
| `metadata search` | Search a metadata provider (`--provider`, `--title`, `--author`) |
| `metadata providers` | List available metadata providers |
| `metadata covers` | Search for cover images (`--provider`, `--title`, `--author`) |
| `tasks list` | List active and recent tasks |
| `changelog [--all]` | Print release notes from the bundled `CHANGELOG.md` (offline) |
| `self-test` | Verify binary integrity (AOT validation, no network required) |

Every command supports `--help` with examples and reference sections. Commands that require a non-default ABS permission render a `Permission required:` block at the top of their `--help` (one or more of `admin`, `update`, `upload`, `download`, `delete` — all listed are required); the absence of that block means any authenticated user can run the command.

Add `--help-full` to see the full help including `Response shape:` blocks. Plain `--help` omits those blocks (printing a one-line pointer instead) to keep output scannable — this CLI is designed for AI-agent consumption where terse default help reduces noise.

For a complete map of the Audiobookshelf HTTP API and which endpoints the CLI implements, see [docs/abs-api-coverage.md](docs/abs-api-coverage.md).

## Logging

Errors and warnings go to stderr by default with a timestamp + level prefix:

```
2026-05-19T14:23:45.123Z ERROR Permission denied. This operation requires 'update' permission.
2026-05-19T14:23:45.123Z WARN  ABS server version 2.37.0 has not been tested with this version of abs-cli.
```

Add `--debug` to any command (or set `ABS_DEBUG=1` in the environment) to also emit one stderr line per HTTP call (method + full URL + status code, plus the response body on non-2xx), token-refresh decisions, and version-check decisions.

Add `--log-json` to switch stderr output to single-line JSON:

```
{"timestamp":"2026-05-19T14:23:45.123Z","level":"Error","message":"Permission denied. …"}
```

The bearer token, refresh token, request bodies, and Authorization header are never logged.

> **Breaking change (v0.5.0):** Error and warning prefixes changed from `Error: …` / `Warning: …` to `2026-05-19T14:23:45.123Z ERROR …` / `WARN …`. Message bodies are unchanged. Scripts that substring-match content keep working; scripts that match the old prefix verbatim need to update.

## Development

### Dev container (recommended)

The repo includes a dev container with .NET 10, clang, and Docker support. Open in VS Code or GitHub Codespaces.

### Running tests

```bash
# Unit tests
dotnet test tests/AbsCli.Tests/AbsCli.Tests.csproj

# Self-test (AOT integrity checks, no network needed)
dotnet run --project src/AbsCli/AbsCli.csproj -- self-test

# Full smoke test against a live ABS instance
docker compose -f docker/docker-compose.yml up -d
bash docker/seed.sh
bash docker/smoke-test.sh                          # builds AOT binary + runs the smoke suite
docker compose -f docker/docker-compose.yml down -v
```

### Project structure

```
src/AbsCli/
  Commands/       # CLI command definitions (System.CommandLine)
  Services/       # Business logic (API orchestration)
  Api/            # HTTP client, endpoints, filter encoder, filename sanitizer, NFC composer, token helper
  Models/         # DTOs matching ABS API JSON exactly (all registered in JsonContext for AOT)
  Configuration/  # Config file, env var, flag resolution
  Output/         # JSON stdout, stderr error helpers
tests/AbsCli.Tests/
  Api/            # FilterEncoder, TokenHelper, FilenameSanitizer, UnicodeNfc unit tests
  Commands/       # Help output, response-shape drift, command-specific tests
  Configuration/  # ConfigManager unit tests
tools/
  GenerateResponseExamples/  # Generates ResponseExamples.g.cs (sample JSON per type for --help)
  GenerateNfcTables/         # Generates UnicodeNfc.g.cs from ICU (run manually)
docker/
  docker-compose.yml  # Local ABS instance for testing
  seed.sh             # Seed test data (15 audiobooks + 1 multi-ebook fixture, 7 authors, 3 series, 5 users)
  smoke-test.sh       # End-to-end CLI smoke tests
```

See [docs/](docs/) for architecture, authentication, build targets, and more.

## Compatibility

Tested against Audiobookshelf **2.39.0 — 3.0.1**. The CLI warns on login if the server version is outside the tested range. See [docs/abs-compatibility.md](docs/abs-compatibility.md) for the full compatibility matrix and policy.

## License

[MIT](LICENSE)
