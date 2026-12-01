"""Team news ingestion from MLB.com's official per-team RSS feeds.

Self-contained Phase-1 feature: a `news_articles` table, an ingester that
walks all 30 teams' feeds and upserts items (deduped on URL), and read
helpers for the `/news` endpoint. Not wired into the nightly pipeline — the
manual `/admin/refresh-news` endpoint drives it for now.

Team identity: `team_code` is the app's canonical Lahman team code (the same
`team_id` used in `team_seasons` and the leaderboard/team-leaders filters,
e.g. CHN=Cubs, LAN=Dodgers, NYA=Yankees), so the rest of the app can query
news with the codes it already has.

MLB.com feed quirks (verified against the live feeds):
  • Per-team URL: https://www.mlb.com/{slug}/feeds/news/rss.xml
  • Items carry <title>, <link>, <pubDate> (RFC-822) and an <image href> we
    never read (no article images — see below). They usually have NO
    <description>, so `summary` is typically null.
"""
import calendar
import datetime
import logging
import re
import time
from typing import Optional

import feedparser
import requests
from bs4 import BeautifulSoup
from sqlalchemy import text

from database import connection

log = logging.getLogger("news")

# Canonical app team code (Lahman) → MLB.com URL slug. All 30 validated to
# return HTTP 200 + valid RSS with items.
_TEAM_SLUGS: dict[str, str] = {
    "ARI": "dbacks",   "ATL": "braves",    "BAL": "orioles",
    "BOS": "redsox",   "CHA": "whitesox",  "CHN": "cubs",
    "CIN": "reds",     "CLE": "guardians", "COL": "rockies",
    "DET": "tigers",   "HOU": "astros",    "KCA": "royals",
    "LAA": "angels",   "LAN": "dodgers",   "MIA": "marlins",
    "MIL": "brewers",  "MIN": "twins",     "NYA": "yankees",
    "NYN": "mets",     "OAK": "athletics", "PHI": "phillies",
    "PIT": "pirates",  "SDN": "padres",    "SFN": "giants",
    "SEA": "mariners", "SLN": "cardinals", "TBA": "rays",
    "TEX": "rangers",  "TOR": "bluejays",  "WAS": "nationals",
}

_SOURCE      = "mlb"
_SOURCE_NAME = "MLB.com"
_FEED_URL    = "https://www.mlb.com/{slug}/feeds/news/rss.xml"
_USER_AGENT  = "BaseballStatsApp/1.0 (+https://baseball-stats-app)"
_FETCH_TIMEOUT_SECONDS = 25
_POLITE_DELAY_SECONDS  = 0.3
_RETENTION_DAYS        = 30
_SUMMARY_MAX_CHARS     = 600

# ---------------------------------------------------------------------------
# Article images: NONE (removed again 2026-12-01, Isaac). MLB's press photos aren't
# ours to show. They were taken out on 2026-08-15, brought back the next day held
# in memory only, and the pre-release audit found they were still on screen —
# where a URL is kept doesn't change what users see. The feed's image is never
# read now; every article goes out with image_url null and the app shows its
# newspaper icon. The news_articles.image_url column stays, inert (see the schema).

# ---------------------------------------------------------------------------
# Schema
# ---------------------------------------------------------------------------
# ⚠️ EVERY statement names the table `public.news_articles`, never bare. User
# requests run with search_path = visible, public (the Negro Leagues switch,
# nel_visibility.py), and `ensure_news_table()` runs on every /news request: a
# bare CREATE TABLE IF NOT EXISTS made an EMPTY visible.news_articles on the
# first request after the switch went on (2026-11-28), and every read then hit
# that copy — Home's news section vanished for three days while the real table
# kept filling.

