use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Profiles') }

my $P = 'Plugins::AudioCD::Profiles';
sub rip_argv    { $P->can('rip_argv')->(@_) }
sub parse_prog  { $P->can('parse_progress')->(@_) }
sub summary     { $P->can('summary')->(@_) }

is_deeply(\@Plugins::AudioCD::Profiles::NAMES, [qw(fast balanced secure)], 'NAMES');

my $disc = {
	discid => 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-', cddbid => '6a0a1f09', source => 'musicbrainz',
	release_id => '11111111-1111-1111-1111-111111111111',
	release_group_id => '33333333-3333-3333-3333-333333333333',
	artist => 'Bobby McFerrin', album_artist_id => '44444444-4444-4444-4444-444444444444',
	album => 'The Story: Of Jazz', year => '1991', disc_number => 1, disc_total => 2,
	tracks => [
		{ n => 1, title => 'Moon: Ça va=x', artist => 'Bobby McFerrin',
		  artist_id => '55555555-5555-5555-5555-555555555555',
		  recording_id => '22222222-2222-2222-2222-222222222222' },
		{ n => 2, title => "It's a \\ test", artist => 'Dvořák: Ž' },
	],
};

my %base = (cyanrip => '/usr/bin/cyanrip', device => '/dev/cdrom', flac_level => 5,
	out_dir => '/tmp/out dir', disc => $disc);

