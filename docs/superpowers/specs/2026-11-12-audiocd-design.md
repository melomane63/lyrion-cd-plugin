# AudioCD - design

Date: 2026-11-12. Status: design approved, spec waiting for review.

## 1. Goal and scope

A Lyrion (LMS 9.1.x) plugin **AudioCD** (`Plugins::AudioCD`) for a CD drive, modeled on Daphile:
an inserted disc is read on its own (metadata and cover from the internet), shown on the plugin
page, and offers **Play** on the active player and **Rip** to FLAC.

The target system is Audio$OS (Debian 13 trixie, Perl 5.40, read-only root, CPU isolation).
Development and checks run on the development server (Ubuntu 24.04, Perl 5.38, LMS 9.1.1, Material Skin).

Repo: `nas963/lyrion-cd-plugin` (public). README in Serbian and English.

### User decisions

| Question | Decision |
|---|---|
| Name | AudioCD (not "CDplayer", to avoid a clash with the old plugin) |
| Automatic reading | on |
| Automatic ripping | an option, **off** by default |
| Format | FLAC only, compression level configurable |
| Scanning | LMS scans only the library (`Muzika`); `CD-Rips` is not in the library |

### Out of scope
- Other formats (WAV, ALAC, MP3).
- Several CD drives at once (one is supported; the device is a setting).
- Installing system packages from the plugin (not possible on Audio$OS; done through the ISO).

## 2. Constraints

- Only pure Perl and modules LMS ships (`Digest::SHA`, `JSON::XS::VersionOneAndTwo`,
  `Slim::Networking::SimpleAsyncHTTP`, `Proc::Background` etc.). No CPAN XS modules.
- The code must work on Perl 5.38 and 5.40.
- All external processes (`cyanrip`, `cd-paranoia`, `flac`, `cd-info`, `eject`) run with
  `nice -n 10 ionice -c3`, never in `audio.slice`, never with RT priority.
- Paths are not hard-coded. Folder for rips: setting → `CD_RIPS_DIR` from
  `/etc/audioos/audioos.conf` → `CD_RIPS_DIR` from `/usr/local/lib/audioos/defaults.conf` →
  `/var/lib/squeezeboxserver/CD-Rips`. The files are shell `KEY=value`, comments after `#`,
  a value may be quoted.
- `squeezeboxserver` must be in the `cdrom` group (a system change, outside the plugin).
- The drive does one operation at a time (caching for Play **or** a rip).

## 3. Architecture

```
udev (media change) ─► systemd audiocd-notify@ ─► curl jsonrpc ["audiocd","load"]
                                                          │
Plugin.pm ── Drive.pm (ioctl: status, TOC, eject) ◄───────┤◄── polling 5 s (fallback)
   │            │                                         │◄── "Load CD" button
   │            ▼
   │        DiscId.pm (MusicBrainz disc ID, CDDB ID; pure Perl)
   │            ▼
   │        Metadata.pm (MusicBrainz → CAA → GnuDB → CD-Text → generic), cache per disc ID
   │
   ├── Cache.pm  (extraction to tmpfs for Play)  ─► ProtocolHandler.pm (audiocd://)
   ├── Ripper.pm (job queue, cyanrip, progress) ─► Profiles.pm (arguments per profile)
   ├── Naming.pm (names and paths, safe for Windows/Samba)
   ├── Library.pm (Move to library + folder scan)
   ├── Config.pm (CD_RIPS_DIR, defaults)
   ├── Jobs.pm   (running processes with nice/ionice, non-blocking output reading)
   ├── Web.pm    (the page and its JSON API)
   ├── Menu.pm   ("CD" item in My Music, for apps and Material)
   ├── MaterialBridge.pm (block in Material custom.js)
   └── Settings.pm (settings page)
```

Pure units without LMS dependencies (tested on their own): `DiscId`, `Metadata` parsing,
`Naming`, `Profiles`, `Config` (file parsing), `MaterialBridge`.
The units that depend on LMS are thin and call the pure units.

