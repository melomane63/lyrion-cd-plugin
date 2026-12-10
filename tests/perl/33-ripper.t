use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp ();
use File::Path ();
use File::Spec ();
use JSON::PP ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Ripper') }

my $R = 'Plugins::AudioCD::Ripper';

binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);

my $root = File::Temp::tempdir('ripper-XXXXXX', DIR => '.', CLEANUP => 1);
my $n = 0;
sub fresh_rips { my $d = "$root/rips" . ++$n; File::Path::make_path($d); return $d }

sub slurp { open my $fh, '<:raw', $_[0] or die "$_[0]: $!"; local $/; my $t = <$fh>; close $fh; $t }
sub mode_of { sprintf '%04o', (stat $_[0])[2] & 07777 }
sub ls { opendir my $d, $_[0] or return (); my @f = sort grep { !/^\.\.?\z/ } readdir $d; closedir $d; @f }

# TOC with 3 tracks: 100 s + 200 s + 300 s (75 frames/s)
my $toc = { first => 1, last => 3, leadout => 600 * 75,
    tracks => [ { n => 1, lba => 0, data => 0 }, { n => 2, lba => 100 * 75, data => 0 }, { n => 3, lba => 300 * 75, data => 0 } ] };

sub mkdisc {
    my (%o) = @_;
    return {
        discid => $o{discid} // 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-',
        artist => $o{artist} // 'Dvořák', album => $o{album} // 'Album',
        disc_number => $o{disc_number} // 1, disc_total => $o{disc_total} // 1,
        (defined $o{year} ? (year => $o{year}) : ()),
        tracks => [ map { { n => $_, title => "Title $_" } } 1 .. 3 ],
    };
}

# ---- needed_bytes ----
is($R->can('needed_bytes')->($toc), int(600 * 176400 * 0.7) + 50 * 1024 * 1024, 'needed_bytes');

# ---- fake spawn ----
my @SPAWNS;       # { argv, on_line, on_exit, dir, killed }
my $AUTO;         # undef = manual, otherwise sub($sp) called right away
my $fake = sub {
    my (%a) = @_;
    my @argv = @{ $a{argv} };
    my ($i) = grep { $argv[$_] eq '-D' } 0 .. $#argv;
    my $sp = { %a, dir => $argv[$i + 1], killed => 0 };
    push @SPAWNS, $sp;
    $sp->{job} = bless $sp, 'FakeJob';
    $AUTO->($sp) if $AUTO;
    return $sp;
};
{
    package FakeJob;
    sub kill { my ($s) = @_; $s->{killed}++; $s->{on_exit}->(143) if $s->{kill_exits} }
}

sub write_rip {
    my ($sp, %o) = @_;
    my $d = $sp->{dir};
    for my $t (1 .. 3) {
        next if $o{skip} && $o{skip} == $t;
        open my $fh, '>', "$d/$t.flac" or die; print {$fh} "flac$t"; close $fh;
        chmod 0664, "$d/$t.flac";
    }
    open my $l, '>:utf8', "$d/Albumˑ.log" or die;
    print {$l} "Tracks to rip:  all\nDisc tracks:    3\nTrack 1 ripped and encoded successfully!\nTrack 2 ripped and encoded successfully!\nTrack 3 ripped and encoded successfully!\nTracks ripped accurately: 2/3\n";
    close $l;
    open my $c, '>:utf8', "$d/Albumˑ.cue" or die;
    print {$c} qq{TITLE "Album"\nFILE "1.flac" WAVE\n  TRACK 01 AUDIO\nFILE "var/lib/squeezeboxserver/CD-Rips/.audiocd-tmp/rip-1/2.flac" WAVE\n  TRACK 02 AUDIO\nFILE "3.flac" WAVE\n  TRACK 03 AUDIO\n};
    close $c;
    chmod 0700, $d;
}

my $big_df = sub { 10 * 1024**3 };
my @CHANGES;
sub mk {
    my (%o) = @_;
    return $R->new(spawn => $fake, df => $big_df, history_file => $o{hist}, on_change => sub { push @CHANGES, 1 }, cyanrip => 'cyanrip',
        ($o{now} ? (now => $o{now}) : ()));
}

