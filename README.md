🇰🇷 [한국어](README.ko.md)

<p align="center">
  <a href="https://github.com/broodwar-live/api.broodwar.live#api">
    <picture>
      <source media="(prefers-color-scheme: dark)" srcset=".github/assets/banner-dark.png">
      <img alt="api.broodwar.live: matches and ratings, as JSON" src=".github/assets/banner-light.png" width="100%">
    </picture>
  </a>
</p>

<div align="center">

<p align="center">
  <em>JSON API for broodwar.live — the StarCraft: Brood War community platform.</em><br>
  <em>Player stats. Replay parsing. Openings. Live streams.</em>
</p>

<p align="center">
  <a href="https://elixir-lang.org/">
    <img alt="Elixir" src="https://img.shields.io/badge/Elixir-1.19-4B275F?logo=elixir&logoColor=white&style=for-the-badge">
  </a>
  <a href="https://www.phoenixframework.org/">
    <img alt="Phoenix" src="https://img.shields.io/badge/Phoenix-1.8-FD4F00?logo=phoenixframework&logoColor=white&style=for-the-badge">
  </a>
  <a href="https://www.sqlite.org/">
    <img alt="SQLite" src="https://img.shields.io/badge/SQLite-003B57?logo=sqlite&logoColor=white&style=for-the-badge">
  </a>
  <a href="LICENSE">
    <img alt="License" src="https://img.shields.io/badge/License-MIT-c6a0f6?style=for-the-badge">
  </a>
</p>

</div>

---

