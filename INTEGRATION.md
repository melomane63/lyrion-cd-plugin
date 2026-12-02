# AudioCD for Audio$OS: integration guide

For the Audio$OS session. The AudioCD plugin (Lyrion/LMS 9.1.1) reads audio CDs, provides metadata (MusicBrainz, GnuDB, CD-Text),
enables Play straight from the disc (cache in RAM) and ripping to FLAC. This file describes what has to be built into the ISO, what is
expected from the system and how to check that it works. Measurement data is from `docs/verification-2026-11.md`.

## 1. Packages (Debian 13 trixie)

| Package (version) | Tool | Why |
|---|---|---|
| `cyanrip` 0.9.3.1 | `/usr/bin/cyanrip` | rip to FLAC, tags, cover, AccurateRip, `.log`/`.cue` |
| `cd-paranoia` | `/usr/bin/cd-paranoia` | reading tracks for the Play cache (`cd-paranoia \| flac`) |
| `flac` 1.5.0 | `/usr/bin/flac` | encoding the Play cache (`flac -0`) |
| `libcdio-utils` 2.2.0 | `/usr/bin/cd-info` | TOC and CD-Text |
| `eject` (util-linux 2.41) | `/usr/bin/eject` | REQUIRED: disc eject (USB slim drives ignore the CDROMEJECT ioctl, which is only a fallback) |
| `curl` | `/usr/bin/curl` | `audiocd-notify` notifies Lyrion over JSON-RPC |

- Tools are looked up in order `/usr/bin`, `/bin`, then `PATH`. `nice`/`ionice` come from coreutils/util-linux (already in the system).
- `udevadm` and `systemctl` are already in the system (notify script and rule).
- LMS already carries all Perl modules the plugin uses; the plugin does not need any XS module from CPAN. Do not install
  extra `lib*-perl` packages for it.
- The plugin does NOT need `python3` (the package build script is for development only).
- cyanrip 0.9.3.1 is not tested (development is on Ubuntu 24.04 with cyanrip 0.9.2, which prints "0.9.0"). See section 9.

## 2. Where the plugin is installed

- `/var/lib/squeezeboxserver/Plugins/AudioCD`, owner `squeezeboxserver:nogroup`, folders 755, files 644.
  That folder is on `/data` (bind-mount), so it survives a restart.
- `/usr/share/squeezeboxserver/Plugins` is read-only (part of the package and the root FS): do not install there.
- To build into the ISO: copy the content of `src/AudioCD/` (or the unpacked `dist/audiocd.zip`, folder `AudioCD`) to the path above
  on first boot (if the folder is empty) or into the layer that is copied to `/data`. Without `install.xml` the plugin is
  not loaded. After a plugin change `lyrionmusicserver` needs a restart.
- Alternative: `packaging/install.sh` (root, on a real Debian/Ubuntu). It does the same steps as below, but changes `/etc`,
  which on a read-only root has to be in the ISO.

## 3. System files (`system/`)

The root is read-only with an overlay in RAM, so these files have to be in the ISO (they are not written at runtime):

| Source | Destination | Mode |
|---|---|---|
| `system/99-audiocd.rules` | `/etc/udev/rules.d/99-audiocd.rules` | 644 |
| `system/audiocd-notify@.service` | `/etc/systemd/system/audiocd-notify@.service` | 644 |
| `system/audiocd-notify` | `/usr/local/lib/audioos/audiocd-notify` | 755 |
| `system/tmpfiles-audiocd.conf` | `/etc/tmpfiles.d/audiocd.conf` | 644 |

- Rule: on a `change` block event for `sr[0-9]*` it runs
  `/usr/bin/systemctl start --no-block audiocd-notify@%k.service`. Deliberately `RUN+=` and not `SYSTEMD_WANTS`:
  `SYSTEMD_WANTS` with the same instance (`@sr0`) most likely fires only on the first change after boot.
