# Check with a real disc (2026-11-12)

Development server (Lyrion 9.1.1, Ubuntu 24.04), plugin AudioCD 0.1.0, real disc: Bobby McFerrin, "The Story of Jazz"
(9 tracks, 43:11, MusicBrainz fuzzy match, no CD-Text). Drive: USB ASUS SDRW-08U7M-U, cyanrip 0.9.0.
Players: Protodac HiFi (main), FiiO SR11 through UPnPBridge (briefly). CastBridge players were not used.
All players were stopped at the end. No files were written to the library.

The USB DAC measurement (Task 17 Step 5) is not possible: this server has no local squeezelite and no DAC.
Instead, process load and priority were measured (see "Load").

## 1. Reading (Step 1)

- `["audiocd","status"]`: status `ready`, source `musicbrainz`, album "The Story of Jazz", artist Bobby McFerrin,
  9 tracks with titles, `release_idx` 2 (EMI Plus, 2000), 4 candidates, `fuzzy: 1`, `cover: 1`.
- Cover `/plugins/AudioCD/cover/<discid>.jpg`: HTTP 200, `image/jpeg`, 500x500, 68346 bytes.
- Web page `/plugins/AudioCD/index.html`: HTTP 200, the view is built in the browser from JSON (not opened in a browser).
  Material: checked by the controller.

## 2. Disc without data (Step 2)

- `["audiocd","load","offline:1"]` -> `ready`, source `generic`, album "Audio CD", artist "Unknown Artist",
  tracks "Track 1" ... "Track 9".
