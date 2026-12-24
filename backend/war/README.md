# Our WAR (versions 1 to 3)

This package computes wins above replacement from our own data. It holds the calculation, its frozen settings and the
scripts that build its inputs. It never reads the stored Baseball-Reference WAR columns, and
`tests/test_war_v1_package.py` checks that no file in this package names them.

**Status (2026-11-17): code only.** It stores nothing, the server doesn't read it, and there's no nightly job yet. Each of
those is a later step that needs its own approval. Three independent reviews (2026-11-16 and 11-17) found problems; all
are fixed here except the nightly freeze rules, which belong to the storage step, and the database fixes listed under
Known limits.

## Versions

- **v1** (`params/war_params_v1.json`, stored 2026-11-18): the method described below.
- **v2** (`params/war_params_v2.json`, approved 2026-11-19): v1 with one change. A pitcher's runs saved are turned
  into wins at the runs per win of *his own games*, using the published pitcher runs-per-win formula:
  ((18 − IP/G) × league RA9 × park + (IP/G) × his RA9) ÷ 18, + 2, × 1.5. The league rate is put in his parks
  (`dyn_rpw_park_adjust`) because his own RA9 is measured there; against a neutral-park league rate, pitchers in
  hitters' parks would get too little credit and pitchers in pitchers' parks too much.
  v1 used the league's runs per win blended 50/50 with Pythagenpat, which left the best starters short: aces since
  2010 came out about 0.8 wins below Baseball-Reference. With v2, aces within one win rise from 68% to 89% (2010–2026)
  and from 84% to 96% (1950–2009); modern aces' careers land within about a win (Maddux, Pedro Martínez, Kershaw).
  The cost is in the heaviest pre-1920 workloads, which were already high and go higher (Alexander, Mathewson,
  Cy Young). Hitters are identical in both versions, and replacement credit is unchanged.
- **v3** (`params/war_params_v3.json`, approved 2026-12-24): v2's formula and settings, unchanged, run again after
  three corrections to the stored season lines. Plate appearances before 1974 or so were often too low (Retrosheet's
  sum over only the games that recorded them; Lou Boudreau 1944 stored 346, official 681), and replacement credit is
  per plate appearance; sacrifice hits became Lahman's; and four 1947 seasons (Doby, Willard Brown, Hank Thompson,
  Bankhead) had Negro Leagues games added in. About 1,900 of 90,284 hitter seasons move by 0.1 wins or more, almost all
  1910–1959; league totals don't move, and neither does 2026.

`build_history.py` builds v3 by default (the version the app serves since 2026-12-24); `--version v1` or `v2` builds an
older one. Run now, v1 and v2 also read the corrected lines, so they no longer reproduce their own stored seasons (which
stay as they were written). `tests/test_war_v2_package.py` checks that v2 is v1 plus exactly its change, and
`tests/test_war_v3_package.py` that v3 is v2's settings exactly.

## What it produces

There's one figure per player-season, from 1871 to the current season. Negro Leagues seasons aren't covered; they're to
be hidden.

### Hitters

- The pieces, all in runs: batting, baserunning, double plays, replacement, position and fielding.
- **Offense** = (batting + baserunning + double plays + replacement) ÷ runs per win.
- **Defense** = (position + fielding) ÷ runs per win.
- **WAR** = Offense + Defense.

A player's plate appearances made as the pitcher are measured against the average hitting pitcher. Those plate
appearances get no replacement, position or fielding credit. A season counts as "pitcher batting" when that share is half
or more.

### Pitchers

**WAR** = wins above average + replacement wins.

Wins above average come from comparing the runs a pitcher allowed with what an average pitcher would allow in the same
parks, in the same league, behind the same defense. Three adjustments follow:

- the result is converted to wins: v1 with a 50/50 blend of linear and Pythagorean wins, v2 and v3 at the runs per win of his own games (see Versions);
- each league-season is re-centered so an average pitcher is worth 0;
- for innings pitched in relief, the result is multiplied by (1 + entry leverage) ÷ 2.

### Rows that can't be rated

- **Players with no plate appearances** (pinch runners, defensive substitutes) are rated on their baserunning, position
  and fielding, with no replacement credit.
