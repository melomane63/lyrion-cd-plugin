# AudioCD for Lyrion

A plugin that turns a Lyrion server with an optical drive into a proper CD player and album ripper, in the spirit of Daphile.

## What it does
- **Automatic disc reading.** When you insert a CD, the plugin reads its table of contents and looks the disc up (MusicBrainz, then GnuDB, plus CD-Text if the disc has it). You get album title, artist, tracks and cover art. If MusicBrainz finds only a fuzzy match, you are offered a choice of releases.
- **Playback.** Tracks are first read into a RAM cache (`/run/audiocd`) and played from there: bit-perfect and gapless. Music starts once about 15 s is loaded and the rest loads while it plays (seeking works once the track is loaded). With **Direct playback** only the current and the next track are read instead of the whole disc. The plugin page has a CD-player style display (click to change the time shown) with the track's waveform under it, like Roon's (shown once the track is loaded; click to seek) and previous, **Play/Pause**, **Stop** and next buttons. When the disc is removed, the player stops and the tracks of that disc leave its playlist. **Rip** offers to stop playback (and reading the disc for playback) first.
- **Ripping.** The album is ripped to FLAC with `cyanrip` in three profiles: `fast`, `balanced` and `secure` (more retries, lower speed). The result is checked against the AccurateRip database.
- **Move to library.** You choose where a ripped album goes: a main music folder (e.g. CD, SACD, Hi-Res), then the artist folder (existing or new) and the album folder name. Lyrion then scans only that folder (if it is already scanning the library, the album scan waits for it to finish, at most 30 minutes). An existing folder is never overwritten.
- **Material Skin.** The CD appears on the Material home screen with cover, track list and buttons for play, rip and eject. In the **Audio CD** menu (My Music) the disc is a single item: open it to get the track list with **Play** and **Add** in the header. Next to the disc are the **Rip** and **Eject** items. The plugin page opened from Material follows its theme (light/dark), plays on the player selected in Material (no separate player picker), and **Settings** opens in a new tab.

The UI language follows the Lyrion language (Serbian or English).

## Requirements
- Lyrion Music Server on Linux (Debian or Ubuntu; the one-command installer needs the `lyrionmusicserver` package).
- An optical drive on the server visible to the system, usually `/dev/cdrom`.
- Packages: `cyanrip`, `cd-paranoia`, `flac`, `libcdio-utils` (provides `cd-info`), `eject`.

## Install and update
1. In Lyrion, **Settings → Plugins**: add the repository at the bottom of the page, enable **AudioCD** and restart Lyrion.
   ```
   https://nas963.github.io/lyrion-cd-plugin/repo.xml
   ```
2. Once, on the server: the tools and permission to read the drive.
   ```bash
   sudo apt install cyanrip cd-paranoia flac libcdio-utils eject
   sudo usermod -aG cdrom squeezeboxserver && sudo systemctl restart lyrionmusicserver
   ```
   If something is missing, the plugin page says so, with the command to run.

**System part (optional):** a udev rule and a small service that tell Lyrion when a disc is inserted or removed, so the disc is picked up at once. Without them the plugin checks the drive every 2 seconds. It is installed with one command, which also does step 2 and can install the plugin itself (it replaces both steps):

```bash
curl -fsSL https://github.com/nas963/lyrion-cd-plugin/releases/latest/download/get.sh | sudo bash
```

If it reports that `curl` or `python3` is missing: `sudo apt install curl python3`. The command downloads the latest release, verifies it, puts the plugin where Lyrion keeps plugins from repositories (`/var/lib/squeezeboxserver/cache/InstalledPlugins/Plugins/AudioCD`), adds the repository to Lyrion, adds the udev rule, the service and `/run/audiocd`, and adds the `squeezeboxserver` user to the `cdrom` group. Lyrion is stopped while this runs (playback stops). Afterwards, reload Material in your browser.

**Updates:** Lyrion downloads new versions itself, as for any other plugin (Settings → Plugins). With automatic updates turned on there, a new version is installed the next time Lyrion restarts. An old manual install in `/var/lib/squeezeboxserver/Plugins/AudioCD` (up to version 1.6.0) is removed by the installer.

## Settings
Lyrion: Settings, Plugins, **AudioCD**.