# ---- successful rip ----
{
    my $rips = fresh_rips();
    my $cover = "$root/cov.jpg";
    open my $cf, '>', $cover; print {$cf} 'jpg'; close $cf;
    @SPAWNS = ();
    $AUTO = sub {
        my ($sp) = @_;
        write_rip($sp);
        $sp->{on_line}->("Ripping and encoding track 1, progress - 50.00%, ETA - 12s");
        $sp->{on_line}->("Track 1 ripped and encoded successfully!");
        $sp->{on_line}->("Accurip v1:  AAAA (not found, x)");
        $sp->{on_line}->("Accurip v2:  AAAA (accurately ripped, confidence 5)");
        $sp->{on_line}->("Track 2 ripped and encoded successfully!");
        $sp->{on_line}->("Accurip v2:  BBBB (accurately ripped, confidence 5)");
        $sp->{on_line}->("Track 3 ripped and encoded successfully!");
        $sp->{on_exit}->(0);
    };
    my $r = mk();
    my ($id, $err) = $r->enqueue(disc => mkdisc(), toc => $toc, device => '/dev/cdrom', profile => 'secure', flac_level => 5,
        rips_dir => $rips, quiet_speed => 4, offset => 6, eject_after => 1, cover_src => $cover);
    ok($id && !$err, 'enqueue returns an id') or diag explain $err;
    is(scalar @SPAWNS, 1, 'one spawn');
    my $argv = join ' ', @{ $SPAWNS[0]{argv} };
    like($argv, qr{-D \Q$rips\E/\.audiocd-tmp/\Q$id\E }, 'cyanrip u tmp folder');
    like($argv, qr/-S 4/, 'quiet_speed');
    like($argv, qr/-s 6/, 'offset');
    like($argv, qr/-C Front=\S+cover\.jpg/, 'cover passed');
    like($argv, qr/ -Q\z/, 'eject_after adds -Q');
    is($SPAWNS[0]{umask}, 022, 'umask 022');

    my $dir = "$rips/Dvořák/Album";
    ok(-d $dir, 'album folder') or diag join ',', ls($rips);
    is_deeply([ ls($dir) ], [ '01 - Title 1.flac', '02 - Title 2.flac', '03 - Title 3.flac', 'Album.cue', 'Album.log', 'cover.jpg' ], 'files in the album');
    is(mode_of("$dir/01 - Title 1.flac"), '0644', 'file 0644');
    is(mode_of("$dir/Album.log"), '0644', 'log 0644');
    is(mode_of($dir), '0755', 'album folder 0755');
    is(mode_of("$rips/Dvořák"), '0755', 'artist folder 0755');
    my $cue = slurp("$dir/Album.cue");
    like($cue, qr/FILE "01 - Title 1\.flac" WAVE/, 'cue FILE 1 rewritten');
    like($cue, qr/FILE "03 - Title 3\.flac" WAVE/, 'cue FILE 3 rewritten');
    unlike($cue, qr/FILE "\d\.flac"/, 'no old names in the cue');
    unlike($cue, qr/audiocd-tmp/, "cue has no temp folder path (cyanrip 0.9 writes the full path)");
    like($cue, qr/FILE "02 - Title 2.flac" WAVE/, "cue FILE 2 rewritten even with a path in front");
    is_deeply([ ls("$rips/.audiocd-tmp") ], [], 'tmp folder deleted');

    my $h = $r->history;
    is(scalar @$h, 1, 'one history entry');
    is($h->[0]{result}, 'ok', 'result ok');
    is($h->[0]{path}, $dir, 'path');
    is($h->[0]{discid}, 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-', 'discid');
    is($h->[0]{album}, 'Album', 'album');
    ok(!exists $h->[0]{year}, 'no year on the disc: no year in the history');
    is($h->[0]{profile}, 'secure', 'profile');
    is($h->[0]{accurip}{state}, 'match', 'accurip state');
    is_deeply($h->[0]{accurip}{tracks}, { 1 => 'match', 2 => 'match' }, 'accurip per track');
    is($h->[0]{accurip}{ok}, 2, 'accurip ok from the log');
    is($h->[0]{accurip}{total}, 3, 'accurip total from the log');
    ok(!$r->busy, 'not busy');
    is($r->status->{current}, undef, 'no current one');
}

# ---- disc with 10+ tracks: cyanrip pads {track} with zeros (01.flac .. 12.flac) ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = sub {
        my ($sp) = @_;
        my $d = $sp->{dir};
        for my $t (1 .. 12) {
            open my $fh, '>', sprintf('%s/%02d.flac', $d, $t) or die; print {$fh} "flac$t"; close $fh;
        }
        open my $c, '>:utf8', "$d/Albumˑ.cue" or die;
        print {$c} join '', map { sprintf qq{FILE "%02d.flac" WAVE\n  TRACK %02d AUDIO\n}, $_, $_ } 1 .. 12;
        close $c;
        $sp->{on_exit}->(0);
    };
    my $disc = mkdisc(album => 'Twelve');
    $disc->{tracks} = [ map { { n => $_, title => "Title $_" } } 1 .. 12 ];
    my $r = mk();
    $r->enqueue(disc => $disc, toc => $toc, rips_dir => $rips);
    my $h = $r->history->[0];
    is($h->{result}, 'ok', '12 tracks (01.flac): rip succeeded') or diag $h->{message};
    my $dir = "$rips/Dvořák/Twelve";
    ok(-f "$dir/01 - Title 1.flac" && -f "$dir/12 - Title 12.flac", '12 tracks: files renamed');
    is(slurp("$dir/09 - Title 9.flac"), 'flac9', '12 tracks: 09.flac is track 9');
    my $cue = slurp("$dir/Twelve.cue");
    like($cue, qr/FILE "01 - Title 1\.flac" WAVE/, '12 tracks: cue FILE 01 rewritten');
    unlike($cue, qr/FILE "\d+\.flac"/, '12 tracks: no old names in the cue');
}

# ---- album folder name: the rip folder follows the setting, the history remembers it ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = sub { write_rip($_[0]); $_[0]{on_exit}->(0) };
    my $r = mk();
    $r->enqueue(disc => mkdisc(year => '2007'), toc => $toc, rips_dir => $rips, folder_name => 'artist_year_album');
    my $h = $r->history->[0];
    is($h->{result}, 'ok', 'folder_name: rip succeeded') or diag $h->{message};
    is($h->{path}, "$rips/Dvořák - (2007) Album", 'folder_name artist_year_album: one level, named');
    ok(-d "$rips/Dvořák - (2007) Album", 'folder_name: folder exists');
    is($h->{folder_name}, 'artist_year_album', 'folder_name kept in the history');

    my $r2 = mk(); my $rips2 = fresh_rips();
    $r2->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips2, folder_name => 'album');
    is($r2->history->[0]{path}, "$rips2/Dvořák/Album", 'folder_name album: artist/album');
    ok(!exists $r2->history->[0]{folder_name}, 'folder_name album: not in the history');
}

# ---- clearing the history: entries and the history file, albums stay; keep keeps the chosen ones ----
{
    my $rips = fresh_rips();
    my $hist = "$rips/history.json";
    @SPAWNS = ();
    $AUTO = sub { write_rip($_[0]); $_[0]{on_exit}->(0) };
    my $r = mk(hist => $hist);
    $r->enqueue(disc => mkdisc(album => 'First'), toc => $toc, rips_dir => $rips);
    $r->enqueue(disc => mkdisc(album => 'Second', discid => 'y' x 28), toc => $toc, rips_dir => $rips);
    is(scalar @{ $r->history }, 2, 'history: two entries');
    my $keep_id = $r->history->[0]{id};
    @CHANGES = ();
    is($r->clear_history(keep => sub { $_[0]{id} eq $keep_id }), 1, 'clear_history(keep): one deleted');
    is_deeply([ map { $_->{id} } @{ $r->history } ], [$keep_id], 'clear_history(keep): the chosen one stays');
    ok(scalar @CHANGES, 'clear_history reports a change');
    is($r->clear_history, 1, 'clear_history: the last one deleted too');
    is_deeply($r->history, [], 'history empty');
    is($r->clear_history, 0, 'empty history: nothing to delete');
    ok(-f "$rips/Dvořák/First/01 - Title 1.flac" && -f "$rips/Dvořák/Second/01 - Title 1.flac", 'albums stay on disk');
    is_deeply(mk(hist => $hist)->history, [], 'empty history saved to the file');
}

# ---- existing Album -> Album (2); multiple discs ----
{
    my $rips = fresh_rips();
    File::Path::make_path("$rips/Dvořák/Album");
    @SPAWNS = ();
    $AUTO = sub { write_rip($_[0]); $_[0]{on_exit}->(0) };
    my $r = mk();
    $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
    ok(-f "$rips/Dvořák/Album (2)/01 - Title 1.flac", 'existing folder -> Album (2)');
    is_deeply([ ls("$rips/Dvořák/Album") ], [], 'old folder untouched');
    is($r->history->[0]{path}, "$rips/Dvořák/Album (2)", 'path with (2)');

    my $r2 = mk();
    $r2->enqueue(disc => mkdisc(album => 'Double', disc_number => 2, disc_total => 2, discid => 'x' x 28), toc => $toc, rips_dir => $rips);
    ok(-f "$rips/Dvořák/Double/Disc 2/01 - Title 1.flac", 'multiple discs: Disc 2 subfolder');
    is(mode_of("$rips/Dvořák/Double/Disc 2"), '0755', 'subfolder 0755');
}

