# Kometa: overriding artwork with asset folders

To replace the artwork Kometa uses for a movie, show, season, episode or collection, put your own image in the asset folder. Kometa never puts files there itself. The folder only holds images you add.

## Where the folders are

| Library  | Inside the Kometa pod   | On the NAS                                   |
|----------|-------------------------|----------------------------------------------|
| Movies   | `/config/assets/movies` | `tank/media/metadata/kometa/assets/movies`   |
| TV Shows | `/config/assets/tv`     | `tank/media/metadata/kometa/assets/tv`       |

Kometa keeps its own backups of the original posters in a separate folder, `kometa/overlays/<library> Original Posters/`. Leave that folder alone. Kometa needs those files to remove or redraw overlays.

## How to override something

1. Find the item's **asset name** (see the table below). It has to match exactly, including spaces, brackets and capital letters.
2. Make a folder with that name under the library's asset folder.
3. Put the image in that folder and give it the file name from the table below.
4. Wait for the next run (daily at 06:00 America/Chicago), or start one now:

   ```sh
   kubectl -n media create job --from=cronjob/kometa kometa-manual
   ```

### What the folder is called (the asset name)

| What you are overriding | Folder name                                                                                  |
|-------------------------|----------------------------------------------------------------------------------------------|
| Movie                   | The name of the movie's folder on disk, e.g. `Star Wars (1977)`                              |
| Show, season or episode | The name of the show's folder on disk, e.g. `The Expanse (2015)`                             |
| Collection              | The collection's name, e.g. `Western Movies`                                                 |

- For a movie or show, copy the folder name from Radarr or Sonarr (the item's **Path**) or from Plex (**Get Info → Files**). Use only the last part of the path.
- For a collection, the Kometa log already lists the exact names it looked for: `Asset Warning: Unable to find asset folder: '<name>'`.
- A collection's folder goes in the asset folder of the library the collection is in.
- One extra level of grouping is allowed (`asset_depth: 1`). For example, `movies/Star Wars/Star Wars (1977)/poster.jpg` works, but two extra levels don't.

### What to name the image

| Artwork                  | File name inside the folder |
|--------------------------|-----------------------------|
| Poster                   | `poster.jpg`                |
| Background               | `background.jpg`            |
| Logo                     | `logo.png`                  |
| Season poster            | `Season01.jpg`              |
| Season background        | `Season01_background.jpg`   |
| Episode poster           | `S01E01.jpg`                |
| Episode background       | `S01E01_background.jpg`     |

- Season and episode numbers always use two digits. Specials are season `00`.
- `.jpg`, `.jpeg`, `.png` and `.webp` all work.
- Posters should be 2:3 (e.g. 1000×1500). Backgrounds should be 16:9 (e.g. 1920×1080).

Example, for a movie, a show and a collection:

```text
assets/
├── movies/
│   ├── Star Wars (1977)/
│   │   ├── poster.jpg
│   │   └── background.jpg
│   └── Western Movies/
│       └── poster.jpg
└── tv/
    └── The Expanse (2015)/
        ├── poster.jpg
        ├── Season01.jpg
        └── S01E01.jpg
```

## What Kometa picks up today

| Override                                                       | Used?                                   |
|----------------------------------------------------------------|-----------------------------------------|
| Collections that Kometa builds                                 | Yes, always                             |
| Posters of movies, shows and episodes that get overlays        | Yes, the overlay step checks here first |
| Anything else: backgrounds, season posters, items with no overlay | Only with `assets_for_all: true`     |

To have Kometa pick up every override, add this to the library in [`config.yml`](config.yml):

```yaml
libraries:
  Movies:
    operations:
      assets_for_all: true
```

This makes each run check the asset folder for every item in the library, so runs take a little longer.

## How overrides work with overlays

- Your image becomes the item's new base poster. Kometa draws the overlays (resolution, audio and so on) on top of it.
- Kometa deletes its own backup of the old poster for that item, because your image replaces it.
- If you delete your image later, Kometa picks a poster without overlays from Plex's choices, then from TMDb. That is usually the poster you had before, but not always.

## Settings that control this

These are under `settings:` in [`config.yml`](config.yml):

| Setting                         | Value   | What it means                                                                                           |
|---------------------------------|---------|---------------------------------------------------------------------------------------------------------|
| `asset_folders`                 | `true`  | One folder per item, as described above                                                                  |
| `asset_depth`                   | `1`     | Folders can be nested one level deep                                                                      |
| `create_asset_folders`          | `false` | Don't create empty folders. If turned on, Kometa makes one for every collection and every item it checks |
| `show_missing_assets`           | `true`  | Log a warning for every collection with no asset folder. Set it to `false` to hide those warnings        |
| `replace_overlaid_posters` (library) | `tmdb` | If a poster already has overlays and there's no backup, get a clean one from TMDb instead of skipping the item |

Full reference: [Kometa Image Asset Directory Guide](https://kometa.wiki/en/latest/kometa/guides/assets/).