- NOT tested on a real installation: two consecutive disc changes (insert, remove, insert) with polling turned off.
  The plugin has a fallback: drive polling every 2 s (in the helper process `audiocd-drive`, section 4) is ON
  by default (`polling=1`), so the disc is detected even if udev misses an event. The Audio$OS session should check the rule (section 10) and report the result.
- Service: `Type=oneshot`, `User=squeezeboxserver`, `Nice=10`, `IOSchedulingClass=idle`. Calls
  `audiocd-notify %I`.
- `audiocd-notify`: reads `udevadm info` (`ID_CDROM_MEDIA_TRACK_COUNT_AUDIO`), then sends `audiocd load` (there are audio
  tracks) or `audiocd eject_event` to `http://127.0.0.1:<httpport>/jsonrpc.js`. It reads the port from
  `/var/lib/squeezeboxserver/prefs/server.prefs` (`httpport:`), 9000 by default. Always exits with 0 (never
  creates a "failed" unit when Lyrion is not running).
- tmpfiles: `d /run/audiocd 0755 squeezeboxserver nogroup -` (Play cache in RAM).

## 4. Groups and permissions

- `usermod -aG cdrom squeezeboxserver` (in the ISO: the `squeezeboxserver` user must be in the `cdrom` group).
- `/dev/sr0` should be `root:cdrom` mode 660 (udev/Debian default). The ioctls (drive status, TOC,
  fallback CDROMEJECT) are done by the helper process `audiocd-drive` (a child of LMS, `nice 10`, ionice `idle`; started by
  the plugin, not systemd), never by the LMS process itself; cyanrip and cd-paranoia read from the device.
- The helper process opens the device for each operation (`O_RDONLY|O_NONBLOCK`, shared) and closes it right away, and while
  cyanrip, cd-info or eject reads the drive (not cd-paranoia for Play) it is paused (no polling, which otherwise runs every 2 s). The pause is asynchronous, it is sent only
  after the job starts and does not interrupt a request the helper process is already working on. A polling ioctl takes milliseconds, but
  reading the TOC of a disc that is just spinning up takes seconds (USB slim drive). Therefore:
  - eject waits (a check every 1.5 s, at most 30 s) while the helper process has a request in progress and until the processes
    of the interrupted job exit, so the `eject` tool never starts in the middle of a TOC ioctl;
  - `cd-paranoia`/`cyanrip` can start while the TOC is still being read (for example Play right after inserting). That does no harm:
    nobody opens the device exclusively and all only read; if the TOC fails because of it, the loaded disc stays.
- Eject: the `eject` tool (util-linux) is the main path, because USB slim drives ignore the CDROMEJECT ioctl;
  CDROMEJECT in the helper process is only a fallback when the tool is missing. After an eject the helper process resumes
  polling and reports the drive state again, so a disc replaced during a job (rip, cache) is still read.
- The default device is `/dev/cdrom` (symlink to `sr0`). It can be changed in the settings.

## 5. Paths

**Rips folder** (`ripsDir`), the first one set in the chain:
1. pref `ripsDir` (plugin settings), if not empty;
2. `CD_RIPS_DIR` from `/etc/audioos/audioos.conf`;
3. `CD_RIPS_DIR` from `/usr/local/lib/audioos/defaults.conf`;
4. `/var/lib/squeezeboxserver/CD-Rips`.

Config files are `KEY=value` (shell style, UTF-8). On Audio$OS it should be `CD_RIPS_DIR=/data/CD-Rips`
(Samba share `CD-Rips`, `force user = squeezeboxserver`, so that files the plugin creates and those the user deletes over the
network have the same owner). The folder must be writable for `squeezeboxserver`. Rip files are 0644, folders 0755;
an existing album folder is never overwritten (it gets the suffix `(2)`, `(3)`...). Temporary work goes into the hidden
`.audiocd-tmp` inside that folder (same FS, so the final move is a rename). Note: the Audio$OS `docs/DESIGN.md`
mentions `/music/CD-Rips`; if that stays, `CD_RIPS_DIR` should be set to that path. The plugin assumes neither.