### State
One in-memory disc state object:
`{ status: empty|reading|ready|error, toc, discid, cddbid, releases[], release_idx,
   metadata{artist, album, year, tracks[{n, title, artist, length}]}, cover_url,
   cover_path, drive_busy: none|cache|rip }`.
Metadata cache: `<LMS cache>/AudioCD/meta/<discid>.json` and the cover
`<LMS cache>/AudioCD/meta/<discid>.jpg`. Rip history: `<LMS cache>/AudioCD/history.json`
(the last 200 entries).

## 4. Disc detection

1. **udev + systemd** (main path; shipped as files, installed outside the plugin):
   - `99-audiocd.rules`: on `ACTION=="change"`, `SUBSYSTEM=="block"`, `KERNEL=="sr[0-9]*"`
     sets `TAG+="systemd"`, `ENV{SYSTEMD_WANTS}+="audiocd-notify@%k.service"`.
   - `audiocd-notify@.service`: `Type=oneshot`, `User=squeezeboxserver`, `Nice=10`,
     `IOSchedulingClass=idle`; calls `/usr/local/lib/audioos/audiocd-notify` (or the path
     from the plugin), which sends JSON-RPC `["audiocd","load"]` or `["audiocd","eject_event"]`
     to `localhost:9000` (port from the LMS prefs, default 9000).
2. **Polling** (fallback, on by default): every 5 s `ioctl(CDROM_DRIVE_STATUS)` on the
   device opened with `O_RDONLY|O_NONBLOCK`. A change to `CDS_DISC_OK` → `load`, a change away
   from it → `eject_event`. It does not run while caching or a rip is in progress.
3. The **"Load CD"** button is always there.

If the device cannot be opened because of permissions, the page shows a clear message
("squeezeboxserver is not in the cdrom group") instead of failing silently.

## 5. Metadata

### TOC and IDs (pure Perl)
- TOC through `ioctl(CDROMREADTOCHDR)` and `ioctl(CDROMREADTOCENTRY)` for every track and
  the lead-out (0xAA), LBA format. The constants and `pack` formats are in `Drive.pm`, with tests on
  packed bytes.
- Data control bit: tracks with the data bit (enhanced CD) are not shown as audio.
- MusicBrainz disc ID: SHA-1 over `sprintf("%02X%02X%08X", first, last, leadout+150)` and 99
  offsets (`%08X`, zeros for missing ones), base64 with the replacements `+`→`.`, `/`→`_`, `=`→`-`.
  For an enhanced CD the lead-out is the start of the data session minus 11400.
- CDDB ID: the standard algorithm (sum of the digits of the seconds, duration, number of tracks).

### Sources (in order, the first success wins; the cover is looked up separately)
1. MusicBrainz `GET /ws/2/discid/<id>?toc=<toc>&inc=recordings+artist-credits+release-groups+media&fmt=json`.
   `toc=` also gives approximate matches when the exact ID is not in the database.
   Several releases → a list to choose from (country, year, format, label, number of discs).
   For a multi-disc release, the medium whose disc ID or track count matches is taken.
2. Cover Art Archive: `GET https://coverartarchive.org/release/<mbid>/front-500`, then
   `release-group/<rgid>/front-500` as a fallback.
3. GnuDB: `cddb query` then `cddb read` over HTTP (`gnudb.gnudb.org/~cddb/cddb.cgi`,
   `hello` = `nas963 gmail.com AudioCD <version>` (registered with GnuDB 2026-12-14) - GnuDB requires a contact
   email and a registered client; until it accepts the client every query gets a fake match
   "500 Unknown application", which is treated as a miss and logged once - protocol 6).
4. CD-Text: `cd-info --no-device-info --no-disc-mode` (from `libcdio-utils`), parsing
   `TITLE`/`PERFORMER`. Optional: if `cd-info` does not exist, it is skipped.
5. Generic: "Track N", artist "Unknown Artist", album "Audio CD", image
   `html/images/cd-generic.png`.