# ---- accurip mismatch / notfound ----
{
    my $rips = fresh_rips();
    $AUTO = sub {
        my ($sp) = @_;
        write_rip($sp);
        $sp->{on_line}->("Track 1 ripped and encoded successfully!");
        $sp->{on_line}->("Accurip v2:  AAAA (not found, x)");
        $sp->{on_exit}->(0);
    };
    my $r = mk();
    $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
    is($r->history->[0]{result}, 'accurip_mismatch', 'mismatch -> accurip_mismatch');
    is($r->history->[0]{accurip}{tracks}{1}, 'mismatch', 'mismatch track 1');

    my $rips2 = fresh_rips();
    $AUTO = sub {
        my ($sp) = @_;
        write_rip($sp);
        $sp->{on_line}->("Track 3 ripped and encoded successfully!");
        $sp->{on_line}->("Accurip:  disc not found in database");
        $sp->{on_exit}->(0);
    };
    my $r2 = mk();
    $r2->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips2);
    is($r2->history->[0]{result}, 'ok', 'notfound -> ok');
    is($r2->history->[0]{accurip}{state}, 'notfound', 'notfound recorded');
}

# ---- no space ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = undef;
    my $r = $R->new(spawn => $fake, df => sub { 1000 });
    my ($id, $err) = $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
    is($id, undef, 'no_space: no id');
    is($err->{error}, 'no_space', 'no_space error');
    is($err->{free}, 1000, 'no_space free');
    is($err->{needed}, $R->can('needed_bytes')->($toc), 'no_space needed');
    is(scalar @SPAWNS, 0, 'nothing starts');
    ok(!$r->busy, 'not busy');
    is_deeply([ ls($rips) ], [], 'nothing created in rips');
}

# ---- queue: the second one waits ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = undef;
    my $r = mk();
    my ($a) = $r->enqueue(disc => mkdisc(discid => 'a' x 28, album => 'A1'), toc => $toc, rips_dir => $rips);
    my ($b, $e) = $r->enqueue(disc => mkdisc(discid => 'b' x 28, album => 'A2'), toc => $toc, rips_dir => $rips, eject_after => 1);
    ok($b && !$e, 'second enqueue accepted');
    is(scalar @SPAWNS, 1, 'only the first one runs');
    ok($r->busy, 'busy');
    my $st = $r->status;
    is($st->{current}{id}, $a, 'status current');
    is($st->{current}{state}, 'ripping', 'state ripping');
    is($st->{current}{eject_after}, 0, 'status: eject_after 0');
    is(scalar @{ $st->{queue} }, 1, 'one in the queue');
    is($st->{queue}[0]{id}, $b, 'the second one is in the queue');

    my (undef, $dup) = $r->enqueue(disc => mkdisc(discid => 'b' x 28), toc => $toc, rips_dir => $rips);
    is($dup->{error}, 'busy_disc', 'the same disc twice is refused');

    # progress
    $SPAWNS[0]{on_line}->("Ripping and encoding track 1, progress - 50.00%, ETA - 12s");
    $st = $r->status;
    is($st->{current}{track}, 1, 'track');
    is($st->{current}{track_percent}, 50, 'track_percent');
    is($st->{current}{percent}, 16, 'percent (1/3 * 50%)');
    $SPAWNS[0]{on_line}->("Track 1 ripped and encoded successfully!");
    is($r->status->{current}{percent}, 33, 'percent after the first track');

    write_rip($SPAWNS[0]);
    $SPAWNS[0]{on_exit}->(0);
    is(scalar @SPAWNS, 2, 'the second starts after the first');
    is($r->status->{current}{id}, $b, 'now the second runs');
    is($r->status->{current}{eject_after}, 1, 'status: eject_after 1 (cyanrip -Q)');
    is(scalar @{ $r->status->{queue} }, 0, 'queue empty');
    $AUTO = sub { write_rip($_[0]); $_[0]{on_exit}->(0) };
    write_rip($SPAWNS[1]);
    $SPAWNS[1]{on_exit}->(0);
    ok(!$r->busy, 'all done');
    is_deeply([ map { $_->{result} } @{ $r->history } ], [ 'ok', 'ok' ], 'both in the history');
    is($r->history->[0]{album}, 'A2', 'newest first');
}

# ---- cancel of the current one / of the queue ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = sub { $_[0]{kill_exits} = 1; mkdir "$_[0]{dir}/x" ; write_rip($_[0]) };
    my $r = mk();
    my ($a) = $r->enqueue(disc => mkdisc(discid => 'a' x 28), toc => $toc, rips_dir => $rips);
    my ($b) = $r->enqueue(disc => mkdisc(discid => 'b' x 28, album => 'B'), toc => $toc, rips_dir => $rips);
    ok(-d "$rips/.audiocd-tmp/$a", 'tmp exists during the rip');
    ok($r->cancel($b), 'cancel from the queue');
    is($r->history->[0]{result}, 'cancelled', 'cancelled from the queue in the history');
    is(scalar @{ $r->status->{queue} }, 0, 'queue empty');
    ok($r->cancel($a), 'cancel of the current one');
    is($SPAWNS[0]{killed}, 1, 'job killed');
    ok(!-e "$rips/.audiocd-tmp/$a", 'tmp deleted');
    is($r->history->[0]{result}, 'cancelled', 'history cancelled');
    ok(!-e "$rips/Dvořák/Album", 'no album');
    ok(!$r->busy, 'free');
    ok(!$r->cancel('missing'), 'unknown id');
}

# ---- cancel with an asynchronous exit ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = undef;
    my $r = mk();
    my ($a) = $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
    write_rip($SPAWNS[0]);
    $r->cancel($a);
    is($r->status->{current}{state}, 'cancelling', 'state cancelling');
    ok($r->busy, 'busy until the process exits');
    $SPAWNS[0]{on_exit}->(0);    # race: it finished successfully after the cancel
    is($r->history->[0]{result}, 'cancelled', 'cancel wins even when the exit is 0');
    ok(!-e "$rips/Dvořák", 'nothing was moved');
    ok(!-e "$rips/.audiocd-tmp/$a", 'tmp deleted');
}