**Play cache** (cd-paranoia | flac, the whole track in FLAC, low priority): for each new disc the first writable
folder with enough space is chosen, in order:
1. `/run/audiocd` (tmpfiles.d, section 3);
2. `/dev/shm/audiocd`;
3. LMS cache, `.../cache/AudioCD/play`.

Space needed = duration x 176400 x 0.65 + 20 MB (an 80 min CD is about 500 MB). Free space is measured with `df -Pk`
(deadline 5 s per candidate); if there is no space anywhere, Play returns the error `cache_no_space`. Recommendation: `/run` (tmpfs) should
have at least 600 MB free for an 80-minute disc (by default that is a part of RAM, check `df -h /run /dev/shm`), or
create a separate tmpfs at `/run/audiocd` (for example `size=700M`). If RAM is small, the third candidate is the disk (`/data`),
slower but it works.

A removed or replaced disc (the button on the drive or Eject) stops the players playing it and removes its
tracks from the lists; this also applies in the middle of extraction (polling and udev are not paused then, and a track whose length does not match
the TOC is discarded). The cache SURVIVES the disc eject: the same disc inserted again resumes extracting
the missing tracks. It is deleted only when ANOTHER disc is read (or a disc without audio tracks) or on an LMS restart
(plugin start/shutdown). For a RAM estimate: up to about 500 MB in `/run` (tmpfs) can stay occupied even when the
drive is empty, until the next different disc or a restart.

**Metadata and cover**: LMS cache, `.../cache/AudioCD/meta` (JSON + cover per disc ID). Persistent if the
LMS cache is on `/data`.

## 6. Settings and default values

Prefs `plugin.audiocd` (from `Config::DEFAULTS`); everything is changed on the plugin settings page:

| Setting | Default | Note |
|---|---|---|
| `device` | `/dev/cdrom` | |
| `profile` | `balanced` | `fast` (-P 0), `balanced`, `secure` (-P 3 -r 5) |
| `flacLevel` | 5 | does NOT exist in cyanrip: always max compression; the value is ignored (not in the UI) |
| `quietDrive` / `quietSpeed` | 0 / 8 | lowers the drive speed (`-S`) when ripping and when extracting for Play (cd-paranoia); a drive that does not change speed: the rip is repeated without `-S` |
| `driveOffset` | empty | cyanrip `-s`; empty means the offset from the AccurateRip drive list (`driveOffsetAuto`), `-s 0` if the drive is not in the list |
| `driveOffsetAuto` | `{}` | internal: the AccurateRip drive list lookup for the current drive (DriveOffset.pm); not shown as a field |
| `autoLoad` | 1 | reads the disc as soon as it is inserted |
| `onInsert` | `none` | `none` / `play` / `rip`; replaces `autoRip` (an enabled `autoRip` is carried over as `rip`) |
| `autoPlayPlayer` | empty | player ID for `onInsert` = `play`; only a really inserted disc is played and only if the player is not playing |
| `autoRipProfile` | `balanced` | |
| `ejectAfterRip` | 0 | |
| `notify` | 1 | |
| `polling` | 1 | drive check every 2 s in the helper process `audiocd-drive` (fallback for udev) |
| `secureCache` | 0 | |
| `directPlay` | 0 | without loading the whole disc: only the requested track and the next one are extracted, reserve about 5 s, applies to all players and bridges |
| `earlyPlay` | 1 | plays a track while it is still being extracted (about 15 s of reserve); does not apply to bridges (modelName contains Bridge) or to `quietSpeed` below 4 |
| `libraryDir` | empty | |
| `ripsDir` | empty | see section 5 |
| `noRipWhileLocalPlays` | 0 | |