| Setting | Default | Meaning |
|---|---|---|
| Device | `/dev/cdrom` | CD device |
| Rips folder | (empty) | see below |
| Library folder | (empty) | destination for moves without a choice (old way, command line); the page lets you pick the destination in a dialog |
| Profile | balanced | ripping profile |
| Quiet drive | off | lower the read speed |
| Quiet drive speed | 8 | speed (x) when quiet drive is on |
| Drive offset | (empty) | read offset correction for AccurateRip; empty = the offset from the AccurateRip drive list (looked up automatically), a number overrides it |
| Load disc automatically | on | read metadata as soon as a disc is inserted |
| When a CD is inserted | nothing | nothing / play on the selected player / rip |
| Player for automatic playback | - | a player that is already playing is not interrupted |
| Auto rip profile | balanced | |
| Eject after rip | off | |
| Notifications | on | udev reports disc insert and eject |
| Background polling | on | fallback when udev is not available |
| Secure cache read | off | tracks are read into the cache slower and more carefully |
| Direct playback | off | no whole-disc loading; works on every player and bridge |
| Start playback right away | on | not for UPnP, Chromecast and AirPlay bridges, nor a reading speed below 4 |

There is no FLAC compression level: `cyanrip` always uses the maximum.

## Ripping
Press **Rip** on the plugin page (or in Material). The album is ripped with `cyanrip` to FLAC (maximum compression), with tags from MusicBrainz (album, artists, track titles, MusicBrainz IDs) and the cover embedded. While it rips, the drive does nothing else: playback from the disc is offered to stop first.

| Profile | What it does | When to use it |
|---|---|---|
| `fast` | no error checking (paranoia off) | clean discs, when speed matters |
| `balanced` (default) | full error checking, 1 retry | most discs |
| `secure` | error checking, 5 retries, read at 8x | scratched or difficult discs |

After the rip every track is checked against the **AccurateRip** database, which holds checksums of the same disc ripped by other people. A match means the rip is bit-identical to theirs. "Not found" only means nobody has submitted that pressing yet; it is not an error.

**Drive offset.** Every drive model reads audio a few samples early or late. AccurateRip can only match when this read offset is corrected, so the plugin looks the drive up in the [AccurateRip drive offset list](http://www.accuraterip.com/driveoffsets.htm) by itself (vendor and model as the drive reports them, once per drive) and uses that offset while the setting is empty; Settings (**Drive offset**) shows the drive and the offset found. Typing a number, 0 included, overrides it. If the drive is not in the list, put in a well-known commercial CD (one that is in AccurateRip), stop playback from the disc in Lyrion, and run on the server:

```bash
sudo cyanrip -d /dev/cdrom -f
```

`cyanrip` reads a few tracks, compares them with AccurateRip and prints the offset (for example `+6`); enter that number in Settings. If after a rip the disc is found in AccurateRip but no track matches, the plugin says so: the offset is missing or wrong.

Finished rips land in the rips folder (below). **Move to library** then puts the album where you choose and Lyrion scans just that folder.

## Where rips go
The rips folder is looked up in this order:
1. the **Rips folder** setting, if set;
2. `CD_RIPS_DIR` in `/etc/audioos/audioos.conf`;
3. `CD_RIPS_DIR` in `/usr/local/lib/audioos/defaults.conf`;
4. `/var/lib/squeezeboxserver/CD-Rips`.

Each album gets its own folder; an existing album folder is never overwritten. Files are 0644, folders 0755.

## Known limitations
- One optical drive is supported. The drive does one thing at a time: reading into the cache or ripping.
- `cyanrip` versions differ (Ubuntu 0.9.2, Debian trixie 0.9.3): output and tags may differ slightly.
- AccurateRip reports "not found" for discs that are not in its database; that is not an error in the rip. If the disc is found but no track matches, the drive offset is missing or wrong (see Drive offset).
- The effect on a USB DAC on the same controller has not been measured yet.

## Uninstall
```bash
curl -fsSL https://github.com/nas963/lyrion-cd-plugin/releases/latest/download/get.sh | sudo bash -s uninstall
```

Removes the plugin, the system files and the AudioCD block from `custom.js` (the rest of the file is untouched) and restarts Lyrion. Ripped albums (CD-Rips) stay, and the `squeezeboxserver` user stays in the `cdrom` group.

## License
GPL-2.0, see `LICENSE`.