- Observation: `cover` stays 1 and `cover_url` points to the cover already cached from MusicBrainz (the cover is cached per disc
  ID, and `offline` does not bypass it). The generic cover only shows for a disc whose cover was never cached. That case could
  not be checked (the cache folder belongs to Lyrion's service account and cannot be cleared without sudo).
- `load force:1` brought back the MusicBrainz data and titles.

## 3. Play (Step 3)

Protodac HiFi, `["audiocd","play","track:1"]` (the queue has all 9 tracks):

| Measurement | Result |
|---|---|
| First track ready to play (cache) | ~34 s from the command (the track lasts 292 s, ~8.6x faster than real time) |
| Whole disc in the cache (RAM) | ~207 s (43:11, ~12.5x) |
| Seeking (`time 270`) | works, the counter continues from 275 s |
| Transition 1 -> 2 | no pause in the counter: 290.4 s then 1.3 s of track 2 (index 0 -> 1), no error in `server.log` |
| Playing during a rip | 297 of 297 samples (15 min, every 3 s) `mode=play`, tracks 1 -> 5 went by without a break |

Gapless was not checked by ear, nobody was there to listen. The time counter and the track index behave as they should.

FiiO SR11 (UPnPBridge), `play track:1`, `time 280`: it played, seeking works. At the end of the first track (292.173 s)
the counter stopped and stayed at 292.173 s for more than 40 s, the index stayed 0: the move to track 2 did NOT happen on its own.
`playlist index +1` (skip) started track 2 at once ("Turtle Shoes", counter 8.5 s then 15.6 s). Stopped.
This looks like a UPnPBridge limitation (no gapless / end of track), not the plugin, but the cause is not proven.
It should be repeated without a rip in the background to rule out load as the cause.

An attempt to `play` while a rip runs and the cache is not finished: `drive_busy` (by the rule "the drive does one thing").

## 4. Rip in all three profiles (Step 4)

Folder `/var/lib/squeezeboxserver/CD-Rips/Bobby McFerrin/`. The same disc three times in a row:

| Profile | Folder | Duration | cyanrip arguments (relevant) | Size |
|---|---|---|---|---|
| fast | `The Story of Jazz` | 1016 s (16.9 min), while playing from the cache | `-P 0` | 233,727,146 B |
| balanced | `The Story of Jazz (2)` | 1400 s (23.3 min) | `-r 1`, paranoia max | 233,727,188 B |
| secure | `The Story of Jazz (3)` | 1447 s (24.1 min) | `-P 3 -r 5`, without `-S` (see below) | 233,726,779 B |

- The second and third rips landed in "(2)" and "(3)", the first folder untouched.
- Every folder: 9 x `.flac`, `cover.jpg`, `The Story of Jazz.cue`, `The Story of Jazz.log` (12 files), files 0644, folder 0755.
- Tags (`metaflac --export-tags-to=-`): title, TRACKNUMBER, album, ALBUMARTIST, artist, date, DISCNUMBER, tracktotal, disctotal,
  discid, cddb, musicbrainz_discid / albumid / releasegroupid / albumartistid / trackid / artistid, ReplayGain (track and album),
  R128, embedded cover (500x500 JPEG, type Front).
- The audio MD5 of all 9 files (`metaflac --show-md5sum`) is IDENTICAL in all three rips (3dcc8b57...). So the read is the same
  in the fast, balanced and secure profiles.
- AccurateRip, exactly as the `.log` says: `AccurateRip: found`, for every track
  `Accurip: disc found in database (max confidence: 15)` (track 4: 14), then
  `Accurip v1: <crc> (not found, either a new pressing, or bad rip)`, the same for `v2` and `450`.
  The disc IS in the AccurateRip database, but no checksum matches (9 of 9 `mismatch`, history `accurip_mismatch`).
- Cause (checked 2026-11-13): most likely the drive's read offset, not a different pressing. The rips were made without a set
  offset (pref `driveOffset` empty -> cyanrip `-s 0`). By then the drive held ANOTHER disc (Enigma "The Cross of
  Changes", MB disc ID N704SvqX04youSS9n7TsOOUp308-, 9 tracks, CDDB 710a5e09; the user inserted it on 2026-11-12), so the
  offset check was done on it. `cyanrip -f` on this drive (ASUS SDRW-08U7M-U, A112) gave
  `Drive offset of +6 found (confidence: 9)` (confirmed on all 9 tracks), the same as the AccurateRip drive list (+6).
  A rip of tracks 1 and 2 of that disc with `-s 6` (arguments from `Profiles::rip_argv`, fast profile, a test folder outside CD-Rips):
  `Accurip: disc found in database (max confidence: 200)`, `Accurip v1: ... (accurately ripped, confidence 197)`,
  `Accurip v2: ... (accurately ripped, confidence 200)` for both tracks, `Tracks ripped accurately: 2/9` (cyanrip divides by
  the disc's track count). Those lines are now the fixture `tests/fixtures/cyanrip-output-ar-match.txt` (parse_progress gives
  `match`, summary 2/9). The offset is NOT written automatically: the user enters it in Settings (Drive offset = 6). A rip that
  ends with every track `mismatch` while the disc is in the database gets `note: check_offset` in the history and the page shows a hint.
  "The Story of Jazz" was not ripped again with offset +6 (the disc is not in the drive): 9/9 mismatch with the disc in the database is a
  typical sign of offset 0 instead of +6, but for that disc it stays unconfirmed. The three existing rips in CD-Rips were not touched.
  Note: the cyanrip `DiscID:` line in the output shows the value from `-a discid=...` (our tag), not a computed ID.
- `.audiocd-tmp` stays empty (only the folder itself), no `.part` leftovers.
- Defect (fixed): the `.cue` in the first two rips has `FILE "var/lib/.../.audiocd-tmp/rip-.../1.flac"`; the fix is
  in the commit "Fix: cue FILE lines ...". The third rip has the correct `FILE "01 - Don't Worry Be Happy.flac"`.
  The first two `.cue` files stay wrong (the folder belongs to another user).
- Defect (fixed): the `secure` profile failed on the first try after 4 s: `Device does not support changing speeds!`
  (`-S 8`, this USB drive does not change speed). Now the Ripper repeats the rip without `-S` on that message
  (commit "Fix: secure profile on a drive that cannot change speed ...").

## 5. Load and priority (instead of the USB measurement)

- All processes (cyanrip, cd-paranoia, flac): `NI 10` and `ionice` class `idle`, normal `TS` scheduling (no RT).
- Caching (cd-paranoia + flac -0): ~1% CPU each, `wa` about 23% in one sample (the drive is the bottleneck), load ~1.2.
- cyanrip: fast ~58% CPU, balanced ~73%, secure ~55% of one core (4 cores), state `D` (waiting for the drive), load ~1.8.
- Playing from the cache (RAM) was not interrupted during the whole fast rip (see Play). Recommendation for `noRipWhileLocalPlays`:
  stays 0 (default): there was no interference on this server; with a USB DAC on the same controller it needs its own check.

## 6. Review Focus (Step 6)

- LMS restart in the middle of a rip (secure, ~2 min after the start): after the restart there are no `cyanrip` / `cd-paranoia` / `flac` processes,
  `.audiocd-tmp` is empty, state `ready`.
- Gap: an interrupted rip does NOT show in the history (neither as `cancelled` nor as `error`); `shutdown` kills the processes and deletes
  tmp, but writes no entry. Not fixed (not small): `kill_all` does not call the callbacks, so the entry would have to be
  written directly in `State::shutdown`.
- `Play all` / a track in the menu (`browselibrary items mode:audiocd`): 12 items (9 tracks, Play all, Rip, Eject).
  A track and Play all call `audiocd play track:N`; `track:1` puts all 9 tracks in the queue (checked: `playlist_tracks` 9).
- Moving (Ruling 19): `CD-Rips` is not writable for the account that runs the tests, so a copy of the album
  was made in a temporary folder on the same disk, and from there `move_async` to `/dev/shm/audiocd-move-test/` (another
  file system, EXDEV). Result: `cp -a` into a hidden `.part`, size check (233,727,146 B equal), rename, source deleted,
  empty parent (`_movetest`) removed, byte-identical (`cmp`) to the original, `on_done ok=1` in 0.4 s.
  The first try gave `verify_failed`: a real defect (fixed), `_verify_tree` double-encoded names with non-ASCII
  characters ("Don't", "Manana") and the test had no such names (commit "Fix: copy check ...").
  CLI `move` with a `dest` outside the music folders: `outside_library` (for both `/tmp` and `/dev/shm/x`); unknown id: `not_found`.
- Offline `load` and back: see 2.

## 7. Left for the user

- Removing the disc during caching and during a rip; udev automatic detection after installing the system files.
- Material click path; looking at the web page in a browser.
- Measurement with a local DAC (USB) once there is one.
- Repeat the FiiO SR11 track transition without a rip in the background.
