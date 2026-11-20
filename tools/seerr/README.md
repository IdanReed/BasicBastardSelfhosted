# Seerr bulk requests

Turn a list of films or shows into Seerr requests. Clean matches go through
unattended; only the ambiguous rows need a person.

| Script | Does |
|---|---|
| `letterboxd-list.py <list-url> -o list.csv` | Exports a Letterboxd list with each film's **TMDB id**, read from the film page. Exact, no title matching. |
| `seerr-request.py <csv> --out <dir>` | Resolves each row and requests it as non-4K, auto-approved by the API key's admin, so it goes straight to Radarr or Sonarr. Skips anything Seerr already has. |

Both scripts are stdlib Python and run from the desktop. The API key is read
over ssh from the services VM's rendered env (`/run/stack-env/media.env`,
`sudo`), unless `SEERR_API_KEY` is already set. `SEERR_URL` defaults to
`https://seerr.svc.idanreed.com`.

## A Letterboxd list

```sh
d=~/seerr-imports/<name>; mkdir -p $d && cd $d
tools/seerr/letterboxd-list.py https://letterboxd.com/<user>/list/<list>/ -o list.csv
tools/seerr/seerr-request.py list.csv --out . --dry-run   # review results.csv
tools/seerr/seerr-request.py list.csv --out .             # request
```

## Any other CSV

`seerr-request.py` reads these columns by header name:

- `title` (required); `"Name (1999)"` is split when there is no `year` column;
- `year`;
- `tmdb_id`;
- `tmdb_type` (`movie`/`tv`), or `type` (`movie`/`show`);
- `slug`.

So `jellyfin-media.csv` (`title,type`) works as-is.

## How a row resolves

1. **`overrides.csv` in `--out`.** A TMDB id, or `skip`.
2. **The CSV's `tmdb_id`.** Looked up directly.
3. **Seerr search.** Accepted only when exactly one result of the right type
   has the same normalised title and a year within 1. Nothing is guessed.

Everything else lands in `unmatched.csv`, with the reason and the top
candidates (`tmdb_id:Title (year)`). Its columns are the `overrides.csv`
columns:

1. Fill `tmdb_id` (and `tmdb_type`, for a show) or write `skip`.
2. Save it as `overrides.csv`.
3. Re-run.

Re-runs are safe: media Seerr already has (pending, processing, partially
available, available) is skipped.

## Pacing

Every approved request makes Radarr or Sonarr search the indexers at once, so
`--delay` (default 20 s) spaces the POSTs. Add `--limit N` to cap a run.
Check free space on `/mnt/slow` before a large list.