Rules:
- User-Agent: `AudioCD/<version> ( https://github.com/nas963/lyrion-cd-plugin )`. No personal data.
- At most 1 request per second to MusicBrainz (a queue with a timer).
- All requests are asynchronous (`SimpleAsyncHTTP`), timeout 15 s.
- The result and the cover are cached per disc ID. Manual metadata edits are kept in the same
  cache and take precedence the next time the disc is inserted.

## 6. Playback: cache in RAM

- **Play** on the page or in the menu picks the active player (the one the request came from; on
  the web page a choice of player, by default the one currently selected in the LMS web UI or Material).
- `Cache.pm` extracts the tracks in order, starting from the chosen one:
  `nice -n 10 ionice -c3 cd-paranoia -Z -d <dev> <N> -` → `flac -0 --silent` with tags
  (title, artist, album, track number, MusicBrainz IDs) → `<cache_dir>/<discid>/NN.flac`
  (first `.part`, then a rename when done).
  `-Z` turns paranoia off (fast). The "safe caching" option uses the default paranoia.
- `cache_dir`: `/run/audiocd` if it exists and is writable (Audio$OS makes it through tmpfiles),
  else `/dev/shm/audiocd`, else `<LMS cache>/AudioCD/play`. It is cleared when the disc is ejected,
  when the plugin shuts down and when another disc's cache would take the space (only the current disc is kept).
- Playlist: `audiocd://<discid>/<N>` for all tracks, starting from the chosen one, once that track
  is extracted (until then the page shows "Preparing...").
- `ProtocolHandler.pm` (registered for `audiocd`):
  - `getMetadataFor` returns the title, artist, album, duration from the TOC and the cover URL
    (`/plugins/AudioCD/cover/<discid>.jpg`);
  - for streaming it behaves like a local FLAC file (inherits `Slim::Player::Protocols::File`,
    the URL is mapped to the cached file);
  - if a track is not extracted yet, it moves it to the front of the queue and delays the start (timer,
    at most 120 s, then the error "track not ready").
- Bit-perfect: FLAC level 0 is lossless, 44.1 kHz / 16 bit, no processing. LMS serves FLAC
  (squeezelite natively; UPnPBridge by its own rules, like any FLAC).
- Gapless and seeking work because these are plain FLAC files with a known length.
- When everything is extracted, the drive is no longer read and spins down on its own.
- While a rip is running, Play is not possible (and the other way round). If the whole disc is in the cache,
  Play works during a rip too, because it does not use the drive.

## 7. Ripping

