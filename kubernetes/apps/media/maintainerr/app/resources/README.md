# Maintainerr Rules

Rule exports for Maintainerr. Import each file into its rule group in the UI (Rules → edit group → Import YAML). Maintainerr skips any rule it cannot resolve on import, so check the rule count after importing.

## How removal works

1. The rules run on a schedule. Anything that matches is added to that group's "Leaving Soon" collection in Plex, with a countdown overlay.
2. If the item stops matching before the countdown ends (for example, someone watches it), it leaves the collection at the next rule run and stays on the server.
3. When the countdown ends, Maintainerr unmonitors the item in Radarr / Sonarr and deletes the files. The movie or series entry is never removed from Radarr / Sonarr, so its history is kept. Seerr's daily availability sync then resets the item so it can be requested again.

| Group | Arr action |
| --- | --- |
| Movies Leaving Soon | Unmonitor and delete files |
| Shows Leaving Soon | Unmonitor show + seasons, delete all episodes |
| Seasons Leaving Soon | Unmonitor and delete season |
| Rolling Episodes | Unmonitor and delete episode |

Avoid "Delete entire show", "… + delete show if empty", and the movie "Delete" action: they remove the entry from Radarr / Sonarr, and its history with it.

"Watched" means any play recorded in Tracearr (which holds the imported Tautulli history), by any user. Dates are counted from today, each time the rules run.

## Shared tags

| Tag | Where | Effect |
| --- | --- | --- |
| `maintainerr-keep` | Radarr / Sonarr | Never removed by any group. Maintainerr also writes it when an item is excluded (exclusion tagging). |
| `maintainerr-rolling` | Sonarr (show) | Opts the show into the rolling episode group. |
| `kometa-universe*` | Radarr (written by Kometa) | Movie is part of a Kometa universe and gets the longer window. |
| `movies-leaving-soon`, `shows-leaving-soon` | Radarr / Sonarr | Written by Maintainerr while an item is in that collection ("Tag in Arr"). Display only; no rule reads it. |

## Movies Leaving Soon (`movies_leaving_soon.yaml`, Movies, 30-day countdown)

### When a movie is deleted

- **Requested and never watched:** someone requested it in Seerr, it has been available for 90 days, and nobody has watched it. Deleted about 4 months after it arrived.
- **Not watched recently:** nobody has watched it in 6 months (or ever), it was released more than a year ago, and it has been on the server for more than 6 months. Deleted 30 days after it first matches.
- **Kometa universe movies** (Star Wars, MCU, and so on) are left out of the two cases above and get a longer window instead: nobody has watched it in 2 years (or ever), and it has been on the server for more than a year.
- **Added before watch history began (2018-09-18) and never watched:** Tracearr cannot answer for these (it only knows plays from that date on), so Plex's own watch history decides. Deleted 30 days after the first rule run.
- **Never deleted:** anything tagged `maintainerr-keep` or excluded in Maintainerr.

### Movie rules

Requested in Seerr = TRUE
AND
Seerr media downloaded date > 90 days
AND
Tracearr times viewed < 1
AND
Radarr tags not containing `kometa-universe`

— OR (next section) —

Tracearr last viewed > 180 days
OR
Tracearr times viewed < 1
AND
Radarr release date > 365 days
AND
Plex date added > 180 days
AND
Radarr tags not containing `kometa-universe`

— OR (next section) —

Tracearr last viewed > 730 days
OR
Tracearr times viewed < 1
AND
Radarr tags containing `kometa-universe`
AND
Plex date added > 365 days

— OR (next section) —

Plex date added before 2018-09-18
AND
Plex times viewed < 1

— AND (next section) —

Radarr tags not `maintainerr-keep`

## Shows Leaving Soon (`shows_leaving_soon.yaml`, TV Shows, show level, 30-day countdown)

### When a whole show is deleted

- **Requested and never watched:** someone requested it in Seerr, it has been available for 90 days, and nobody has watched a single episode. Deleted about 4 months after it arrived.
- **Abandoned:** nobody has watched any episode in 6 months (or ever), no new episode has aired in over a year, and it has been on the server for more than 6 months. Deleted 30 days after it first matches.
- **Never deleted:** anything tagged `maintainerr-keep` or excluded in Maintainerr.

A show that is still airing, or that anyone has watched in the last 6 months, is not removed as a whole. Its old seasons are handled by Seasons Leaving Soon.

### Show rules

Requested in Seerr = TRUE
AND
Seerr media downloaded date > 90 days
AND
Tracearr watched episodes < 1

— OR (next section) —

Tracearr last viewed > 180 days
OR
Tracearr total views < 1
AND
Plex last episode aired > 365 days
AND
Plex date added > 180 days

— AND (next section) —

Sonarr tags not `maintainerr-keep`

## Seasons Leaving Soon (`seasons_leaving_soon.yaml`, TV Shows, season level, 30-day countdown)

### When a season is deleted

- **Old, unwatched season of a show that stays:** it is not the show's latest season, it has been on the server for more than 6 months, nobody has watched an episode of it in a year (or ever), and nobody has watched it or any earlier season in a year. Deleted 30 days after it first matches. The show and its other seasons stay.
- **Kept while someone is working through the show:** if anyone watched this season or an earlier one in the last year, the season stays, so a viewer on season 2 keeps seasons 3 onwards.
- **Never deleted:** the latest season, and any show tagged `maintainerr-keep` or excluded in Maintainerr.

### Season rules

Tracearr newest episode view (season) > 365 days
OR
Tracearr watched episodes (season) < 1
AND
Plex newest episode view in this or an earlier season > 365 days
AND
Sonarr part of latest season = FALSE
AND
Plex date added (season) > 180 days

— AND (next section) —

Sonarr tags not `maintainerr-keep`

## Rolling Episodes (`episodes_rolling.yaml`, TV Shows, episode level, 7-day countdown)

### When an episode is deleted

- **Only for shows tagged `maintainerr-rolling`** in Sonarr: long-running shows with large episodes.
- **Watched and done:** the episode is in an older season (not the latest aired or airing one), someone watched it, and it has not been played again in 30 days. Deleted about 5 weeks after the last play.
- **The latest season is always kept whole** by this group. It is only removed with the whole show (Shows Leaving Soon). Once a newer season starts airing, the previous one becomes an older season: its watched episodes roll off here, and the rest of it can go through Seasons Leaving Soon.
- **Unwatched episodes are never removed** by this group.
- **Never deleted:** shows tagged `maintainerr-keep`.

### Episode rules

Sonarr tags containing `maintainerr-rolling`
AND
Sonarr part of latest season = FALSE
AND
Tracearr last viewed > 30 days (an episode never watched has no date, so it never matches)

— AND (next section) —

Sonarr tags not `maintainerr-keep`
