package Plugins::AudioCD::Ripper;

# Rip queue: free space check, cyanrip into a temp folder, move into the
# album folder, history. Pure Perl, no Slim dependencies; spawn and df are injected (tests).
# All names are Perl character strings; for the file system they are encoded via Naming::fs_bytes.

use strict;
use warnings;
use utf8;

use Encode ();
use File::Copy ();
use File::Path ();
use JSON::PP ();

use Plugins::AudioCD::DiscId;
use Plugins::AudioCD::Jobs;
use Plugins::AudioCD::Naming;
use Plugins::AudioCD::Profiles;
use Plugins::AudioCD::Tools;

use constant TMP_NAME      => '.audiocd-tmp';
use constant HISTORY_MAX   => 200;
use constant BYTES_PER_SEC => 176400;
use constant RESERVE       => 50 * 1024 * 1024;

my $SEQ = 0;

# Runs the rip, then computes ReplayGain with metaflac over the tracks in the rip folder (the cwd).
# cyanrip built against an older ffmpeg (Debian Bookworm, some piCorePlayer builds) writes -18.00 dB
# gain tags for every track, so in the 'metaflac' mode cyanrip gets -K (no ReplayGain tags) and metaflac
# writes them once. Arguments: metaflac path, count of the rip argv, rip argv. The exit status is the
# rip's; a metaflac failure only prints a line (metaflac's own error is on the lines before it).
my $RG_WRAPPER = <<'PERL';
$| = 1;
my $mf = shift @ARGV;
my $n  = shift @ARGV;
my @a  = splice(@ARGV, 0, $n);
system { $a[0] } @a;
my $rc = $? == -1 ? 127 : ($? & 127) ? 128 + ($? & 127) : $? >> 8;
exit $rc if $rc;
opendir(my $dh, '.') or exit 0;
my @f = sort grep { /\A\d+\.flac\z/ && -f $_ } readdir $dh;
closedir $dh;
exit 0 unless @f;
print "ReplayGain: recomputing\n";
system($mf, '--add-replay-gain', @f);
my $st = $? == -1 ? "cannot run: $!" : ($? & 127) ? 'signal ' . ($? & 127) : 'exit ' . ($? >> 8);
print $? == 0 ? "ReplayGain: done\n" : "ReplayGain: metaflac failed ($st)\n";
exit 0;
PERL

# replaygain_plan($mode, $metaflac) -> ($cyanrip_K, $wrap_with_metaflac)
# metaflac: cyanrip writes no ReplayGain, metaflac computes it; without metaflac on the system the same as cyanrip.
# cyanrip: cyanrip's own tags. none: no ReplayGain tags at all.
sub replaygain_plan {
    my ($mode, $metaflac) = @_;
    my $have = defined $metaflac && length $metaflac;
    return (0, 0) if defined $mode && $mode eq 'cyanrip';
    return (1, 0) if defined $mode && $mode eq 'none';
    return $have ? (1, 1) : (0, 0);
}

sub _replaygain_mode {
    my ($self) = @_;
    my $m = $self->{replaygain} ? eval { $self->{replaygain}->() } : undef;
    return defined $m && $m =~ /\A(?:metaflac|cyanrip|none)\z/ ? $m : 'metaflac';
}

# replaygain_argv($metaflac, @rip_argv) -> argv that runs the rip and then recomputes ReplayGain
sub replaygain_argv {
    my ($metaflac, @rip) = @_;
    return ($^X, '-e', $RG_WRAPPER, $metaflac, scalar(@rip), @rip);
}