# ---- non-ASCII rips_dir: tmp, stage and destination ----
{
    my $rips = "$root/Rips ćšž";
    File::Path::make_path($rips);
    @SPAWNS = ();
    $AUTO = sub { write_rip($_[0]); $_[0]{on_exit}->(0) };
    my $r = mk();
    my ($id, $err) = $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
    ok($id && !$err, 'neASCII rips_dir: enqueue') or diag explain $err;
    ok(!utf8::is_utf8($SPAWNS[0]{cwd}), 'cwd is bytes (not a character string)');
    like($SPAWNS[0]{cwd}, qr/\.audiocd-tmp\//, 'cwd in the tmp folder');
    is($r->history->[0]{result}, 'ok', 'neASCII: result ok') or diag explain $r->history->[0];
    ok(-f "$rips/Dvořák/Album/01 - Title 1.flac", 'non-ASCII: file at the destination');
    ok(-f "$rips/Dvořák/Album/Album.cue", 'non-ASCII: cue at the destination');
    is_deeply([ ls("$rips/.audiocd-tmp") ], [], 'non-ASCII: tmp deleted');
}

# ---- failure in the middle of the move: nothing stays ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = sub { write_rip($_[0]); $_[0]{on_exit}->(0) };
    my $cnt = 0;
    my $r = $R->new(spawn => $fake, df => $big_df, cyanrip => 'cyanrip',
        rename => sub { if (++$cnt == 2) { $! = 13; return 0 } CORE::rename($_[0], $_[1]) });
    $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
    is($r->history->[0]{result}, 'error', 'move failure -> error');
    like($r->history->[0]{message}, qr/moving/, 'the message mentions moving');
    ok(!-e "$rips/Dvořák", 'no album and no new empty artist folder');
    is_deeply([ ls($rips) ], ['.audiocd-tmp'], 'only .audiocd-tmp stays in rips');
    is_deeply([ ls("$rips/.audiocd-tmp") ], [], 'tmp (and stage) deleted');
    ok(!$r->busy, 'free after the failure');

    # an existing artist folder stays untouched
    my $rips2 = fresh_rips();
    File::Path::make_path("$rips2/Dvořák");
    $cnt = 0;
    my $r2 = $R->new(spawn => $fake, df => $big_df, cyanrip => 'cyanrip',
        rename => sub { if (++$cnt == 3) { $! = 13; return 0 } CORE::rename($_[0], $_[1]) });
    $r2->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips2);
    is($r2->history->[0]{result}, 'error', 'second failure -> error');
    is_deeply([ ls("$rips2/Dvořák") ], [], 'existing artist folder empty and in place');

    # the destination is not touched during the build: only a complete album appears, all at once
    my $rips3 = fresh_rips();
    my @seen;
    my $r3 = $R->new(spawn => $fake, df => $big_df, cyanrip => 'cyanrip',
        rename => sub { push @seen, (-e "$rips3/Dvořák" ? 1 : 0); CORE::rename($_[0], $_[1]) });
    $r3->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips3);
    is_deeply([ grep { $_ } @seen ], [], 'the destination does not appear while the album is built');
    ok(-f "$rips3/Dvořák/Album/02 - Title 2.flac", 'and afterwards it is complete');
}

# ---- a drive without speed control: secure retries without -S ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = sub {
        my ($sp) = @_;
        if (grep { $_ eq '-S' } @{ $sp->{argv} }) { $sp->{on_line}->('Device does not support changing speeds!'); $sp->{on_exit}->(1) }
        else { write_rip($sp); $sp->{on_exit}->(0) }
    };
    my $r = mk();
    $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips, profile => 'secure');
    is(scalar @SPAWNS, 2, 'secure: second attempt after the speed is refused');
    ok((grep { $_ eq '-S' } @{ $SPAWNS[0]{argv} }) && !(grep { $_ eq '-S' } @{ $SPAWNS[1]{argv} }), 'secure: first with -S, second without');
    is($r->history->[0]{result}, 'ok', 'secure: rip succeeded');
    is(scalar @{ $r->history }, 1, 'secure: one record in the history');
    ok(-f "$rips/Dvořák/Album/01 - Title 1.flac", 'secure: album exists');
}

# ---- error ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = sub { write_rip($_[0]); $_[0]{on_line}->("read error"); $_[0]{on_exit}->(1) };
    my $r = mk();
    my ($a) = $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
    is($r->history->[0]{result}, 'error', 'exit 1 -> error');
    is($r->history->[0]{status}, 1, 'status saved');
    like($r->history->[0]{message}, qr/read error/, 'message from the output');
    ok(!-e "$rips/.audiocd-tmp/$a", 'tmp deleted');
    ok(!-e "$rips/Dvořák", 'no album');

    # exit 0 but a file is missing
    my $rips2 = fresh_rips();
    $AUTO = sub { write_rip($_[0], skip => 2); $_[0]{on_exit}->(0) };
    my $r2 = mk();
    $r2->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips2);
    is($r2->history->[0]{result}, 'error', 'a missing track -> error');
    like($r2->history->[0]{message}, qr/2\.flac/, 'the message says which');
    ok(!-e "$rips2/Dvořák", 'no partial album');
    is_deeply([ ls("$rips2/.audiocd-tmp") ], [], 'tmp deleted here too');

    # spawn throws an exception
    my $rips3 = fresh_rips();
    my $r3 = $R->new(spawn => sub { die "no cyanrip\n" }, df => $big_df);
    $r3->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips3);
    is($r3->history->[0]{result}, 'error', 'spawn exception -> error');
    ok(!$r3->busy, 'not busy after a spawn error');
    is_deeply([ ls("$rips3/.audiocd-tmp") ], [], 'tmp deleted after a spawn error');
}

# ---- abort_all ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = sub { $_[0]{kill_exits} = 1 };
    my $r = mk();
    my ($a) = $r->enqueue(disc => mkdisc(discid => 'a' x 28), toc => $toc, rips_dir => $rips);
    $r->enqueue(disc => mkdisc(discid => 'b' x 28, album => 'B'), toc => $toc, rips_dir => $rips);
    $r->enqueue(disc => mkdisc(discid => 'c' x 28, album => 'C'), toc => $toc, rips_dir => $rips);
    is($r->abort_all('ejected'), 3, 'abort_all returns a count');
    ok(!$r->busy, 'everything cancelled');
    is(scalar @SPAWNS, 1, 'nothing new started');
    is($SPAWNS[0]{killed}, 1, 'current one killed');
    my $h = $r->history;
    is(scalar @$h, 3, 'three entries');
    is_deeply([ map { $_->{result} } @$h ], [ ('cancelled') x 3 ], 'all cancelled');
    is_deeply([ map { $_->{reason} } @$h ], [ ('ejected') x 3 ], 'reason ejected');
    ok(!-e "$rips/.audiocd-tmp/$a", 'tmp deleted');
    is($r->abort_all('x'), 0, 'empty abort_all');
}

# ---- history: persistence and limit ----
{
    my $hist = "$root/hist/history.json";
    my $rips = fresh_rips();
    $AUTO = sub { write_rip($_[0]); $_[0]{on_exit}->(0) };
    my $r = mk(hist => $hist);
    $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
    ok(-f $hist, 'history written');
    is(mode_of($hist), '0644', 'history 0644');
    my $r2 = mk(hist => $hist);
    is(scalar @{ $r2->history }, 1, 'history loaded from the file');
    is($r2->history->[0]{album}, 'Album', 'history content');

    my @big = map { { id => "h$_", result => 'ok' } } 1 .. 250;
    open my $fh, '>:raw', $hist; print {$fh} JSON::PP->new->utf8->encode(\@big); close $fh;
    my $r3 = mk(hist => $hist);
    is(scalar @{ $r3->history }, 200, 'at most 200 loaded');
    my $rips2 = fresh_rips();
    $r3->enqueue(disc => mkdisc(discid => 'q' x 28), toc => $toc, rips_dir => $rips2);
    is(scalar @{ $r3->history }, 200, '200 stay');
    is($r3->history->[0]{album}, 'Album', 'newest on top');

    open $fh, '>:raw', $hist; print {$fh} '{broken'; close $fh;
    is(scalar @{ mk(hist => $hist)->history }, 0, 'a broken history is tolerated');
}