`api.broodwar.live` is the slim JSON API behind [broodwar.live](https://broodwar.live). The website itself is a Zola static site on Cloudflare Pages; it calls this API with `fetch()` for dynamic data. This repo has **no HTML, LiveView or static assets**.

What it does:

- Parses uploaded `.rep` files with a Rust NIF ([replay-core](https://github.com/broodwar-live/bw-engine) via Rustler)
- Serves players, matches, replays, openings, balance stats, tournaments and maps
- Polls live streams (Twitch, SOOP/AfreecaTV) every 3 minutes
- Ingests match results (series + per-map games) from Liquipedia (operator-run)
- Computes Elo ratings, head-to-head records, and map/matchup stats from those games

## API

The base URL is `https://api.broodwar.live`, and all endpoints are under `/api`. Errors look like `{"error": {"code": "NOT_FOUND", "message": "..."}}`. Lists take `?page=` and `?per_page=` (default 50, max 200).

```
GET  /api/health                     # Liveness + DB check (used by the deploy health check)
GET  /api/players                    # ?race= &status= &search= &liquipedia_page=
GET  /api/players/:id
GET  /api/players/:id/matches        # Series with games + source, paginated
GET  /api/players/:id/ratings        # Elo history, one point per rated game
GET  /api/players/:id/stats          # Series record + replay-derived stats
GET  /api/matches                    # ?tournament_id= &matchup=
GET  /api/head_to_head               # ?player_a=ID &player_b=ID
GET  /api/rankings                   # ?scene=korea|international &min_games= &active_days=
GET  /api/replays                    # Summaries only (no parsed_data)
GET  /api/replays/:id                # Full parsed replay
POST /api/replays                    # Multipart "file" upload (see below)
GET  /api/openings                   # ?race=T|P|Z &matchup=TvZ
GET  /api/builds
GET  /api/maps
GET  /api/maps/:id/stats             # Matchup winrates on a map
GET  /api/balance                    # Matchup winrates overall + per year, ?map_id=
GET  /api/streams                    # ?platform= &live=true
GET  /api/tournaments[/:slug[/:season]]

POST /api/admin/replays              # Bearer ADMIN_API_KEY: upload + link + rate
POST /api/admin/replays/:id/rate     # Bearer ADMIN_API_KEY: link + rate existing
```

Every statistic carries its sample size (`n`), and responses built from match data include `meta.source` (Liquipedia attribution) plus, per series, `source` with the Liquipedia page, URL and revision id.

### Match data and attribution

Match results come from [Liquipedia](https://liquipedia.net/starcraft) and are licensed under [CC-BY-SA 3.0](https://creativecommons.org/licenses/by-sa/3.0/). Every series stores the Liquipedia page and revision it was read from and links back to it in API responses. If you reuse the data, keep that attribution and the license. The wikitext samples under `test/fixtures/liquipedia/` are Liquipedia content under the same license (revision links are in `test/broodwar/ingestion/match2_test.exs`).

Ingestion (`Broodwar.Ingestion.MatchIngest`, parser in `Broodwar.Ingestion.Match2`):

- Reads Match2 wikitext (`{{Matchlist}}`, `{{Bracket}}`, `{{Match}}`, `{{Map}}`) via `action=query&prop=revisions`, never `action=parse`
- Stores series (`matches`) and games (`games`, one row per map). Walkovers are stored as series with no games. Score-only series (older brackets without per-map results) get `inferred` games with no map, so they count for ratings but not for map stats.
- Upserts are idempotent on `(source_page, source_match_id)`. Series removed from the page are deleted. A bad series is reported, and the rest of the page is still ingested.
- `date_precision` records where a date came from: `minute` / `day` (the match itself), `stage` (group table), `inherited` (previous match on the page) or `tournament` (infobox start date)
- Players are created only from Liquipedia identities. Each opponent's page is first resolved to its canonical Liquipedia title (redirects followed, one request per 50 new titles) and players are matched on that title exactly: titles are case-sensitive, and `SoulKey` and `Soulkey` are two different players. Opponents without a page resolve by alias (case-insensitive) among players with no linked page. Anything ambiguous is reported, not merged.
- A series stores only the race its page states. Where a page omits races, the player's race comes from their own Liquipedia page (50 pages per request), not from another page that happened to mention the name first
- Older OSL/MSL seasons keep each round on its own sub-page. The result pages a page transcludes or links from its tab bar are ingested with it, under the same tournament; each series keeps its sub-page as its source. A bracket repeated on a sub-page is stored once.
- The series score a page states on the opponents is trusted over its per-map winners: where the two differ, the map list is incomplete or wrong, so the stated score is kept and the games are stored as `inferred`. A candidate score that contradicts the declared winner is not used; if nothing consistent is left, the series is skipped and reported.
- A grand-final `advantage` (the head start of the winners'-bracket finalist) counts in the series score but is not a game.
- Only 1v1 opponents are ingested. Team leagues (Proleague-style `{{TeamOpponent}}`) are skipped and reported.

Liquipedia API terms are enforced in code (`Broodwar.Ingestion.LiquipediaThrottle`): a descriptive User-Agent, gzip, at most 1 request every 2 s and 1 `action=parse` every 30 s, across the whole node, with no automatic retries. A 403/429 stops the job.

### Ratings

Elo, updated per game (map) in chronological order (date, then position on the Liquipedia page). Everyone starts at 1500, and K is 40 for a player's first 30 games, 24 up to 100 games, and 16 after that. Walkovers don't count. Replay games count only after an admin links the replay to players. `mix broodwar.recompute_ratings` rebuilds everything in one transaction and is deterministic. Ingestion runs it after each batch.

Why Elo and not Glicko-2: Glicko-2 treats the games inside a rating period as simultaneous and depends on two tuning constants (period length, volatility). For this data, exact game order is known, and the per-game K schedule is easy to audit. Glicko's main advantage, uncertainty for inactive or new players, is covered by a high provisional K and by the rankings filter (`config :broodwar, :rankings, min_games: 20, active_days: 365`). See `Broodwar.Ratings` for details.

### Player identity

`player_aliases` maps names to players: Liquipedia page titles, display names, IDs from player profiles, and in-game names an admin has confirmed. The admin replay endpoints resolve in-game names through aliases and never create players. An unknown or ambiguous name returns `422 UNRESOLVED_PLAYERS` with candidates. Retry with `player_a_id` / `player_b_id`, and that name is remembered as an alias.

### Replay uploads

`POST /api/replays` is anonymous, so it is deliberately limited:

- Max 5 MiB per file (real replays are ~50–300 KB); larger → `413`
- The file must start with the `.rep` magic (`reRS`/`seRS`); otherwise → `422` without touching the parser
- 10 uploads per hour per client IP → `429` with `retry-after` (reads: 600/min per IP)
- Duplicate files (same SHA-256) return the existing replay with `200`
- Anonymous uploads **never** create players or change Elo. Linking replays to players and rating them happens only through the admin endpoints or the operator batch import (`mix broodwar.import_replays`), and at most once per replay.
- Parsed output includes `command_warnings` (unknown or truncated commands the parser skipped). `clean: false` means APM and build-order data may be incomplete.

### Player images

The static site hosts player photos under `https://broodwar.live/images/players/`. The API stores the path and returns an absolute `image_url`; it does not serve images itself.

## Development

Prerequisites: Elixir 1.19.5 on OTP 28 (pinned in `.tool-versions`, which mise and CI read), Rust stable (Rustler compiles the NIF during `mix compile`).

```bash
mix setup            # deps, create + migrate SQLite DB, seeds
mix phx.server       # http://localhost:4000/api/health
mix test
```

CI-equivalent checks:

```bash
mix format --check-formatted
mix compile --warnings-as-errors
mix credo --strict
mix test
(cd native/replay_parser && cargo fmt --check && cargo clippy --all-targets -- -D warnings)
```

Data tasks:

```bash
mix broodwar.ingest_matches --tournament "AfreecaTV/StarCraft League Remastered/17"
mix broodwar.recompute_ratings           # Rebuild Elo from all games
mix broodwar.seed                        # Player profiles + tournament infoboxes from Liquipedia
mix broodwar.import_replays <dir>        # Trusted batch import (links via aliases + rates)
```

`priv/repo/seeds.exs` is for development only and inserts only a few map names. It contains no players, ratings or matches. All competitive data comes from ingestion.

Backfilling history: run `ingest_matches` page by page, or pass several `--tournament` flags (or `--enqueue` to run through Oban). At the throttle, each page costs one request (~2 s), plus one request per 50 new players for races. Some series split results into subpages, which the task lists as transclusions so they can be ingested too. Don't run unattended bulk scrapes. Stop at the first 403/429.

### Replay parser NIF

`native/replay_parser` is the only Elixir binding for replay-core. It depends on `bw-engine` by pinned git `rev` (bump it deliberately with `cargo update -p replay-core` after editing `Cargo.toml`). `bw-engine/crates/replay-nif` is a separate, unused binding; its NIFs are subsets of this crate's `parse/1`.

`native/replay_parser/.cargo/config.toml` sets `git-fetch-with-cli = true` so Cargo uses the `git` CLI, which respects SSH `insteadOf` rewrites in a global git config.

### Configuration

| Env var | Purpose | Default |
|---|---|---|
| `SECRET_KEY_BASE` | Required in prod (`mix phx.gen.secret`) | — |
| `DATABASE_PATH` | SQLite file | set in `Vela.toml` (prod) |
| `PHX_HOST` | Public host | `api.broodwar.live` |
| `ADMIN_API_KEY` | Bearer token for `/api/admin/*`; admin routes are disabled when unset | unset |
| `CLIENT_IP_HEADER` | Header with the real client IP behind the proxy | `cf-connecting-ip` (prod) |
| `TWITCH_CLIENT_ID` / `TWITCH_CLIENT_SECRET` | Twitch polling; skipped when unset | unset |
| `SOOP_CLIENT_ID` / `SOOP_CATEGORY` | SOOP (AfreecaTV) polling; skipped when unset | unset |
| `STATIC_SITE_URL` | Base for player image URLs | `https://broodwar.live` |

SOOP note: the old `openapi.afreecatv.com/broad/search` endpoint returns 404. SOOP's `openapi.sooplive.co.kr/broad/list` requires a `client_id` registered at [developers.sooplive.co.kr](https://developers.sooplive.co.kr), plus the StarCraft category number. Until both are set, SOOP polling is skipped. The request shape is based on SOOP's public Open API and is unverified without a key.

## Deployment (vela)

The API runs as one BEAM release on a Linux server managed by [vela](https://github.com/raskell-io/vela). `Vela.toml` describes it: the release is built on the server (including the Rust NIF), SQLite lives in the app's persistent data directory, and deploys are sequential so two instances never share the database. Migrations run automatically on boot.

The server address is not committed. Pass it to every command with `--server user@host`.

```bash
# 1. Secrets (once)
vela secret set broodwar-api SECRET_KEY_BASE=... --server user@host    # mix phx.gen.secret
vela secret set broodwar-api ADMIN_API_KEY=... --server user@host      # optional: enables /api/admin/*
vela secret set broodwar-api TWITCH_CLIENT_ID=... TWITCH_CLIENT_SECRET=... --server user@host   # optional
vela secret set broodwar-api SOOP_CLIENT_ID=... SOOP_CATEGORY=... --server user@host            # optional

# 2. Deploy the committed HEAD and check it
vela deploy --server user@host
vela status --server user@host
```

In Cloudflare DNS for `broodwar.live`, add an `A` record `api` → the server's IP, **proxied** (orange cloud), with SSL mode Full (strict) and Authenticated Origin Pulls enabled for the zone. Cloudflare passes the real client IP in `CF-Connecting-IP`, which the rate limiter reads (`CLIENT_IP_HEADER`). That header is only trustworthy while the origin accepts nothing but Cloudflare.

Backups: the database is a single file, `/var/vela/apps/broodwar-api/data/broodwar.db`. For a consistent copy, run `sqlite3 broodwar.db ".backup ..."` on the server.

## Related Projects

- [broodwar.live](https://github.com/broodwar-live/broodwar.live) — Zola static site (frontend)
- [bw-engine](https://github.com/broodwar-live/bw-engine) — Rust replay parser and game engine

## Legal Disclaimer

This project is not affiliated with, endorsed by, or associated with Blizzard Entertainment, Inc. or Microsoft Corporation. "StarCraft" and "Brood War" are registered trademarks of Blizzard Entertainment, Inc. This is a free, open-source, non-commercial community project built by fans for fans.

## License

MIT