**Drive read offset (`driveOffset`)**. Without a correct offset AccurateRip gives "mismatch" on all tracks even though the
disc is in the database (the rip is then marked `check_offset` in the history). Measured: ASUS SDRW-08U7M-U, firmware A112 = **+6**
(`cyanrip -f` gave `Drive offset of +6 found (confidence: 9)`, the same as the AccurateRip drive list; a rip with `-s 6` on
another disc: AccurateRip v1 197, v2 200, accurate). The plugin reads the vendor and model from `/sys/block/srN/device/{vendor,model}`, downloads
http://www.accuraterip.com/driveoffsets.htm (about 1.7 MB) once per drive and keeps the result in `driveOffsetAuto`;
rips use it while `driveOffset` is empty. Only an exact match is taken (vendor+model, or the model alone when all such
rows have the same offset). A drive that is not in the list is looked up again after 30 days, a failed download after
one day. Audio$OS does not need to set `driveOffset`. For a drive that is not in the list the offset is found with a real audio disc that
is in the AccurateRip database: `cyanrip -f` (the option for finding the offset; see `cyanrip -h`) or the drive list at
accuraterip.com.

## 7. Process priority

Every external process the plugin starts runs as `nice -n 10 ionice -c3 <cmd>` (`Jobs::low_prio`): `cyanrip`,
`cd-paranoia | flac`, `cd-info`, `cp -a` (moving an album across an FS boundary), `eject` and the helper process
`audiocd-drive`. `df -Pk` is started
directly (no nice, short, with a 5 s deadline). Nothing is RT (`SCHED_FIFO/RR`), nothing goes into `audio.slice`.
Processes inherit the cgroup of the `lyrionmusicserver` service. Measured: `NI 10`, ionice `idle`, scheduling `TS`. If
Audio$OS puts LMS into some slice, the rip will be in it: do not raise its priority and do not put it into `audio.slice`
with the RT threads of the DAC.

## 8. USB and DAC

The development server has no local DAC or squeezelite, so the measurement "rip on the same xHCI controller as the USB DAC" was not
done. Only this was measured: Protodac HiFi (network player) played for 15 min from the cache during a `fast` rip without interruption
(297 of 297 samples `mode=play`); load: cyanrip 55-73% of one core (4 cores), state `D`, load about 1.8;
caching about 1% CPU per process. Recommendation for Audio$OS: measure with a local DAC on the same controller as the CD drive
(the commands are a suggestion):

```sh
lsusb -t                                  # whether the DAC and the CD drive share an xHCI controller/hub
# during a rip (start the rip from the web page) and playback from the DAC:
journalctl -k -f | grep -iE 'xrun|underrun|usb'   # and the player log
vmstat 3; ps -eo pid,ni,cls,pri,cmd | grep -E 'cyanrip|cd-paranoia|flac|squeezelite'
```

If there are dropouts, turn on `noRipWhileLocalPlays` (a rip does not start while a local player plays; default
0) or put the CD drive on another controller.

## 9. Check results and known limitations

Real disc, Lyrion 9.1.1: Play first track ready in about 34 s (8.6x faster than real time), the whole disc (43:11) in the cache in about
207 s; seeking and track transitions work (no error in the log). Rip of 9 tracks: `fast` 1016 s, `balanced` 1400 s,
`secure` 1447 s; the audio part of all rips is byte-identical (same MD5), 12 files per album, 0644/0755, tags and
embedded cover correct. An LMS restart in the middle of a rip leaves no processes or tmp. Test suite (1.0.1): 1963 checks, PASS.

Known limitations and open questions:

- **udev**: two consecutive changes without polling are not tested (section 3).
- **Offset**: the AccurateRip match is confirmed only on another disc (Enigma, +6); 9/9 mismatch on "The Story of
  Jazz" is probably the offset, but that disc was not ripped again.
- **SR11 auto-advance**: the FiiO SR11 (UPnPBridge) does not move on to the next track by itself at the end of a track (the same with a track from the
  library), but stops until skipped. That is the bridge/player, not the plugin.
- **An interrupted rip** (LMS restart) does not show up in the history.
- Parked (accepted): (a) solved in 1.0.1: while a disc inserted again is being read, `request_cache` returns `not_ready`
  (the track waits and retries), and `wrong_disc` only for an empty drive or a known different disc; (b) automatic caching (Play) can get ahead of an auto-rip that is about
  to start (the auto-rip is recorded as "not started", the user starts it manually); (c) `df` limited to 5 s per
  candidate (rarely a delay of up to 15 s on a new disc); (d) a leftover partial cache copy in another candidate folder
  until the next disc or a restart (RAM only); (e) a Latin-1 path in a config file would be encoded twice (Audio$OS
  uses ASCII).