# ---- cleanup_stale ----
{
    my $rips = fresh_rips();
    File::Path::make_path("$rips/.audiocd-tmp/rip-1/sub", "$rips/.audiocd-tmp/rip-2", "$rips/Artist/Album");
    open my $fh, '>', "$rips/.audiocd-tmp/rip-1/sub/1.flac"; close $fh;
    open $fh, '>', "$rips/Artist/Album/keep.flac"; close $fh;
    is($R->can('cleanup_stale')->($rips), 2, 'cleanup_stale counts');
    is_deeply([ ls("$rips/.audiocd-tmp") ], [], 'leftovers deleted');
    ok(-f "$rips/Artist/Album/keep.flac", 'albums untouched');
    is($R->can('cleanup_stale')->("$rips/missing"), 0, 'a missing folder is ok');
}

# ---- the year in the history (album folder name in Move to library) ----
{
    my $r = mk(hist => "$root/year-hist.json");
    $r->_add_history({ id => 'y-1', disc => mkdisc(year => '1993'), profile => 'secure' }, 'ok');
    $r->_add_history({ id => 'y-2', disc => mkdisc(year => ''), profile => 'secure' }, 'ok');
    is($r->history->[1]{year}, '1993', 'history: year of the disc');
    ok(!exists $r->history->[0]{year}, 'history: an empty year is left out');
}