_CREATE_TABLE_SQL = """
CREATE TABLE IF NOT EXISTS public.news_articles (
    id           BIGSERIAL PRIMARY KEY,
    source       TEXT NOT NULL,
    source_name  TEXT NOT NULL,
    team_code    TEXT NOT NULL,
    title        TEXT NOT NULL,
    summary      TEXT,
    url          TEXT NOT NULL,
    -- RETAINED, NEVER WRITTEN, NEVER READ (since 2026-08-15). Article images
    -- were removed; the column stays because dropping it would open a window
    -- during a rolling deploy where the previous revision still INSERTs into
    -- it. Existing values are nulled by a one-off backfill run AFTER this code
    -- deploys — running it before would let the old code repopulate them on
    -- the next poll.
    image_url    TEXT,
    published_at TIMESTAMPTZ,
    fetched_at   TIMESTAMPTZ NOT NULL DEFAULT now()
)
"""
# Unique index on url is the ON CONFLICT dedupe target; composite index
# powers the team-scoped newest-first query.
_CREATE_URL_INDEX_SQL  = (
    "CREATE UNIQUE INDEX IF NOT EXISTS ix_news_articles_url "
    "ON public.news_articles (url)"
)
_CREATE_TEAM_INDEX_SQL = (
    "CREATE INDEX IF NOT EXISTS ix_news_team_published "
    "ON public.news_articles (team_code, published_at DESC)"
)


def ensure_news_table() -> None:
    """Create the table + indexes if missing. Idempotent — safe to call on
    every request / run (CREATE ... IF NOT EXISTS is a no-op once present)."""
    with connection.get_session() as db:
        db.execute(text(_CREATE_TABLE_SQL))
        db.execute(text(_CREATE_URL_INDEX_SQL))
        db.execute(text(_CREATE_TEAM_INDEX_SQL))


# ---------------------------------------------------------------------------
# Parsing helpers
# ---------------------------------------------------------------------------

def _strip_html(value: Optional[str]) -> Optional[str]:
    """Plain text from an HTML/CDATA summary, whitespace-collapsed and
    trimmed. Returns None for empty/missing input."""
    if not value:
        return None
    txt = BeautifulSoup(value, "html.parser").get_text(separator=" ")
    txt = re.sub(r"\s+", " ", txt).strip()
    if not txt:
        return None
    return txt[:_SUMMARY_MAX_CHARS].rstrip()


def _published_to_utc(entry) -> Optional[datetime.datetime]:
    """Parse the item's publish date to a timezone-aware UTC datetime.
    feedparser normalizes `published_parsed` to a UTC struct_time."""
    st = entry.get("published_parsed") or entry.get("updated_parsed")
    if st is None:
        return None
    try:
        epoch = calendar.timegm(st)   # struct_time is UTC → epoch
        return datetime.datetime.fromtimestamp(epoch, tz=datetime.timezone.utc)
    except (ValueError, OverflowError):
        return None


# ---------------------------------------------------------------------------
# Ingest
# ---------------------------------------------------------------------------

# `image_url` is deliberately absent from both the column list and the DO UPDATE
# set. The COLUMN still exists (see _CREATE_TABLE_SQL) — dropping it would open a
# window during a rolling deploy where the previous revision still writes to a
# missing column. Omitting it here means new rows get NULL and, crucially, that
# re-ingesting an existing article no longer refreshes a stored image URL.
_UPSERT_SQL = text("""
    INSERT INTO public.news_articles
        (source, source_name, team_code, title, summary, url, published_at, fetched_at)
    VALUES
        (:source, :source_name, :team_code, :title, :summary, :url, :published_at, now())
    ON CONFLICT (url) DO UPDATE SET
        title      = EXCLUDED.title,
        summary    = EXCLUDED.summary,
        fetched_at = now()
    RETURNING (xmax = 0) AS inserted
""")


def _fetch_feed(team_code: str) -> list:
    """Fetch + parse one team's feed. Returns the feedparser entries.
    Raises on HTTP / parse failure so the caller can record the feed as
    failed."""
    url = _FEED_URL.format(slug=_TEAM_SLUGS[team_code])
    resp = requests.get(
        url, timeout=_FETCH_TIMEOUT_SECONDS, headers={"User-Agent": _USER_AGENT}
    )
    resp.raise_for_status()
    raw = resp.text
    parsed = feedparser.parse(raw.encode("utf-8"))
    if parsed.bozo and not parsed.entries:
        raise ValueError(f"feed did not parse: {parsed.get('bozo_exception')}")
    return parsed.entries


