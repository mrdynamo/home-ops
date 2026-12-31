# Volsync

## Replication Sources

| Workload                   | Size  | Volsync Replication Schedule | Crontab (UTC) | Crontab (CST -5) | Crontab (CDT -6) |
|----------------------------|-------|------------------------------|---------------|------------------|------------------|
| atuin                      | 256Mi | Tuesday @ 09:00              | `0 9 * * 2`   | `0 14 * * 2`     | `0 15 * * 2`     |
| bazarr                     | 256Mi | Wednesday @ 10:00            | `0 10 * * 3`  | `0 15 * * 3`     | `0 16 * * 3`     |
| calibre                    | 768Mi | Friday @ 10:00               | `0 10 * * 5`  | `0 15 * * 5`     | `0 16 * * 5`     |
| calibre-web-automated      | 1 Gi  | Tuesday @ 09:00              | `0 9 * * 2`   | `0 14 * * 2`     | `0 15 * * 2`     |
| channel-identifiarr        | 1 Gi  | Tuesday @ 10:00              | `0 10 * * 2`  | `0 15 * * 2`     | `0 16 * * 2`     |
| chaptarr                   | 128Mi | Wednesday @ 10:00            | `0 10 * * 3`  | `0 15 * * 3`     | `0 16 * * 3`     |
| classic4kast               | 1536Mi| Tuesday @ 10:00              | `0 10 * * 2`  | `0 15 * * 2`     | `0 16 * * 2`     |
| dispatcharr                | 1536Mi| Friday @ 10:00               | `0 10 * * 5`  | `0 15 * * 5`     | `0 16 * * 5`     |
| emby                       | 3 Gi  | Monday @ 10:00               | `0 10 * * 1`  | `0 15 * * 1`     | `0 16 * * 1`     |
| enhanced-channel-manager   | 3 Gi  | Tuesday @ 10:00              | `0 10 * * 2`  | `0 15 * * 2`     | `0 16 * * 2`     |
| epg-matcharr               | 2 Gi  | Tuesday @ 10:00              | `0 10 * * 2`  | `0 15 * * 2`     | `0 16 * * 2`     |
| goodreads-cookie-refresher | 1 Gi  | Thursday @ 09:00             | `0 9 * * 4`   | `0 14 * * 4`     | `0 15 * * 4`     |
| homepage                   | 1 Gi  | Thursday @ 04:00             | `0 4 * * 4`   | `0 9 * * 4`      | `0 10 * * 4`     |
| invoiceninja               | 256Mi | Wednesday @ 12:00            | `0 12 * * 3`  | `0 17 * * 3`     | `0 18 * * 3`     |
| invoiceninja-db            | 384Mi | Wednesday @ 12:00            | `0 12 * * 3`  | `0 17 * * 3`     | `0 18 * * 3`     |
| karakeep                   | 1 Gi  | Friday @ 10:00               | `0 10 * * 5`  | `0 15 * * 5`     | `0 16 * * 5`     |
| kometa                     | 512Mi | Thursday @ 05:00             | `0 5 * * 4`   | `0 10 * * 4`     | `0 11 * * 4`     |
| konflate                   | 2 Gi  | Thursday @ 07:00             | `0 7 * * 4`   | `0 12 * * 4`     | `0 13 * * 4`     |
| krr                        | 256Mi | Monday @ 18:00               | `0 18 * * 1`  | `0 23 * * 1`     | `0 0 * * 2`      |
| lubelogger                 | 256Mi | Monday @ 13:00               | `0 13 * * 1`  | `0 18 * * 1`     | `0 19 * * 1`     |
| maintainerr                | 256Mi | Tuesday @ 08:00              | `0 8 * * 2`   | `0 13 * * 2`     | `0 14 * * 2`     |
| mealie                     | 512Mi | Thursday @ 06:00             | `0 6 * * 4`   | `0 11 * * 4`     | `0 12 * * 4`     |
| nexroll                    | 256Mi | Monday @ 07:00               | `0 7 * * 1`   | `0 12 * * 1`     | `0 13 * * 1`     |
| open-webui                 | 3 Gi  | Thursday @ 08:00             | `0 8 * * 4`   | `0 13 * * 4`     | `0 14 * * 4`     |
| paperless                  | 1 Gi  | Friday @ 11:00               | `0 11 * * 5`  | `0 16 * * 5`     | `0 17 * * 5`     |
| paperless-ai               | 256Mi | Friday @ 11:00               | `0 11 * * 5`  | `0 16 * * 5`     | `0 17 * * 5`     |
| paperless-gpt              | 256Mi | Friday @ 11:00               | `0 11 * * 5`  | `0 16 * * 5`     | `0 17 * * 5`     |
| pgadmin                    | 1 Gi  | Tuesday @ 11:00              | `0 11 * * 2`  | `0 16 * * 2`     | `0 17 * * 2`     |
| plex                       | 4 Gi  | Monday @ 07:00               | `0 7 * * 1`   | `0 12 * * 1`     | `0 13 * * 1`     |
| prowlarr                   | 256Mi | Thursday @ 07:00             | `0 7 * * 4`   | `0 12 * * 4`     | `0 13 * * 4`     |
| radarr                     | 768Mi | Wednesday @ 08:00            | `0 8 * * 3`   | `0 13 * * 3`     | `0 14 * * 3`     |
| recyclarr                  | 128Mi | Thursday @ 05:00             | `0 5 * * 4`   | `0 10 * * 4`     | `0 11 * * 4`     |
| sabnzbd                    | 256Mi | Tuesday @ 06:00              | `0 6 * * 2`   | `0 11 * * 2`     | `0 12 * * 2`     |
| seerr                      | 256Mi | Tuesday @ 04:00              | `0 4 * * 2`   | `0 9 * * 2`      | `0 10 * * 2`     |
| shelfmark                  | 512Mi | Tuesday @ 09:00              | `0 9 * * 2`   | `0 14 * * 2`     | `0 15 * * 2`     |
| sonarr                     | 1.5Gi | Wednesday @ 04:00            | `0 4 * * 3`   | `0 9 * * 3`      | `0 10 * * 3`     |
| stirling-pdf               | 256Mi | Tuesday @ 09:00              | `0 9 * * 2`   | `0 14 * * 2`     | `0 15 * * 2`     |
| streamflow                 | 1 Gi  | Tuesday @ 10:00              | `0 10 * * 2`  | `0 15 * * 2`     | `0 16 * * 2`     |
| syncthing                  | 256Mi | Monday @ 12:00               | `0 12 * * 1`  | `0 17 * * 1`     | `0 18 * * 1`     |
| teamarr                    | 3 Gi  | Tuesday @ 10:00              | `0 10 * * 2`  | `0 15 * * 2`     | `0 16 * * 2`     |
| tautulli                   | 2 Gi  | Friday @ 04:00               | `0 4 * * 5`   | `0 9 * * 5`      | `0 10 * * 5`     |
| twitchpoints               | 1 Gi  | Friday @ 12:00               | `0 12 * * 5`  | `0 17 * * 5`     | `0 18 * * 5`     |
| wizarr                     | 512Mi | Friday @ 08:00               | `0 8 * * 5`   | `0 13 * * 5`     | `0 14 * * 5`     |
| your-spotify               | 2 Gi  | Wednesday @ 11:00            | `0 11 * * 3`  | `0 16 * * 3`     | `0 17 * * 3`     |