- **A pitcher who never batted** gets no hitting row, because there is nothing to rate.
- **Rows with no playing time at all** (no games and no plate appearances; or no innings and no runs) come back in
  `empty`, with a reason.
- **Any other row that can't be rated** comes back in `skipped`, with a reason. That includes six seasons copied under a
  wrong player id, left out until the database is cleaned up (approved 2026-11-17).

## How each piece works

| Piece | Method | Settings (`params/war_params_v1.json`) |
|---|---|---|
| Batting | Each event is worth its run value, measured from that season's play-by-play. League average is non-pitchers. Adjusted for park, with reached-on-error credit and small per-era corrections to event values, then re-centred so position players' batting sums to zero in each league-season. Players traded between leagues use each league's baseline, weighted by their plate appearances there (team-by-team lines from Lahman before 1898, matched by Retrosheet id and confirmed against our season rows). | `bat_delta`, `ibb_weight`, `roe_weight`, `sf_as_out` |
| Baserunning | Steals and caught stealing, plus extra bases taken and outs on the bases on singles and doubles (not on outs in play). | `sb_runs`, `cs_runs`, `xb_runs`, `out_on_bases_runs` |
| Double plays | Grounded into double plays compared with the league rate on chances. | `gidp_runs_pbp`, `gidp_runs_season` |
| Replacement | About 1,000 WAR per 2,430 games, split hitters 58.6% and pitchers 40.9%. It's spread per plate appearance across both leagues; weaker leagues get less (measured from players who switched leagues). Relief innings (the estimated share of his innings in relief) get 0.85 of a starter's replacement credit, and a pitcher traded between leagues gets each league's credit for his innings there. | `hit_rep_share`, `pit_rep_share`, `rep_pool_leagues`, `league_strength_k`, `league_strength_k_1900`, `pit_league_strength_k`, `reliever_rep_weight` |
| Position | Runs per 1,458 innings by position for each decade from the 1870s, interpolated between decades. Re-centered so each league-season sums to 0. | `positions`, `center_positions` |
| Fielding 1910–2025 | Total Zone-style play counting from Retrosheet: plays made vs chances, with hits charged to the responsible fielder, adjusted for park. Also uses the batter × pitcher out pattern, team hits saved on balls in play, arms, double plays and catchers' running game. Weights are held to sensible signs. Seasons from 2003 use the 1989–2002 weights (option B). Re-centered so each league-season sums to 0. | `fld_retro`, `center_fielding` |
| Fielding, current season | The same idea from balldontlie: ball coordinates, totals, double plays and outfield throws from play text, and team hits saved. Calibrated to our own Total Zone values for 2015–2025, and centered per position. | `fld_bdl` |
| Fielding without play-by-play | Season totals (putouts, assists, errors, double plays) compared with league per game. | `fld_totals` |
| Pitchers | League runs allowed per 9 × park, plus a reliever adjustment, minus the defense behind him (the team's fielding runs, catchers included, shared by his balls in play). Team balls in play come from each pitcher's team-by-team lines (stints where they add up; Lahman before 1898). A blank runs-allowed falls back to earned runs. Impossibly low batters-faced counts (some 1901–07 rows) are replaced by 3 × innings + hits + walks + hit batsmen. Before 1910, team hits saved is added directly at half weight, because season-totals fielding doesn't carry it. | `reliever_ra9_shift`, `team_der_weight`, `pythag_blend` (v1), `pitcher_wins_model` + `dyn_rpw_add` + `dyn_rpw_mult` + `dyn_rpw_park_adjust` (v2, v3), `center_pitcher_waa`, `pre1910_team_def_scale` |
| Reliever leverage | Entry leverage index, from a win-expectancy table measured on Retrosheet and applied to balldontlie plays for the current season. | `reliever_leverage`, `start_to_relief_ip_ratio` |
| Runs per win | 10 × √(runs per inning, both teams). | — |

## Where the settings came from

The settings were tuned in November 2026 so that our figures land close to the stored Baseball-Reference ones:

- 94% of regular hitters' seasons within one win;
- 97% of starters' seasons within one win (93% before 1910);
- all but two reliever seasons with 40+ innings within one win (Mike Marshall 1973 +1.0, Lindy McDaniel 1968 −1.5);
- league totals within about 1% in most decades, and every season within about 1% of the 1,000-WAR target.

The tuning scripts read those stored columns, so they live outside this repository, in
`~/baseballstats-tools/scripts/war/v1/`:

- `freeze_params.py`
- `fit_retro.py` and `fit_retro_signed.py` (fielding)
- `fit_bdl.py`
- `fit_totals_eval.py` and `fit_totals_signed.py` (season-totals fielding)
- `fit_bat_delta2.py` (batting corrections)
- `fit_pos_pre1910.py` (1870s–1900s positions)
- `fit_rep_shares.py`

The full record is the audit page linked from the project notes. Once the stored columns are deleted, these scripts can't
run again; the frozen settings here are what remain.

## When a season's figures change (approved 2026-11-16)

- **The current season is provisional.** It's built from balldontlie inputs and recomputed every night.
- **When Retrosheet publishes that season (each winter),** it's recomputed once from Retrosheet and becomes final.
- **A finished season changes only when we deliberately release a new formula version.** The storage step will hold
  versions side by side.

Rebuilding inputs can still nudge recent final seasons. Park factors use the season after, and league strength uses a
±4-year window. So final seasons must be stored, not recomputed. The storage step enforces this.

## Running it

Everything here is read-only.

```bash
export WAR_INPUTS=~/baseballstats-tools/scripts/war        # where the input files go
export WAR_SEASON=2026                                     # the balldontlie (current) season
# 1. inputs (needs the Retrosheet DuckDB and the balldontlie download on this machine)
for b in retro_coverage retro_positions retro_batting retro_roe retro_fielding retro_zone retro_catchers \
         retro_total_zone retro_batter_range retro_team_hits_saved retro_leverage league_strength \
         league_strength_pre1900 bdl_season bdl_fielding bdl_runners bdl_leverage; do <backend python> war/builders/$b.py; done
# 2. compute every season to a local file
<backend python> -m war.build_history
# 3. check it still matches the reviewed numbers
<backend python> tests/test_war_v1_package.py
# once Retrosheet publishes the balldontlie season: recompute every season from Retrosheet only (the 'final' run)
<backend python> -m war.build_history --season 0 --through 2026
```

`builders/bdl_download.py` and `builders/bdl_plays.py` download a season from balldontlie. That's about 22,500 requests,
one at a time, and needs `BDL_KEY`. Both are resumable. They write the raw layout (1.5 GB for 2026) that the four
`bdl_*` builders' command lines read from `WAR_BDL_DIR`.

For the nightly update, `bdl_store.py` keeps the current season as one small compressed file per game (40 MB for 2026),
fetching only new games, games whose line score changed, and the last few days' games again for scorer corrections:

```bash
<backend python> -m war.bdl_store sync   --season 2027 --root <store folder>       # needs BDL_KEY; read-only otherwise
<backend python> -m war.bdl_store status --season 2027 --root <store folder>
<backend python> -m war.bdl_store import --season 2026 --root <store folder> --raw ~/baseballstats-tools/data/bdl2026
```

`provisional.py` is the nightly current-season update: one run at a time (advisory lock), only from Opening Day to three
days after the last regular-season day, download → build → `compute(y0=S, current=S)` on one read-only database snapshot
→ checks that each input arrived → a guarded replacement of the season's provisional rows (mode `write` only; `dry_run`
reports what it would do). It reads the small static inputs in `static/current_season.json` (178 KB, written by
`python -m war.static_inputs export`; see `static_inputs.py` for what's in it and why nothing else is needed), not the
input files. On 2026 it reproduces the stored rows (`dry_run` reports "unchanged").

Before Retrosheet publishes last season, park factors borrow it from our own game logs (`parks.build`: matches
Retrosheet's 2025 factors within 0.001), and "same ballpark as last season" compares balldontlie's venue names (the
static file keeps 2026's), since team_seasons has no 2026 park names. Team-defense park factors (`tder`) have no such
fallback: two seasons past Retrosheet (2027) they are 1.0 until it publishes. A team in a different ballpark than last
season is listed in every night's warnings with both names (2026: the Rays, back at Tropicana): if balldontlie only
renamed the park, add the new name to last season's venues in the static file and the team borrows again.

Games balldontlie gave no lineups or no plate appearances are used as they are (2026's twelve Opening Day games never
got any), up to max(25, 1.5% of stored games); past that the night is refused as a feed outage. Two cases are left as
they are, on purpose: a nightly that half-fails (some players' season lines a day old) still feeds the WAR step, and the
catch-up four hours later refreshes every player whose games are behind, and the WAR step runs again after it; and a refusal that compares with last night (a jump, a new row
above 1.5 wins, dropped rows) repeats every night until someone checks it and sends `accept_change`, which monitoring
alerts on the first night.

The server runs it after the nightly and after each catch-up (`WAR_NIGHTLY` = off | dry_run | write, default off),
saves each report under `WAR_STORE/reports` (the /data volume), and serves the last one at `GET /war/nightly-status`,
which `.github/workflows/war-nightly-freshness.yml` checks twice a day.

```bash
<backend python> -m war.provisional --season 2026 --root <store folder> --no-download --force --mode dry_run
```

Each `bdl_*` builder is a `build(...)` function of the season's games in memory (`bdl_store.load()` hands them over),
which the nightly calls directly. `tests/test_war_bdl_builders.py` checks that all of 2026 built from the store equals
the build from the raw download, value for value. balldontlie lists the All-Star Game as a regular-season final between
two 'Unknown' teams; both paths leave it out.

| Input file | Built by | From |
|---|---|---|
| `coverage.json`, `coverage_league.json` | `retro_coverage.py` | Retrosheet, Lahman |
| `posPA.pkl` | `retro_positions.py` | Retrosheet |
| `bat_raw.pkl` (run values, baserunning, double plays) | `retro_batting.py` | Retrosheet |
| `roe.pkl` | `retro_roe.py` | Retrosheet |
| `fld2_raw.pkl` (range, double plays, arms, catchers) | `retro_fielding.py` | Retrosheet |
| `zfld_raw.pkl` | `retro_zone.py` | Retrosheet |
| `cat_raw.pkl` | `retro_catchers.py` | Retrosheet |
| `tz_raw.pkl` | `retro_total_zone.py` | Retrosheet |
| `rb_raw.pkl` | `retro_batter_range.py` | Retrosheet |
| `tder_raw.pkl` | `retro_team_hits_saved.py` | Retrosheet |
| `li_raw.pkl` (leverage table, reliever entrances) | `retro_leverage.py` | Retrosheet |
| `lgstr.pkl` | `league_strength.py` | our database |
| `lgstr_pre1900.pkl` | `league_strength_pre1900.py` | Lahman |
| `bdlYY.pkl`, `bdlYY_fld.pkl`, `bdlYY_runs.pkl`, `bdlYY_li.pkl` | `bdl_season.py`, `bdl_fielding.py`, `bdl_runners.py`, `bdl_leverage.py` | balldontlie |

## Known limits

- **Individual fielding** matches Baseball-Reference less closely than everything else: a correlation of 0.84–0.90 before
  2003. From 2003, their figures come from a licensed video-scouting source we don't have.
- **Starters before 1910** are the weakest pitching group: 93% within one win.
- **A few heavy-workload starters from the 1910s** come out above Baseball-Reference: Pete Alexander +9.6, Christy
  Mathewson +7. Walter Johnson comes out below (−7.7 pitching).
- **Cap Anson** (−7 wins) is the largest remaining 19th-century batting gap.
- **Database fixes pending** (each its own approved write): three 2026 pitcher rows with no player or team (skipped); six
  seasons copied under wrong ids 817009 and 817503 (skipped); Retrosheet id mismatches that cost a few players their
  play-by-play inputs (Curtis Roberts 1954–56 `robec103` vs `robec102`; Hal Jones 1961–62 `joneh106` vs `joneh103`).
- **Outfielders with no left/centre/right split** (1910s–1940s seasons without full play-by-play) get that era's fitted
  unsplit outfield value, which sits a little below the left/centre/right average. It was fitted that way on purpose.
- **The golden test runs against the live database.** It will need regenerating when 2026 rows change or new Retrosheet
  ids are mapped. That's expected, and one more reason final seasons are stored rather than recomputed.