# ---- shutdown and an interrupted rip (Review Focus 4) ----
{
    my $rips = fresh_rips();
    my $hist = "$root/shut-hist.json";
    @SPAWNS = ();
    $AUTO = undef;
    my $r = mk(hist => $hist);
    my ($id1) = $r->enqueue(disc => mkdisc(year => '1984'), toc => $toc, device => '/dev/cdrom', rips_dir => $rips);
    my ($id2) = $r->enqueue(disc => mkdisc(discid => 'second-disc-id'), toc => $toc, device => '/dev/cdrom', rips_dir => $rips);
    ok(-f "$rips/.audiocd-tmp/$id1/job.json", 'job.json marker at rip start');
    my $m = JSON::PP->new->utf8->decode(slurp("$rips/.audiocd-tmp/$id1/job.json"));
    is($m->{id}, $id1, 'marker: id');
    is($m->{artist}, 'Dvořák', 'marker: artist');
    is($m->{year}, '1984', 'marker: year');
    is($m->{profile}, 'balanced', 'marker: profile');
    ok($m->{started}, 'marker: started');
    $r->shutdown('shutdown');
    my $disk = JSON::PP->new->utf8->decode(slurp($hist));
    is(scalar @$disk, 2, 'shutdown: both entries saved synchronously');
    is_deeply([ sort map { "$_->{id}:$_->{result}:$_->{reason}" } @$disk ],
        [ sort "$id1:cancelled:shutdown", "$id2:cancelled:shutdown" ], 'shutdown: cancelled + reason');
    ok(!$r->busy, 'shutdown: nothing runs anymore');
    $SPAWNS[0]{on_exit}->(143);
    is(scalar @{ $r->history }, 2, 'a late on_exit does not duplicate the history');
}
{
    my $rips = fresh_rips();
    my $hist = "$root/crash-hist.json";
    my $t = "$rips/.audiocd-tmp";
    File::Path::make_path("$t/rip-1-1", "$t/rip-2-2", "$t/rip-3-3");
    for my $e ([ 'rip-1-1', 'Dvořák' ], [ 'rip-2-2', 'Second' ]) {
        open my $fh, '>:raw', "$t/$e->[0]/job.json" or die;
        print {$fh} JSON::PP->new->utf8->encode({ id => $e->[0], discid => "d-$e->[0]", artist => $e->[1], album => 'Alb', year => '1977', profile => 'secure', started => 1000 });
        close $fh;
    }
    my $pre = mk(hist => $hist);
    $pre->_add_history({ id => 'rip-2-2', disc => { discid => 'd-rip-2-2' }, profile => 'secure' }, 'ok');
    my $r = mk(hist => $hist);
    is($r->recover_interrupted($rips), 3, 'recover deletes all leftovers');
    is_deeply([ ls($t) ], [], 'tmp empty');
    my $h = $r->history;
    is(scalar @$h, 2, 'one new entry (rip-2-2 already exists, rip-3-3 has no marker)');
    my ($e) = grep { $_->{id} eq 'rip-1-1' } @$h;
    is($e->{result}, 'error', 'interrupted: result error');
    is($e->{message}, 'interrupted', 'interrupted: message');
    is($e->{artist}, 'Dvořák', 'interrupted: artist from the marker');
    is($e->{discid}, 'd-rip-1-1', 'interrupted: discid');
    is($e->{profile}, 'secure', 'interrupted: profile');
    is($e->{started}, 1000, 'interrupted: started from the marker');
    is($e->{year}, '1977', 'interrupted: year from the marker');
    my $disk = JSON::PP->new->utf8->decode(slurp($hist));
    is(scalar @$disk, 2, 'interrupted: saved on disk');
    is($r->recover_interrupted("$rips/missing"), 0, 'recover: missing folder');
}
{
    # retry without -S: the history records a note; the rip succeeds
    my $rips = fresh_rips();
    @SPAWNS = ();
    my $n = 0;
    $AUTO = sub {
        my ($sp) = @_;
        if (++$n == 1) { $sp->{on_line}->('drive does not support changing speeds'); $sp->{on_exit}->(1) }
        else { write_rip($sp); $sp->{on_exit}->(0) }
    };
    my $r = mk();
    $r->enqueue(disc => mkdisc(), toc => $toc, device => '/dev/cdrom', rips_dir => $rips);
    is(scalar @SPAWNS, 2, 'retry without -S: second spawn');
    is($r->history->[0]{note}, 'no_speed', 'history: note no_speed');
    is($r->history->[0]{result}, 'ok', 'retry without -S succeeds');
}
{
    # cyanrip refuses -S but eject is there: the retry sets the speed with eject -x
    my $rips = fresh_rips();
    @SPAWNS = ();
    my $n = 0;
    my $speed_line = 'DriveSpeed: set';
    $AUTO = sub {
        my ($sp) = @_;
        if (++$n == 1) { $sp->{on_line}->('Device does not support changing speeds!'); $sp->{on_exit}->(1) }
        else { $sp->{on_line}->($speed_line); write_rip($sp); $sp->{on_exit}->(0) }
    };
    my $r = $R->new(spawn => $fake, df => $big_df, cyanrip => 'cyanrip', eject => '/usr/bin/eject');
    $r->enqueue(disc => mkdisc(), toc => $toc, device => '/dev/cdrom', profile => 'balanced', quiet_speed => 12, rips_dir => $rips);
    is(scalar @SPAWNS, 2, 'eject fallback: second spawn');
    ok((grep { $_ eq '-S' } @{ $SPAWNS[0]{argv} }), 'eject fallback: the first try passes -S to cyanrip');
    my @a = @{ $SPAWNS[1]{argv} };
    is_deeply([ @a[0, 1, 3 .. 6] ], [ $^X, '-e', '/usr/bin/eject', '/dev/cdrom', 12, 1 ], 'eject fallback: speed wrapper with eject, device, speed, reset');
    is($a[7], scalar(@a) - 8, 'eject fallback: count of the rip argv');
    ok(!(grep { $_ eq '-S' } @a), 'eject fallback: no -S for cyanrip');
    is($r->history->[0]{result}, 'ok', 'eject fallback: rip ok');
    ok(!defined $r->history->[0]{note}, 'eject fallback: speed set, so no no_speed note');

    # eject -x failed: the note stays
    @SPAWNS = ();
    ($n, $speed_line) = (0, 'DriveSpeed: failed (eject: Input/output error)');
    {
        my @w;
        local $SIG{__WARN__} = sub { push @w, $_[0] };
        $r->enqueue(disc => mkdisc(album => 'S2'), toc => $toc, device => '/dev/cdrom', profile => 'balanced', quiet_speed => 12, rips_dir => fresh_rips());
        ok((grep { /could not set the drive speed.*Input\/output error/ } @w), 'eject -x failed: logged with the error');
    }
    is($r->history->[0]{note}, 'no_speed', 'eject -x failed: note no_speed');

    # set after a few tries: no note
    ($n, $speed_line) = (0, 'DriveSpeed: set (after 3 tries)');
    $r->enqueue(disc => mkdisc(album => 'S2b'), toc => $toc, device => '/dev/cdrom', profile => 'balanced', quiet_speed => 12, rips_dir => fresh_rips());
    ok(!defined $r->history->[0]{note}, 'eject -x set after 3 tries: no no_speed note');

    # eject after the rip (cyanrip -Q): no speed reset on the open tray
    @SPAWNS = ();
    ($n, $speed_line) = (0, 'DriveSpeed: set');
    $r->enqueue(disc => mkdisc(album => 'S3'), toc => $toc, device => '/dev/cdrom', profile => 'balanced', quiet_speed => 12, eject_after => 1, rips_dir => fresh_rips());
    is($SPAWNS[1]{argv}[6], 0, 'eject after the rip: no speed reset');

    # no speed wanted (balanced, quiet off): plain retry, no wrapper
    @SPAWNS = ();
    $n = 0;
    $r->enqueue(disc => mkdisc(album => 'S4'), toc => $toc, device => '/dev/cdrom', profile => 'balanced', rips_dir => fresh_rips());
    is($SPAWNS[1]{argv}[0], 'nice', 'no speed wanted: the retry is not wrapped');
    $AUTO = undef;
}
{
    # the speed wrapper itself, with a fake eject that records its arguments
    my $d = "$root/sp" . ++$n;
    File::Path::make_path($d);
    $d = File::Spec->rel2abs($d);
    my $log = "$d/ej.log";
    my $ej  = "$d/eject";
    open my $fh, '>', $ej or die;
    # EJ_FAIL: always fails; EJ_FAIL_N: fails that many times (counted in ej.n), then works
    print {$fh} "#!$^X\nopen my \$l, '>>', '$log' or die; print {\$l} join(' ', \@ARGV), \"\\n\";\n"
        . "my \$k = 0; if (open my \$c, '<', '$d/ej.n') { \$k = <\$c> }\n"
        . "if (\$ENV{EJ_FAIL} || \$k < (\$ENV{EJ_FAIL_N} // 0)) { open my \$c, '>', '$d/ej.n'; print {\$c} \$k + 1; print STDERR \"eject: CD-ROM select speed command failed: Input/output error\\n\"; exit 1 }\n"
        . "exit 0;\n";
    close $fh;
    chmod 0755, $ej;
    my $run = sub {
        my ($reset, @rip) = @_;
        my @argv = $R->can('speed_argv')->($ej, '/dev/cdrom', 12, $reset, @rip);
        my $pid = open(my $out, '-|') // die "fork: $!";
        if (!$pid) { exec { $argv[0] } @argv; die "exec: $!" }
        local $/;
        my $text = <$out>;
        close $out;
        return ($? >> 8, $text);
    };
    my ($rc, $text) = $run->(1, $^X, '-e', 'print "ripping\n"; exit 0');
    is($rc, 0, 'speed wrapper: exit 0 after a good rip');
    is($text, "DriveSpeed: set\nripping\n", 'speed wrapper: speed line, then the rip output');
    is(slurp($log), "-x 12 /dev/cdrom\n-x 0 /dev/cdrom\n", 'speed wrapper: sets the speed, then back to full speed');
    unlink $log;
    ($rc, $text) = $run->(0, $^X, '-e', 'exit 4');
    is($rc, 4, 'speed wrapper: exit status of the rip');
    is(slurp($log), "-x 12 /dev/cdrom\n", 'speed wrapper: no reset when asked not to');
    unlink $log;
    local $ENV{AUDIOCD_SPEED_PAUSE} = 0;
    {
        # the drive is not ready right after the first cyanrip: eject -x is tried again
        local $ENV{EJ_FAIL_N} = 2;
        ($rc, $text) = $run->(1, $^X, '-e', 'exit 0');
        is($text, "DriveSpeed: set (after 3 tries)\n", 'speed wrapper: set on the third try');
        is(slurp($log), "-x 12 /dev/cdrom\n" x 3 . "-x 0 /dev/cdrom\n", 'speed wrapper: three tries, then the reset after the rip');
        unlink $log, "$d/ej.n";
    }
    local $ENV{EJ_FAIL} = 1;
    ($rc, $text) = $run->(1, $^X, '-e', 'print "ripping\n"; exit 0');
    is($text, "DriveSpeed: failed (eject: CD-ROM select speed command failed: Input/output error)\nripping\n",
        'speed wrapper: eject failure reported with its error, then the rip runs');
    is(slurp($log), "-x 12 /dev/cdrom\n" x 10, 'speed wrapper: 10 tries, no reset after a failed set');
    unlink $log, "$d/ej.n";
    is(Plugins::AudioCD::Profiles::rip_speed('secure', undef), 8, 'rip_speed: profile speed');
    is(Plugins::AudioCD::Profiles::rip_speed('balanced', 12), 12, 'rip_speed: quiet speed wins');
    ok(!defined Plugins::AudioCD::Profiles::rip_speed('balanced', undef), 'rip_speed: no limit');
}
{
    # a drive that refused -S is remembered: the next rip on it starts with eject -x, without the cyanrip -S try
    my @learned;
    my %known;
    @SPAWNS = ();
    my $n = 0;
    $AUTO = sub {
        my ($sp) = @_;
        if (++$n == 1) { $sp->{on_line}->('Device does not support changing speeds!'); $sp->{on_exit}->(1) }
        else { $sp->{on_line}->('DriveSpeed: set'); write_rip($sp); $sp->{on_exit}->(0) }
    };
    my $r = $R->new(spawn => $fake, df => $big_df, cyanrip => 'cyanrip', eject => '/usr/bin/eject',
        no_speed_drive => sub { $known{ $_[0] } }, on_no_speed_drive => sub { push @learned, $_[0]; $known{ $_[0] } = 1 });
    $r->enqueue(disc => mkdisc(album => 'K1'), toc => $toc, device => '/dev/sr0', profile => 'balanced', quiet_speed => 4, rips_dir => fresh_rips());
    is_deeply(\@learned, ['/dev/sr0'], 'refused -S: the drive is remembered');
    is(scalar @SPAWNS, 2, 'refused -S: first rip still needs the retry');

    @SPAWNS = ();
    $n = 1;    # the next spawn succeeds
    $r->enqueue(disc => mkdisc(album => 'K2'), toc => $toc, device => '/dev/sr0', profile => 'balanced', quiet_speed => 4, rips_dir => fresh_rips());
    is(scalar @SPAWNS, 1, 'known drive: one spawn');
    my @a = @{ $SPAWNS[0]{argv} };
    is_deeply([ @a[0, 1, 3 .. 5] ], [ $^X, '-e', '/usr/bin/eject', '/dev/sr0', 4 ], 'known drive: the speed wrapper from the start');
    ok(!(grep { $_ eq '-S' } @a), 'known drive: no -S for cyanrip');
    is($r->history->[0]{result}, 'ok', 'known drive: rip ok');
    ok(!defined $r->history->[0]{note}, 'known drive: speed set, no note');
    is_deeply(\@learned, ['/dev/sr0'], 'known drive: not learned again');

    # no speed wanted (balanced, quiet off): a plain rip, the memory does not matter
    @SPAWNS = ();
    $n = 1;
    $r->enqueue(disc => mkdisc(album => 'K3'), toc => $toc, device => '/dev/sr0', profile => 'balanced', rips_dir => fresh_rips());
    is($SPAWNS[0]{argv}[0], 'nice', 'known drive, no speed wanted: plain rip');
    ok(!defined $r->history->[0]{note}, 'known drive, no speed wanted: no note');

    # another drive is not affected
    @SPAWNS = ();
    $n = 1;
    $r->enqueue(disc => mkdisc(album => 'K4'), toc => $toc, device => '/dev/sr1', profile => 'balanced', quiet_speed => 4, rips_dir => fresh_rips());
    ok((grep { $_ eq '-S' } @{ $SPAWNS[0]{argv} }), 'other drive: cyanrip -S as usual');
    $AUTO = undef;
}
{
    # the retry fails in _start (no space): the queue must not stall
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = undef;
    my $calls = 0;
    my $df = sub { ++$calls == 4 ? 1 : 10 * 1024**3 };    # 4th call = retry
    my $r = $R->new(spawn => $fake, df => $df, cyanrip => 'cyanrip');
    $r->enqueue(disc => mkdisc(), toc => $toc, device => '/dev/cdrom', rips_dir => $rips);
    $r->enqueue(disc => mkdisc(discid => 'second-disc-id'), toc => $toc, device => '/dev/cdrom', rips_dir => $rips);
    $SPAWNS[0]{on_line}->('drive does not support changing speeds');
    $SPAWNS[0]{on_exit}->(1);
    is(scalar @SPAWNS, 2, 'retry failed: the next one from the queue started');
    is($r->history->[0]{result}, 'error', 'retry failed: error in the history');
    is($r->history->[0]{note}, 'no_speed', 'retry failed: note no_speed');
    ok($r->busy, 'the queue did not stall');
}

