use strict;
use warnings;
use utf8;
use Test::More;
use File::Basename qw(dirname);
use JSON::PP ();
use Encode ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Metadata::Lookup') }

my $L   = 'Plugins::AudioCD::Metadata::Lookup';
my $dir = dirname($0) . '/fixtures';

sub slurp {
	my ($name) = @_;
	open my $fh, '<:raw', "$dir/$name" or die "$name: $!";
	local $/;
	return scalar <$fh>;
}

my $toc = JSON::PP->new->utf8->decode(slurp('real-disc-toc.json'))->{toc};

# Fake world: $routes { mb => [status, body]|'err', query => ..., read => ..., cdinfo => text }
sub world {
	my (%r) = @_;
	my $w = { urls => [], mb_times => [], clock => 100, delays => [], argv => [] };
	$w->{http_get} = sub {
		my ($url, $ok, $err) = @_;
		push @{ $w->{urls} }, $url;
		my $key = $url =~ m{musicbrainz\.org} ? 'mb' : $url =~ /cmd=cddb\+query/ ? 'query' : $url =~ /cmd=cddb\+read/ ? 'read' : 'other';
		push @{ $w->{mb_times} }, $w->{clock} if $key eq 'mb';
		my $v = $r{$key};
		return $err->('network') if !defined $v || $v eq 'err';
		$ok->($v->[1], $v->[0]);
	};
	# The limiter (<= 1 s) runs right away while moving the clock; watchdogs (10 s, 60 s) wait in $w->{pending}.
	$w->{pending} = [];
	$w->{timer} = sub {
		my ($s, $cb) = @_;
		if ($s <= 1) { push @{ $w->{delays} }, $s; $w->{clock} += $s; $cb->() }
		else         { push @{ $w->{pending} }, [ $s, $cb ] }
	};
	$w->{now}   = sub { $w->{clock} };
	$w->{run_cmd} = sub { my ($argv, $cb) = @_; $w->{argv} = $argv; $cb->($r{cdinfo}) };
	$w->{lookup} = $L->can('new')->($L,
		http_get => $w->{http_get}, run_cmd => $w->{run_cmd}, timer => $w->{timer}, now => $w->{now},
		version => '0.1.0', device => '/dev/cdrom');
	return $w;
}

sub run {
	my ($w) = @_;
	my ($res, $n) = (undef, 0);
	$w->{lookup}->lookup($toc, sub { $res = $_[0]; $n++ });
	$w->{count} = $n;
	is($n, 1, 'callback exactly once') unless $w->{no_count_check};
	return $res;
}

# --- generic_disc / fill_lengths ---
{
	my $d = $L->can('generic_disc')->($toc);
	is($d->{source}, 'generic', 'generic: source');
	is(scalar @{ $d->{tracks} }, 9, 'generic: 9 tracks');
	is($d->{tracks}[0]{title}, 'Track 1', 'generic: Track 1');
	is($d->{tracks}[8]{title}, 'Track 9', 'generic: Track 9');
	is($d->{artist}, 'Unknown Artist', 'generic: artist');
	is($d->{album}, 'Audio CD', 'generic: album');
	is($d->{tracks}[0]{length}, 292, 'generic: length from the TOC (21913/75)');

	my $disc = { tracks => [ { n => 1, length => undef }, { n => 2, length => 5 } ] };
	$L->can('fill_lengths')->($disc, $toc);
	is($disc->{tracks}[0]{length}, 292, 'fill_lengths: filled in');
	is($disc->{tracks}[1]{length}, 5, 'fill_lengths: an existing one stays');
}

