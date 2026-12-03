use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp ();
use File::Path ();
use File::Spec ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Cache') }

my $C = 'Plugins::AudioCD::Cache';

binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);

my $root = File::Spec->rel2abs(File::Temp::tempdir('cache-XXXXXX', DIR => '.', CLEANUP => 1));
my $n = 0;
sub fresh_dir { my $d = "$root/c" . ++$n; File::Path::make_path($d); return $d }

# TOC with 5 audio tracks + data track 6 (enhanced CD), 60 s each
my $toc = { first => 1, last => 6, leadout => 400 * 75,
    tracks => [ (map { { n => $_, lba => ($_ - 1) * 60 * 75, data => 0 } } 1 .. 5), { n => 6, lba => 350 * 75, data => 1 } ] };
my $DISCID = 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-';

sub mkdisc {
    my (%o) = @_;
    return {
        discid => $o{discid} // $DISCID, artist => 'Dvořák', album => 'Album',
        release_id => 'rel-1', album_artist_id => 'aa-1',
        tracks => [ map { { n => $_, title => "Title $_", recording_id => "rec-$_" } } 1 .. 5 ],
    };
}

# ---- fake spawn ----
my @SPAWNS;    # { argv, cmd, out, n, on_exit, killed }
my $fake = sub {
    my (%a) = @_;
    my @argv = @{ $a{argv} };
    # pipeline() argv: ... perl -e WRAPPER <count of a> a... b...; rebuilt as "'a' ... | 'b' ..." for the checks below
    my ($e) = grep { $argv[$_] eq '-e' } 0 .. $#argv;
    my $cmd = $argv[-1];
    if (defined $e) {
        my @rest = @argv[ $e + 3 .. $#argv ];
        my @a    = splice(@rest, 0, $argv[ $e + 2 ]);
        $cmd = join(' ', map { "'$_'" } @a) . ' | ' . join(' ', map { "'$_'" } @rest);
    }
    my ($out) = $cmd =~ /'-o' '([^']*)'/;
    my ($tn)  = $cmd =~ /'-d' '[^']*' '(\d+)'/;
    my $sp = bless { %a, cmd => $cmd, out => $out, n => $tn, killed => 0 }, 'FakeJob';
    if (defined $out) { open my $fh, '>', $out or die "$out: $!"; print {$fh} 'part'; close $fh }
    push @SPAWNS, $sp;
    return $sp;
};
{
    package FakeJob;
    sub kill { $_[0]{killed}++ }
}
sub finish { my ($sp, $st) = @_; $sp->{on_exit}->($st // 0) }
sub order { map { $_->{n} } @SPAWNS }

my $changes = 0;
sub mk {
    my (%o) = @_;
    @SPAWNS = ();
    return $C->new(spawn => $fake, dir => $o{dir} // fresh_dir(), device => '/dev/sr0', secure => $o{secure} // 0, speed => $o{speed}, early => $o{early},
        on_change => sub { $changes++ }, paranoia => 'cd-paranoia', flac => 'flac');
}

# ---- cache_dir ----
{
    my $base = fresh_dir();
    my $ro = "$base/ro";
    File::Path::make_path($ro);
    chmod 0555, $ro;
    my $got = $C->can('cache_dir')->(candidates => [ "$ro", "$ro/sub", "$base/ok/audiocd" ]);
    is $got, "$base/ok/audiocd", 'cache_dir skips a candidate that is not writable and cannot be created';
    ok -d $got, 'cache_dir creates the folder';
    is $C->can('cache_dir')->(candidates => [ "$base/ok/audiocd", "$base/x" ]), "$base/ok/audiocd", 'the first writable wins';
    ok !-e "$base/x", 'later candidates are not created';
    is $C->can('cache_dir')->(candidates => [ $ro ]), undef, 'none writable: undef';
    chmod 0755, $ro;
}

# ---- length of the extracted track ----
{
    my $flac = sub {
        my ($sp, $secs) = @_;
        my $samples = 44100 * $secs;
        open my $fh, '>:raw', $sp->{out} or die $!;
        print {$fh} 'fLaC', pack('C4', 0, 0, 0, 34), pack('n2', 4096, 4096), "\0" x 6,
            pack('NN', (44100 << 12) | (1 << 9) | (15 << 4) | int($samples / 4294967296), $samples % 4294967296), "\0" x 16;
        close $fh;
    };
    my ($mm, $dir) = (0, fresh_dir());
    @SPAWNS = ();
    my $c = $C->new(spawn => $fake, dir => $dir, device => '/dev/sr0', on_mismatch => sub { $mm++ }, paranoia => 'p', flac => 'f');
    $c->start(mkdisc(), $toc, 1);
    $flac->($SPAWNS[0], 60.5); finish($SPAWNS[0]);
    ok $c->ready(1), 'length as in the TOC: the track is done';
    is $mm, 0, '...without a disc check';
    $flac->($SPAWNS[1], 140); finish($SPAWNS[1]);
    ok !$c->ready(2), 'a track of another disc is not accepted';
    ok !-e $SPAWNS[1]{out}, '...and it is deleted';
    is_deeply $c->status->{failed}, [2], '...it counts as failed';
    is $mm, 1, '...a disc check is requested';
    $flac->($SPAWNS[2], 30); finish($SPAWNS[2]);
    ok !$c->ready(3), 'a too short track is not accepted';
    finish($SPAWNS[3]);
    ok $c->ready(4), 'an unknown length is not checked';
    $flac->($SPAWNS[4], 20); finish($SPAWNS[4]);
    ok $c->ready(5), 'the last track before the data track is not checked';
}

# ---- progress during a track ----
{
    my $grow = sub { my ($sp, $bytes) = @_; truncate $sp->{out}, $bytes or die "truncate: $!" };
    my $c = mk();
    $c->start(mkdisc(), $toc, 1);
    is $c->status->{percent}, 0, 'start: 0%';
    $grow->($SPAWNS[0], 60 * 176400 * 0.65 / 2);
    my $all = 60 * 4 + (350 * 75 - 11400 - 4 * 4500) / 75;    # track 5 up to the data track
    is $c->status->{percent}, int(30 / $all * 100), 'half of the first track shows';
    $grow->($SPAWNS[0], 60 * 176400 * 2);
    my $top = $c->status->{percent};
    ok $top > 15 && $top * $all < 60 * 100, 'the current track at most 99%';
    $grow->($SPAWNS[0], 1000);
    is $c->status->{percent}, $top, 'progress does not go back';
    $grow->($SPAWNS[0], 60 * 50000);
    finish($SPAWNS[0]);
    $grow->($SPAWNS[1], 30 * 50000);
    is $c->status->{percent}, int(90 / $all * 100), 'compression estimated from a finished track';
}

# ---- jump to another track while the current one is being extracted ----
{
    my $c = mk(early => 1);
    $c->start(mkdisc(), $toc, 1);
    my $w = $c->waiter(key => 'A', discid => $DISCID, n => 3, early => $c->early_bytes);
    is(($w->poll(1))[0], 'wait', 'jump to 3: waits');
    is $SPAWNS[0]{killed}, 1, 'a track nobody listens to is stopped';
    is scalar @SPAWNS, 1, 'the new one does not start while the old process holds the drive';
    ok $c->busy, 'the cache is still busy';
    finish($SPAWNS[0], 15);
    is $SPAWNS[1]{n}, 3, 'after the old one exits, 3 starts';
    is_deeply $c->{queue}, [4, 5, 1, 2], 'the stopped track stays in the queue';
    is_deeply $c->status->{failed}, [], 'the stopped track is not failed';
    $w->poll(1);
    is $SPAWNS[1]{killed}, 0, 'the requested track is not stopped';

    # a track that another player listens to or waits for stays
    my $w2 = $c->waiter(key => 'B', discid => $DISCID, n => 5);
    $w2->poll(1);
    is $SPAWNS[1]{killed}, 0, 'another player waits for the current one: not stopped';
    is $c->{queue}[0], 5, '...and the new one is next';
    delete $c->{waiting}{A};
    open my $fh, '<', $SPAWNS[1]{out} or die;
    Plugins::AudioCD::Cache::add_reader($c->{current}, 'A', $fh);
    $w2->poll(1);
    is $SPAWNS[1]{killed}, 0, 'another player reads the current one: not stopped';
    close $fh;
    $w2->poll(1);
    is $SPAWNS[1]{killed}, 1, 'a closed reader no longer holds the track';
    $c->stop;
    finish($SPAWNS[1], 15);
    is scalar @SPAWNS, 2, 'after stop, the exit of the old one starts nothing';
    # its own reader (the same player skipped) does not hold the track
    $c->start(mkdisc(), $toc, 1);
    my $cur = $SPAWNS[-1];
    open my $fh2, '<', $cur->{out} or die;
    Plugins::AudioCD::Cache::add_reader($c->{current}, 'A', $fh2);
    $c->waiter(key => 'A', discid => $DISCID, n => 2)->poll(1);
    is $cur->{killed}, 1, 'skipping on the same player stops the track it was listening to';
}

# ---- direct playback ----
{
    my $direct = 1;
    @SPAWNS = ();
    my $c = $C->new(spawn => $fake, dir => fresh_dir(), device => '/dev/sr0', direct => sub { $direct }, paranoia => 'p', flac => 'f');
    ok $c->early_bytes, 'direct: early playback even without the early pref';
    cmp_ok $c->early_bytes, '<', mk(early => 1)->early_bytes, 'direct: a smaller buffer';
    @SPAWNS = ();
    $c->start(mkdisc(), $toc, 2);
    is_deeply $c->{queue}, [], 'direct: only the requested track';
    my @ens;
    my $mkw = sub { $c->waiter(key => 'A', discid => $DISCID, n => $_[0], early => 2, ensure => sub { push @ens, $_[1]; return $c->start(mkdisc(), $toc, $_[1]) }) };
    is(($mkw->(2)->poll(1))[0], 'early', 'direct: plays right away');
    is_deeply $c->{queue}, [3], 'direct: the next track in the queue';
    finish($SPAWNS[0]);
    is $SPAWNS[1]{n}, 3, 'after the requested one comes the next';
    finish($SPAWNS[1]);
    ok !$c->busy, 'the drive is idle';
    ok !$c->resumable($DISCID), 'direct: no resume of the whole disc';
    is(($mkw->(3)->poll(1))[0], 'ready', 'move to 3');
    is_deeply \@ens, [4], 'direct: the next track is requested';
    is $SPAWNS[2]{n}, 4, '...and it is extracted';
    $mkw->(1)->poll(1);
    is $SPAWNS[2]{killed}, 1, 'a jump back stops the extraction';
    finish($SPAWNS[2], 15);
    is $SPAWNS[3]{n}, 1, '...and the requested track starts';
    is $c->status->{direct}, 1, 'status carries direct';
    $direct = 0;
    is $c->status->{direct}, 0, 'a settings change applies right away';
}

# ---- argv ----
{
    my $c = mk(secure => 0);
    $c->start(mkdisc(), $toc, 2);
    my $sp = $SPAWNS[0];
    is_deeply [ @{ $sp->{argv} }[0 .. 4] ], [ 'nice', '-n', '10', 'ionice', '-c3' ], 'argv starts with nice -n 10 ionice -c3';
    like $sp->{cmd}, qr/^'cd-paranoia' '-Z' '-d' '\/dev\/sr0' '2' '-' \| 'flac' '-0' '--silent' '-f' /, 'cd-paranoia -Z u pipe ka flac -0';
    like $sp->{cmd}, qr/'-T' 'TITLE=Title 2'/, 'TITLE';
    like $sp->{cmd}, qr/'-T' 'ARTIST=Dvořák'/, 'ARTIST (disc artist when the track has none)';
    like $sp->{cmd}, qr/'-T' 'ALBUM=Album'/, 'ALBUM';
    like $sp->{cmd}, qr/'-T' 'TRACKNUMBER=2'/, 'TRACKNUMBER';
    like $sp->{cmd}, qr/'-T' 'MUSICBRAINZ_TRACKID=rec-2'/, 'MusicBrainz track ID';
    like $sp->{cmd}, qr/'-T' 'MUSICBRAINZ_ALBUMID=rel-1'/, 'MusicBrainz album ID';
    unlike $sp->{cmd}, qr/MUSICBRAINZ_RELEASEGROUPID/, 'empty IDs are left out';
    my $dir = $c->{dir};
    like $sp->{cmd}, qr/'-o' '\Q$dir\E\/\Q$DISCID\E\/02\.flac\.part' '-'$/, 'output NN.flac.part, input stdin';
    is $sp->{umask}, 022, 'umask 022';
    $c->stop;

    my $s = mk(secure => 1);
    $s->start(mkdisc(), $toc, 1);
    unlike $SPAWNS[0]{cmd}, qr/'-Z'/, 'secure => 1: without -Z';
    like $SPAWNS[0]{cmd}, qr/^'cd-paranoia' '-d' /, 'secure => 1: default paranoia';
    $s->stop;

    # quiet drive: the speed is read for every track
    my $speed = 8;
    my $q = mk(speed => sub { $speed });
    $q->start(mkdisc(), $toc, 1);
    like $SPAWNS[0]{cmd}, qr/'cd-paranoia' '-Z' '-S' '8' '-d' '\/dev\/sr0' '1' '-'/, 'speed 8: -S 8';
    $speed = undef;
    finish($SPAWNS[0]);
    unlike $SPAWNS[1]{cmd}, qr/'-S'/, 'limit turned off: the next track without -S';
    $q->stop;

    for my $bad ('', 0, 'abc', '-3', 100) {
        my $b = mk(speed => $bad);
        $b->start(mkdisc(), $toc, 1);
        unlike $SPAWNS[0]{cmd}, qr/'-S'/, "invalid speed '$bad': without -S";
        $b->stop;
    }
}

# ---- device and secure as a code ref: read for every track ----
{
    @SPAWNS = ();
    my ($dev, $sec) = ('/dev/sr0', 0);
    my $c = $C->new(spawn => $fake, dir => fresh_dir(), device => sub { $dev }, secure => sub { $sec },
        paranoia => 'cd-paranoia', flac => 'flac');
    $c->start(mkdisc(), $toc, 1);
    like $SPAWNS[0]{cmd}, qr/'cd-paranoia' '-Z' '-d' '\/dev\/sr0' '1'/, 'code ref: /dev/sr0, fast';
    ($dev, $sec) = ('/dev/sr1', 1);
    finish($SPAWNS[0]);
    like $SPAWNS[1]{cmd}, qr/'cd-paranoia' '-d' '\/dev\/sr1' '2'/, 'code ref: a device and secure change applies to the next track';
    $c->stop;
}

# ---- order, path, ready, status ----
{
    my $c = mk();
    $changes = 0;
    $c->start(mkdisc(), $toc, 3);
    ok $c->busy, 'busy after start';
    is scalar(@SPAWNS), 1, 'one track at a time';
    is $c->path($DISCID, 3), undef, 'path undef while it is .part';
    ok -f $SPAWNS[0]{out}, '.part exists';
    is $c->ready(3), 0, 'ready 0 while it runs';
    is $c->status->{current}, 3, 'status current';
    finish($SPAWNS[0]);
    my $p = $c->path($DISCID, 3);
    ok defined $p && $p =~ m{/03\.flac\z} && -f $p, 'path after finishing';
    ok !-e "$p.part", '.part renamed';
    is sprintf('%04o', (stat $p)[2] & 07777), '0644', 'file 0644';
    is $c->ready(3), 1, 'ready 1';
    ok $changes > 0, 'on_change called';
    finish($SPAWNS[-1]) for 1 .. 4;
    is_deeply [ order() ], [ 3, 4, 5, 1, 2 ], 'order 3,4,5,1,2 (the data track is skipped)';
    ok !$c->busy, 'not busy when everything is done';
    my $st = $c->status;
    is_deeply $st->{done}, [ 1 .. 5 ], 'status done';
    is $st->{current}, undef, 'no current';
    is $st->{percent}, 100, 'percent 100';
    is $c->path('other', 3), undef, 'path for another disc: undef';
    is $c->path($DISCID, 6), undef, 'path for the data track: undef';

    # a new start of the same disc does not extract again
    $c->start(mkdisc(), $toc, 1);
    is scalar(@SPAWNS), 5, 'finished tracks are not extracted again';
    ok !$c->busy, 'still not busy';
}

# ---- prioritize ----
{
    my $c = mk();
    $c->start(mkdisc(), $toc, 1);
    $c->prioritize(5);
    is $c->status->{current}, 1, 'the current track is not stopped';
    finish($SPAWNS[0]);
    is $SPAWNS[1]{n}, 5, 'prioritize(5): 5 is next';
    is $c->status->{percent}, 30, 'percent by track duration, not by count';
    $c->prioritize(1);
    finish($SPAWNS[1]);
    is $SPAWNS[2]{n}, 2, 'prioritize of a finished track does not change the order';
    $c->stop;
}

# ---- track error ----
{
    my $c = mk();
    $c->start(mkdisc(), $toc, 1);
    my $out = $SPAWNS[0]{out};
    my @w;
    { local $SIG{__WARN__} = sub { push @w, @_ }; finish($SPAWNS[0], 1) }
    like "@w", qr/track 1 was not extracted \(status 1\)/, 'the error is logged';
    ok !-e $out, 'failed track: .part deleted';
    is $c->path($DISCID, 1), undef, 'failed track: no path';
    is_deeply $c->status->{failed}, [1], 'status failed';
    is $SPAWNS[1]{n}, 2, 'after an error the next one goes';
    $c->stop;
}

# ---- stop ----
{
    my $c = mk();
    $c->start(mkdisc(), $toc, 2);
    my $sp = $SPAWNS[0];
    $c->stop;
    is $sp->{killed}, 1, 'stop kills the job';
    ok !-e $sp->{out}, 'stop deletes .part';
    ok !$c->busy, 'not busy after stop';
    is $c->status->{current}, undef, 'no current after stop';
    finish($sp, 143);
    is $c->path($DISCID, 2), undef, 'a late on_exit after stop does not create a file';
    is scalar(@SPAWNS), 1, 'nothing new starts after stop';
}

# ---- clear and another disc ----
{
    my $dir = fresh_dir();
    my $c = mk(dir => $dir);
    $c->start(mkdisc(), $toc, 1);
    finish($SPAWNS[0]);
    ok -d "$dir/$DISCID", 'the disc folder exists';
    File::Path::make_path("$dir/not-a-disc", "$dir/short-");
    $c->start(mkdisc(discid => 'xBFBpdDGyUnu4ofAwN5ZrxozKwM-'), $toc, 1);
    ok !-e "$dir/$DISCID", 'starting another disc deletes the cache of the previous one';
    ok -d "$dir/not-a-disc" && -d "$dir/short-", 'folders that are not a disc ID stay';
    ok -d "$dir/xBFBpdDGyUnu4ofAwN5ZrxozKwM-", 'folder of the new disc';
    is $c->path($DISCID, 1), undef, 'the old disc is no longer in the cache';
    $c->clear;
    ok !-e "$dir/xBFBpdDGyUnu4ofAwN5ZrxozKwM-", 'clear deletes the disc folder';
    ok !$c->busy, 'clear stops the job';
    is_deeply $c->status->{done}, [], 'clear empties done';
    ok -d $dir, 'cache_dir stays';
}

# ---- new: dir must be an absolute path ----
for my $bad (undef, '', 'relative/dir', '/') {
    my $ok = eval { $C->new(spawn => $fake, dir => $bad, device => '/dev/sr0'); 1 };
    ok !$ok && $@ =~ /absolute path/, 'new refuses dir ' . (defined $bad ? "'$bad'" : 'undef');
}

# ---- start refuses an invalid disc ID ----
{
    my $c = mk();
    my @w;
    { local $SIG{__WARN__} = sub { push @w, @_ }; ok !$c->start(mkdisc(discid => '../x'), $toc, 1), 'start refuses ../x' }
    like "@w", qr/invalid disc/, 'a warning for an invalid disc';
    is scalar(@SPAWNS), 0, 'nothing starts';
}

# ---- empty track artist -> disc artist ----
{
    my $c = mk();
    my $d = mkdisc();
    $d->{tracks}[0]{artist} = '';
    $d->{tracks}[1]{artist} = 'Guest';
    $c->start($d, $toc, 1);
    like $SPAWNS[0]{cmd}, qr/'-T' 'ARTIST=Dvořák'/, 'empty track artist: disc artist';
    finish($SPAWNS[0]);
    like $SPAWNS[1]{cmd}, qr/'-T' 'ARTIST=Guest'/, 'track artist when there is one';
    $c->stop;
    is $C->can('track_artist')->({ artist => '' }, { artist => 'D' }), 'D', 'track_artist: empty -> disc';
    is $C->can('track_artist')->({}, { artist => 'D' }), 'D', 'track_artist: none -> disc';
}

# ---- leftovers in the disc folder (_scan_existing) ----
{
    my $dir = fresh_dir();
    File::Path::make_path("$dir/$DISCID");
    for my $f ('03.flac', '04.flac.part') { open my $fh, '>', "$dir/$DISCID/$f" or die; print {$fh} 'x'; close $fh }
    my $c = mk(dir => $dir);
    $c->start(mkdisc(), $toc, 1);
    ok !-e "$dir/$DISCID/04.flac.part", 'old .part deleted';
    is $c->ready(3), 1, 'the existing 03.flac is done';
    finish($SPAWNS[-1]) for 1 .. 3;
    is_deeply [ order() ], [ 1, 2, 4, 5 ], 'an existing track is not extracted again';
}

# ---- a spawn that dies or returns no job ----
for my $case ([ 'die', sub { die "boom\n" } ], [ 'undef', sub { return undef } ]) {
    my ($name, $sp) = @$case;
    my $c = $C->new(spawn => $sp, dir => fresh_dir(), device => '/dev/sr0', paranoia => 'p', flac => 'f');
    my @w;
    { local $SIG{__WARN__} = sub { push @w, @_ }; $c->start(mkdisc(), $toc, 1) }
    is_deeply $c->status->{failed}, [ 1 .. 5 ], "spawn $name: all tracks failed";
    ok !$c->busy, "spawn $name: not busy";
    like "@w", ($name eq 'die' ? qr/boom/ : qr/no job/), "spawn $name: warning";
}

# ---- start of the same disc during extraction ----
{
    my $c = mk();
    $c->start(mkdisc(), $toc, 1);
    $c->start(mkdisc(), $toc, 1);
    is scalar(@SPAWNS), 1, 'a new start does not start a new job';
    is $SPAWNS[0]{killed}, 0, 'the current job is not killed';
    finish($SPAWNS[-1]) for 1 .. 5;
    is_deeply [ order() ], [ 1 .. 5 ], 'the current track is not in the queue again';
}

# ---- waiter: one waiter per player ----
{
    my $c = mk();
    $c->start(mkdisc(), $toc, 1);
    my $w2 = $c->waiter(key => 'p1', discid => $DISCID, n => 2);
    my $w3 = $c->waiter(key => 'p1', discid => $DISCID, n => 3);
    my $w4 = $c->waiter(key => 'p1', discid => $DISCID, n => 4);
    my $o5 = $c->waiter(key => 'p2', discid => $DISCID, n => 5);
    is_deeply [ $w2->poll(1) ], ['stop'], 'the old waiter (skip 1) stops';
    is_deeply [ $w3->poll(1) ], ['stop'], 'the old waiter (skip 2) stops';
    is_deeply $c->{queue}, [ 2, 3, 4, 5 ], 'stale waiters do not touch the queue';
    is_deeply [ $w4->poll(1) ], ['wait'], 'the newest one waits';
    is $c->{queue}[0], 4, 'only the newest one prioritizes';
    is_deeply [ $w2->poll(1) ], ['stop'], 'the old one still stops';
    is $c->{queue}[0], 4, 'the queue stays';
    is_deeply [ $o5->poll(1) ], ['wait'], 'another player has its own waiter';
    my $w5 = $c->waiter(key => 'p3', discid => $DISCID, n => 3);
    is_deeply [ $w5->poll(0) ], ['stop'], 'LMS no longer waits for the track: stop';
    is $c->{queue}[0], 5, 'an inactive waiter does not prioritize';
    finish($SPAWNS[0]);
    is $SPAWNS[1]{n}, 5, 'the prioritized track is extracted';
    finish($SPAWNS[1]);
    my @r = $o5->poll(1);
    is $r[0], 'ready', 'ready when the track is done';
    like $r[1], qr{/05\.flac\z}, 'ready returns the path';
    my $wd = $c->waiter(key => 'p4', discid => 'xBFBpdDGyUnu4ofAwN5ZrxozKwM-', n => 1);
    is_deeply [ $wd->poll(1) ], [ 'fail', 'disc not in cache' ], 'another disc: fail';
    $c->stop;
    my $wi = $c->waiter(key => 'p4', discid => $DISCID, n => 2);
    is_deeply [ $wi->poll(1) ], [ 'fail', 'cache is not extracting tracks' ], 'cache stopped: fail';
}

# ---- waiter: 120 s deadline, extended while .part grows, at most 600 s ----
{
    my $T = 0;
    my $c = mk();
    $c->start(mkdisc(), $toc, 1);
    my $part = $SPAWNS[0]{out};
    my $grow = sub { open my $fh, '>>', $part or die; print {$fh} 'x' x 10; close $fh };

    $c->{waiting}{x} = { n => 1, t => time };    # another player waits for the current track, so waiter q does not stop it
    my $q = $c->waiter(key => 'q', discid => $DISCID, n => 3, now => sub { $T });
    $T = 119;
    is_deeply [ $q->poll(1) ], ['wait'], 'track in the queue: waits up to 120 s';
    $T = 120;
    is_deeply [ $q->poll(1) ], [ 'fail', 'wait timed out' ], 'track in the queue: fail after 120 s';

    $T = 0;
    my $w = $c->waiter(key => 'w', discid => $DISCID, n => 1, now => sub { $T });
    is_deeply [ $w->poll(1) ], ['wait'], 'current track: waits';
    for my $t (100, 200, 300, 400, 500) {
        $T = $t;
        $grow->();
        is_deeply [ $w->poll(1) ], ['wait'], "t=$t: .part grows, deadline extended";
    }
    $T = 599;
    is_deeply [ $w->poll(1) ], ['wait'], 't=599: still within the deadline';
    $T = 600;
    $grow->();
    is_deeply [ $w->poll(1) ], [ 'fail', 'wait timed out' ], 't=600: hard limit even while growing';

    $T = 0;
    my $s = $c->waiter(key => 's', discid => $DISCID, n => 1, now => sub { $T });
    $T = 50;
    $s->poll(1);
    $T = 171;
    is_deeply [ $s->poll(1) ], [ 'fail', 'wait timed out' ], 'no growth: 120 s since the last growth';
    $c->stop;
}

# ---- waiter + ensure: the cache is not started for this disc (list after a restart, Add, disc inserted again) ----
{
    my $T = 0;
    my $c = mk();
    my @calls;
    my @answer = (1, undef);
    my $ensure = sub { push @calls, [@_]; my @a = @answer; $c->start(mkdisc(), $toc, $_[1]) if $a[0]; return @a };

    my $w = $c->waiter(key => 'e', discid => $DISCID, n => 3, now => sub { $T }, ensure => $ensure);
    is_deeply [ $w->poll(1) ], ['wait'], 'ensure: cache started, waits';
    is_deeply \@calls, [ [ $DISCID, 3 ] ], 'ensure called with discid and track';
    is $SPAWNS[0]{n}, 3, 'the requested track is extracted';
    $w->poll(1);
    is scalar(@calls), 1, 'ensure only once while the cache runs';
    finish($SPAWNS[0]);
    is(($w->poll(1))[0], 'ready', 'ensure: track done -> ready');
    $c->stop;

    # another disc in the drive: fail right away (without waiting 120 s)
    @calls = ();
    @answer = (undef, { error => 'wrong_disc' });
    my $x = $c->waiter(key => 'e', discid => 'xBFBpdDGyUnu4ofAwN5ZrxozKwM-', n => 1, now => sub { $T }, ensure => $ensure);
    my @r = $x->poll(1);
    is $r[0], 'fail', 'ensure wrong_disc -> fail right away';
    like $r[1], qr/wrong_disc/, 'reason wrong_disc';

    # rip in progress: fail right away
    @answer = (undef, { error => 'drive_busy', busy => 'rip' });
    my $rp = $c->waiter(key => 'e', discid => $DISCID, n => 1, now => sub { $T }, ensure => $ensure);
    is(($rp->poll(1))[0], 'fail', 'ensure drive_busy rip -> fail');

    # cd-info / a process that dies / the disc is being read: retried for up to 60 s
    for my $e ([ 'drive_busy', 'lookup' ], [ 'drive_busy', 'process' ], [ 'not_ready', undef ]) {
        @calls = ();
        @answer = (undef, { error => $e->[0], defined $e->[1] ? (busy => $e->[1]) : () });
        $T = 0;
        my $b = $c->waiter(key => 'e', discid => $DISCID, n => 2, now => sub { $T }, ensure => $ensure);
        is_deeply [ $b->poll(1) ], ['wait'], "ensure $e->[0]/" . ($e->[1] // '') . ': waits';
        $T = 59;
        is_deeply [ $b->poll(1) ], ['wait'], 'still within the retry deadline';
        is scalar(@calls), 2, 'ensure is retried';
        $T = 60;
        is(($b->poll(1))[0], 'fail', 'fail after 60 s');
    }

    # after retrying, the drive is free: the cache starts
    @calls = ();
    $T = 0;
    @answer = (undef, { error => 'drive_busy', busy => 'lookup' });
    my $l = $c->waiter(key => 'e', discid => $DISCID, n => 2, now => sub { $T }, ensure => $ensure);
    $l->poll(1);
    @answer = (1, undef);
    $T = 1;
    is_deeply [ $l->poll(1) ], ['wait'], 'drive free: cache started, waits';
    is $SPAWNS[-1]{n}, 2, 'track 2 is extracted';
    $c->stop;

    # without ensure: the old behavior
    my $o = $c->waiter(key => 'e', discid => $DISCID, n => 2, now => sub { $T });
    is_deeply [ $o->poll(1) ], [ 'fail', 'cache is not extracting tracks' ], 'without ensure: fail';
}

# ---- free space: /run is a small tmpfs; needed ~ seconds * 176400 * 0.65 + 20 MB ----
{
    # $toc: 5 audio tracks (enhanced CD: the audio leadout is before the data session)
    my $secs = 0;
    $secs += $_ for values %{ Plugins::AudioCD::DiscId::track_lengths($toc) };
    ok $secs > 0, "audio seconds: $secs";
    my $need = int($secs * 176400 * 0.65) + 20 * 1024 * 1024;
    is $C->can('needed_bytes')->($toc), $need, 'needed_bytes: audio seconds * 176400 * 0.65 + 20 MB';

    my ($a, $b, $c3) = (fresh_dir(), fresh_dir(), fresh_dir());
    my %free = ($a => $need - 1, $b => $need, $c3 => 10 * $need);
    my @asked;
    my $df = sub { push @asked, $_[0]; return $free{ $_[0] } };
    @SPAWNS = ();
    my $c = $C->new(spawn => $fake, dir => $a, candidates => [ $a, $b, $c3 ], df => $df,
        device => '/dev/sr0', paranoia => 'cd-paranoia', flac => 'flac');
    ok $c->start(mkdisc(), $toc, 1), 'start: the first folder has no space, the second has';
    is $c->dir, $b, 'the cache is in the second candidate';
    like $SPAWNS[0]{cmd}, qr/'-o' '\Q$b\E\/\Q$DISCID\E\/01\.flac\.part'/, 'the track is written to the second folder';
    is_deeply \@asked, [ $a, $b ], 'df in order, stops at the first that has space';
    is $c->last_error, undef, 'no error';
    my $p = $c->waiter(key => 'z', discid => $DISCID, n => 1);
    finish($SPAWNS[0]);
    like(($p->poll(1))[1], qr{^\Q$b\E/}, 'path from the new folder');
    $c->stop;

    # the same disc again: no new check (the cache already exists)
    @asked = ();
    ok $c->start(mkdisc(), $toc, 2), 'same disc: continues';
    is_deeply \@asked, [], 'same disc: df is not asked';
    $c->stop;

    # no space anywhere: a clear error, nothing starts
    %free = ($a => 1, $b => 1, $c3 => 1);
    @SPAWNS = ();
    my $n2 = $C->new(spawn => $fake, dir => $a, candidates => [ $a, $b, $c3 ], df => $df,
        device => '/dev/sr0', paranoia => 'cd-paranoia', flac => 'flac');
    ok !$n2->start(mkdisc(), $toc, 1), 'no space anywhere: start 0';
    my $e = $n2->last_error;
    is ref $e eq 'HASH' && $e->{error}, 'cache_no_space', 'error cache_no_space';
    is $e->{needed}, $need, 'error: needed';
    is scalar(@SPAWNS), 0, 'nothing started';
    ok !$n2->busy, 'the cache is not running';

    # df does not know (slow, dead mount): allowed
    @SPAWNS = ();
    my $u = $C->new(spawn => $fake, dir => $a, candidates => [ $a ], df => sub { undef },
        device => '/dev/sr0', paranoia => 'cd-paranoia', flac => 'flac');
    my @warn;
    local $SIG{__WARN__} = sub { push @warn, $_[0] };
    ok $u->start(mkdisc(), $toc, 1), 'df unknown: start works';
    ok scalar(grep { /free space/ } @warn), 'df unknown: warning';
    $u->stop;
}

# ---- the cache stays after the disc is ejected (stop without clear) ----
{
    my $dir = fresh_dir();
    my $c = mk(dir => $dir);
    $c->start(mkdisc(), $toc, 1);
    finish($SPAWNS[0]);                  # track 1 done, 2 being extracted
    is $SPAWNS[1]{n}, 2, 'track 2 in progress';
    $c->stop;                            # eject: stop, not clear
    ok $SPAWNS[1]{killed}, 'extraction stopped';
    ok !$c->busy, 'no job after stop';
    ok -f "$dir/$DISCID/01.flac", 'a finished track stays on disk';
    ok !-e "$dir/$DISCID/02.flac.part", 'an unfinished track deleted';
    is $c->discid, $DISCID, 'the cache discid stays';
    is $c->path($DISCID, 1), "$dir/$DISCID/01.flac", 'a finished track is still served';
    is $c->path($DISCID, 2), undef, 'an unfinished track is not served';
    is_deeply $c->status->{done}, [1], 'status.done stays';
    is_deeply $c->status->{failed}, [], 'a stopped track is not failed';

    # ProtocolHandler waiter: finished -> ready; unfinished -> fail right away (without waiting 120 s)
    my $w = $c->waiter(key => 'p1', discid => $DISCID, n => 1);
    my ($what, $arg) = $w->poll(1);
    is $what, 'ready', 'waiter: a finished track of an ejected disc plays';
    is $arg, "$dir/$DISCID/01.flac", 'waiter: path';
    $w = $c->waiter(key => 'p1', discid => $DISCID, n => 3);
    ($what, $arg) = $w->poll(1);
    is $what, 'fail', 'waiter: an unfinished track of an ejected disc fails right away';
    like $arg, qr/not extracting/, 'waiter: reason';

    # a new track does not start spawns until the disc is back
    my $n0 = @SPAWNS;
    is scalar(@SPAWNS), $n0, 'nothing starts by itself';

    # resumable: the same disc, has missing tracks, nothing runs
    ok $c->resumable($DISCID), 'resumable: the same disc with missing tracks';
    ok !$c->resumable('xBFBpdDGyUnu4ofAwN5ZrxozKwM-'), 'resumable: another disc no';

    # the same disc again: continues only the missing tracks
    @SPAWNS = ();
    ok $c->start(mkdisc(), $toc, 1), 'start of the same disc after stop';
    is_deeply [ order() ], [2], 'continues from the first missing track (1 is not extracted again)';
    finish($SPAWNS[-1]);
    is_deeply [ order() ], [2, 3], 'then the next';
    ok -f "$dir/$DISCID/01.flac", 'track 1 untouched';

    # all done: not resumable
    for (1 .. 3) { finish($SPAWNS[-1]) if $c->busy }
    ok !$c->resumable($DISCID), 'resumable: all done -> no';

    # another disc deletes the cache of the ejected one
    my $dir2 = fresh_dir();
    my $c2 = mk(dir => $dir2);
    $c2->start(mkdisc(), $toc, 1);
    finish($SPAWNS[0]);
    $c2->stop;
    $c2->start(mkdisc(discid => 'xBFBpdDGyUnu4ofAwN5ZrxozKwM-'), $toc, 1);
    ok !-e "$dir2/$DISCID", 'another disc after an eject: the previous cache deleted';
    is $c2->path($DISCID, 1), undef, 'the old disc is no longer served';
}

# ---- resume does not retry failed tracks; an explicit start retries them ----
{
    my $dir = fresh_dir();
    my $c = mk(dir => $dir);
    $c->start(mkdisc(), $toc, 1);
    finish($SPAWNS[0]);                              # 1 done
    { local $SIG{__WARN__} = sub { }; finish($SPAWNS[1], 1) }    # 2 failed (bad sector)
    finish($SPAWNS[2]);                              # 3 done
    $c->stop;                                        # 4 stopped by the eject, 5 never tried
    is_deeply $c->status->{failed}, [2], 'resume: track 2 failed';
    ok $c->resumable($DISCID), 'resume: has missing ones (4, 5)';

    @SPAWNS = ();
    ok $c->start(mkdisc(), $toc, 4, resume => 1), 'resume start';
    is_deeply [ order() ], [4], 'resume: starts from the missing track';
    finish($SPAWNS[-1]);
    finish($SPAWNS[-1]);
    is_deeply [ order() ], [4, 5], 'resume: the failed track 2 is not retried';
    ok !$c->busy, 'resume: done';
    is_deeply $c->status->{failed}, [2], 'resume: track 2 stays failed';
    ok !$c->resumable($DISCID), 'resumable: only failed tracks missing -> no';

    # explicit Play/ensure: a failed track is retried
    @SPAWNS = ();
    ok $c->start(mkdisc(), $toc, 2), 'explicit start';
    is_deeply [ order() ], [2], 'explicit start: a failed track is retried';
    is_deeply $c->status->{failed}, [], 'explicit start: failed cleared';
    finish($SPAWNS[-1]);

    # eject: errors caused by removing the disc are forgotten (forget_failed)
    my $c2 = mk(dir => fresh_dir());
    $c2->start(mkdisc(), $toc, 1);
    { local $SIG{__WARN__} = sub { }; finish($SPAWNS[-1], 1) for 1 .. 5 }
    is_deeply $c2->status->{failed}, [1 .. 5], 'disc removed: all tracks failed';
    ok !$c2->resumable($DISCID), 'before forget_failed: not resumable';
    $c2->forget_failed;
    is_deeply $c2->status->{failed}, [], 'forget_failed clears the failures';
    ok $c2->resumable($DISCID), 'after forget_failed: resumable';
}

# ---- early playback ----
{
    is mk()->early_bytes, undef, 'early: off';
    is mk(early => 1, speed => 2)->early_bytes, undef, 'early: drive too slow';
    my $base = mk(early => 1)->early_bytes;
    ok $base > 1_000_000, 'early: buffer';
    is mk(early => sub { 1 }, speed => 8)->early_bytes, $base, 'early: speed 8';
    is mk(early => 1, secure => 1)->early_bytes, 2 * $base, 'early: secure reading doubles the buffer';

    my $c = mk(early => 1);
    $c->start(mkdisc(), $toc, 1);
    is $c->track_secs($DISCID, 1), 60, 'duration from the TOC';
    my $w = $c->waiter(key => 'p', discid => $DISCID, n => 1, early => 10);
    is(($w->poll(1))[0], 'wait', 'early: buffer still small');
    { open my $fh, '>>', $SPAWNS[0]{out} or die; print {$fh} 'x' x 20; close $fh }
    is(($w->poll(1))[0], 'early', 'early: buffer large enough');
    my $w2 = $c->waiter(key => 'q', discid => $DISCID, n => 1);
    is(($w2->poll(1))[0], 'wait', 'without early: waits for the whole track');
    my $w3 = $c->waiter(key => 'r', discid => $DISCID, n => 2, early => 1);
    is(($w3->poll(1))[0], 'wait', 'early: a track that is not being extracted waits');

    my $rec = $c->growing($DISCID, 1);
    is $rec->{state}, 'part', 'growing: grows';
    is $c->growing($DISCID, 2), undef, 'growing: only the current one';
    is $c->growing('xBFBpdDGyUnu4ofAwN5ZrxozKwM-', 1), undef, 'growing: another disc';
    finish($SPAWNS[0]);
    is $rec->{state}, 'done', 'growing: done';
    is(($w2->poll(1))[0], 'ready', 'done -> ready');
    my $r2 = $c->growing($DISCID, 2);
    $c->stop;
    is $r2->{state}, 'gone', 'growing: stopped';
    my $c2 = mk(early => 1);
    $c2->start(mkdisc(), $toc, 1);
    my $r3 = $c2->growing($DISCID, 1);
    { local $SIG{__WARN__} = sub { }; finish($SPAWNS[0], 1) }
    is $r3->{state}, 'gone', 'growing: failed';
    $c2->stop;
}

done_testing;