# ---- every track an AccurateRip mismatch while the disc is in the database: probably the drive offset (note check_offset) ----
{
    my $run = sub {
        my (@states) = @_;    # per track: 'match' | 'mismatch'
        my $rips = fresh_rips();
        @SPAWNS = ();
        $AUTO = sub {
            my ($sp) = @_;
            write_rip($sp);
            for my $t (1 .. 3) {
                $sp->{on_line}->("Track $t ripped and encoded successfully!");
                $sp->{on_line}->('  Accurip:       disc found in database (max confidence: 15)');
                my $v = $states[ $t - 1 ] eq 'match' ? '(accurately ripped, confidence 197)' : '(not found, either a new pressing, or bad rip)';
                $sp->{on_line}->("    Accurip v1:  7D75D046 $v");
                $sp->{on_line}->("    Accurip v2:  02BA6BE2 $v");
                $sp->{on_line}->('    Accurip 450: 6B879E77 (not found)');
            }
            $sp->{on_exit}->(0);
        };
        my $r = mk();
        $r->enqueue(disc => mkdisc(), toc => $toc, rips_dir => $rips);
        return $r->history->[0];
    };
    my $e = $run->(qw(mismatch mismatch mismatch));
    is($e->{result}, 'accurip_mismatch', 'all mismatch: accurip_mismatch');
    is($e->{note}, 'check_offset', 'all mismatch, disc in the database: note check_offset');
    $e = $run->(qw(match mismatch mismatch));
    is($e->{result}, 'accurip_mismatch', 'partial: accurip_mismatch');
    ok(!defined $e->{note}, 'partial: no check_offset (the offset is good, a bad copy)');
    $e = $run->(qw(match match match));
    is($e->{result}, 'ok', 'all match: ok');
    ok(!defined $e->{note}, 'all match: no note');
    $AUTO = undef;
}

# ---- default df ----
{
    my $free = $R->can('default_df')->('.');
    ok(defined $free && $free > 0, 'default_df returns bytes') or diag explain $free;
    is($R->can('default_df')->("$root/no/such"), undef, 'default_df for a missing folder is undef');

    # LMS ties STDERR to its logger (tie without OPEN): the child must not crash
    {
        package TiedNoOpenDf;
        sub TIEHANDLE { bless {}, shift }
        sub PRINT { 1 }
        sub PRINTF { 1 }
    }
    my $parent = $$;
    tie *STDERR, 'TiedNoOpenDf';
    my $f2 = $R->can('default_df')->('.');
    untie *STDERR;
    exit 0 if $$ != $parent;    # guard: the child must not continue the test
    ok(defined $f2 && $f2 > 0, 'default_df with a tied STDERR returns bytes') or diag explain $f2;
}

# ---- bad arguments ----
{
    my $r = mk();
    my (undef, $e) = $r->enqueue(disc => mkdisc(), toc => $toc);
    is($e->{error}, 'bad_args', 'without rips_dir');
    (undef, $e) = $r->enqueue(toc => $toc, rips_dir => fresh_rips());
    is($e->{error}, 'bad_args', 'without a disc');
}

# ---- rip duration: started in the history, unchanged on a retry without -S ----
{
    my $rips = fresh_rips();
    @SPAWNS = ();
    my $T = 1000;
    my $n = 0;
    $AUTO = sub {
        my ($sp) = @_;
        if (++$n == 1) { $T = 1030; $sp->{on_line}->('drive does not support changing speeds'); $sp->{on_exit}->(1) }
        else { $T = 1754; write_rip($sp); $sp->{on_exit}->(0) }
    };
    my $r = mk(now => sub { $T });
    $r->enqueue(disc => mkdisc(), toc => $toc, device => '/dev/cdrom', rips_dir => $rips);
    my $e = $r->history->[0];
    is($e->{result}, 'ok', 'duration: rip succeeded');
    is($e->{started}, 1000, 'duration: started = start of the first attempt');
    is($e->{time}, 1754, 'duration: time = end');
}
{
    # a rip cancelled from the queue (never started) has no started
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = undef;
    my $r = mk();
    $r->enqueue(disc => mkdisc(), toc => $toc, device => '/dev/cdrom', rips_dir => $rips);
    my ($id2) = $r->enqueue(disc => mkdisc(discid => 'second-disc-id'), toc => $toc, device => '/dev/cdrom', rips_dir => $rips);
    $r->shutdown('shutdown');
    my ($q) = grep { $_->{id} eq $id2 } @{ $r->history };
    ok(!exists $q->{started}, 'duration: a rip from the queue has no started');
    my ($c) = grep { $_->{id} ne $id2 } @{ $r->history };
    ok(defined $c->{started}, 'duration: a cancelled current rip has started');
}