# --- MusicBrainz fuzzy + GnuDB preselection (real disc) ---
{
	my $w = world(
		mb    => [ 200, slurp('mb-fuzzy-real.json') ],
		query => [ 200, slurp('gnudb-query-210.txt') ],
		read  => [ 200, slurp('gnudb-read.txt') ],
	);
	my $r = run($w);
	is($r->{disc}{source}, 'musicbrainz', 'fuzzy: source musicbrainz');
	is(scalar @{ $r->{candidates} }, 4, 'fuzzy: 4 candidates');
	is($r->{candidates}[ $r->{selected} ]{title}, 'The Story of Jazz', 'fuzzy: The Story of Jazz preselected');
	is($r->{selected}, 2, 'fuzzy: index 2');
	is($r->{fuzzy}, 1, 'fuzzy: result.fuzzy');
	ok((!grep { !$_->{fuzzy} } @{ $r->{candidates} }), 'fuzzy: every candidate fuzzy');
	is($r->{disc}{tracks}[0]{length}, 292, 'fuzzy: length filled in');
	is($r->{discid}, 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-', 'fuzzy: discid');
	is($r->{cddbid}, '6a0a1f09', 'fuzzy: cddbid');
	is($r->{disc}{discid}, $r->{discid}, 'disc carries the discid');
	like($r->{cover_urls}[0], qr{^https://coverartarchive\.org/release/}, 'cover_urls filled in');
	is(scalar(grep { /cddb\+query/ } @{ $w->{urls} }), 1, 'fuzzy: one GnuDB query');
}

# --- preselection: upper/lower case, accents, spaces ---
{
	my $read = Encode::decode('UTF-8', slurp('gnudb-read.txt'));
	$read =~ s{^DTITLE=.*$}{DTITLE=Bobby McFerrin /   THE  Story of J\x{e0}zz  }m;
	my $w = world(
		mb    => [ 200, slurp('mb-fuzzy-real.json') ],
		query => [ 200, slurp('gnudb-query-210.txt') ],
		read  => [ 200, Encode::encode('UTF-8', $read) ],
	);
	my $r = run($w);
	is($r->{selected}, 2, 'preselection: accents/upper case/spaces');
}

# --- fuzzy, GnuDB fails -> index 0 ---
{
	my $w = world(mb => [ 200, slurp('mb-fuzzy-real.json') ], query => [ 200, slurp('gnudb-query-202.txt') ]);
	my $r = run($w);
	is($r->{selected}, 0, 'fuzzy without GnuDB: index 0');
	is($r->{fuzzy}, 1, 'fuzzy without GnuDB: still fuzzy');
}

# --- exact match: without GnuDB, fuzzy 0 ---
{
	# a fixture with the exact ID: using mb-single with its TOC is not available, so we check
	# via the parser: we build a body with the exact ID of the real disc from the fuzzy fixture.
	my $body = JSON::PP->new->utf8->decode(slurp('mb-fuzzy-real.json'));
	push @{ $body->{releases}[2]{media}[0]{discs} }, { id => 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-' };
	my $w = world(mb => [ 200, JSON::PP->new->utf8->encode($body) ]);
	my $r = run($w);
	is($r->{disc}{source}, 'musicbrainz', 'exact: musicbrainz');
	is($r->{fuzzy}, 0, 'exact: not fuzzy');
	is($r->{selected}, 0, 'exact: index 0');
	ok(!(grep { /cddb/ } @{ $w->{urls} }), 'exact: GnuDB is not asked');
	ok(!$r->{candidates}[0]{fuzzy}, 'exact: the candidate is not fuzzy');
}

# --- MB 404 + GnuDB 200 ---
{
	my $w = world(mb => [ 404, slurp('mb-notfound.json') ], query => [ 200, slurp('gnudb-query-210.txt') ], read => [ 200, slurp('gnudb-read.txt') ]);
	my $r = run($w);
	is($r->{disc}{source}, 'gnudb', 'MB 404 + GnuDB -> gnudb');
	is($r->{disc}{album}, 'The Story of Jazz', 'gnudb album');
	is($r->{disc}{artist}, 'Bobby McFerrin', 'gnudb artist');
	is($r->{disc}{tracks}[0]{length}, 292, 'gnudb: length filled in');
	is($r->{disc}{discid}, 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-', 'gnudb: discid');
	is($r->{fuzzy}, 0, 'gnudb: not fuzzy');
}

# --- (1) UTF-8 bytes from GnuDB are decoded ---
{
	my $w = world(mb => 'err', query => [ 200, slurp('gnudb-query-200.txt') ], read => [ 200, slurp('gnudb-read-utf8.txt') ]);
	my $r = run($w);
	is($r->{disc}{source}, 'gnudb', 'utf8: gnudb');
	ok(utf8::is_utf8($r->{disc}{album}) && $r->{disc}{album} =~ /[^\x00-\x7f]/, 'utf8: album decoded to characters');
	is($r->{disc}{album}, 'Sigue la l' . "\x{ed}" . 'nea morada', 'utf8: exact title');
}

# --- (2) GnuDB read with an error (empty disc) -> miss, goes on ---
{
	my $w = world(mb => 'err', query => [ 200, slurp('gnudb-query-210.txt') ], read => [ 200, "401 Specified CDDB entry not found.\n" ],
		cdinfo => slurp('cdinfo-cdtext.txt'));
	my $r = run($w);
	is($r->{disc}{source}, 'cdtext', 'garbage read -> CD-Text');
}

# --- MB and GnuDB error + CD-Text ---
{
	my $w = world(mb => 'err', query => 'err', cdinfo => slurp('cdinfo-cdtext.txt'));
	my $r = run($w);
	is($r->{disc}{source}, 'cdtext', 'CD-Text');
	is($r->{disc}{tracks}[0]{length}, 292, 'cdtext: length');
	is($w->{argv}[0], 'nice', 'cd-info goes through nice');
	ok((grep { $_ eq '/dev/cdrom' } @{ $w->{argv} }), 'cd-info gets the device');
}

# --- offline: without MusicBrainz and GnuDB, only CD-Text or generic ---
{
	my $w = world(mb => [ 200, slurp('mb-fuzzy-real.json') ], query => [ 200, slurp('gnudb-query-200.txt') ],
		read => [ 200, slurp('gnudb-read.txt') ], cdinfo => slurp('cdinfo-cdtext.txt'));
	my ($res, $n) = (undef, 0);
	$w->{lookup}->lookup($toc, sub { $res = $_[0]; $n++ }, offline => 1);
	is($n, 1, 'offline: callback exactly once');
	is(scalar @{ $w->{urls} }, 0, 'offline: no HTTP requests');
	is($res->{disc}{source}, 'cdtext', 'offline: CD-Text');

	$w = world(mb => [ 200, slurp('mb-fuzzy-real.json') ], cdinfo => slurp('cdinfo-none.txt'));
	($res, $n) = (undef, 0);
	$w->{lookup}->lookup($toc, sub { $res = $_[0]; $n++ }, offline => 1);
	is(scalar @{ $w->{urls} }, 0, 'offline without CD-Text: no HTTP requests');
	is($res->{disc}{source}, 'generic', 'offline without CD-Text: generic');
}

# --- (3) fuzzy with exactly one candidate ---
{
	my $body = JSON::PP->new->utf8->decode(slurp('mb-fuzzy-real.json'));
	$body->{releases} = [ $body->{releases}[0] ];
	my $w = world(mb => [ 200, JSON::PP->new->utf8->encode($body) ]);
	my $r = run($w);
	is($r->{disc}{source}, 'musicbrainz', 'fuzzy 1: musicbrainz');
	is($r->{fuzzy}, 1, 'fuzzy 1: result.fuzzy');
	is($r->{candidates}[0]{fuzzy}, 1, 'fuzzy 1: candidate.fuzzy');
	ok(!(grep { /cddb/ } @{ $w->{urls} }), 'fuzzy 1: GnuDB is not asked');
}

# --- (1) a parser that dies -> next source, callback once ---
{
	no warnings 'redefine';
	local *Plugins::AudioCD::Metadata::MusicBrainz::parse_releases = sub { die "boom
" };
	my $w = world(mb => [ 200, slurp('mb-fuzzy-real.json') ], query => [ 200, slurp('gnudb-query-210.txt') ], read => [ 200, slurp('gnudb-read.txt') ]);
	my $r = run($w);
	is($r->{disc}{source}, 'gnudb', 'MB parser dies -> GnuDB');
}
{
	no warnings 'redefine';
	local *Plugins::AudioCD::Metadata::GnuDB::parse_read = sub { die "boom
" };
	my $w = world(mb => 'err', query => [ 200, slurp('gnudb-query-210.txt') ], read => [ 200, slurp('gnudb-read.txt') ], cdinfo => slurp('cdinfo-cdtext.txt'));
	my $r = run($w);
	is($r->{disc}{source}, 'cdtext', 'GnuDB parser dies -> CD-Text');
}
{
	no warnings 'redefine';
	local *Plugins::AudioCD::Metadata::CdText::parse = sub { die "boom
" };
	my $w = world(mb => 'err', query => 'err', cdinfo => slurp('cdinfo-cdtext.txt'));
	my $r = run($w);
	is($r->{disc}{source}, 'generic', 'CD-Text parser dies -> generic');
}
{
	no warnings 'redefine';
	local *Plugins::AudioCD::Metadata::MusicBrainz::cover_urls = sub { die "boom
" };
	my $w = world(mb => [ 200, slurp('mb-fuzzy-real.json') ], query => [ 200, slurp('gnudb-query-210.txt') ], read => [ 200, slurp('gnudb-read.txt') ]);
	my $r = run($w);
	is($r->{disc}{source}, 'gnudb', 'building the MB result dies -> GnuDB');
}

# --- (1) a getter that calls both ok and err -> exactly one callback ---
{
	my $w = world(mb => [ 200, slurp('mb-fuzzy-real.json') ], query => [ 200, slurp('gnudb-query-210.txt') ], read => [ 200, slurp('gnudb-read.txt') ]);
	my $inner = $w->{http_get};
	my $lk = $L->can('new')->($L, http_get => sub {
			my ($url, $ok, $err) = @_;
			$inner->($url, $ok, $err);
			$err->('late error');
			$ok->('', 200);
		}, timer => $w->{timer}, now => $w->{now}, run_cmd => $w->{run_cmd});
	my ($res, $n) = (undef, 0);
	$lk->lookup($toc, sub { $res = $_[0]; $n++ });
	is($n, 1, 'ok+err: exactly one callback');
	is($res->{candidates}[ $res->{selected} ]{title}, 'The Story of Jazz', 'ok+err: the first answer wins');
}

# --- (2) watchdog: a run_cmd that never answers ---
{
	my $w = world(mb => 'err', query => 'err');
	my $lk = $L->can('new')->($L, http_get => $w->{http_get}, timer => $w->{timer}, now => $w->{now},
		run_cmd => sub { $w->{hung_cb} = $_[1] });
	my ($res, $n) = (undef, 0);
	$lk->lookup($toc, sub { $res = $_[0]; $n++ });
	is($n, 0, 'hung: no result yet');
	my ($wd) = grep { $_->[0] == 10 } @{ $w->{pending} };
	ok($wd, 'hung: there is a 10 s watchdog');
	$wd->[1]->();
	is($n, 1, 'hung: the watchdog finishes the lookup');
	is($res->{disc}{source}, 'generic', 'hung: generic');
	$w->{hung_cb}->(slurp('cdinfo-cdtext.txt'));
	$_->[1]->() for @{ $w->{pending} };
	is($n, 1, 'hung: late results are ignored');
}

# --- (2) overall watchdog of 60 s ---
{
	my $w = world(mb => 'err');
	my $lk = $L->can('new')->($L,
		http_get => sub { my ($u, $ok, $err) = @_; $w->{stuck} = $ok if $u =~ /cmd=cddb\+query/; $err->('x') if $u =~ /musicbrainz/ },
		timer => $w->{timer}, now => $w->{now}, run_cmd => $w->{run_cmd});
	my ($res, $n) = (undef, 0);
	$lk->lookup($toc, sub { $res = $_[0]; $n++ });
	is($n, 0, 'overall: GnuDB hangs');
	my ($wd) = grep { $_->[0] == 60 } @{ $w->{pending} };
	ok($wd, 'overall: there is a 60 s watchdog');
	$wd->[1]->();
	is($n, 1, 'overall: finished');
	is($res->{disc}{source}, 'generic', 'overall: generic');
	$w->{stuck}->(slurp('gnudb-query-210.txt'), 200);
	is($n, 1, 'overall: a late answer ignored');
}

# --- everything empty -> generic ---
{
	my $w = world(mb => [ 404, slurp('mb-notfound.json') ], query => [ 200, slurp('gnudb-query-202.txt') ], cdinfo => slurp('cdinfo-none.txt'));
	my $r = run($w);
	is($r->{disc}{source}, 'generic', 'generic fallback');
	is(scalar @{ $r->{disc}{tracks} }, 9, 'generic: 9 tracks');
	is_deeply([ map { $_->{title} } @{ $r->{disc}{tracks} } ], [ map { "Track $_" } 1 .. 9 ], 'Track 1..9');
	is($r->{selected}, 0, 'generic: selected 0');
}

# --- rate limit: two consecutive lookups ---
{
	my $w = world(mb => [ 200, slurp('mb-fuzzy-real.json') ], query => [ 202, "202 No match\n" ]);
	run($w);
	run($w);
	is(scalar @{ $w->{mb_times} }, 2, 'two MB requests');
	cmp_ok($w->{mb_times}[1] - $w->{mb_times}[0], '>=', 1, 'MB requests at least 1 s apart');
	cmp_ok($w->{delays}[0], '>=', 1, 'the second request scheduled by a timer');
}

# --- privacy: URLs contain only discid/toc/cddb and a static hello ---
{
	my $w = world(mb => [ 200, slurp('mb-fuzzy-real.json') ], query => [ 200, slurp('gnudb-query-210.txt') ], read => [ 200, slurp('gnudb-read.txt') ]);
	run($w);
	ok(scalar @{ $w->{urls} } >= 3, 'there are URLs');
	for my $u (@{ $w->{urls} }) {
		if ($u =~ m{^https://musicbrainz\.org/ws/2/discid/[A-Za-z0-9._-]{28}\?toc=[0-9+]+&inc=[a-z+-]+&fmt=json$}) { pass("MB URL clean: $u") }
		elsif ($u =~ m{^https://gnudb\.gnudb\.org/~cddb/cddb\.cgi\?cmd=cddb\+(query|read)\+[0-9a-z+]+&hello=nas963\+gmail\.com\+AudioCD-for-Lyrion-Music-Server\+0\.1\.0&proto=6$}) { pass("GnuDB URL clean: $u") }
		else { fail("unexpected URL: $u") }
	}
}

# --- GnuDB rejects the client (not registered yet): miss, no read, CD-Text next, warning logged once ---
{
	my $w = world(mb => [ 404, '{}' ], query => [ 200, slurp('gnudb-query-unregistered.txt') ], read => [ 200, slurp('gnudb-read.txt') ],
		cdinfo => slurp('cdinfo-cdtext.txt'));
	my @logged;
	$w->{lookup} = $L->can('new')->($L, http_get => $w->{http_get}, run_cmd => $w->{run_cmd},
		timer => $w->{timer}, now => $w->{now}, version => '0.1.0', device => '/dev/cdrom', log => sub { push @logged, [@_] });
	my $r = run($w);
	is($r->{disc}{source}, 'cdtext', 'GnuDB rejected -> CD-Text');
	ok(!(grep { /cmd=cddb\+read/ } @{ $w->{urls} }), 'GnuDB rejected: no read request');
	is(scalar @logged, 1, 'GnuDB rejected: one log line');
	is($logged[0][0], 'warn', 'GnuDB rejected: logged as warn');
	like($logged[0][1], qr/GnuDB/, 'GnuDB rejected: message names GnuDB');
	run($w);
	is(scalar @logged, 1, 'GnuDB rejected: logged only once per server run');
}

# --- device as a code ref: read on every lookup (the pref changes without a restart) ---
{
	my $dev = '/dev/sr0';
	my $w = world(mb => 'err', query => 'err', cdinfo => slurp('cdinfo-cdtext.txt'));
	$w->{lookup} = $L->can('new')->($L, http_get => $w->{http_get}, run_cmd => $w->{run_cmd},
		timer => $w->{timer}, now => $w->{now}, version => '0.1.0', device => sub { $dev });
	run($w);
	ok((grep { $_ eq '/dev/sr0' } @{ $w->{argv} }), 'device code ref: /dev/sr0');
	$dev = '/dev/sr1';
	run($w);
	ok((grep { $_ eq '/dev/sr1' } @{ $w->{argv} }), 'device code ref: a pref change applies right away');
	ok(!(grep { ref } @{ $w->{argv} }), 'no references in argv');
}

# --- MusicBrainz busy (503): retried after a delay, then MusicBrainz data; 404 and network errors are not retried ---
sub mb_seq_world {
	my (@answers) = @_;    # per MB request: [status, body] (ok) or 'msg' (err)
	my $w = world(query => [ 200, slurp('gnudb-query-210.txt') ], read => [ 200, slurp('gnudb-read.txt') ]);
	$w->{mb_n} = 0;
	my $inner = $w->{http_get};
	$w->{lookup} = $L->can('new')->($L, run_cmd => $w->{run_cmd}, timer => $w->{timer}, now => $w->{now},
		http_get => sub {
			my ($url, $ok, $err) = @_;
			return $inner->(@_) unless $url =~ m{musicbrainz\.org};
			push @{ $w->{urls} }, $url;
			my $a = $answers[ $w->{mb_n}++ ] // '404 Not Found';
			return ref $a ? $ok->($a->[1], $a->[0]) : $err->($a);
		});
	return $w;
}
sub fire_retries {    # runs the pending retry timers (3 s), not the watchdogs
	my ($w) = @_;
	while (my ($i) = grep { $w->{pending}[$_][0] < 10 } 0 .. $#{ $w->{pending} }) {
		my ($t) = splice @{ $w->{pending} }, $i, 1;
		$t->[1]->();
	}
}
{
	my $w = mb_seq_world('503 Service Temporarily Unavailable', [ 200, slurp('mb-fuzzy-real.json') ]);
	my ($res, $n) = (undef, 0);
	$w->{lookup}->lookup($toc, sub { $res = $_[0]; $n++ });
	is($n, 0, '503: no result yet, a retry is waiting');
	fire_retries($w);
	is($n, 1, '503 then 200: exactly one callback');
	is($w->{mb_n}, 2, '503 then 200: two MusicBrainz requests');
	is($res->{disc}{source}, 'musicbrainz', '503 then 200: MusicBrainz data');
}
{
	my $w = mb_seq_world(('503 Service Unavailable') x 5);
	my ($res, $n) = (undef, 0);
	$w->{lookup}->lookup($toc, sub { $res = $_[0]; $n++ });
	fire_retries($w);
	is($w->{mb_n}, 3, 'always 503: 1 + 2 retries');
	is($n, 1, 'always 503: exactly one callback');
	is($res->{disc}{source}, 'gnudb', 'always 503: then GnuDB');
}
{
	my $w = mb_seq_world([ 502, '' ], [ 200, slurp('mb-fuzzy-real.json') ]);
	my ($res, $n) = (undef, 0);
	$w->{lookup}->lookup($toc, sub { $res = $_[0]; $n++ });
	fire_retries($w);
	is($res->{disc}{source}, 'musicbrainz', '502 as a status: retried too');
}
for my $case ([ '404 Not Found', '404' ], [ 'network', 'network error' ], [ 'Timed out waiting for data', 'timeout' ]) {
	my $w = mb_seq_world($case->[0], [ 200, slurp('mb-fuzzy-real.json') ]);
	my ($res, $n) = (undef, 0);
	$w->{lookup}->lookup($toc, sub { $res = $_[0]; $n++ });
	is($w->{mb_n}, 1, "$case->[1]: no retry");
	is($res && $res->{disc}{source}, 'gnudb', "$case->[1]: straight to GnuDB");
}

done_testing();