# Sets the read speed with `eject -x` before the rip. Some drives (ASUS SDRW-08U7M-U) report that
# they cannot change speed, so cyanrip refuses -S, but they do slow down when asked. Arguments: eject
# path, device, speed, reset (1 = back to full speed after the rip), count of the rip argv, rip argv.
# The exit status is the rip's. Right after the first cyanrip stopped some drives are not ready yet
# (BU40N: eject -x gives an Input/output error, then cyanrip finds no medium), so eject -x is tried up
# to 10 times, 1 s apart (AUDIOCD_SPEED_PAUSE changes the pause, for the tests), before the rip
# starts. The speed line says how many tries it took, or the last error of eject.
my $SPEED_WRAPPER = <<'PERL';
$| = 1;
my ($ej, $dev, $sp, $reset, $n) = splice(@ARGV, 0, 5);
my @a = splice(@ARGV, 0, $n);
my $pause = $ENV{AUDIOCD_SPEED_PAUSE} // 1;
my ($ok, $err, $try) = (0, '', 0);
while (++$try <= 10) {
    my $pid = open(my $fh, '-|');
    if (defined $pid && !$pid) { open STDERR, '>&', \*STDOUT; exec { $ej } $ej, '-x', $sp, $dev; print "exec $ej: $!\n"; exit 127 }
    if (!defined $pid) { $err = "fork: $!"; last }
    $err = do { local $/; <$fh> } // '';
    close $fh;
    if ($? == 0) { $ok = 1; last }
    $err =~ s/\s+/ /g; $err =~ s/\A | \z//g;
    $err = 'exit ' . ($? >> 8) unless length $err;
    select(undef, undef, undef, $pause) if $try < 10;
}
$err = substr($err, 0, 200);
print $ok ? ($try > 1 ? "DriveSpeed: set (after $try tries)\n" : "DriveSpeed: set\n") : "DriveSpeed: failed ($err)\n";
system { $a[0] } @a;
my $rc = $? == -1 ? 127 : ($? & 127) ? 128 + ($? & 127) : $? >> 8;
system($ej, '-x', '0', $dev) if $ok && $reset;
exit $rc;
PERL

# speed_argv($eject, $device, $speed, $reset, @rip_argv) -> argv that sets the drive speed, then runs the rip
sub speed_argv {
    my ($eject, $device, $speed, $reset, @rip) = @_;
    return ($^X, '-e', $SPEED_WRAPPER, $eject, $device, $speed, $reset ? 1 : 0, scalar(@rip), @rip);
}

sub _fs { Plugins::AudioCD::Naming::fs_bytes($_[0]) }

# ---------- helper functions ----------

# Space needed: duration * 176400 * 0.7 (FLAC) + 50 MiB reserve.
sub needed_bytes {
    my ($toc) = @_;
    my $lens = Plugins::AudioCD::DiscId::track_lengths($toc);
    my $secs = 0;
    $secs += $_ for values %$lens;
    return int($secs * BYTES_PER_SEC * 0.7) + RESERVE;
}

# Deletes leftovers of interrupted rips: <rips>/.audiocd-tmp/*. Called at startup, while nothing is running.
sub cleanup_stale {
    my ($rips_dir) = @_;
    return 0 unless defined $rips_dir && length $rips_dir;
    my $tmp = _fs("$rips_dir/" . TMP_NAME);
    return 0 if -l $tmp || !-d $tmp;
    opendir(my $dh, $tmp) or return 0;
    my @kids = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
    closedir $dh;
    my $n = 0;
    for my $k (@kids) {
        File::Path::remove_tree("$tmp/$k", { error => \my $err });
        $n++;
    }
    return $n;
}

# df -Pk <dir> without a shell, with a deadline (Tools::df_free); free bytes or undef if it cannot be
# found out (also when df does not answer in time: a dead network mount must not stop LMS).
sub default_df {
    my ($dir) = @_;
    return Plugins::AudioCD::Tools::df_free(_fs($dir));
}

# ---------- object ----------

sub new {
    my ($class, %a) = @_;
    my $self = bless {
        spawn        => $a{spawn} || sub { Plugins::AudioCD::Jobs->spawn(@_) },
        df           => $a{df} || \&default_df,
        history_file => (defined $a{history_file} ? _fs($a{history_file}) : undef),
        rename       => $a{rename} || sub { CORE::rename($_[0], $_[1]) },
        on_change    => $a{on_change},
        cyanrip      => $a{cyanrip} || Plugins::AudioCD::Tools::find('cyanrip') || 'cyanrip',
        metaflac     => $a{metaflac},    # path; undef = no metaflac on the system
        eject        => $a{eject},       # path; set the speed with eject -x when cyanrip refuses -S; undef = no fallback
        replaygain   => $a{replaygain},  # sub -> metaflac | cyanrip | none (live pref); undef = 'metaflac'
        # drives that refused -S before: sub($device) -> true; on_no_speed_drive: sub($device), called when
        # cyanrip refuses -S, so the next rip on that drive sets the speed with eject -x from the start
        no_speed_drive    => $a{no_speed_drive},
        on_no_speed_drive => $a{on_no_speed_drive},
        now          => $a{now} || sub { time },
        current      => undef,
        queue        => [],
        history      => [],
    }, $class;
    $self->_load_history;
    return $self;
}