sub opt_val {    # value of option $o in argv (the first)
	my ($o, @a) = @_;
	for my $i (0 .. $#a - 1) { return $a[ $i + 1 ] if $a[$i] eq $o }
	return undef;
}
sub has_opt { my ($o, @a) = @_; return scalar grep { $_ eq $o } @a }

# ---- prefix ----
my @f = rip_argv(%base, profile => 'fast');
is_deeply([ @f[ 0 .. 3 ] ], [qw(nice -n 10 ionice)], 'argv starts with nice/ionice') if $f[3] eq 'ionice';
my ($ci) = grep { $f[$_] eq '/usr/bin/cyanrip' } 0 .. $#f;
ok(defined $ci && $ci >= 3, 'cyanrip after the nice prefix');
is_deeply([ @f[ 0 .. 2 ] ], [qw(nice -n 10)], 'nice -n 10');

# ---- common options ----
is(opt_val('-d', @f), '/dev/cdrom', 'device');
is(opt_val('-o', @f), 'flac', 'output flac');
is(opt_val('-D', @f), '/tmp/out dir', 'output folder as one argument');
is(opt_val('-F', @f), '{track}', 'the file name scheme is just the track number');
ok(has_opt('-N', @f), 'no cyanrip MusicBrainz lookup');
ok(!has_opt('-Q', @f), 'no disc eject');
ok(!has_opt('-L', @f), 'flac_level is not passed on (cyanrip always uses the maximum)');
is(opt_val('-s', @f), 0, 'offset 0 when not set (cyanrip requires it)');
is(opt_val('-s', rip_argv(%base, profile => 'fast', offset => 667)), 667, 'offset from the settings');
is(opt_val('-s', rip_argv(%base, profile => 'fast', offset => -6)), -6, 'negative offset');

# ---- profiles ----
is(opt_val('-P', @f), 0, 'fast: paranoia 0');
ok(!has_opt('-S', @f), 'fast: without -S');
ok(!has_opt('-r', @f), 'fast: no retries');

my @b = rip_argv(%base, profile => 'balanced');
ok(!has_opt('-P', @b), 'balanced: default paranoia');
is(opt_val('-r', @b), 1, 'balanced: -r 1');
ok(!has_opt('-S', @b), 'balanced: without -S');

my @s = rip_argv(%base, profile => 'secure');
is(opt_val('-P', @s), 3, 'secure: full paranoia');
is(opt_val('-r', @s), 5, 'secure: -r 5');
is(opt_val('-S', @s), 8, 'secure: -S 8');

for my $p (@Plugins::AudioCD::Profiles::NAMES) {
	is(opt_val('-S', rip_argv(%base, profile => $p, quiet_speed => 4)), 4, "quiet_speed 4 in profile $p");
}
is(opt_val('-S', rip_argv(%base, profile => 'secure', quiet_speed => 4)), 4, 'quiet_speed wins over 8x');

my @u = rip_argv(%base, profile => 'unknown');
is(opt_val('-r', @u), 1, 'unknown profile -> balanced');

# ---- tags ----
my $album_tags = opt_val('-a', @f);
my @tracks_t   = map { $f[$_ + 1] } grep { $f[$_] eq '-t' } 0 .. $#f - 1;
is(scalar @tracks_t, 2, 'one -t for each track');

# split on a ':' that is not escaped and on the first '=' that is not escaped
sub parse_tags {
	my ($s) = @_;
	my @pairs = split /(?<!\\):/, $s;    # (\\: at the end of a value does not work, see the escape test)
	my %h;
	for my $p (@pairs) {
		my ($k, $v) = split /=/, $p, 2;
		$v =~ s/\\(.)/$1/g if defined $v;
		$h{$k} = $v;
	}
	return \%h;
}
my $at = parse_tags($album_tags);
is($at->{album}, 'The Story: Of Jazz', 'album sa ":" (escape)');
is($at->{album_artist}, 'Bobby McFerrin', 'album_artist');
is($at->{date}, '1991', 'date');
is($at->{disc}, 1, 'disc');
is($at->{totaldiscs}, 2, 'totaldiscs');
is($at->{musicbrainz_albumid}, $disc->{release_id}, 'musicbrainz_albumid');
is($at->{musicbrainz_releasegroupid}, $disc->{release_group_id}, 'musicbrainz_releasegroupid');
is($at->{musicbrainz_albumartistid}, $disc->{album_artist_id}, 'musicbrainz_albumartistid');
is($at->{discid}, $disc->{discid}, 'discid (cyanrip name for MUSICBRAINZ_DISCID)');
is($at->{musicbrainz_discid}, $disc->{discid}, 'musicbrainz_discid');

# The first two segments must have a key and must not contain ':' (the cyanrip pre-parser does not know escapes)
like($album_tags, qr/\A[a-z_]+=[^:\\]*:[a-z_]+=[^:\\]*:/, 'album: first two segments without ":" in the value');
like($tracks_t[0], qr/\A1=[a-z_]+=[^:\\]*:[a-z_]+=[^:\\]*:/, 'track: first two segments without ":" in the value');

my ($n1) = $tracks_t[0] =~ /\A(\d+)=/;
is($n1, 1, 'track number in front');
(my $t1 = $tracks_t[0]) =~ s/\A1=//;
my $t1h = parse_tags($t1);
is($t1h->{title}, 'Moon: Ça va=x', 'title with ":", "=" and non-ASCII');
is($t1h->{artist}, 'Bobby McFerrin', 'track artist');
is($t1h->{track}, 1, 'track');
is($t1h->{tracktotal}, 2, 'tracktotal');
is($t1h->{musicbrainz_trackid}, '22222222-2222-2222-2222-222222222222', 'musicbrainz_trackid');
is($t1h->{musicbrainz_artistid}, '55555555-5555-5555-5555-555555555555', 'musicbrainz_artistid');
like($tracks_t[0], qr/title=Moon\\: Ça va\\=x/, 'raw form: \\: and \\= escape');

(my $t2 = $tracks_t[1]) =~ s/\A2=//;
like($t2, qr/title=It\\'s a \\\\ test/, 'apostrophe and backslash escaped');
like($t2, qr/artist=Dvořák\\: Ž/, 'artist with ":"');
unlike($t2, qr/musicbrainz_trackid/, 'without recording_id there is no musicbrainz_trackid');

# Without MB ids there are no such keys
my %gen = (%base, profile => 'fast', disc => { discid => 'x' x 28, artist => 'A', album => 'B', year => '',
	disc_number => 1, disc_total => 1, tracks => [ { n => 1, title => 'T', artist => 'A' } ] });
my @g = rip_argv(%gen);
unlike(opt_val('-a', @g), qr/musicbrainz_albumid|musicbrainz_releasegroupid|date=/, 'without ids and year there are no empty keys');
ok(!has_opt('-c', @g), 'one disc -> without -c');
is(opt_val('-c', @f), '1/2', 'several discs -> -c disc/total');

# cover / release id
ok(!has_opt('-C', @f), 'without a cover there is no -C');
is(opt_val('-C', rip_argv(%base, profile => 'fast', cover => '/tmp/c.jpg')), 'Front=/tmp/c.jpg', 'cover Front=path');
ok(!has_opt('-R', rip_argv(%base, profile => 'fast', release_id => 'abc')), 'release_id does not go into -R (conflicts with -N)');

# ---- parse_progress ----
{
	open my $fh, '<:encoding(UTF-8)', 't/fixtures/cyanrip-output.txt' or BAIL_OUT("fixture: $!");
	local $/;
	my $raw = <$fh>;
	close $fh;
	my @lines = split /[\r\n]+/, $raw;
	my @pct   = map { $_->{percent} } grep { ref $_ && defined $_->{percent} } map { parse_prog($_) } @lines;
	cmp_ok(scalar @pct, '>', 10, 'the fixture contains progress lines');
	my $mono = 1;
	for my $i (1 .. $#pct) { $mono = 0 if $pct[$i] < $pct[ $i - 1 ] }
	ok($mono, 'percentages grow');
	cmp_ok($pct[-1], '>=', 99, 'last percentage close to 100');
	my @ev   = grep { defined } map { parse_prog($_) } @lines;
	my @done = grep { defined $_->{done_track} } @ev;
	is_deeply(\@done, [ { done_track => 1 } ], 'finished track 1 recognized');
	my @acc = grep { defined $_->{accurip} } @ev;
	is_deeply([ map { $_->{accurip} } @acc ], [qw(mismatch mismatch)], 'accurip v1 and v2 lines (not confirmed)');
}
# Real cyanrip output with the correct offset (+6, ASUS SDRW-08U7M-U), tracks 1-2: AccurateRip match.
# Disc: Enigma "The Cross of Changes" (the metadata in -a/-t was the fake "AR test"; the DiscID line shows our -a tag).
{
	open my $fh, '<:encoding(UTF-8)', 't/fixtures/cyanrip-output-ar-match.txt' or BAIL_OUT("fixture: $!");
	my @lines = map { s/\r?\n\z//r } <$fh>;
	close $fh;
	my @ev = grep { defined } map { parse_prog($_) } @lines;
	is_deeply([ map { $_->{done_track} } grep { defined $_->{done_track} } @ev ], [ 1, 2 ], 'real match: tracks 1 and 2');
	is_deeply([ map { $_->{accurip} } grep { defined $_->{accurip} } @ev ], [qw(match match match match)], 'real match: v1 and v2 for both tracks');
	is_deeply(parse_prog('    Accurip v1:  CB46B521 (accurately ripped, confidence 197)'), { accurip => 'match' }, 'accurip match (real line)');
	my $s = summary(join "\n", @lines);
	is($s->{accurip_ok}, 2, 'real match: summary accurip_ok');
	is($s->{accurip_total}, 9, 'real match: summary accurip_total');
	is($s->{tracks_total}, 2, 'real match: "Tracks to rip:  1, 2" -> 2');
	is($s->{tracks_ok}, 2, 'real match: tracks_ok');
}
is_deeply(parse_prog('  Accurip:       disc not found in database'), { accurip => 'notfound' }, 'accurip notfound');
is(parse_prog('    Accurip 450: 6B879E77 (not found)'), undef, 'Accurip 450 is not counted');
is(parse_prog('  Accurip:       disc found in database (max confidence: 15)'), undef, 'the accurip header is skipped');
is_deeply(parse_prog('Ripping and encoding track 3, progress - 42.50%, ETA - 12s   '),
	{ track => 3, percent => 42.5 }, 'parse_progress progress line');
is(parse_prog('Opening drive...'), undef, 'unknown line -> undef');
is(parse_prog(''), undef, 'empty line -> undef');

# ---- summary ----
{
	open my $fh, '<:encoding(UTF-8)', 't/fixtures/cyanrip-log.txt' or BAIL_OUT("fixture: $!");
	local $/;
	my $log = <$fh>;
	close $fh;
	my $s = summary($log);
	is($s->{tracks_total}, 1, 'summary: tracks_total');
	is($s->{tracks_ok}, 1, 'summary: tracks_ok');
	is($s->{accurip_total}, 9, 'summary: accurip_total (cyanrip counts all tracks of the disc)');
	is($s->{accurip_ok}, 0, 'summary: accurip_ok (fast profile, the track is not confirmed)');
}
is_deeply(summary("Disc tracks:    9\nTracks to rip:  all\nTrack 1 ripped and encoded successfully!\nTrack 2 ripped and encoded successfully!\nTrack 3 failed to rip\nTracks ripped accurately: 8/9\n"),
	{ tracks_ok => 2, tracks_total => 9, accurip_ok => 8, accurip_total => 9 }, 'summary: all tracks');
is_deeply(summary(''), { tracks_ok => 0, tracks_total => 0, accurip_ok => 0, accurip_total => 0 }, 'summary of an empty log');
is_deeply(summary(undef), { tracks_ok => 0, tracks_total => 0, accurip_ok => 0, accurip_total => 0 }, 'summary undef');

done_testing;