def refresh_news() -> dict:
    """Walk all 30 teams' MLB.com feeds and upsert items into news_articles
    (deduped on url). Each team is isolated in its own try/except so one bad
    feed doesn't abort the run. Prunes articles older than the retention
    window at the end. Returns a per-team + totals summary."""
    ensure_news_table()

    teams: dict[str, dict] = {}
    failed: list[dict] = []
    total_inserted = 0
    total_updated = 0

    for team_code in _TEAM_SLUGS:
        try:
            entries = _fetch_feed(team_code)
        except Exception as exc:   # network / HTTP / parse — record + continue
            log.warning("news: feed failed for %s: %s", team_code, exc)
            failed.append({"team": team_code, "error": str(exc)})
            time.sleep(_POLITE_DELAY_SECONDS)
            continue

        inserted = 0
        updated = 0
        with connection.get_session() as db:
            for entry in entries:
                url = (entry.get("link") or "").strip()
                title = (entry.get("title") or "").strip()
                if not url or not title:
                    continue   # url is the dedupe key; title is required
                row = db.execute(_UPSERT_SQL, {
                    "source":       _SOURCE,
                    "source_name":  _SOURCE_NAME,
                    "team_code":    team_code,
                    "title":        title,
                    "summary":      _strip_html(entry.get("summary")),
                    "url":          url,
                    "published_at": _published_to_utc(entry),
                }).first()
                if row is not None and row.inserted:
                    inserted += 1
                else:
                    updated += 1

        teams[team_code] = {
            "fetched":  len(entries),
            "inserted": inserted,
            "updated":  updated,
        }
        total_inserted += inserted
        total_updated += updated
        time.sleep(_POLITE_DELAY_SECONDS)

    # Retention prune — drop anything past the window so the table stays bounded.
    pruned = 0
    try:
        with connection.get_session() as db:
            result = db.execute(text(
                "DELETE FROM public.news_articles "
                "WHERE published_at < now() - make_interval(days => :days)"
            ), {"days": _RETENTION_DAYS})
            pruned = result.rowcount or 0
    except Exception as exc:
        log.warning("news: retention prune failed: %s", exc)


    return {
        "status":         "ok",
        "teams":          teams,
        "total_inserted": total_inserted,
        "total_updated":  total_updated,
        "failed_feeds":   failed,
        "pruned":         pruned,
    }


# ---------------------------------------------------------------------------
# Read
# ---------------------------------------------------------------------------

def get_news(team: Optional[str] = None, limit: int = 20) -> list[dict]:
    """Newest-first articles, optionally filtered to one team_code. `limit`
    is clamped to 1…50 by the caller. Returns the public article shape."""
    ensure_news_table()
    sql = (
        # image_url is intentionally NOT selected — the column survives for
        # deploy-ordering safety but is never read back out.
        "SELECT id, source_name, team_code, title, summary, url, published_at "
        "FROM public.news_articles "
    )
    params: dict = {"limit": limit}
    if team:
        sql += "WHERE team_code = :team "
        params["team"] = team
    # NULLS LAST so a missing publish date never floats to the top.
    sql += "ORDER BY published_at DESC NULLS LAST, id DESC LIMIT :limit"

    with connection.get_session() as db:
        rows = db.execute(text(sql), params).mappings().all()

    out = [
        {
            "id":           r["id"],
            "source_name":  r["source_name"],
            "team_code":    r["team_code"],
            "title":        r["title"],
            "summary":      r["summary"],
            "url":          r["url"],
            "image_url":    None,   # no article images (see the note at the top)
            "published_at": r["published_at"].isoformat() if r["published_at"] else None,
        }
        for r in rows
    ]

    return out