### Tool: cyanrip (Debian trixie `cyanrip` 0.9.3.1)
- The plugin supplies the metadata (it does not rely on cyanrip's MusicBrainz lookup), through
  `-a` (album tags) and `-t` (per-track tags), so the release choice and manual edits are respected.
  If cyanrip accepts a MusicBrainz release ID (`-R`), that is passed too.
- Cover: the plugin saves `cover.jpg` in the album folder and passes it to cyanrip for embedding
  if that version supports it.
- Output: cyanrip writes to a temporary folder `<CD-Rips>/.audiocd-tmp/<jobid>/`; after
  success the plugin moves and renames the files following `Naming.pm` and deletes the temporary folder.
  This way naming is under our control and does not depend on cyanrip templates.
- The exact cyanrip options (paranoia, retries, speed, drive offset, FLAC level) are determined
  on the server from `cyanrip -h` for the version in trixie and fixed in `Profiles.pm` and the tests.
  Drive offset: cyanrip looks it up in the AccurateRip database; if it does not find it, the
  "Drive offset" setting is used (empty by default → cyanrip's default).
- Fallback if cyanrip turns out to be unusable on trixie: `cd-paranoia` + `flac` +
  AccurateRip calculation in Perl. That is not part of the first version.

### Profiles

| Profile | Paranoia | Drive speed | AccurateRip | Retries |
|---|---|---|---|---|
| Fastest | off | maximum | computed and reported | no |
| Balanced (default) | default | maximum | checked; a track that does not match is ripped again once | 1 |
| Maximum safety | full | limited (setting, default 8x) | check required; a mismatch = a warning in the log and on the page | up to 5 |

Extra settings: FLAC level (0 to 8, default 5), quieter drive (speed limit in all
profiles), eject the disc after a rip, automatic rip on insert (the profile is chosen),
a notice when a rip finishes (a message on the players that are on, a short `showBriefly`).

### Names and paths (`Naming.pm`)
- `<CD-Rips>/<Artist>/<Album>/NN - <Title>.flac`; several discs:
  `<Artist>/<Album>/Disc N/NN - <Title>.flac`.
- Compilations (several artists): artist folder "Various Artists", file name
  `NN - <Artist> - <Title>.flac`.
- Sanitizing: removes `: ? * " < > | \ /` and control characters (`-` replaces `:` and `/`,
  the rest are deleted), strips trailing dots and spaces, reserved Windows names (`CON`, `NUL`...)
  get `_`, a component is at most 200 bytes of UTF-8 (cut at a character boundary).
  An empty name → "Unknown".
- If the target album folder already exists: ` (2)`, ` (3)`... is added. Nothing is ever overwritten.
- Permissions: files 0644, folders 0755 (umask 022 for the rip process).
- Next to the files: `cover.jpg`, `<Album>.log` (the cyanrip log with the AccurateRip result), `<Album>.cue`.
- Tags: TITLE, ARTIST, ALBUM, ALBUMARTIST, TRACKNUMBER, TRACKTOTAL, DISCNUMBER, DISCTOTAL,
  DATE, MUSICBRAINZ_ALBUMID, MUSICBRAINZ_RELEASEGROUPID, MUSICBRAINZ_ARTISTID,
  MUSICBRAINZ_ALBUMARTISTID, MUSICBRAINZ_TRACKID, MUSICBRAINZ_DISCID.

### Job flow
- Job queue (FIFO). One job is one disc; a job cannot be added for a disc that is not in the drive.
- Before the start: a free space check (`df` through `statvfs` is not available in pure Perl,
  so `df -Pk <folder>`): needed = sum of durations × 176400 B/s × 0.7 + 50 MB. If there is no room:
  a clear error on the page, the job does not start.
- Progress: cyanrip's output is read without blocking (`Jobs.pm`), the per-track percentage is parsed;
  total = (finished tracks + share of the current one) / number of tracks, weighted by duration.
- Cancelling: `SIGTERM` to the process group, then `SIGKILL` after 5 s; the temporary folder is deleted.
- History: time, disc, profile, result (AccurateRip: tracks accurate/total), path.

### Move to library (`Library.pm`)
- Setting "Library folder for CDs" (default: the first LMS music folder; on the
  development server the user picks e.g. a `CD` folder inside the music library).
- An action for a finished rip in the history: confirmation in a dialog, destination
  `<library>/<Artist>/<Album>`. If the destination exists → an error, nothing changes.
- Moving: `rename` if on the same file system, otherwise a copy (`File::Copy`) + a size check +
  deleting the source. The HDD may be asleep: the first write can wait up to ~10 s, the timeout is 60 s.
- After success: an LMS scan of only that folder (`rescan` with a path, the same as
  "Scan folder" in LMS).

## 8. User interface

- **Page** `/plugins/AudioCD/index.html` (static HTML + JS, data through JSON-RPC
  `["audiocd","status"]` and the commands `load`, `play`, `rip`, `cancel`, `eject`, `select_release`,
  `edit`, `move`, `history`). Refresh every 2 s while a job runs, otherwise 10 s.
  Shows: cover, artist, album, year, tracks with durations, release choice, metadata
  editing, the Play / Rip / Eject / Load CD buttons, progress, queue, history with
  "Move to library". Light and dark themes follow the system.
- **Rip dialog**: folder (the default can be changed), profile, FLAC level, eject after the rip.
- **Material Skin**: `MaterialBridge.pm` writes a block into Material's `custom.js` (like Unified Music);
  the script adds a "CD" item that opens the plugin page in a Material dialog/iframe.
- **Menu** "CD" in My Music (and Extras) through `Slim::Menu`/Jive: items disc (artist - album),
  Play, Rip (default profile), Eject. Works from the apps and from Material.
- **Settings**: device (default `/dev/cdrom`), rips folder, library folder,
  default profile, FLAC level, quieter drive and speed, drive offset, automatic reading
  (on), automatic rip (off), eject after a rip (off),
  notices (on), polling (on), safe caching for Play (off).
- Texts in `strings.txt` (EN and SR).

## 9. Errors

| Situation | Behavior |
|---|---|
| No permission on the device | a message with instructions (`cdrom` group) |
| No disc / data disc | "No audio disc" |
| No internet / timeout | generic names, a "Try again" button |
| No `cyanrip` / `cd-paranoia` / `flac` | button disabled, a message naming the missing package |
| No room | an error before the rip starts, with the needed and the free space |
| Disc removed during a job | the job stops, temporary files are deleted, a message |
| AccurateRip mismatch | the rip finishes, a warning in the history and on the page |
| Destination exists | ` (2)` for a rip; an error without changes for "Move" |

## 10. Audio priority and USB

- All processes: `nice -n 10 ionice -c3` (the command is built in one place, `Jobs.pm`, and tested).
- On Audio$OS, LMS already runs outside `audio.slice`; the processes inherit its cgroup.
- Measurement on the development server: rip and caching while the local squeezelite plays through a USB DAC
  (the same USB 2.0 controller as the drive). `xrun`/dropouts in the squeezelite log and by ear are noted.
  The result goes into `INTEGRATION.md`. If there are dropouts: a setting "Do not rip while the local player
  plays" (on by default on Audio$OS).

## 11. Tests (Perl, `prove`, without LMS)

- `DiscId`: known TOCs → MusicBrainz disc ID and CDDB ID (examples from the MusicBrainz
  documentation and the TOC of a real disc from the server); enhanced CD.
- `Drive`: packing/unpacking ioctl structures.
- `Metadata`: fixtures of MusicBrainz answers (one release, several releases, several discs,
  Various Artists, empty answer), a GnuDB answer, CD-Text output.
- `Naming`: sanitizing, reserved names, UTF-8 cutting, multi-disc, compilations, ` (2)`.
- `Profiles`: exact cyanrip arguments and the `nice`/`ionice` prefix for every profile and option.
- `Config`: parsing `KEY=value` with comments and quotes, source order.
- `MaterialBridge`: adding and removing the block.

## 12. Delivery

- `src/AudioCD/` (plugin), `tests/perl/`, `tools/` (release build, running tests),
  `packaging/` (`get.sh`, `install.sh`, `uninstall.sh`, README sr/en), modeled on Unified Music.
- `system/`: `99-audiocd.rules`, `audiocd-notify@.service`, the `audiocd-notify` script,
  `tmpfiles.d/audiocd.conf` (`/run/audiocd`, owner `squeezeboxserver`).
- `INTEGRATION.md` for Audio$OS: packages (trixie: `cyanrip`, `cd-paranoia`, `flac`,
  `libcdio-utils`, `eject`, `curl`), udev, systemd, tmpfiles, the `cdrom` group, the plugin path
  (`/var/lib/squeezeboxserver/Plugins/AudioCD` or built into the ISO), settings and
  defaults, what runs with `nice`/`ionice`, the USB measurement result, smoke test commands.
- A GitHub release with a zip package and `get.sh`.

### Check on the development server (definition of "done")
- Reading a real disc with metadata and cover.
- A disc without data (simulation: internet off or a fake disc ID) → Track N and the generic cover.
- Play on the local squeezelite and on the FiiO SR11 (UPnPBridge), gapless transition.
- A rip in all three profiles with the AccurateRip result in the log.
- Files visible in `/var/lib/squeezeboxserver/CD-Rips`.
