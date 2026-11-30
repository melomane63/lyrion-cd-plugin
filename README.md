# AudioCD for Lyrion

A plugin that turns a Lyrion Music Server with an optical drive into a proper CD player and album ripper, in the spirit of Daphile: automatic disc lookup (MusicBrainz, GnuDB, CD-Text), bit-perfect gapless playback from a RAM cache, ripping to FLAC with `cyanrip` and AccurateRip, and Material Skin integration.

<img src="docs/audiocd-page.jpg" alt="AudioCD page: CD-player display, track waveform, controls and track list" width="600">

*The plugin page while a CD plays: CD-player display, the track's waveform (click to seek) and the track list. The cover is replaced by the plugin's generic disc image for this screenshot.*

With the [Cast Now Playing](https://github.com/nas963/lyrion-cast-nowplaying) plugin the same display appears on the TV:

![TV screen with the CD-player display](docs/tv-cd.jpg)

*Album on the TV picture: Nine Inch Nails – Ghosts I–IV ([CC BY-NC-SA 3.0](https://creativecommons.org/licenses/by-nc-sa/3.0/us/)).*

Install with one command, on the server:

```bash
curl -fsSL https://github.com/nas963/lyrion-cd-plugin/releases/latest/download/get.sh | sudo bash
```

After that Lyrion updates the plugin itself from the repository `https://nas963.github.io/lyrion-cd-plugin/repo.xml`, like any other plugin.

Requirements: Lyrion Music Server 9.x on Debian or Ubuntu (installed as a package), an optical drive, and the packages `cyanrip cd-paranoia flac libcdio-utils eject curl`.

Full guide: [packaging/README.en.md](packaging/README.en.md). Uputstvo na srpskom: [packaging/README.md](packaging/README.md).

License: GPL-2.0.
