# AudioCD for Lyrion

A plugin that turns a Lyrion Music Server with an optical drive into a proper CD player and album ripper, in the spirit of Daphile: automatic disc lookup (MusicBrainz, GnuDB, CD-Text), bit-perfect gapless playback from a RAM cache, ripping to FLAC with `cyanrip` and AccurateRip, and Material Skin integration.

**Discussion and support:** [Lyrion forum thread](https://forums.lyrion.org/forum/user-forums/3rd-party-software/1844534-announce-audiocd-cd-player-and-ripper-for-lms-gapless-cache-accuraterip) · Bug reports: [GitHub issues](https://github.com/nas963/lyrion-cd-plugin/issues)

<img src="docs/audiocd-page.jpg" alt="AudioCD page: CD-player display, track waveform, controls and track list" width="600">

*The plugin page while a CD plays: CD-player display, the track's waveform (click to seek) and the track list. Normally the album cover is shown here (from the Cover Art Archive); for this screenshot it was replaced by the plugin's generic disc image, for copyright reasons.*

With the [Cast Now Playing](https://github.com/nas963/lyrion-cast-nowplaying) plugin the same display appears on the TV:

![TV screen with the CD-player display](docs/tv-cd.jpg)

*Album on the TV picture: Nine Inch Nails – Ghosts I–IV ([CC BY-NC-SA 3.0](https://creativecommons.org/licenses/by-nc-sa/3.0/us/)).*

## Disc lookup

AudioCD asks MusicBrainz first. Only when MusicBrainz has no data for the disc does it ask GnuDB, then the disc's CD-Text.

**GnuDB note (December 2026):** GnuDB answers only clients that are registered with it. AudioCD versions up to 1.7.12 were not registered, so GnuDB never gave them any data. 1.7.13 identifies itself as GnuDB asks, and registration has been requested. Until GnuDB accepts it, the GnuDB step gives no data: AudioCD writes one warning in the server log and goes on with CD-Text. Nothing needs to be done on your side.

## Install

1. In Lyrion, **Settings > Manage Plugins**, add this repository at the bottom of the page, enable **AudioCD** and restart Lyrion. Updates then come through Lyrion like for any other plugin.
   ```
   https://nas963.github.io/lyrion-cd-plugin/repo.xml
   ```
2. Once, on the server: install the tools and let Lyrion read the drive.
   ```bash
   sudo apt install cyanrip cd-paranoia flac libcdio-utils eject
   sudo usermod -aG cdrom squeezeboxserver && sudo systemctl restart lyrionmusicserver
   ```
   The plugin page tells you if something is still missing, with the command to run.

Optional, for instant disc detection: the system part (udev rule and a small notify service) with one command. It also does step 2 and can install the plugin itself, so it can replace both steps:

```bash
curl -fsSL https://github.com/nas963/lyrion-cd-plugin/releases/latest/download/get.sh | sudo bash
```

Without it the plugin checks the drive every few seconds instead.

Requirements: Lyrion Music Server on Linux (Debian or Ubuntu; the one-command installer needs the `lyrionmusicserver` package), an optical drive on the server.

## Ripping in short

Profiles `fast`, `balanced` (default) and `secure`; every rip is checked against AccurateRip. For AccurateRip to match, the drive's read offset must be corrected. The plugin reads the drive's vendor and model and looks the offset up in the [AccurateRip drive list](http://www.accuraterip.com/driveoffsets.htm) by itself, once per drive; Settings (**Drive offset**) shows what it found. If your drive is not in the list, find the offset with a well-known commercial CD in the drive (playback from the disc stopped):

```bash
sudo cyanrip -d /dev/cdrom -f
```

and enter the printed number (e.g. `+6`). More in the [full guide](packaging/README.en.md#ripping).

Full guide: [packaging/README.en.md](packaging/README.en.md). Guide in Serbian: [packaging/README.md](packaging/README.md).

License: GPL-2.0.