# ---- ReplayGain recompute after the rip (cyanrip writes -18 dB tags on some systems) ----
{
    # the wrapper itself, with a fake rip and a fake metaflac that records its arguments
    my $d = "$root/rg" . ++$n;
    File::Path::make_path($d);
    $d = File::Spec->rel2abs($d);    # the wrapper runs with the rip folder as cwd
    my $log = "$d/mf.log";
    my $mf  = "$d/metaflac";
    open my $fh, '>', $mf or die;
    print {$fh} "#!$^X\nopen my \$l, '>>', '$log' or die; print {\$l} join(' ', \@ARGV), \"\\n\"; exit(\$ENV{MF_FAIL} ? 1 : 0);\n";
    close $fh;
    chmod 0755, $mf;
    my $run = sub {
        my (@rip) = @_;
        my @argv = $R->can('replaygain_argv')->($mf, @rip);
        my $pid = open(my $out, '-|') // die "fork: $!";
        if (!$pid) { chdir $d or die; exec { $argv[0] } @argv; die "exec: $!" }
        local $/;
        my $text = <$out>;
        close $out;
        return ($? >> 8, $text);
    };
    for my $f ('1.flac', '02.flac', 'Album.log', 'x.flac.part') { open my $t, '>', "$d/$f" or die; close $t }

    my ($rc, $text) = $run->($^X, '-e', 'print "ripping\n"; exit 0');
    is($rc, 0, 'replaygain wrapper: exit 0 after a good rip');
    like($text, qr/ripping\nReplayGain: recomputing\nReplayGain: done\n/, 'replaygain wrapper: rip output, then progress lines');
    is(slurp($log), "--add-replay-gain 02.flac 1.flac\n",
        'replaygain wrapper: one metaflac --add-replay-gain over the track files only (cyanrip ran with -K)');

    unlink $log;
    ($rc, $text) = $run->($^X, '-e', 'exit 3');
    is($rc, 3, 'replaygain wrapper: exit status of a failed rip');
    ok(!-e $log, 'replaygain wrapper: metaflac not run after a failed rip');

    local $ENV{MF_FAIL} = 1;
    ($rc, $text) = $run->($^X, '-e', 'exit 0');
    is($rc, 0, 'replaygain wrapper: a metaflac failure does not fail the rip');
    like($text, qr/ReplayGain: metaflac failed \(exit 1\)\n/, 'replaygain wrapper: metaflac failure reported with its exit status');

    # Ripper: argv wrapped only with metaflac set, a failure lands in the history note
    my $rips = fresh_rips();
    @SPAWNS = ();
    $AUTO = sub {
        my ($sp) = @_;
        write_rip($sp);
        $sp->{on_line}->('ReplayGain: recomputing');
        $sp->{on_line}->('02.flac: ERROR: bad metadata');
        $sp->{on_line}->('ReplayGain: metaflac failed (exit 1)');
        $sp->{on_exit}->(0);
    };
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, $_[0] };
    my $r = $R->new(spawn => $fake, df => $big_df, cyanrip => 'cyanrip', metaflac => '/usr/bin/metaflac');
    $r->enqueue(disc => mkdisc(album => 'RG'), toc => $toc, device => '/dev/cdrom', profile => 'secure', flac_level => 5, rips_dir => $rips);
    my @argv = @{ $SPAWNS[0]{argv} };
    ok((grep { $_ eq '-K' } @argv), 'metaflac mode: cyanrip gets -K');
    is_deeply([ @argv[0, 1, 3] ], [ $^X, '-e', '/usr/bin/metaflac' ], 'metaflac set: rip runs through the ReplayGain wrapper');
    is($argv[5], 'nice', 'wrapped argv: the low-priority rip argv follows the count');
    is($argv[4], scalar(@argv) - 5, 'wrapped argv: count of the rip argv');
    is($r->history->[0]{result}, 'ok', 'metaflac failure: the rip is still ok');
    like($r->history->[0]{note} // '', qr/\breplaygain_failed\b/, 'metaflac failure: note in the history');
    is($r->history->[0]{replaygain_error}, '02.flac: ERROR: bad metadata | exit 1', 'metaflac failure: its output in the history');
    like(join('', @warn), qr/metaflac --add-replay-gain failed: 02\.flac: ERROR: bad metadata \| exit 1/, 'metaflac failure: its output in the log');

    @SPAWNS = ();
    $AUTO = sub { write_rip($_[0]); $_[0]{on_exit}->(0) };
    my $r2 = $R->new(spawn => $fake, df => $big_df, cyanrip => 'cyanrip');
    $r2->enqueue(disc => mkdisc(album => 'RG2'), toc => $toc, device => '/dev/cdrom', profile => 'secure', flac_level => 5, rips_dir => fresh_rips());
    is($SPAWNS[0]{argv}[0], 'nice', 'no metaflac: the rip argv is not wrapped');
    ok(!(grep { $_ eq '-K' } @{ $SPAWNS[0]{argv} }), 'no metaflac: no -K, cyanrip keeps writing its tags');
    ok(!defined $r2->history->[0]{note}, 'no metaflac: no note');

    # the replayGain setting (read for every rip)
    my $mode;
    my $r3 = $R->new(spawn => $fake, df => $big_df, cyanrip => 'cyanrip', metaflac => '/usr/bin/metaflac', replaygain => sub { $mode });
    for my $c (['cyanrip', 0, 0], ['none', 1, 0], ['metaflac', 1, 1], ['bogus', 1, 1], [undef, 1, 1]) {
        my ($m, $k, $wrap) = @$c;
        $mode = $m;
        @SPAWNS = ();
        $r3->enqueue(disc => mkdisc(album => 'RG3'), toc => $toc, device => '/dev/cdrom', profile => 'secure', flac_level => 5, rips_dir => fresh_rips());
        my @a = @{ $SPAWNS[0]{argv} };
        my $name = defined $m ? $m : 'undef';
        is((grep { $_ eq '-K' } @a) ? 1 : 0, $k, "replayGain $name: -K " . ($k ? 'passed' : 'not passed'));
        is($a[0] eq $^X ? 1 : 0, $wrap, "replayGain $name: " . ($wrap ? 'metaflac wrapper' : 'no wrapper'));
    }
    is_deeply([ $R->can('replaygain_plan')->('metaflac', undef) ], [0, 0], 'plan: metaflac mode without metaflac = cyanrip tags');
    is_deeply([ $R->can('replaygain_plan')->('none', undef) ], [1, 0], 'plan: none without metaflac = -K only');
    $AUTO = undef;
}

# ---- on_change ----
ok(scalar @CHANGES > 0, 'on_change called');

done_testing;