sub _load_history {
    my ($self) = @_;
    my $f = $self->{history_file};
    return unless defined $f && -f $f;
    open my $fh, '<:raw', $f or return;
    local $/;
    my $text = <$fh>;
    close $fh;
    my $data = eval { JSON::PP->new->utf8->decode($text) };
    $self->{history} = [ @$data[ 0 .. (@$data > HISTORY_MAX ? HISTORY_MAX - 1 : $#$data) ] ]
        if ref $data eq 'ARRAY';
    return;
}

sub _save_history {
    my ($self) = @_;
    my $f = $self->{history_file};
    return unless defined $f && length $f;
    my $tmp = "$f.tmp$$";
    eval {
        (my $dir = $f) =~ s{/[^/]*\z}{};
        File::Path::make_path($dir, { mode => 0755 }) if length $dir && !-d $dir;
        open my $fh, '>:raw', $tmp or die "open: $!\n";
        print {$fh} JSON::PP->new->utf8->canonical->encode($self->{history}) or die "write: $!\n";
        close $fh or die "close: $!\n";
        chmod 0644, $tmp;
        rename $tmp, $f or die "rename: $!\n";
        1;
    } or do {
        unlink $tmp;
        warn "Ripper: history not saved: $@";
    };
    return;
}

sub _notify {
    my ($self) = @_;
    my $cb = $self->{on_change} or return;
    eval { $cb->(); 1 } or warn "Ripper on_change: $@";
    return;
}

# note: 'no_speed' (rip repeated without a speed limit: cyanrip refused -S and eject -x was not there
# or failed; also applies when the retry gives up in _start),
# 'check_offset' (all tracks AccurateRip mismatch, and the disc is in the database); several notes: comma separated.
sub _add_history {
    my ($self, $rec, $result, %extra) = @_;
    my $d = $rec->{disc};
    my @notes = (($rec->{no_speed} && !$rec->{speed_set} ? 'no_speed' : ()), (($rec->{replaygain} // '') eq 'failed' ? 'replaygain_failed' : ()),
        (defined $extra{note} ? $extra{note} : ()));
    delete $extra{note};
    $extra{note} = join ',', @notes if @notes;
    unshift @{ $self->{history} }, {
        id      => $rec->{id},
        time    => $self->{now}->(),
        discid  => $d->{discid},
        artist  => $d->{artist},
        album   => $d->{album},
        (defined $d->{year} && length $d->{year} ? (year => $d->{year}) : ()),
        # the rip folder already has the album folder name; Move to library keeps it
        (defined $rec->{folder_name} && $rec->{folder_name} ne 'album' ? (folder_name => $rec->{folder_name}) : ()),
        profile => $rec->{profile},
        result  => $result,
        (defined $rec->{started} ? (started => $rec->{started}) : ()),
        (defined $rec->{replaygain_error} ? (replaygain_error => $rec->{replaygain_error}) : ()),
        %extra,
    };
    splice @{ $self->{history} }, HISTORY_MAX if @{ $self->{history} } > HISTORY_MAX;
    $self->_save_history;
    return;
}

# ---------- public API ----------

sub _free {
    my ($self, $dir) = @_;
    my $free = $self->{df}->($dir);
    warn "Ripper: cannot find the free space in $dir; skipping the check
" unless defined $free;
    return $free;
}

sub busy {
    my ($self) = @_;
    return ($self->{current} || @{ $self->{queue} }) ? 1 : 0;
}

sub history { return [ @{ $_[0]{history} } ] }

# clear_history([keep => sub($entry) -> 0|1]) -> number deleted. Deletes only history entries (and the history
# file), never ripped albums on disk; keep keeps entries (for example a move to the library in progress).
sub clear_history {
    my ($self, %o) = @_;
    my @keep = $o{keep} ? grep { $o{keep}->($_) } @{ $self->{history} } : ();
    my $removed = @{ $self->{history} } - @keep;
    return 0 unless $removed;
    $self->{history} = \@keep;
    $self->_save_history;
    $self->_notify;
    return $removed;
}

# After a move to the library the history points to the new path.
sub update_path {
    my ($self, $id, $path) = @_;
    my ($e) = grep { defined $_->{id} && defined $id && $_->{id} eq $id } @{ $self->{history} };
    return 0 unless $e;
    $e->{path} = $path;
    $e->{moved} = 1;    # in the library (a fact from the server, not a guess by path)
    $self->_save_history;
    return 1;
}

sub _brief {
    my ($rec) = @_;
    return {
        id      => $rec->{id},
        disc    => $rec->{disc}{discid},
        artist  => $rec->{disc}{artist},
        album   => $rec->{disc}{album},
        profile => $rec->{profile},
    };
}

sub status {
    my ($self) = @_;
    my $c = $self->{current};
    return {
        current => $c ? {
            %{ _brief($c) },
            percent       => $c->{percent},
            track         => $c->{track},
            track_percent => $c->{track_percent},
            state         => $c->{cancel} ? 'cancelling' : 'ripping',
            eject_after   => $c->{eject_after} ? 1 : 0,    # cyanrip -Q opens the tray itself at the end
        } : undef,
        queue => [ map { _brief($_) } @{ $self->{queue} } ],
    };
}

# enqueue(disc, toc, device, profile, flac_level, rips_dir, quiet_speed, offset, eject_after, cover_src, folder_name)
#   -> ($job_id, undef) | (undef, { error => 'no_space', needed, free } | { error => 'bad_args'|'rips_dir'|'busy_disc', message })
sub enqueue {
    my ($self, %a) = @_;
    my $disc = $a{disc};
    return (undef, { error => 'bad_args', message => 'disc (with tracks), toc and rips_dir are required' })
        unless ref $disc eq 'HASH' && ref $disc->{tracks} eq 'ARRAY' && @{ $disc->{tracks} }
        && ref $a{toc} eq 'HASH' && defined $a{rips_dir} && length $a{rips_dir};

    for my $r ($self->{current} ? $self->{current} : (), @{ $self->{queue} }) {
        return (undef, { error => 'busy_disc', message => 'this disc is already queued' })
            if defined $r->{disc}{discid} && defined $disc->{discid} && $r->{disc}{discid} eq $disc->{discid};
    }

    my $rips = $a{rips_dir};
    unless (-d _fs($rips)) {
        eval { File::Path::make_path(_fs($rips), { mode => 0755 }); 1 } or do {
            return (undef, { error => 'rips_dir', message => "cannot create $rips" });
        };
    }
    my $needed = needed_bytes($a{toc});
    my $free   = $self->_free($rips);
    return (undef, { error => 'no_space', needed => $needed, free => $free })
        if defined $free && $free < $needed;

    my $id = sprintf('rip-%d-%d', $self->{now}->(), ++$SEQ);
    # a drive that refused -S before: no first cyanrip with -S (on some drives, BU40N on piCorePlayer, the disc
    # was out after it), the speed is set with eject -x before the rip right away
    my $known = defined $a{device} && $self->{no_speed_drive}
        && defined Plugins::AudioCD::Profiles::rip_speed($a{profile} // 'balanced', $a{quiet_speed})
        && eval { $self->{no_speed_drive}->($a{device}) } ? 1 : 0;
    push @{ $self->{queue} }, {
        ($known ? (no_speed => 1) : ()),
        id          => $id,
        disc        => $disc,
        toc         => $a{toc},
        device      => $a{device},
        profile     => $a{profile} // 'balanced',
        flac_level  => $a{flac_level},
        rips_dir    => $rips,
        quiet_speed => $a{quiet_speed},
        offset      => $a{offset},
        eject_after => $a{eject_after},
        cover_src   => $a{cover_src},
        folder_name => $a{folder_name},
        tmp         => "$rips/" . TMP_NAME . "/$id",
    };
    $self->_notify;
    $self->_pump;
    return ($id, undef);
}

sub cancel {
    my ($self, $id) = @_;
    return 0 unless defined $id;
    my $c = $self->{current};
    if ($c && $c->{id} eq $id) {
        return 1 if $c->{cancel};
        $c->{cancel} = 'cancelled';
        $c->{job}->kill if $c->{job};
        $self->_notify;
        return 1;
    }
    my ($i) = grep { $self->{queue}[$_]{id} eq $id } 0 .. $#{ $self->{queue} };
    return 0 unless defined $i;
    my ($rec) = splice @{ $self->{queue} }, $i, 1;
    $self->_add_history($rec, 'cancelled');
    $self->_notify;
    return 1;
}

# Cancels the current rip and everything in the queue (for example disc removed). $reason goes into the history.
sub abort_all {
    my ($self, $reason) = @_;
    $reason = 'aborted' unless defined $reason && length $reason;
    my @q = splice @{ $self->{queue} };
    $self->_add_history($_, 'cancelled', reason => $reason) for @q;
    my $c = $self->{current};
    if ($c && !$c->{cancel}) {
        $c->{cancel} = 'cancelled';
        $c->{reason} = $reason;
        $c->{job}->kill if $c->{job};
    }
    $self->_notify;
    return scalar(@q) + ($c ? 1 : 0);
}

# LMS shutdown: kill_all does not call callbacks, so we write the history for the current rip and the queue here,
# synchronously (the history is on disk before exit). The queue is recorded as 'cancelled', like the current one.
# Starts nothing new and does not call on_change.
sub shutdown {
    my ($self, $reason) = @_;
    $reason = 'shutdown' unless defined $reason && length $reason;
    my @q = splice @{ $self->{queue} };
    $self->_add_history($_, 'cancelled', reason => $reason) for @q;
    my $c = $self->{current};
    if ($c && !$c->{finished}++) {
        $self->{current} = undef;
        $c->{job} = undef;
        $self->_add_history($c, 'cancelled', reason => $reason);
    }
    return scalar(@q) + ($c ? 1 : 0);
}

# Marker in the rip's tmp folder: after a crash (kill -9) the next start gives the history 'interrupted'.
sub _write_marker {
    my ($self, $rec) = @_;
    my $d = $rec->{disc};
    my $f = _fs($rec->{tmp}) . '/job.json';
    eval {
        open my $fh, '>:raw', $f or die "open: $!\n";
        print {$fh} JSON::PP->new->utf8->canonical->encode({
            id => $rec->{id}, discid => $d->{discid}, artist => $d->{artist}, album => $d->{album}, year => $d->{year},
            profile => $rec->{profile}, started => $rec->{started} // $self->{now}->(),
        }) or die "write: $!\n";
        close $fh or die "close: $!\n";
        1;
    } or warn "Ripper: marker not written: $@";
    return;
}

# At startup: for each leftover with a marker and without a history entry write error/interrupted, then
# delete the leftovers (cleanup_stale). Returns the number of deleted folders.
sub recover_interrupted {
    my ($self, $rips_dir) = @_;
    return 0 unless defined $rips_dir && length $rips_dir;
    my $tmp = _fs("$rips_dir/" . TMP_NAME);
    if (!-l $tmp && -d $tmp && opendir(my $dh, $tmp)) {
        my @kids = sort grep { $_ ne '.' && $_ ne '..' } readdir $dh;
        closedir $dh;
        for my $k (@kids) {
            my $mf = "$tmp/$k/job.json";
            next unless -f $mf;
            my $m = eval { JSON::PP->new->utf8->decode(_slurp($mf)) };
            next unless ref $m eq 'HASH' && defined $m->{id};
            next if grep { defined $_->{id} && $_->{id} eq $m->{id} } @{ $self->{history} };
            $self->_add_history({ id => $m->{id}, profile => $m->{profile},
                disc => { discid => $m->{discid}, artist => $m->{artist}, album => $m->{album}, year => $m->{year} } },
                'error', message => 'interrupted', started => $m->{started});
        }
    }
    return cleanup_stale($rips_dir);
}

# ---------- execution ----------

sub _pump {
    my ($self) = @_;
    return if $self->{current} || $self->{starting};
    local $self->{starting} = 1;
    while (!$self->{current} && @{ $self->{queue} }) {
        my $rec = shift @{ $self->{queue} };
        $self->_start($rec);
    }
    return;
}

sub _start {
    my ($self, $rec) = @_;
    $rec->{started}     //= $self->{now}->();    # start of the rip (a retry without -S does not change it)
    $rec->{percent}       = 0;
    $rec->{track}         = undef;
    $rec->{track_percent} = 0;
    $rec->{done}          = [];
    $rec->{accurip}       = {};
    $rec->{tail}          = [];

    my $free = $self->_free($rec->{rips_dir});
    my $need = needed_bytes($rec->{toc});
    if (defined $free && $free < $need) {
        $self->_add_history($rec, 'error', message => "no_space: needed $need, free $free");
        $self->_notify;
        return;
    }

    my $tmp = _fs($rec->{tmp});
    my $argv = eval {
        File::Path::make_path($tmp, { mode => 0755 });
        die "tmp folder not created\n" unless -d $tmp;
        my $cover;
        if (defined $rec->{cover_src} && -f _fs($rec->{cover_src})) {
            File::Copy::copy(_fs($rec->{cover_src}), "$tmp/cover.jpg") and $cover = "$rec->{tmp}/cover.jpg";
        }
        $rec->{has_cover} = defined $cover ? 1 : 0;
        $self->_write_marker($rec);
        my @c = Plugins::AudioCD::Profiles::rip_argv(
            cyanrip     => $self->{cyanrip},
            disc        => $rec->{disc},
            device      => $rec->{device},
            profile     => $rec->{profile},
            flac_level  => $rec->{flac_level},
            quiet_speed => $rec->{quiet_speed},
            no_speed    => $rec->{no_speed},
            offset      => $rec->{offset},
            out_dir     => $rec->{tmp},
            cover       => $cover,
        );
        push @c, '-Q' if $rec->{eject_after};
        my ($k, $wrap) = replaygain_plan($self->_replaygain_mode, $self->{metaflac});
        push @c, '-K' if $k;
        @c = replaygain_argv($self->{metaflac}, @c) if $wrap;
        # cyanrip refused -S (the drive says it cannot change speed): set it with eject -x instead
        my $speed = Plugins::AudioCD::Profiles::rip_speed($rec->{profile}, $rec->{quiet_speed});
        @c = speed_argv($self->{eject}, $rec->{device}, $speed, !$rec->{eject_after}, @c)
            if $rec->{no_speed} && defined $speed && defined $self->{eject} && length $self->{eject} && defined $rec->{device};
        [@c];
    };
    unless ($argv) {
        $self->_add_history($rec, 'error', message => "preparing: " . ($@ || 'unknown error'));
        $self->_remove_tmp($rec);
        $self->_notify;
        return;
    }

    $self->{current} = $rec;
    my $job = eval {
        $self->{spawn}->(
            argv    => $argv,
            cwd     => _fs($rec->{tmp}),
            umask   => 022,
            on_line => sub { $self->_on_line($rec, $_[0]) },
            on_exit => sub { $self->_on_exit($rec, $_[0]) },
        );
    };
    if (!$job && !$rec->{finished}) {
        my $err = $@ || 'spawn did not return a job';
        $self->_finish($rec, 'error', message => "spawn: $err");
        return;
    }
    $rec->{job} = $job unless $rec->{finished};
    $self->_notify;
    return;
}

sub _on_line {
    my ($self, $rec, $line) = @_;
    return if $rec->{finished};
    push @{ $rec->{tail} }, $line;
    shift @{ $rec->{tail} } while @{ $rec->{tail} } > 8;

    if ($line =~ /\ADriveSpeed: (set|failed)(?: \((.*)\))?\z/) {
        $rec->{speed_set} = $1 eq 'set' ? 1 : 0;
        if ($rec->{speed_set}) {
            warn "Ripper: drive speed set with eject -x" . (defined $2 ? " ($2)" : '') . "\n";
        }
        else {
            warn "Ripper: eject -x could not set the drive speed, the rip runs at full speed: " . ($2 // 'unknown error') . "\n";
        }
        return;
    }
    if ($line =~ /\AReplayGain: (recomputing|done|metaflac failed)(?: \((.*)\))?\z/) {
        $rec->{replaygain} = $1 eq 'recomputing' ? 'running' : $1 eq 'done' ? 'ok' : 'failed';
        if ($rec->{replaygain} eq 'running') {
            $rec->{rg_out} = [];
        }
        elsif ($rec->{replaygain} eq 'failed') {
            my $err = join ' | ', @{ $rec->{rg_out} || [] }, (defined $2 ? $2 : ());
            $rec->{replaygain_error} = length $err ? $err : 'unknown error';
            warn "Ripper: metaflac --add-replay-gain failed: $rec->{replaygain_error}\n";
        }
        return;
    }
    if (($rec->{replaygain} // '') eq 'running') {    # metaflac's own output (stdout and stderr share the pipe)
        push @{ $rec->{rg_out} }, $line;
        shift @{ $rec->{rg_out} } while @{ $rec->{rg_out} } > 5;
        return;
    }
    my $p = Plugins::AudioCD::Profiles::parse_progress($line) or return;
    my $total = scalar @{ $rec->{disc}{tracks} };
    my $changed = 0;
    if (defined $p->{track}) {
        my $pct = int($p->{percent});
        $changed = 1 if !defined $rec->{track} || $rec->{track} != $p->{track} || $rec->{track_percent} != $pct;
        $rec->{track}         = $p->{track};
        $rec->{track_percent} = $pct;
        $rec->{percent}       = int((@{ $rec->{done} } + $p->{percent} / 100) / $total * 100);
        $rec->{percent}       = 99 if $rec->{percent} > 99;
    }
    elsif (defined $p->{done_track}) {
        push @{ $rec->{done} }, $p->{done_track};
        $rec->{last_done}     = $p->{done_track};
        $rec->{track_percent} = 100;
        $rec->{percent}       = int(@{ $rec->{done} } / $total * 100);
        $rec->{percent}       = 99 if $rec->{percent} > 99;
        $changed = 1;
    }
    elsif (defined $p->{accurip}) {
        # Accurip lines arrive after the line of the finished track; they belong to the last one
        # cyanrip reports v1 and v2 separately: a track is accurate if at least one matches
        if (defined $rec->{last_done}) {
            my $cur = $rec->{accurip}{ $rec->{last_done} };
            $rec->{accurip}{ $rec->{last_done} } = $p->{accurip}
                if !defined $cur || $cur eq 'notfound' || $p->{accurip} eq 'match';
        }
        $rec->{accurip_seen}{ $p->{accurip} } = 1;
    }
    $self->_notify if $changed;
    return;
}

sub _on_exit {
    my ($self, $rec, $status) = @_;
    return if $rec->{finished};
    if ($rec->{cancel}) {
        $self->_finish($rec, 'cancelled', defined $rec->{reason} ? (reason => $rec->{reason}) : ());
    }
    elsif ($status != 0 && !$rec->{no_speed} && grep { /does not support changing speeds/i } @{ $rec->{tail} }) {
        # some USB drives do not change speed so cyanrip stops at -S: repeat the same rip without -S
        $rec->{no_speed} = 1;
        if (defined $rec->{device} && $self->{on_no_speed_drive}) {
            eval { $self->{on_no_speed_drive}->($rec->{device}); 1 } or warn "Ripper on_no_speed_drive: $@";
        }
        $self->{current} = undef;
        $rec->{job}      = undef;
        $self->_remove_tmp($rec);
        $self->_start($rec);
        $self->_pump unless $self->{current};    # _start may have given up: the queue must not stall
    }
    elsif ($status == 0) {
        my %res = eval { $self->_collect($rec) };
        if ($@) {
            my $e = $@;
            chomp $e;
            $self->_finish($rec, 'error', message => "moving: $e");
        }
        else {
            $self->_finish($rec, delete $res{result}, %res);
        }
    }
    else {
        $self->_finish($rec, 'error', status => $status, message => join(' | ', @{ $rec->{tail} }));
    }
    return;
}

sub _finish {
    my ($self, $rec, $result, %extra) = @_;
    return if $rec->{finished}++;
    $self->_remove_tmp($rec);
    $self->{current} = undef if $self->{current} && $self->{current} == $rec;
    $rec->{job} = undef;
    $self->_add_history($rec, $result, %extra);
    $self->_notify;
    $self->_pump;
    return;
}

sub _remove_tmp {
    my ($self, $rec) = @_;
    my $tmp = _fs($rec->{tmp});
    File::Path::remove_tree($tmp, { error => \my $err }) if -d $tmp && $tmp =~ m{/\Q@{[ TMP_NAME ]}\E/[^/]+\z};
    return;
}

# File of track $n that cyanrip created (-F '{track}') or undef. cyanrip pads {track} with zeros
# according to the number of tracks on the disc (get_dir_tag_val, 0.9.0 and 0.9.3.1): up to 9 tracks "1.flac", 10-99 "01.flac",
# 100+ "001.flac". Earlier only "1.flac" was looked for, so a rip of a disc with 10+ tracks failed at the end.
sub _track_src {
    my ($dir, $n) = @_;
    for my $name ($n . '.flac', sprintf('%02d.flac', $n), sprintf('%03d.flac', $n)) {
        return "$dir/$name" if -f "$dir/$name";
    }
    return undef;
}

# Files in the folder with the given extension (name bytes), sorted; $ext undef = all files.
# cyanrip: <N>.flac (N zero-padded on discs with 10+ tracks) + one .log and .cue with unicode characters in the name.
sub _glob_files {
    my ($dir, $ext) = @_;
    opendir(my $dh, $dir) or return ();
    my @f = sort grep { $_ ne '.' && $_ ne '..' && -f "$dir/$_" && (!defined $ext || /\.\Q$ext\E\z/i) } readdir $dh;
    closedir $dh;
    return @f;
}

sub _slurp {
    my ($path) = @_;
    open my $fh, '<:raw', $path or die "cannot read $path: $!\n";
    local $/;
    my $t = <$fh>;
    close $fh;
    return $t;
}

# Move within the same file system (tmp is under the rips folder); hook $self->{rename} for tests.
sub _move {
    my ($self, $from, $to) = @_;
    $self->{rename}->($from, $to) or die "cannot move $from: $!\n";
    return 1;
}

# Builds the album in <tmp>/stage, then puts it at the destination with one rename. An error leaves
# nothing except what deletes tmp (and the caller does that); new empty parent folders are removed.
# Returns (result =>, accurip =>, path =>).
sub _collect {
    my ($self, $rec) = @_;
    my $disc = $rec->{disc};
    my $tmp  = _fs($rec->{tmp});
    my @tracks = @{ $disc->{tracks} };

    my %src;
    for my $t (@tracks) {
        $src{ $t->{n} } = _track_src($tmp, $t->{n}) // die "missing $t->{n}.flac\n";
    }

    my $stage = "$tmp/stage";
    mkdir $stage, 0755 or die "cannot create the stage folder: $!\n";

    my (%newname, $log_text);
    $log_text = '';
    for my $t (@tracks) {
        my $name = Plugins::AudioCD::Naming::track_file($disc, $t);
        $newname{ $t->{n} } = $name;
        $self->_move($src{ $t->{n} }, "$stage/" . _fs($name));
    }
    $self->_move("$tmp/cover.jpg", "$stage/cover.jpg") if -f "$tmp/cover.jpg";

    my $album = Plugins::AudioCD::Naming::sanitize($disc->{album});
    my ($log) = _glob_files($tmp, 'log');
    my ($cue) = _glob_files($tmp, 'cue');
    if (defined $log) {
        $log_text = Encode::decode('UTF-8', _slurp("$tmp/$log"));
        $self->_move("$tmp/$log", "$stage/" . _fs("$album.log"));
    }
    if (defined $cue) {
        my $text = _slurp("$tmp/$cue");
        # cyanrip 0.9 writes the whole path of the temp folder in front of the number: FILE "var/.../1.flac"
        $text =~ s{(FILE\s+")(?:[^"]*/)?(\d+)(\.flac")}{
            my ($pre, $n, $post) = ($1, $2, $3);
            defined $newname{ $n + 0 } ? $pre . _fs($newname{ $n + 0 }) . '"' : "$pre$n$post"
        }ge;
        my $out = "$stage/" . _fs("$album.cue");
        open my $fh, '>:raw', $out or die "cannot write $out: $!\n";
        print {$fh} $text;
        close $fh or die "cannot close $out: $!\n";
    }

    # cyanrip creates 0700/0664; Samba and other readers want 0755/0644
    chmod 0644, map { "$stage/$_" } _glob_files($stage);
    chmod 0755, $stage;

    my $base = Plugins::AudioCD::Naming::album_dir($rec->{rips_dir}, $disc, $rec->{folder_name});
    my $sub  = Plugins::AudioCD::Naming::disc_subdir($disc);
    $base .= "/$sub" if length $sub;
    my $dest   = Plugins::AudioCD::Naming::unique_dir($base, sub { -e _fs($_[0]) });
    my $dest_b = _fs($dest);
    (my $parent = $dest_b) =~ s{/[^/]*\z}{};

    my @created;
    my $ok = eval {
        @created = File::Path::make_path($parent, { mode => 0755 });
        chmod 0755, @created;
        die "folder $dest appeared in the meantime\n" if -e $dest_b || -l $dest_b;
        rename $stage, $dest_b or die "cannot put $dest in place: $!\n";
        1;
    };
    unless ($ok) {
        my $e = $@ || 'unknown error';
        rmdir $_ for reverse @created;    # only empty ones, only those this rip created
        die $e;
    }

    my %states = %{ $rec->{accurip} };
    my %seen   = (map { $_ => 1 } values %states);
    $seen{notfound} = 1 if $rec->{accurip_seen}{notfound};
    my $overall = $seen{mismatch} ? 'mismatch' : $seen{match} ? 'match' : $seen{notfound} ? 'notfound' : 'none';
    my $sum = Plugins::AudioCD::Profiles::summary($log_text);
    # The disc is in the AccurateRip database, and no track matches: a classic sign of a wrong drive offset
    # (without a configured offset cyanrip gets -s 0). A partial mismatch is a bad copy, not the offset.
    my $all_bad = %states && !grep { $_ ne 'mismatch' } values %states;
    return (
        result  => $overall eq 'mismatch' ? 'accurip_mismatch' : 'ok',
        ($all_bad ? (note => 'check_offset') : ()),
        path    => $dest,
        accurip => {
            state  => $overall,
            tracks => { %states },
            ok     => $sum->{accurip_ok},
            total  => $sum->{accurip_total},
        },
    );
}

1;