- **cyanrip versions**: development and all checks are on 0.9.2 (prints "0.9.0"); the Audio$OS target is 0.9.3.1. Options used:
  `-N -s -d -P -r -S -o flac -D -F '{track}' -c -C -a -t`, never `-Q` (ejects) or `-R`. `-s` is required in 0.9.0
  (without it the rip is refused); 0.9.3.1 may look for the offset itself, `-s` is still accepted. To check in 0.9.3.1: the output format
  `Ripping and encoding track N, progress - X%` (the plugin parses it), file names `<N>.flac` without a zero,
  `.log`/`.cue` in the album folder (the glob `*.log`/`*.cue` is used), and that `-N` still turns off the MusicBrainz query.
  There is no option for the FLAC level.
- **UI language** (web page, messages) follows the LMS language (English or Serbian).
- `cd-info` on a real disc takes 40 s to 2 min; the plugin stops it after 10 s, and polling does not touch the drive while it runs.

## 10. Checking that it works (smoke test)

```sh
id squeezeboxserver                              # must have the cdrom group
for t in cyanrip cd-paranoia flac cd-info eject curl; do command -v $t || echo "MISSING $t"; done
cyanrip -V; flac --version; cd-info --version | head -1
ls -l /dev/sr0                                   # brw-rw---- root cdrom
ls -ld /var/lib/squeezeboxserver/Plugins/AudioCD  # squeezeboxserver nogroup, 755
ls -l /etc/udev/rules.d/99-audiocd.rules /usr/local/lib/audioos/audiocd-notify /etc/tmpfiles.d/audiocd.conf
ls -ld /run/audiocd; df -h /run /dev/shm         # squeezeboxserver nogroup 755

# insert an audio CD, then:
systemctl status audiocd-notify@sr0              # oneshot: "inactive (dead)" with status=0/SUCCESS is correct
journalctl -u 'audiocd-notify@*' -n 20           # "audiocd-notify: sr0 -> load"
# remove and insert the disc again (with polling=0 in the settings): the journal must have 2 new entries

PORT=9000   # httpport from server.prefs
curl -s -d '{"id":1,"method":"slim.request","params":["",["audiocd","status"]]}' http://127.0.0.1:$PORT/jsonrpc.js
curl -s -d '{"id":1,"method":"slim.request","params":["",["audiocd","history"]]}' http://127.0.0.1:$PORT/jsonrpc.js
ls -l /run/audiocd                               # after "Play": FLAC cache files (they stay after an eject too)

# drive helper process (status, TOC, polling every 2 s): a child of LMS, low priority
pgrep -a audiocd-drive                           # exactly one process
ps -o pid,ni,cls,cmd -p "$(pgrep -n audiocd-drive)"   # NI 10, cls TS
ionice -p "$(pgrep -n audiocd-drive)"            # idle

# during a rip (start it from the plugin web page):
ps -eo pid,ni,cls,cmd | grep -E 'cyanrip|cd-paranoia|flac|cp -a' | grep -v grep   # NI 10, cls TS (never FF/RR)
ionice -p "$(pgrep -n cyanrip)"                  # idle

# Samba share CD-Rips
testparm -s 2>/dev/null | grep -A8 '\[CD-Rips\]'   # path = CD_RIPS_DIR, force user = squeezeboxserver
smbclient -N -L //127.0.0.1 | grep CD-Rips
ls -l "$(sed -n 's/^CD_RIPS_DIR=//p' /etc/audioos/audioos.conf)"   # writable for squeezeboxserver
```

Expected: `status` returns the state `ready` (disc read) or an empty state without a disc; after a rip
`Artist/Album/` with `.flac`, `cover.jpg`, `.cue`, `.log` appears in `CD_RIPS_DIR`, visible over the Samba share, and `history` has an entry.
