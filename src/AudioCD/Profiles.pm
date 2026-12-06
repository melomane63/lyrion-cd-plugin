package Plugins::AudioCD::Profiles;

# cyanrip: arguments per quality profile, progress parsing and log summary.
# Pure Perl, no Slim dependencies. Checked against cyanrip 0.9.0 (Ubuntu package 0.9.2);
# for the options used see tests/fixtures/cyanrip-help.txt.

use strict;
use warnings;
use utf8;

use Plugins::AudioCD::Jobs;

our @NAMES = qw(fast balanced secure);

# paranoia: undef = default (cyanrip: max), retries: undef = cyanrip default
# speed: undef = without -S
my %PROFILE = (
	fast     => { paranoia => 0,     retries => undef, speed => undef },
	balanced => { paranoia => undef, retries => 1,     speed => undef },
	secure   => { paranoia => 3,     retries => 5,     speed => 8 },
);

# Value in cyanrip -a/-t syntax. The cyanrip pre-parser does not know about escapes,
# but the character parser itself (av_dict) does: \ : = ' are escaped with a backslash.
sub _esc {
	my ($v) = @_;
	$v = '' unless defined $v;
	$v =~ s/[\x00-\x1f\x7f]+/ /g;
	$v =~ s/([\\:='])/\\$1/g;
	utf8::upgrade($v);    # Jobs encodes to UTF-8 only strings with the utf8 flag
	return $v;
}

# List of key=value pairs -> "k=v:k=v"; empty values are left out.
# The cyanrip pre-parser splits on EVERY ':' (escaped ones too) and looks for '=' in the first two segments;
# so the first two pairs must be safe (no ':' in the value) and always present.
sub _pairs {
	my (@kv) = @_;
	my @out;
	while (@kv) {
		my ($k, $v) = splice @kv, 0, 2;
		next unless defined $v && $v ne '';
		push @out, "$k=" . _esc($v);
	}
	return join ':', @out;
}

sub _album_tags {
	my ($disc, $total) = @_;
	my $dn = $disc->{disc_number} || 1;
	my $dt = $disc->{disc_total}  || 1;
	return _pairs(
		media_type                 => 'CD',
		discid                     => $disc->{discid},
		album                      => $disc->{album},
		album_artist               => $disc->{artist},
		date                       => $disc->{year},
		disc                       => $dn,
		totaldiscs                 => $dt,
		disctotal                  => $dt,
		musicbrainz_discid         => $disc->{discid},
		musicbrainz_albumid        => $disc->{release_id},
		musicbrainz_releasegroupid => $disc->{release_group_id},
		musicbrainz_albumartistid  => $disc->{album_artist_id},
	);
}

sub _track_tags {
	my ($t, $total) = @_;
	return $t->{n} . '=' . _pairs(
		track                => $t->{n},
		tracktotal           => $total,
		title                => $t->{title},
		artist               => $t->{artist},
		musicbrainz_trackid  => $t->{recording_id},
		musicbrainz_artistid => $t->{artist_id},
	);
}

# rip_speed($profile, $quiet_speed) -> read speed for the rip, or undef (no limit)
sub rip_speed {
	my ($profile, $quiet) = @_;
	my $p = $PROFILE{ $profile // '' } || $PROFILE{balanced};
	return defined $quiet ? $quiet : $p->{speed};
}

sub rip_argv {
	my (%a) = @_;
	my $name = exists $PROFILE{ $a{profile} // '' } ? $a{profile} : 'balanced';
	my $p    = $PROFILE{$name};
	my $disc = $a{disc} || {};

	my @c = ($a{cyanrip} || 'cyanrip', '-N');    # -N: no cyanrip MusicBrainz lookup, we provide the metadata
	push @c, '-s', defined $a{offset} ? $a{offset} : 0;    # cyanrip refuses to run without -s
	push @c, '-d', $a{device} if defined $a{device};
	push @c, '-P', $p->{paranoia} if defined $p->{paranoia};
	push @c, '-r', $p->{retries} if defined $p->{retries};
	my $speed = $a{no_speed} ? undef : rip_speed($name, $a{quiet_speed});
	push @c, '-S', $speed if defined $speed;
	push @c, '-o', 'flac';    # flac_level is not passed on: cyanrip flac always uses maximum compression
	push @c, '-D', $a{out_dir}, '-F', '{track}';    # <out_dir>/<N>.flac, log and cue in the same folder
	push @c, '-c', ($disc->{disc_number} || 1) . '/' . $disc->{disc_total}
		if ($disc->{disc_total} || 1) > 1;
	push @c, '-C', 'Front=' . $a{cover} if defined $a{cover} && $a{cover} ne '';

	my @tracks = @{ $disc->{tracks} || [] };
	push @c, '-a', _album_tags($disc);
	push @c, '-t', _track_tags($_, scalar @tracks) for @tracks;

	return Plugins::AudioCD::Jobs::low_prio(@c);
}

# One line of cyanrip output (split on \r and \n):
#   "Ripping and encoding track 3, progress - 42.50%, ETA - 12s"  -> { track, percent }
#   "Track 3 ripped and encoded successfully!"                    -> { done_track }
#   "Accurip v1/v2: XXXX (accurately ripped, ...)"                -> { accurip => 'match' }
#   "Accurip v1/v2: XXXX (not found, ...)"                        -> { accurip => 'mismatch' }
#   "Accurip:  disc not found in database"                        -> { accurip => 'notfound' }
# Accurip lines arrive in the summary AFTER the line of the finished track; they belong to the last done_track.
sub parse_progress {
	my ($line) = @_;
	return undef unless defined $line;
	if ($line =~ /Ripping and encoding track (\d+), progress - ([\d.]+)%/) {
		return { track => $1 + 0, percent => $2 + 0 };
	}
	if ($line =~ /\bTrack (\d+) ripped and encoded successfully/) {
		return { done_track => $1 + 0 };
	}
	if ($line =~ /Accurip:\s+disc not found in database/i) {
		return { accurip => 'notfound' };
	}
	if ($line =~ /Accurip v[12]:\s+\S+\s+\((.*)\)/i) {
		return { accurip => ($1 =~ /^accurately ripped/i ? 'match' : 'mismatch') };
	}
	return undef;
}

sub summary {
	my ($log) = @_;
	my %s = (tracks_ok => 0, tracks_total => 0, accurip_ok => 0, accurip_total => 0);
	return \%s unless defined $log && length $log;

	my $all_tracks;
	# "Tracks to rip:  1, 2" is the list of selected tracks (-l); "all" = all tracks of the disc
	if ($log =~ /^Tracks to rip:\s+(\d+(?:\s*,\s*\d+)*)\s*$/m) {
		my @l = split /\s*,\s*/, $1;
		$s{tracks_total} = scalar @l;
	}
	$all_tracks = $1 + 0 if $log =~ /^Disc tracks:\s+(\d+)\s*$/m;
	$s{tracks_total} = $all_tracks || 0 if $log =~ /^Tracks to rip:\s+all\s*$/m;
	$s{tracks_ok} = () = $log =~ /^Track \d+ ripped and encoded successfully/mg;
	if ($log =~ /^Tracks ripped accurately:\s+(\d+)\/(\d+)/m) {
		($s{accurip_ok}, $s{accurip_total}) = ($1 + 0, $2 + 0);
	}
	return \%s;
}

1;
