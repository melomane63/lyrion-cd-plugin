use strict;
use warnings;
use utf8;
use Test::More;
use File::Basename qw(dirname);
use File::Temp ();
use File::Path ();
use File::Spec ();
use JSON::PP ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::State') }

binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);

my $S   = 'Plugins::AudioCD::State';
my $fix = dirname($0) . '/fixtures';

sub slurp {
	my ($name) = @_;
	open my $fh, '<:raw', "$fix/$name" or die "$name: $!";
	local $/;
	return scalar <$fh>;
}

my $TOC = JSON::PP->new->utf8->decode(slurp('real-disc-toc.json'))->{toc};
my $ID  = 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-';
# another disc: 3 tracks, 60 s each
my $TOC2 = { first => 1, last => 3, leadout => 3 * 60 * 75,
	tracks => [ map { { n => $_, lba => ($_ - 1) * 60 * 75, data => 0 } } 1 .. 3 ] };
# data track only
my $TOC_DATA = { first => 1, last => 1, leadout => 1000, tracks => [ { n => 1, lba => 0, data => 1 } ] };

my $root = File::Spec->rel2abs(File::Temp::tempdir('state-XXXXXX', DIR => '.', CLEANUP => 1));
my $seq  = 0;

sub mkdisc {
	my (%o) = @_;
	my $n = $o{tracks} // 9;
	return {
		discid => $o{discid} // $ID, cddbid => '6a0a1f09', source => $o{source} // 'musicbrainz',
		release_id => $o{release_id} // 'rel-1', release_group_id => 'rg-1',
		artist => $o{artist} // 'Bobby McFerrin', album => $o{album} // 'The Story of Jazz', year => 1995,
		disc_number => 1, disc_total => 1, compilation => 0,
		tracks => [ map { { n => $_, title => "Track $_", artist => 'Bobby McFerrin', length => 100 } } 1 .. $n ],
	};
}

sub mkresult {
	my (%o) = @_;
	my @c = map {
		my $d = mkdisc(%o, release_id => "rel-$_", album => ($_ == 1 ? ($o{album} // 'The Story of Jazz') : "Other release $_"));
		{ release_id => "rel-$_", title => $d->{album}, artist => $d->{artist}, country => 'US', date => '1995',
			label => 'Lbl', format => 'CD', disc_count => 1, medium_position => 1, disc => $d }
	} 1 .. ($o{candidates} // 1);
	return {
		discid => $o{discid} // $ID, cddbid => '6a0a1f09', candidates => \@c, selected => 0,
		fuzzy => $o{fuzzy} // 0, disc => $c[0]{disc},
		cover_urls => $o{cover_urls} // [],
	};
}

# ---- fake Lookup ----
{
	package FakeLookup;
	sub new { bless { calls => [] }, shift }
	sub lookup { my ($s, $toc, $cb, %o) = @_; push @{ $s->{calls} }, { toc => $toc, cb => $cb, opt => {%o} } }
	sub last_cb { $_[0]{calls}[-1]{cb} }
}

# ---- fake Cache ----
{
	package FakeCache;
	sub new { bless { discid => undef, done => {}, failed => {}, busy => 0, starts => [], stops => 0, clears => 0, forgets => 0 }, shift }
	sub start {
		my ($s, $disc, $toc, $n, %o) = @_;
		push @{ $s->{starts} }, { disc => $disc, toc => $toc, n => $n, opt => {%o} };
		return 0 if $s->{fail};
		if (!defined $s->{discid} || $s->{discid} ne $disc->{discid}) { $s->{done} = {} }
		$s->{discid} = $disc->{discid};
		$s->{busy}   = 1;
		$s->{started} = 1;
		return 1;
	}
	sub stop   { my $s = shift; $s->{stops}++; $s->{busy} = 0 }
	sub clear  { my $s = shift; $s->{clears}++; $s->{busy} = 0; $s->{discid} = undef; $s->{done} = {}; $s->{started} = 0 }
	sub busy   { $_[0]{busy} }
	sub resumable { my ($s, $id) = @_; return defined $s->{discid} && $s->{discid} eq $id && $s->{started} && !$s->{busy} && !$s->{complete} ? 1 : 0 }
	sub forget_failed { my $s = shift; $s->{forgets}++; $s->{failed} = {} }
	sub last_error { $_[0]{fail} }
	sub discid { $_[0]{discid} }
	sub ready  { my ($s, $n) = @_; $s->{done}{$n} ? 1 : 0 }
	sub status { my $s = shift; { done => [ sort { $a <=> $b } keys %{ $s->{done} } ], failed => [ sort { $a <=> $b } keys %{ $s->{failed} } ], current => undef, percent => 0 } }
	sub complete_all { my ($s, $n) = @_; $s->{done} = { map { $_ => 1 } 1 .. $n }; $s->{busy} = 0; $s->{complete} = 1 }
}

# ---- fake Ripper ----
{
	package FakeRipper;
	sub new { bless { enq => [], aborts => [], cancels => [], current => undef, queue => [], history => [], err => undef }, shift }
	sub enqueue {
		my ($s, %a) = @_;
		push @{ $s->{enq} }, {%a};
		return (undef, $s->{err}) if $s->{err};
		my $id = 'rip-' . scalar @{ $s->{enq} };
		$s->{current} = { id => $id, disc => $a{disc}{discid}, percent => 0, state => 'ripping', eject_after => $a{eject_after} ? 1 : 0 };
		return ($id, undef);
	}
	sub shutdown  { my ($s, $r) = @_; push @{ $s->{shutdowns} }, $r; push @{ $s->{order} }, 'ripper'; 1 }
	sub abort_all { my ($s, $r) = @_; push @{ $s->{aborts} }, $r; $s->{current} = undef; $s->{queue} = []; 1 }
	sub cancel    { my ($s, $id) = @_; push @{ $s->{cancels} }, $id; 1 }
	sub busy      { $_[0]{current} || @{ $_[0]{queue} } ? 1 : 0 }
	sub status    { { current => $_[0]{current}, queue => $_[0]{queue} } }
	sub history   { [ @{ $_[0]{history} } ] }
}

# World: State with fake dependencies. $w->{toc} is what the drive returns right now.
sub world {
	my (%o) = @_;
	my $w = {
		toc     => exists $o{toc} ? $o{toc} : $TOC,
		toc_err => $o{toc_err},
		prefs   => { device => '/dev/cdrom', autoLoad => 1, onInsert => 'none', autoRipProfile => 'secure',
			ejectAfterRip => 0, notify => 1, quietDrive => 0, quietSpeed => 8, driveOffset => '',
			profile => 'balanced', %{ $o{prefs} || {} } },
		lookup  => FakeLookup->new,
		cache   => FakeCache->new,
		ripper  => FakeRipper->new,
		missing => $o{missing} || [],
		released => [],
		plays   => [],
		covers  => [],
		ejects  => 0,
		notes   => [],
		kills   => 0,
		reads   => 0,
		cdinfo  => 0,
		procs   => 0,
		lookup_kills => 0,
		drive   => [ 4, undef ],
		drive_calls => 0,
		eject_args => [],
		dir     => "$root/w" . ++$seq,
	};
	File::Path::make_path("$w->{dir}/meta", "$w->{dir}/rips");
	$w->{ripper}{history} = $o{history} if $o{history};
	require Plugins::AudioCD::MetaCache;
	$w->{meta} = Plugins::AudioCD::MetaCache->new(dir => "$w->{dir}/meta");
	$w->{state} = $S->new(
		pref        => sub { $w->{prefs}{ $_[0] } },
		# asynchronous drive (helper process): without $w->{async} the answer arrives right away (synchronously),
		# with it the callbacks are kept in toc_cbs / status_cbs and the test calls them when it wants
		request_toc => sub {
			my ($dev, $cb) = @_;
			$w->{reads}++;
			return push @{ $w->{toc_cbs} }, $cb if $w->{async};
			return $w->{toc_err} ? $cb->(undef, $w->{toc_err}) : $cb->($w->{toc}, undef);
		},
		lookup      => $w->{lookup},
		metacache   => $w->{meta},
		cache       => $w->{cache},
		ripper      => $w->{ripper},
		rips_dir    => sub { "$w->{dir}/rips" },
		media_dirs  => sub { $o{media} // ['/mnt'] },
		fetch_cover => sub { push @{ $w->{covers} }, [@_] },
		play        => sub { push @{ $w->{plays} }, [@_]; return (1, undef) },
		auto_player => sub { exists $w->{auto_player} ? @{ $w->{auto_player} } : ('aa:bb', undef) },
		released    => sub { push @{ $w->{released} }, [ $_[0], $w->{cache}{busy} ? 1 : 0 ] },
		eject       => sub { $w->{ejects}++; push @{ $w->{eject_args} }, $_[0]; $w->{eject_done} = $_[1] },
		missing_tools => sub { @{ $w->{missing} } },
		notify      => sub { push @{ $w->{notes} }, $_[0] },
		kill_all    => sub { $w->{kills}++; push @{ $w->{ripper}{order} }, 'kill_all' },
		request_status => sub {
			my ($dev, $cb) = @_;
			$w->{drive_calls}++;
			return push @{ $w->{status_cbs} }, $cb if $w->{async};
			$cb->(@{ $w->{drive} });
		},
		lookup_busy => sub { $w->{cdinfo} },
		drive_procs => sub { $w->{procs} },
		kill_lookup => sub { $w->{lookup_kills}++ },    # asynchronous: the process is still alive
	);
	return $w;
}

sub loaded {
	my (%o) = @_;
	my $w = world(%o);
	$w->{state}->on_load;
	$w->{lookup}->last_cb->(mkresult(%{ $o{result} || {} }));
	return $w;
}

# ---------- load / lookup ----------
{
	my $w = world();
	my $st = $w->{state};
	is($st->snapshot->{status}, 'empty', 'initial state empty');
	$st->on_load;
	is($st->snapshot->{status}, 'reading', 'on_load -> reading');
	is($st->snapshot->{discid}, $ID, 'discid computed from the TOC');
	is($st->snapshot->{cddbid}, '6a0a1f09', 'cddbid computed from the TOC');
	is(scalar @{ $w->{lookup}{calls} }, 1, 'one lookup');
	ok(!$w->{lookup}{calls}[0]{opt}{offline}, 'online lookup');
	$w->{lookup}->last_cb->(mkresult(candidates => 2, fuzzy => 1));
	my $snap = $st->snapshot;
	is($snap->{status}, 'ready', 'lookup done -> ready');
	is($snap->{metadata}{album}, 'The Story of Jazz', 'metadata');
	is(scalar @{ $snap->{releases} }, 2, 'two releases');
	is($snap->{releases}[1]{title}, 'Other release 2', 'release: title');
	ok(!exists $snap->{releases}[0]{disc}, 'release without the whole disc in the snapshot');
	is($snap->{release_idx}, 0, 'release_idx');
	is($snap->{fuzzy}, 1, 'fuzzy flag');
	is($snap->{drive_busy}, 'none', 'drive_busy none');
	ok($w->{meta}->get($ID), 'result saved in MetaCache');
	for my $k (qw(status toc discid cddbid releases release_idx metadata cover_url drive_busy cache rip errors missing_tools)) {
		ok(exists $snap->{$k}, "snapshot has $k");
	}
	ok(eval { JSON::PP->new->encode($snap); 1 }, 'snapshot is JSON') or diag $@;

	# the same disc again: no new lookup
	$st->on_load;
	is(scalar @{ $w->{lookup}{calls} }, 1, 'on_load for the same discid does not start a lookup');
	is($st->snapshot->{status}, 'ready', 'still ready');

	# force: try again
	$st->on_load(force => 1);
	is(scalar @{ $w->{lookup}{calls} }, 2, 'force -> new lookup');
}

# MetaCache hit: no lookup
{
	my $w = world();
	$w->{meta}->put($ID, mkresult(album => 'From cache'));
	$w->{state}->on_load;
	is(scalar @{ $w->{lookup}{calls} }, 0, 'cache hit: no lookup');
	is($w->{state}->snapshot->{status}, 'ready', 'cache hit: ready');
	is($w->{state}->snapshot->{metadata}{album}, 'From cache', 'cache hit: album');
}

# GnuDB / CD-Text result in the cache: used while fresh, looked up again after RELOOKUP_AFTER (MusicBrainz may know the disc now)
{
	my $old = time - $S->can('RELOOKUP_AFTER')->() - 10;
	for my $src (qw(gnudb cdtext)) {
		my $w = world();
		$w->{meta}->put($ID, mkresult(album => "From $src", source => $src));
		$w->{state}->on_load;
		is(scalar @{ $w->{lookup}{calls} }, 0, "$src cache, fresh: no lookup");
		is($w->{state}->snapshot->{metadata}{album}, "From $src", "$src cache, fresh: cached data");

		my $w2 = world();
		$w2->{meta}->put($ID, mkresult(album => "From $src", source => $src));
		utime $old, $old, "$w2->{dir}/meta/$ID.json";
		$w2->{state}->on_load;
		is(scalar @{ $w2->{lookup}{calls} }, 1, "$src cache, old: looked up again");
		$w2->{lookup}->last_cb->(mkresult(album => 'From MusicBrainz'));
		is($w2->{state}->snapshot->{metadata}{album}, 'From MusicBrainz', "$src cache, old: the new result is used");
		is($w2->{meta}->get($ID)->{disc}{source}, 'musicbrainz', "$src cache, old: and cached");
	}
	# old MusicBrainz result: stays
	my $w = world();
	$w->{meta}->put($ID, mkresult(album => 'From cache'));
	utime $old, $old, "$w->{dir}/meta/$ID.json";
	$w->{state}->on_load;
	is(scalar @{ $w->{lookup}{calls} }, 0, 'old MusicBrainz cache: no lookup');
	# old GnuDB result with a manual edit: the edit is the user's decision, no lookup
	my $w3 = world();
	$w3->{meta}->put($ID, mkresult(album => 'From gnudb', source => 'gnudb'));
	$w3->{meta}->put_manual($ID, mkdisc(album => 'My title'));
	utime $old, $old, "$w3->{dir}/meta/$ID.json";
	$w3->{state}->on_load;
	is(scalar @{ $w3->{lookup}{calls} }, 0, 'old GnuDB cache with a manual edit: no lookup');
	is($w3->{state}->snapshot->{metadata}{album}, 'My title', 'old GnuDB cache with a manual edit: the edit');
}

# offline: skips MetaCache and asks only for CD-Text/generic
{
	my $w = world();
	$w->{meta}->put($ID, mkresult(album => 'From cache'));
	$w->{state}->on_load(offline => 1);
	is(scalar @{ $w->{lookup}{calls} }, 1, 'offline: lookup despite the cache');
	ok($w->{lookup}{calls}[0]{opt}{offline}, 'offline: Lookup gets offline => 1');
	my $gen = mkresult();
	$gen->{disc}{source} = 'generic';
	$gen->{disc}{album}  = 'Audio CD';
	$w->{lookup}->last_cb->($gen);
	is($w->{state}->snapshot->{metadata}{album}, 'Audio CD', 'offline: generic');
	is($w->{meta}->get($ID)->{disc}{album}, 'From cache', 'an offline result does not overwrite the cache');
}

# a generic result (for example no network) is not cached
{
	my $w = world();
	$w->{state}->on_load;
	my $gen = mkresult();
	$gen->{disc}{source} = 'generic';
	$w->{lookup}->last_cb->($gen);
	ok(!$w->{meta}->get($ID), 'a generic result is not cached');
}

# drive errors
{
	my $w = world(toc_err => 'permission');
	$w->{state}->on_load;
	my $s = $w->{state}->snapshot;
	is($s->{status}, 'error', 'permission -> error');
	is($s->{errors}[0]{code}, 'permission', 'error permission');
	is(scalar @{ $w->{lookup}{calls} }, 0, 'no lookup');

	$w = world(toc_err => 'no_disc');
	$w->{state}->on_load;
	is($w->{state}->snapshot->{status}, 'empty', 'no_disc -> empty');
	is($w->{state}->snapshot->{errors}[0]{code}, 'no_disc', 'error no_disc');

	$w = world(toc => $TOC_DATA);
	$w->{state}->on_load;
	is($w->{state}->snapshot->{status}, 'empty', 'data disc -> empty');
	is($w->{state}->snapshot->{errors}[0]{code}, 'no_audio', 'error no_audio');
}

# ---------- cover ----------
{
	my $w = loaded(result => { cover_urls => [ 'http://caa/a', 'http://caa/b' ] });
	is(scalar @{ $w->{covers} }, 1, 'the cover is downloaded');
	is_deeply($w->{covers}[0][0], [ 'http://caa/a', 'http://caa/b' ], 'cover: URLs in order');
	is($w->{covers}[0][1], $w->{meta}->cover_path($ID), 'the cover goes to MetaCache::cover_path');
	ok(!defined $w->{state}->snapshot->{cover_url}, 'no cover_url before the download');
	open my $fh, '>', $w->{meta}->cover_path($ID) or die $!;
	print {$fh} 'jpg';
	close $fh;
	$w->{covers}[0][2]->(1);
	is($w->{state}->snapshot->{cover_url}, "/plugins/AudioCD/cover/cd.$ID.jpg", 'cover_url after the download');
	ok(!exists $w->{state}->snapshot->{cover_path}, 'snapshot without the file path on the server');

	# the cover already exists: not downloaded again
	my $w2 = world();
	File::Path::make_path("$w2->{dir}/meta");
	open $fh, '>', $w2->{meta}->cover_path($ID) or die $!;
	close $fh;
	$w2->{state}->on_load;
	$w2->{lookup}->last_cb->(mkresult(cover_urls => ['http://caa/a']));
	is(scalar @{ $w2->{covers} }, 0, 'an existing cover is not downloaded');
	ok(defined $w2->{state}->snapshot->{cover_url}, 'existing cover: cover_url');
}

# ---------- select_release / edit ----------
{
	my $w = loaded(result => { candidates => 3 });
	my $st = $w->{state};
	my ($ok, $err) = $st->select_release(2);
	ok($ok, 'select_release(2)');
	is($st->snapshot->{release_idx}, 2, 'release_idx 2');
	is($st->snapshot->{metadata}{album}, 'Other release 3', 'metadata of the chosen release');
	is($w->{meta}->get($ID)->{selected}, 2, 'choice saved in the cache');
	my $w3 = world();
	$w3->{meta}->put($ID, { %{ mkresult(candidates => 3) }, selected => '2' });
	$w3->{state}->on_load;
	like(JSON::PP->new->encode({ i => $w3->{state}->snapshot->{release_idx} }), qr/"i":2\}/, 'release_idx is a number in JSON');
	($ok, $err) = $st->select_release(7);
	ok(!$ok, 'a missing index is refused');
	is($err->{error}, 'bad_index', 'error bad_index');

	($ok, $err) = $st->edit({ artist => 'Đorđe Balašević', album => 'Ça va', year => 1990,
		tracks => [ { n => 1, title => 'First' }, { n => 2, title => 'Second', artist => 'Guest' } ] });
	ok($ok, 'edit') or diag explain $err;
	my $m = $st->snapshot->{metadata};
	is($m->{artist}, 'Đorđe Balašević', 'edit: artist');
	is($m->{album}, 'Ça va', 'edit: album');
	is($m->{source}, 'manual', 'edit: source manual');
	is($m->{tracks}[0]{title}, 'First', 'edit: title 1');
	is($m->{tracks}[1]{artist}, 'Guest', 'edit: artist of track 2');
	is($m->{tracks}[2]{title}, 'Track 3', 'edit: an unchanged track stays');
	is($m->{tracks}[0]{length}, 100, 'edit: duration stays');
	is($m->{discid}, $ID, 'edit: discid stays');
	is($w->{meta}->get($ID)->{disc}{album}, 'Ça va', 'edit saved (manual wins)');
	($ok, $err) = $st->edit('not a hash');
	ok(!$ok, 'edit: bad input refused');

	my $e = world();
	($ok, $err) = $e->{state}->edit({ album => 'x' });
	is($err->{error}, 'no_disc', 'edit without a disc -> no_disc');

	# a manual edit, then choosing a release: the user's last choice wins (also after a reload)
	($ok, $err) = $st->select_release(1);
	ok($ok, 'select_release after an edit');
	is($st->snapshot->{metadata}{album}, 'Other release 2', 'select_release: the chosen release');
	is($w->{meta}->get($ID)->{disc}{album}, 'Other release 2', 'select_release after an edit: the cache has the release, not the manual edit');
	is($w->{meta}->get($ID)->{disc}{source}, 'musicbrainz', 'select_release deletes the manual edit');
}

# ---------- Play ----------
{
	my $w = loaded();
	my $st = $w->{state};
	my ($ok, $err) = $st->request_play('aa:bb', 3);
	ok($ok, 'request_play') or diag explain $err;
	is(scalar @{ $w->{cache}{starts} }, 1, 'cache started');
	is($w->{cache}{starts}[0]{n}, 3, 'the cache starts from the chosen track');
	is($w->{cache}{starts}[0]{disc}{discid}, $ID, 'the cache gets the disc');
	my $p = $w->{plays}[0];
	is($p->[0], 'aa:bb', 'play: player');
	is_deeply($p->[1], [ map { "audiocd://$ID/$_" } 1 .. 9 ], 'play: all tracks');
	is($p->[2], 2, 'play: start from the chosen one (index 2)');
	is($st->drive_busy, 'cache', 'drive_busy cache');

	# Review Focus 5: a second Play of the same disc (another player) uses the same cache
	($ok, $err) = $st->request_play('cc:dd', 5);
	ok($ok, 'second request_play');
	is(scalar @{ $w->{cache}{starts} }, 2, 'second Play: the same cache, continues');
	is($w->{cache}{clears} + $w->{cache}{stops}, 0, 'second Play: the cache is not deleted or stopped');
	is($w->{cache}{starts}[1]{disc}{discid}, $ID, 'second Play: the same disc');
	is(scalar @{ $w->{ripper}{enq} }, 0, 'never two processes on the drive');

	# Review Focus 5: rip while caching runs
	($ok, $err) = $st->request_rip(profile => 'fast');
	ok(!$ok, 'rip while caching is refused');
	is($err->{error}, 'drive_busy', 'rip while caching: drive_busy');
	is(scalar @{ $w->{ripper}{enq} }, 0, 'rip not added to the queue');
	is($err->{busy}, 'cache', 'rip while caching: busy cache');
	is($w->{cache}{stops}, 0, 'rip without stop_cache does not touch the cache');

	# stop_cache with an invalid request: the cache is not stopped
	($ok, $err) = $st->request_rip(profile => 'ultra', stop_cache => 1);
	is($err->{error}, 'bad_args', 'stop_cache + bad profile: bad_args');
	is($w->{cache}{stops}, 0, 'stop_cache + bad request: the cache stays');

	# stop_cache while cd-paranoia is still dying: cache stopped, the rip waits (drive_busy process)
	$w->{procs} = 1;
	($ok, $err) = $st->request_rip(profile => 'fast', stop_cache => 1);
	ok(!$ok, 'stop_cache: the process is still dying -> refused');
	is($err->{error}, 'drive_busy', 'stop_cache: drive_busy');
	is($err->{busy}, 'process', 'stop_cache: busy process');
	is($w->{cache}{stops}, 1, 'stop_cache: extraction stopped');
	is(scalar @{ $w->{ripper}{enq} }, 0, 'stop_cache: the rip is not in the queue yet');
	$w->{procs} = 0;
	$w->{cache}{busy} = 1;    # Play started the extraction again

	# cache complete -> rip can go
	$w->{cache}->complete_all(9);
	is($st->drive_busy, 'none', 'cache done -> none');
	($ok, $err) = $st->request_rip(profile => 'fast');
	ok($ok, 'rip after a complete cache') or diag explain $err;
	is($st->drive_busy, 'rip', 'drive_busy rip');

	# Play during a rip: the whole disc is in the cache -> works
	($ok, $err) = $st->request_play('aa:bb', 1);
	ok($ok, 'Play during a rip works when the whole disc is in the cache');

	# missing track
	($ok, $err) = $st->request_play('aa:bb', 42);
	is($err->{error}, 'bad_track', 'missing track');
}

# Rip with stop_cache while caching for listening: extraction stopped, rip in the queue
{
	my $w = loaded();
	my $st = $w->{state};
	my ($ok, $err) = $st->request_play('aa:bb', 2);
	ok($ok, 'Play before the rip');
	is($st->drive_busy, 'cache', 'caching');
	($ok, $err) = $st->request_rip(profile => 'fast', stop_cache => 1);
	ok($ok, 'rip sa stop_cache') or diag explain $err;
	is($w->{cache}{stops}, 1, 'rip with stop_cache: extraction stopped');
	is(scalar @{ $w->{ripper}{enq} }, 1, 'rip sa stop_cache: u redu');
	is($st->drive_busy, 'rip', 'rip with stop_cache: the drive rips');

	# stop_cache when not caching: nothing is stopped
	$w = loaded();
	($ok, $err) = $w->{state}->request_rip(profile => 'fast', stop_cache => 1);
	ok($ok, 'stop_cache without a cache: rip');
	is($w->{cache}{stops}, 0, 'stop_cache without a cache: Cache::stop not called');
}

# Play during a rip without a cache -> drive_busy
{
	my $w = loaded();
	my $st = $w->{state};
	my ($ok, $err) = $st->request_rip(profile => 'balanced');
	ok($ok, 'rip');
	($ok, $err) = $st->request_play('aa:bb', 1);
	ok(!$ok, 'Play during a rip refused');
	is($err->{error}, 'drive_busy', 'Play during a rip: drive_busy');
	is(scalar @{ $w->{cache}{starts} }, 0, 'cache not started');
	is(scalar @{ $w->{plays} }, 0, 'player not touched');
}

# Play/rip without a disc, without tools
{
	my $w = world();
	my ($ok, $err) = $w->{state}->request_play('aa:bb', 1);
	is($err->{error}, 'no_disc', 'Play without a disc');
	($ok, $err) = $w->{state}->request_rip;
	is($err->{error}, 'no_disc', 'rip without a disc');

	$w = loaded(missing => ['cyanrip', 'flac']);
	($ok, $err) = $w->{state}->request_rip;
	is($err->{error}, 'missing_tools', 'rip without cyanrip');
	is_deeply($err->{tools}, ['cyanrip'], 'rip: which tool is missing');
	($ok, $err) = $w->{state}->request_play('aa:bb', 1);
	is($err->{error}, 'missing_tools', 'Play without flac');
	is_deeply($w->{state}->snapshot->{missing_tools},
		[ { tool => 'cyanrip', package => 'cyanrip' }, { tool => 'flac', package => 'flac' } ], 'snapshot: missing_tools with the package');
}

# ---------- rip arguments ----------
{
	my $w = loaded(prefs => { quietDrive => 1, quietSpeed => 4, driveOffset => '6', ejectAfterRip => 1 });
	open my $fh, '>', $w->{meta}->cover_path($ID) or die $!;
	close $fh;
	my ($ok, $err) = $w->{state}->request_rip(profile => 'secure', flac => 8);
	ok($ok, 'rip');
	my $a = $w->{ripper}{enq}[0];
	is($a->{profile}, 'secure', 'rip: profile');
	is($a->{disc}{album}, 'The Story of Jazz', 'rip: disc');
	is($a->{toc}, $TOC, 'rip: toc');
	is($a->{device}, '/dev/cdrom', 'rip: device');
	is($a->{rips_dir}, "$w->{dir}/rips", 'rip: default folder');
	is($a->{quiet_speed}, 4, 'rip: quieter drive');
	is($a->{offset}, '6', 'rip: offset');
	is($a->{eject_after}, 1, 'rip: eject from the prefs');
	is($a->{cover_src}, $w->{meta}->cover_path($ID), 'rip: cover');
	ok(!exists $a->{flac_level}, 'rip: no flac level (Ruling 15)');

	$w = loaded();
	($ok, $err) = $w->{state}->request_rip(dir => '/mnt/x', eject => 0);
	$a = $w->{ripper}{enq}[0];
	is($a->{rips_dir}, '/mnt/x', 'rip: folder from the request');
	is($a->{profile}, 'balanced', 'rip: default profile from the prefs');
	ok(!defined $a->{quiet_speed}, 'rip: no quieter drive');
	ok(!defined $a->{offset}, 'rip: empty offset -> undef');
	is($a->{eject_after}, 0, 'rip: eject 0');
	ok(!defined $a->{cover_src}, 'rip: no cover');

	# empty setting: the offset that the AccurateRip drive list gave for this drive
	my $auto = { key => 'ASUS|SDRW-08U7M-U', found => 1, offset => 6 };
	$w = loaded(prefs => { driveOffsetAuto => $auto });
	($ok, $err) = $w->{state}->request_rip;
	is($w->{ripper}{enq}[0]{offset}, 6, 'rip: empty offset setting uses the AccurateRip list');
	$w = loaded(prefs => { driveOffset => '0', driveOffsetAuto => $auto });
	($ok, $err) = $w->{state}->request_rip;
	is($w->{ripper}{enq}[0]{offset}, 0, 'rip: offset setting 0 wins over the list');
	$w = loaded(prefs => { driveOffsetAuto => { key => 'X|Y', found => 0 } });
	($ok, $err) = $w->{state}->request_rip;
	ok(!defined $w->{ripper}{enq}[0]{offset}, 'rip: drive not in the list -> undef');

	($ok, $err) = $w->{state}->request_rip(dir => 'relative');
	is($err->{error}, 'bad_args', 'rip: a relative folder is refused');

	# dir: only below the rips folder or an LMS music folder
	$w = loaded();
	($ok, $err) = $w->{state}->request_rip(dir => '/etc/cron.d');
	ok(!$ok, 'rip: a folder outside the rips/music folders is refused');
	is($err->{error}, 'rip_dir_outside', 'rip: rip_dir_outside');
	is($err->{field}, 'dir', 'rip: field dir');
	($ok, $err) = $w->{state}->request_rip(dir => '/mntx/a');
	is($err->{error}, 'rip_dir_outside', 'rip: /mntx is not below /mnt');
	is(scalar @{ $w->{ripper}{enq} }, 0, 'rip: nothing in the queue');
	($ok, $err) = $w->{state}->request_rip(dir => "$w->{dir}/rips/Special");
	ok($ok, 'rip: a subfolder of the rips folder works') or diag explain $err;
	$w = loaded(media => []);
	($ok, $err) = $w->{state}->request_rip(dir => '/mnt/x');
	is($err->{error}, 'rip_dir_outside', 'rip: without music folders only the rips folder');

	$w = loaded();
	$w->{ripper}{err} = { error => 'no_space', needed => 500, free => 100 };
	($ok, $err) = $w->{state}->request_rip;
	is_deeply($err, { error => 'no_space', needed => 500, free => 100 }, 'rip: the Ripper error is passed on');
}

# ---------- Review Focus 1: eject during a job ----------
{
	my $w = loaded();
	my $st = $w->{state};
	$st->request_play('aa:bb', 1);
	$st->on_eject;
	my $s = $st->snapshot;
	is($s->{status}, 'empty', 'eject during caching -> empty');
	ok(!defined $s->{discid}, 'the old discid is not shown');
	ok(!defined $s->{metadata}, 'the old metadata is not shown');
	is_deeply($s->{releases}, [], 'no releases');
	ok($w->{cache}{stops} >= 1, 'Cache::stop');
	is($w->{cache}{clears}, 0, 'eject: Cache::clear is NOT called (the cache stays)');
	is($w->{cache}->discid, $ID, 'eject: the disc cache stays');
	is($s->{cache}{discid}, $ID, 'eject: the snapshot carries cache.discid');

	$w = loaded();
	$st = $w->{state};
	$w->{cache}->complete_all(9);
	$st->request_rip;
	$st->on_eject;
	is_deeply($w->{ripper}{aborts}, ['ejected'], "eject during a rip -> abort_all('ejected')");
	is($st->snapshot->{status}, 'empty', 'eject during a rip -> empty');
	is($st->drive_busy, 'none', 'drive free');

	# a late lookup after an eject is ignored
	$w = world();
	$st = $w->{state};
	$st->on_load;
	my $cb = $w->{lookup}->last_cb;
	$st->on_eject;
	$cb->(mkresult());
	is($st->snapshot->{status}, 'empty', 'a late lookup after an eject is ignored');
	ok(!defined $st->snapshot->{discid}, 'late lookup: no discid');

	# a replaced disc: the new disc stops the old one's job
	$w = loaded();
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	my $reads = $w->{reads};
	my ($lok, $lerr) = $st->on_load(force => 1);
	is($lerr->{error}, 'drive_busy', 'force load during caching -> drive_busy');
	is($w->{reads}, $reads, 'force load during caching: no TOC');
	$st->on_load;
	is($w->{reads}, $reads + 1, 'load during caching: the TOC is compared');
	is($st->snapshot->{status}, 'ready', 'same disc: the state stays');
	is($st->drive_busy, 'cache', 'same disc: extraction continues');
	$w->{toc} = undef; $w->{toc_err} = 'io';
	$st->on_load;
	is($st->drive_busy, 'cache', 'TOC error during caching: extraction continues');
	is_deeply($w->{released}, [], '...players are not touched');
	$w->{toc} = $TOC2; delete $w->{toc_err};
	$st->on_load;
	is_deeply($w->{released}, [ [ $ID, 1 ] ], 'disc replaced during caching: players stop before the cache');
	is($w->{cache}{busy}, 0, 'disc replaced: extraction stopped');
	ok($w->{cache}{clears} >= 1, 'disc replaced: the old cache deleted');
	is($st->snapshot->{status}, 'reading', 'disc replaced: reading');
	isnt($st->snapshot->{discid}, $ID, 'disc replaced: new discid');
	ok(!defined $st->snapshot->{metadata}, 'disc replaced: no old metadata');

	# eject command: stops jobs and ejects
	$w = loaded();
	$st = $w->{state};
	$st->request_rip;
	$st->eject;
	is_deeply($w->{ripper}{aborts}, ['ejected'], 'eject command: abort_all');
	is($w->{ejects}, 1, 'eject command: drive ejected');
	is($st->snapshot->{status}, 'empty', 'eject command: empty');
}

# ---------- the cache stays after an eject ----------
{
	# eject command: extraction stops, the cache is not deleted
	my $w = loaded();
	my $st = $w->{state};
	$st->request_play('aa:bb', 1);
	$w->{cache}{done} = { 1 => 1 };
	$st->eject;
	is($w->{cache}{clears}, 0, 'eject command: cache not deleted');
	ok($w->{cache}{stops} >= 1, 'eject command: extraction stopped');
	my $s = $st->snapshot;
	is($s->{status}, 'empty', 'eject command: empty');
	is($s->{cache}{discid}, $ID, 'eject command: cache.discid in the snapshot');
	is_deeply($s->{cache}{done}, [1], 'eject command: done list in the snapshot');

	# eject_event and polling: the same
	$w = loaded();
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	$w->{cache}{busy} = 0;
	$w->{drive} = [ 2, undef ];
	$st->on_eject_event;
	is($w->{cache}{clears}, 0, 'eject_event: cache not deleted');
	is($w->{cache}->discid, $ID, 'eject_event: the disc cache stays');
	$w = loaded();
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	$w->{cache}{busy} = 0;
	$st->on_drive_status(2, undef);
	is($w->{cache}{clears}, 0, 'polling without a disc: cache not deleted');

	# the same disc again: continues extracting the remaining tracks, without deleting
	$w = loaded();
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	$w->{cache}{done} = { 1 => 1 };
	$st->eject;
	$w->{eject_done}->();
	my $starts = scalar @{ $w->{cache}{starts} };
	$st->on_drive_status(4, undef);
	$w->{lookup}->last_cb->(mkresult());
	is($w->{cache}{clears}, 0, 'same disc again: cache not deleted');
	is(scalar @{ $w->{cache}{starts} }, $starts + 1, 'same disc again: extraction continued');
	is_deeply($w->{cache}{done}, { 1 => 1 }, 'same disc again: finished tracks stay');

	# the same disc, cache complete: no new start
	$w = loaded();
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	$w->{cache}->complete_all(9);
	$st->on_eject;
	my $s0 = scalar @{ $w->{cache}{starts} };
	$st->on_load;
	$w->{lookup}->last_cb->(mkresult());
	is(scalar @{ $w->{cache}{starts} }, $s0, 'same disc again with a complete cache: no new start');

	# another disc: only then is the old cache deleted
	$w = loaded();
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	$st->eject;
	$w->{eject_done}->();
	is($w->{cache}{clears}, 0, 'another disc: before insertion the cache still exists');
	$w->{toc} = $TOC2;
	$st->on_load;
	ok($w->{cache}{clears} >= 1, 'another disc: the old disc cache deleted');
	ok(!defined $w->{cache}->discid, 'another disc: no old discid in the cache');
}

# ---------- polling ----------
{
	my $w = world();
	my $st = $w->{state};
	$st->on_drive_status(4, undef);    # CDS_DISC_OK
	is(scalar @{ $w->{lookup}{calls} }, 1, 'polling: disc inserted -> load');
	$st->on_drive_status(4, undef);
	is(scalar @{ $w->{lookup}{calls} }, 1, 'polling: same status -> nothing');
	$w->{lookup}->last_cb->(mkresult());
	$st->on_drive_status(2, undef);    # CDS_TRAY_OPEN
	is($st->snapshot->{status}, 'empty', 'polling: disc removed -> eject_event');

	# while a rip runs, polling does nothing
	$w = loaded();
	$st = $w->{state};
	$st->request_rip;
	$st->on_drive_status(1, undef);
	is($st->snapshot->{status}, 'ready', 'polling: does nothing while a rip runs');

	# disc removed with the drive button while tracks are being extracted
	$w = loaded(prefs => { onInsert => 'play' });
	$st = $w->{state};
	$st->on_drive_status(4, undef);
	$st->request_play('aa:bb', 1);
	my $rd = $w->{reads};
	$st->on_drive_status(4, undef);
	is($w->{reads}, $rd, 'caching: the same status does not read the TOC');
	$st->on_drive_status(3, undef);
	$st->on_drive_status(undef, 'io');
	is($st->drive_busy, 'cache', 'caching: not ready and an error do not stop it');
	$st->on_drive_status(4, undef);
	is($w->{reads}, $rd + 1, 'caching: DISC_OK after that compares the TOC');
	is($st->drive_busy, 'cache', 'same disc: extraction continues');
	for my $code (1, 2) {
		$w = loaded(prefs => { onInsert => 'play' });
		$st = $w->{state};
		$st->on_drive_status(4, undef);
		$st->request_play('aa:bb', 1);
		$st->on_drive_status($code, undef);
		is($st->snapshot->{status}, 'empty', "caching, status $code: disc removed, screen empty");
		is($w->{cache}{busy}, 0, '...extraction stopped');
		is_deeply($w->{released}, [ [ $ID, 1 ] ], '...players stop before the cache');
		my $plays = scalar @{ $w->{plays} };
		$w->{toc} = $TOC2;
		$st->on_drive_status(4, undef);
		isnt($st->snapshot->{discid}, $ID, '...the other disc is read');
		$w->{lookup}->last_cb->(mkresult(discid => $st->snapshot->{discid}, tracks => 3));
		is(scalar @{ $w->{plays} }, $plays + 1, '...and plays by itself');
		is($w->{cache}{clears}, 1, '...the old cache is deleted');
	}
	$w = loaded();
	$w->{state}->request_play('aa:bb', 1);
	$w->{toc} = undef; $w->{toc_err} = 'no_disc';
	$w->{state}->on_load;
	is($w->{state}->snapshot->{status}, 'empty', 'load during caching, the TOC says no disc: empty');
	is_deeply($w->{released}, [ [ $ID, 1 ] ], '...players stop');

	# autoLoad off: an inserted disc is not read by itself
	$w = world(prefs => { autoLoad => 0 });
	$w->{state}->on_drive_status(4, undef);
	is(scalar @{ $w->{lookup}{calls} }, 0, 'autoLoad 0: no automatic reading');
}

# ---------- auto-rip ----------
{
	my $w = loaded(prefs => { onInsert => 'rip', autoRipProfile => 'secure' });
	is(scalar @{ $w->{ripper}{enq} }, 1, 'autoRip: rip after the lookup');
	is($w->{ripper}{enq}[0]{profile}, 'secure', 'autoRip: profile autoRipProfile');

	is($w->{ripper}{enq}[0]{folder_name}, 'album', 'autoRip: folder_name default album');
	$w = loaded(prefs => { onInsert => 'rip', albumFolderName => 'artist_album' });
	is($w->{ripper}{enq}[0]{folder_name}, 'artist_album', 'autoRip: folder_name from albumFolderName');

	$w = world(prefs => { onInsert => 'rip' });
	$w->{ripper}{history} = [ { id => 'old', discid => $ID, result => 'ok' } ];
	$w->{state}->on_load;
	$w->{lookup}->last_cb->(mkresult());
	is(scalar @{ $w->{ripper}{enq} }, 0, 'autoRip: disc already ripped successfully -> no repeat');

	$w = loaded(prefs => { onInsert => 'none' });
	is(scalar @{ $w->{ripper}{enq} }, 0, 'onInsert none: no rip');
}

# ---------- onInsert = play ----------
{
	my $ins = sub {    # empty drive -> disc inserted -> lookup
		my ($w) = @_;
		$w->{state}->on_drive_status(1, undef);
		$w->{state}->on_drive_status(4, undef);
		$w->{lookup}->last_cb->(mkresult());
		return $w;
	};
	my $w = $ins->(world(prefs => { onInsert => 'play' }));
	is(scalar @{ $w->{plays} }, 1, 'play: an inserted disc plays');
	is($w->{plays}[0][0], 'aa:bb', 'play: the chosen player');
	is($w->{plays}[0][2], 0, 'play: from the first track');
	is(scalar @{ $w->{ripper}{enq} }, 0, 'play: no rip');

	$w = $ins->(world(prefs => { onInsert => 'rip' }));
	is(scalar @{ $w->{plays} }, 0, 'rip: no playback');
	is(scalar @{ $w->{ripper}{enq} }, 1, 'rip: rip');
	$w = $ins->(world());
	is(scalar(@{ $w->{plays} }) + scalar(@{ $w->{ripper}{enq} }), 0, 'none: nothing');

	$w = world(prefs => { onInsert => 'play' });    # LMS started with a disc in the drive
	$w->{state}->on_drive_status(3, undef);
	$w->{state}->on_drive_status(4, undef);
	$w->{lookup}->last_cb->(mkresult());
	is(scalar @{ $w->{plays} }, 0, 'play: a disc found at startup does not play');
	$w->{state}->on_load(force => 1);
	$w->{lookup}->last_cb->(mkresult());
	is(scalar @{ $w->{plays} }, 0, 'play: rereading the same disc does not play');

	$w = $ins->(world(prefs => { onInsert => 'play' }));
	$w->{cache}->complete_all(9);
	$w->{state}->on_load(force => 1);
	$w->{lookup}->last_cb->(mkresult());
	is(scalar @{ $w->{plays} }, 1, 'play: after playback a reread does not play again');
	$w->{state}->on_drive_status(2, undef);
	$w->{state}->on_drive_status(4, undef);    # metadata from the cache
	is(scalar @{ $w->{plays} }, 2, 'play: the same disc really inserted again plays');

	$w = world(prefs => { onInsert => 'play' });
	$w->{auto_player} = [ undef, 'already playing' ];
	$ins->($w);
	is(scalar @{ $w->{plays} }, 0, 'play: a busy player is not interrupted');
	$w->{auto_player} = [ 'aa:bb', undef ];
	$w->{state}->on_jobs_changed;
	is(scalar @{ $w->{plays} }, 0, 'play: a player freed later does not start by itself');

	for my $k (qw(cdinfo procs)) {
		$w = world(prefs => { onInsert => 'play' });
		$w->{state}->on_drive_status(1, undef);
		$w->{state}->on_drive_status(4, undef);
		$w->{$k} = 1;
		$w->{lookup}->last_cb->(mkresult());
		is(scalar @{ $w->{plays} }, 0, "play: waits ($k)");
		$w->{$k} = 0;
		$w->{state}->on_jobs_changed;
		$w->{state}->on_lookup_idle;
		is(scalar @{ $w->{plays} }, 1, "play: once after waiting ($k)");
	}

	$w = world(prefs => { onInsert => 'play' });    # ejected while waiting
	$w->{state}->on_drive_status(1, undef);
	$w->{state}->on_drive_status(4, undef);
	$w->{cdinfo} = 1;
	$w->{lookup}->last_cb->(mkresult());
	$w->{cdinfo} = 0;
	$w->{state}->on_eject;
	$w->{state}->on_jobs_changed;
	is(scalar @{ $w->{plays} }, 0, 'play: an ejected disc cancels the postponed playback');
}

# ---------- notification at the end of a rip ----------
{
	my $w = loaded();
	my $st = $w->{state};
	$w->{ripper}{history} = [ { id => 'r1', result => 'ok', album => 'A' } ];
	$st->on_rip_change;
	is(scalar @{ $w->{notes} }, 1, 'notification for a finished rip');
	is($w->{notes}[0]{id}, 'r1', 'notification: history entry');
	$st->on_rip_change;
	is(scalar @{ $w->{notes} }, 1, 'the same entry is not reported twice');
	unshift @{ $w->{ripper}{history} }, { id => 'r2', result => 'cancelled' };
	$st->on_rip_change;
	is(scalar @{ $w->{notes} }, 1, 'a cancelled rip without a notification');
	$w->{prefs}{notify} = 0;
	unshift @{ $w->{ripper}{history} }, { id => 'r3', result => 'error' };
	$st->on_rip_change;
	is(scalar @{ $w->{notes} }, 1, 'notify 0: no notification');

	# old history at startup is not reported
	my $w2 = world(history => [ { id => 'old', result => 'ok' } ]);
	$w2->{state}->on_rip_change;
	is(scalar @{ $w2->{notes} }, 0, 'old history is not reported');
}

# ---------- Review Focus 4: shutdown ----------
{
	my $w = loaded();
	my $st = $w->{state};
	$st->request_play('aa:bb', 1);
	File::Path::make_path("$w->{dir}/rips/.audiocd-tmp/rip-1");
	$st->shutdown;
	is($w->{kills}, 1, 'shutdown: kill_all');
	is_deeply($w->{ripper}{shutdowns}, ['shutdown'], 'shutdown: rip history before kill_all');
	is_deeply($w->{ripper}{order}, [qw(ripper kill_all)], 'shutdown: ripper pa kill_all');
	ok($w->{cache}{clears} >= 1, 'shutdown: Cache::clear');
	ok(!-e "$w->{dir}/rips/.audiocd-tmp/rip-1", 'shutdown: the rip tmp deleted');

	my $w2 = world();
	$w2->{state}->on_load;
	my $cb = $w2->{lookup}->last_cb;
	$w2->{state}->shutdown;
	$cb->(mkresult(cover_urls => ['http://x']));
	is(scalar @{ $w2->{covers} }, 0, 'after shutdown a late lookup has no effect');
}

# ---------- disc_info ----------
{
	my $w = loaded();
	is($w->{state}->disc_info($ID)->{album}, 'The Story of Jazz', 'disc_info: the current disc');
	ok(!defined $w->{state}->disc_info('x' x 28), 'disc_info: unknown disc');
	$w->{state}->on_eject;
	is($w->{state}->disc_info($ID)->{album}, 'The Story of Jazz', 'disc_info: after an eject from MetaCache');
}

# ---------- fix round 1: cd-info (lookup) guards the drive ----------
{
	# load (force/offline) while a rip or the cache runs -> drive_busy, no ioctl
	my $w = loaded();
	my $st = $w->{state};
	$w->{cache}->complete_all(9);
	$st->request_rip;
	my $reads = $w->{reads};
	for my $o ([ force => 1 ], [ offline => 1 ], []) {
		my ($ok, $err) = $st->on_load(@$o);
		is($err->{error}, 'drive_busy', "load (@$o) during a rip -> drive_busy");
	}
	is($w->{reads}, $reads, 'load during a rip: no read_toc');
	is(scalar @{ $w->{lookup}{calls} }, 1, 'load during a rip: no lookup');

	$w = loaded();
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	my ($ok, $err) = $st->on_load(force => 1);
	is($err->{error}, 'drive_busy', 'force load during caching -> drive_busy');

	# cd-info runs: drive_busy 'lookup'; load refused
	$w = world();
	$st = $w->{state};
	$st->on_load(offline => 1);
	$w->{cdinfo} = 1;
	is($st->drive_busy, 'lookup', 'cd-info runs -> drive_busy lookup');
	$reads = $w->{reads};
	($ok, $err) = $st->on_load(force => 1);
	is($err->{error}, 'drive_busy', 'load while cd-info runs -> drive_busy');
	is($w->{reads}, $reads, 'load while cd-info runs: no ioctl');
	$st->on_drive_status(1, undef);
	is($st->snapshot->{status}, 'reading', 'polling does nothing while cd-info runs');

	# eject while cd-info runs: kills cd-info and takes the postponed path
	$st->eject;
	is($w->{lookup_kills}, 1, 'eject kills cd-info');
	is_deeply($w->{eject_args}, [1], 'eject while cd-info runs: postponed (was_busy)');
	is($st->snapshot->{status}, 'empty', 'eject: empty');

	# eject without a job: right away
	$w = loaded();
	$w->{state}->eject;
	is_deeply($w->{eject_args}, [0], 'eject without a job: right away');

	# the end of the lookup kills cd-info
	$w = world();
	$st = $w->{state};
	$st->on_load(offline => 1);
	$w->{cdinfo} = 1;
	$w->{lookup}->last_cb->(mkresult());
	is($w->{lookup_kills}, 1, 'lookup done -> cd-info killed');

	# Play/rip while cd-info is still alive: kills it and refuses (the drive must not be read by two processes)
	($ok, $err) = $st->request_play('aa:bb', 1);
	is($err->{error}, 'drive_busy', 'Play while cd-info is alive -> drive_busy');
	is(scalar @{ $w->{cache}{starts} }, 0, 'cache not started while cd-info is alive');
	($ok, $err) = $st->request_rip;
	is($err->{error}, 'drive_busy', 'rip while cd-info is alive -> drive_busy');
	is(scalar @{ $w->{ripper}{enq} }, 0, 'rip not added while cd-info is alive');
	ok($w->{lookup_kills} >= 2, 'the request kills cd-info');
	$w->{cdinfo} = 0;
	($ok, $err) = $st->request_play('aa:bb', 1);
	ok($ok, 'Play after cd-info works');

	# autoRip waits for cd-info to finish
	$w = world(prefs => { onInsert => 'rip' });
	$st = $w->{state};
	$st->on_load;
	$w->{cdinfo} = 1;
	$w->{lookup}->last_cb->(mkresult());
	is(scalar @{ $w->{ripper}{enq} }, 0, 'autoRip waits for cd-info');
	$w->{cdinfo} = 0;
	$st->on_lookup_idle;
	is(scalar @{ $w->{ripper}{enq} }, 1, 'autoRip after cd-info');
	$st->on_lookup_idle;
	is(scalar @{ $w->{ripper}{enq} }, 1, 'autoRip only once');

	# shutdown kills cd-info
	$w = world();
	$w->{cdinfo} = 1;
	$w->{state}->shutdown;
	is($w->{lookup_kills}, 1, 'shutdown kills cd-info');
}

# ---------- eject_event ----------
{
	# without a job: checks the drive
	my $w = loaded();
	my $st = $w->{state};
	$w->{drive} = [ 4, undef ];
	my ($ok, $err, $info) = $st->on_eject_event;
	is($st->snapshot->{status}, 'ready', 'eject_event, the disc still inside -> ignored');
	$w->{drive} = [ 2, undef ];
	$st->on_eject_event;
	is($st->snapshot->{status}, 'empty', 'eject_event, no disc -> empty');

	# during caching: the status is checked right away
	$w = loaded();
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	$w->{drive} = [ 3, undef ];
	$st->on_eject_event;
	is($st->snapshot->{status}, 'ready', 'eject_event during caching, not ready: stays');
	$w->{drive} = [ 4, undef ];
	$st->on_eject_event;
	is($st->snapshot->{status}, 'ready', 'eject_event during caching, same disc: stays');
	$w->{drive} = [ 1, undef ];
	$st->on_eject_event;
	is($st->snapshot->{status}, 'empty', 'eject_event during caching, no disc: empty');

	# during a rip: no ioctl, the check is postponed
	$w = loaded();
	$st = $w->{state};
	$st->request_rip;
	my $calls = $w->{drive_calls};
	$st->on_eject_event;
	is($w->{drive_calls}, $calls, 'eject_event during a rip: no ioctl');
	is($st->snapshot->{status}, 'ready', 'eject_event during a rip: postponed');
	$w->{ripper}{current} = undef;
	$st->on_drive_status(1, undef);
	is($st->snapshot->{status}, 'empty', 'postponed check: disc removed -> empty');

	# postponed check, and there is a (different) disc in the drive: it is read again
	$w = loaded();
	$st = $w->{state};
	$st->on_drive_status(4, undef);
	$st->request_rip;
	$st->on_eject_event;
	$w->{ripper}{current} = undef;
	$w->{toc} = $TOC2;
	$st->on_drive_status(4, undef);
	isnt($st->snapshot->{discid}, $ID, 'postponed check: the new disc is read');

	# rip with eject_after: cyanrip -Q opens the tray -> eject_event does not stop a finished rip
	$w = loaded();
	$st = $w->{state};
	$st->on_drive_status(4, undef);
	$st->request_rip(eject => 1);
	$st->on_eject_event;
	is_deeply($w->{ripper}{aborts}, [], 'eject_event during a rip with eject_after: the rip is not stopped');
	is($st->snapshot->{status}, 'ready', 'eject_event during a rip with eject_after: the state stays');
	$w->{ripper}{current} = undef;    # rip finished
	$st->on_drive_status(2, undef);
	is($st->snapshot->{status}, 'empty', 'after the rip: tray open -> empty');

	# rip without eject_after: the check is postponed, the event does not stop the rip
	$w = loaded();
	$st = $w->{state};
	$st->request_rip(eject => 0);
	$calls = $w->{drive_calls};
	$st->on_eject_event;
	is_deeply($w->{ripper}{aborts}, [], 'eject_event during a rip: no stop (cyanrip fails by itself if the disc is removed)');
	is($w->{drive_calls}, $calls, 'eject_event during a rip: no ioctl');
}

# ---------- small things ----------
{
	# after on_eject a new DISC_OK reads the disc
	my $w = loaded();
	my $st = $w->{state};
	$st->on_drive_status(4, undef);
	$st->on_eject;
	my $r0 = $w->{reads};
	$st->on_drive_status(4, undef);
	is($w->{reads}, $r0 + 1, 'after an eject DISC_OK reads the disc again');
	is($st->snapshot->{discid}, $ID, 'after an eject the disc is loaded again');

	# edit: n must be a number (no warning)
	$w = loaded();
	my @warn;
	local $SIG{__WARN__} = sub { push @warn, @_ };
	my ($ok) = $w->{state}->edit({ tracks => [ { n => 'abc', title => 'X' }, { n => '2', title => 'Two' } ] });
	ok($ok, 'edit with a bad n');
	is($w->{state}->snapshot->{metadata}{tracks}[1]{title}, 'Two', 'edit: a valid n applied');
	is_deeply(\@warn, [], 'edit: no warning for an n that is not a number');

	# rip folder sa ..
	$w = loaded();
	my ($ok2, $err) = $w->{state}->request_rip(dir => '/mnt/../etc');
	is($err->{error}, 'bad_args', 'rip: a folder with .. refused');
	($ok2, $err) = $w->{state}->request_rip(dir => '/mnt/x/..');
	is($err->{error}, 'bad_args', 'rip: a folder ending with .. refused');
}

# ---------- fix round 2: eject_pending, processes on the drive, recheck without polling ----------
{
	# Eject during a rip: until the postponed CDROMEJECT finishes, polling/load/autoRip do not bring the disc back
	my $w = loaded(prefs => { onInsert => 'rip' });
	my $st = $w->{state};
	$st->on_drive_status(4, undef);
	is(scalar @{ $w->{ripper}{enq} }, 1, 'autoRip started a rip');
	$st->eject;
	is_deeply($w->{eject_args}, [1], 'eject during a rip: postponed');
	is(ref $w->{eject_done}, 'CODE', 'eject gets a callback for the end');
	$w->{ripper}{current} = undef;    # cyanrip died, the drive is "free" before CDROMEJECT
	my $reads = $w->{reads};
	$st->on_drive_status(4, undef);
	is($w->{reads}, $reads, 'eject_pending: polling does not read the disc');
	is($st->snapshot->{status}, 'empty', 'eject_pending: stays empty');
	my ($ok, $err) = $st->on_load(force => 1);
	is($err->{error}, 'eject_pending', 'eject_pending: load refused');
	is($w->{reads}, $reads, 'eject_pending: load without ioctl');
	is(scalar @{ $w->{ripper}{enq} }, 1, 'eject_pending: a cancelled rip does not start again');
	$w->{eject_done}->();
	$st->on_drive_status(2, undef);    # tray open
	is($st->snapshot->{status}, 'empty', 'after the eject: empty');
	$st->on_drive_status(4, undef);    # new disc
	is($w->{reads}, $reads + 1, 'after a finished eject the disc is read again');

	# eject without a job: the callback also clears eject_pending
	$w = loaded();
	$w->{state}->eject;
	is_deeply($w->{eject_args}, [0], 'eject without a job: right away');
	$w->{eject_done}->();
	($ok, $err) = $w->{state}->on_load;
	ok($ok, 'after the eject callback load works');
}

{
	# a process on the drive is still dying (for example a killed cd-paranoia): drive busy, no ioctl
	my $w = loaded();
	my $st = $w->{state};
	$w->{procs} = 1;
	is($st->drive_busy, 'process', 'a live process on the drive -> drive_busy process');
	my $calls = $w->{drive_calls};
	$st->on_eject_event;
	is($w->{drive_calls}, $calls, 'eject_event while the process dies: no ioctl');
	my $reads = $w->{reads};
	my ($ok, $err) = $st->on_load(force => 1);
	is($err->{error}, 'drive_busy', 'load while the process dies -> drive_busy');
	is($w->{reads}, $reads, 'load while the process dies: no ioctl');
	$w->{procs} = 0;
	$w->{drive} = [ 2, undef ];
	$st->on_jobs_changed;
	is($st->snapshot->{status}, 'empty', 'postponed check after the process died');
}

{
	# the postponed check works without polling too: the end of a job triggers it (on_jobs_changed)
	my $w = loaded(prefs => { polling => 0 });
	my $st = $w->{state};
	$st->request_rip;
	$st->on_eject_event;
	my $calls = $w->{drive_calls};
	$w->{drive} = [ 2, undef ];
	$st->on_jobs_changed;
	is($w->{drive_calls}, $calls, 'on_jobs_changed while a rip runs: nothing');
	is($st->snapshot->{status}, 'ready', 'the rip still runs: the state stays');
	$w->{ripper}{current} = undef;
	$st->on_jobs_changed;
	is($w->{drive_calls}, $calls + 1, 'end of the job: one drive check');
	is($st->snapshot->{status}, 'empty', 'end of the job: disc removed -> empty');
	$st->on_jobs_changed;
	is($w->{drive_calls}, $calls + 1, 'the check only once');

	# without a postponed check on_jobs_changed does not touch the drive
	$w = loaded();
	$calls = $w->{drive_calls};
	$w->{state}->on_jobs_changed;
	is($w->{drive_calls}, $calls, 'without a postponed check: no ioctl');
}

# ---------- M5: Play while a process on the drive is still dying ----------
{
	my $w = loaded();
	$w->{procs} = 1;
	is($w->{state}->drive_busy, 'process', 'drive_busy process');
	my ($ok, $err) = $w->{state}->request_play('aa:bb', 1);
	ok(!$ok, 'Play while the process dies refused');
	is($err->{error}, 'drive_busy', 'Play while the process dies: drive_busy');
	is($err->{busy}, 'process', 'Play while the process dies: busy process');
	is(scalar @{ $w->{cache}{starts} }, 0, 'cache not started while the process dies');
	is(scalar @{ $w->{plays} }, 0, 'player not touched');
	$w->{procs} = 0;
	($ok, $err) = $w->{state}->request_play('aa:bb', 1);
	ok($ok, 'Play after the process works');
}

# ---------- request_cache: an audiocd:// track played without audiocd play (list after a restart, Add, ...) ----------
{
	my $w = loaded();
	my $st = $w->{state};
	my ($ok, $err) = $st->request_cache($ID, 4);
	ok($ok, 'request_cache: disc in the drive') or diag explain $err;
	is(scalar @{ $w->{cache}{starts} }, 1, 'request_cache starts the cache');
	is($w->{cache}{starts}[0]{n}, 4, 'request_cache: from the requested track');
	is(scalar @{ $w->{plays} }, 0, 'request_cache does not touch the player playlist');

	# cache complete: nothing new
	$w->{cache}->complete_all(9);
	($ok, $err) = $st->request_cache($ID, 2);
	ok($ok, 'request_cache: cache complete -> ok');
	is(scalar @{ $w->{cache}{starts} }, 1, 'a complete cache does not start again');

	# another disc in the drive: a quick refusal
	($ok, $err) = $st->request_cache('xBFBpdDGyUnu4ofAwN5ZrxozKwM-', 1);
	is($err->{error}, 'wrong_disc', 'another disc -> wrong_disc');
	($ok, $err) = $st->request_cache($ID, 42);
	is($err->{error}, 'bad_track', 'missing track -> bad_track');
}
{
	# the same rule for a busy drive as request_play
	my $w = loaded();
	my $st = $w->{state};
	$st->request_rip(profile => 'fast');
	my ($ok, $err) = $st->request_cache($ID, 1);
	is($err->{error}, 'drive_busy', 'request_cache during a rip -> drive_busy');
	is($err->{busy}, 'rip', 'request_cache during a rip: busy rip');
	is(scalar @{ $w->{cache}{starts} }, 0, 'cache not started during a rip');

	$w = loaded();
	$w->{cdinfo} = 1;
	($ok, $err) = $w->{state}->request_cache($ID, 1);
	is($err->{error}, 'drive_busy', 'request_cache while cd-info is alive -> drive_busy');
	is($err->{busy}, 'lookup', 'request_cache: busy lookup');
	ok($w->{lookup_kills} >= 1, 'request_cache kills cd-info');

	$w = loaded();
	$w->{procs} = 1;
	($ok, $err) = $w->{state}->request_cache($ID, 1);
	is($err->{busy}, 'process', 'request_cache while the process dies: busy process');

	$w = loaded(missing => ['flac']);
	($ok, $err) = $w->{state}->request_cache($ID, 1);
	is($err->{error}, 'missing_tools', 'request_cache without flac');

	# the disc is still being read (lookup in progress): not_ready (the ProtocolHandler retries)
	$w = world();
	$w->{state}->on_load;
	($ok, $err) = $w->{state}->request_cache($ID, 1);
	is($err->{error}, 'not_ready', 'disc being read -> not_ready');

	# empty drive
	$w = world();
	($ok, $err) = $w->{state}->request_cache($ID, 1);
	is($err->{error}, 'wrong_disc', 'empty drive -> wrong_disc');
}

# ---------- cache without space: a clear error (cache_no_space) ----------
{
	my $w = loaded();
	$w->{cache}{fail} = { error => 'cache_no_space', needed => 123 };
	my ($ok, $err) = $w->{state}->request_play('aa:bb', 1);
	ok(!$ok, 'Play without space for the cache refused');
	is($err->{error}, 'cache_no_space', 'Play: cache_no_space');
	is($err->{needed}, 123, 'Play: needed');
	is(scalar @{ $w->{plays} }, 0, 'player not touched');
	($ok, $err) = $w->{state}->request_cache($ID, 1);
	is($err->{error}, 'cache_no_space', 'request_cache: cache_no_space');
}

# ---------- 1.0.1: the drive in a separate process, TOC and status arrive asynchronously ----------
{
	# load answers right away (started), state 'reading'; the result arrives later
	my $w = world();
	$w->{async} = 1;
	my $st = $w->{state};
	my ($ok, $err, $what) = $st->on_load;
	ok($ok, 'async load: ok');
	is($what, 'started', 'async load: started');
	is($st->snapshot->{status}, 'reading', 'async load: reading right away');
	is(scalar @{ $w->{toc_cbs} }, 1, 'async load: one TOC request');
	is(scalar @{ $w->{lookup}{calls} }, 0, 'async load: lookup only after the TOC');
	$w->{toc_cbs}[0]->($TOC, undef);
	is($st->snapshot->{discid}, $ID, 'TOC arrived: discid');
	is(scalar @{ $w->{lookup}{calls} }, 1, 'TOC arrived: lookup');

	# a late TOC of a replaced request is ignored
	$w = world();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_load;
	$st->on_load(force => 1);
	is(scalar @{ $w->{toc_cbs} }, 2, 'two TOC requests');
	$w->{toc_cbs}[1]->($TOC2, undef);
	my $id2 = $st->snapshot->{discid};
	ok(defined $id2 && $id2 ne $ID, 'the newer request applied');
	$w->{toc_cbs}[0]->($TOC, undef);
	is($st->snapshot->{discid}, $id2, 'a late TOC of the old request ignored');
	is(scalar @{ $w->{lookup}{calls} }, 1, 'late TOC: no second lookup');
	$w->{toc_cbs}[1]->($TOC, undef);
	is(scalar @{ $w->{lookup}{calls} }, 1, 'a repeated answer of the same request ignored');

	# eject while the TOC is on its way: the result is ignored
	$w = world();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_load;
	$st->on_eject;
	is($st->snapshot->{status}, 'empty', 'eject while the TOC is read: empty');
	$w->{toc_cbs}[0]->($TOC, undef);
	is($st->snapshot->{status}, 'empty', 'TOC after an eject ignored');
	ok(!defined $st->snapshot->{discid}, 'TOC after an eject: no discid');

	# polling: tray open while the TOC is on its way -> empty, the TOC is ignored
	$w = world();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_drive_status(4, undef);
	is($st->snapshot->{status}, 'reading', 'DISC_OK: reading');
	$st->on_drive_status(2, undef);
	is($st->snapshot->{status}, 'empty', 'tray open while reading: empty');
	$w->{toc_cbs}[0]->($TOC, undef);
	is($st->snapshot->{status}, 'empty', 'a late TOC after the tray opened ignored');

	# busy drive: no TOC request
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	$st->request_play('aa:bb', 1);
	($ok, $err) = $st->on_load(force => 1);
	is($err->{error}, 'drive_busy', 'busy: load refused');
	ok(!$w->{toc_cbs}, 'busy: no TOC request is sent');

	# offline load: the lookup gets offline when the TOC arrives
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	($ok, $err, $what) = $st->on_load(offline => 1);
	is($what, 'started', 'offline: started');
	is($st->snapshot->{status}, 'reading', 'offline: reading right away');
	ok(!$st->_ready, 'offline: the disc is not ready while it is read');
	$w->{toc_cbs}[0]->($TOC, undef);
	is(scalar @{ $w->{lookup}{calls} }, 2, 'offline: new lookup');
	ok($w->{lookup}{calls}[-1]{opt}{offline}, 'offline: lookup offline');

	# force load of the same disc: a new lookup
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_load(force => 1);
	is($st->snapshot->{status}, 'reading', 'force: reading right away');
	$w->{toc_cbs}[0]->($TOC, undef);
	is(scalar @{ $w->{lookup}{calls} }, 2, 'force: new lookup');
	is($st->snapshot->{discid}, $ID, 'force: same disc');

	# load without force on a ready disc: the state stays ready while the TOC is on its way, same disc -> nothing
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_load;
	is($st->snapshot->{status}, 'ready', 'load without force: ready while the TOC is read');
	$w->{toc_cbs}[0]->($TOC, undef);
	is($st->snapshot->{status}, 'ready', 'same disc: ready');
	is(scalar @{ $w->{lookup}{calls} }, 1, 'same disc: no new lookup');

	# the helper does not work: error 'helper', the drive is not "empty"
	$w = world(toc_err => 'helper');
	$w->{state}->on_load;
	is($w->{state}->snapshot->{status}, 'error', 'helper error -> error');
	is($w->{state}->snapshot->{errors}[0]{code}, 'helper', 'helper error: code');
	# an exception in request_toc: io error, no hanging in 'reading'
	$w = world();
	$w->{state}{d}{request_toc} = sub { die "broke\n" };
	$w->{state}->on_load;
	is($w->{state}->snapshot->{status}, 'error', 'request_toc dies: error');
}

{
	# a status without information (the helper died, timeout) does not mean the disc was removed
	my $w = loaded();
	my $st = $w->{state};
	$st->on_drive_status(4, undef);
	$st->on_drive_status(undef, 'helper');
	is($st->snapshot->{status}, 'ready', 'helper error in the status: the disc stays');
	$st->on_drive_status(undef, 'drive_timeout');
	is($st->snapshot->{status}, 'ready', 'drive_timeout in the status: the disc stays');

	# eject_event asynchronously: answer 'checking', the check arrives later
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	my ($ok, $err, $what) = $st->on_eject_event;
	is($what, 'checking', 'eject_event: check in progress');
	is($st->snapshot->{status}, 'ready', 'eject_event: the state stays while the check runs');
	$w->{status_cbs}[0]->(4, undef);
	is($st->snapshot->{status}, 'ready', 'eject_event: disc inside -> ignored');
	$st->on_eject_event;
	$w->{status_cbs}[1]->(2, undef);
	is($st->snapshot->{status}, 'empty', 'eject_event: no disc -> empty');

	# eject_event: a job started while the check is on its way -> the check is postponed (recheck)
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_eject_event;
	$st->request_rip;
	$w->{status_cbs}[0]->(2, undef);
	is($st->snapshot->{status}, 'ready', 'check arrived during a rip: no eject');
	$w->{ripper}{current} = undef;
	$st->on_jobs_changed;
	is(scalar @{ $w->{status_cbs} }, 2, 'end of the job: a new check');
	$w->{status_cbs}[1]->(2, undef);
	is($st->snapshot->{status}, 'empty', 'postponed check: empty');

	# on_jobs_changed: at most one check in flight
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	$st->request_rip;
	$st->on_eject_event;
	$w->{ripper}{current} = undef;
	$st->on_jobs_changed;
	$st->on_jobs_changed;
	is(scalar @{ $w->{status_cbs} || [] }, 1, 'recheck: one check in flight');
	$w->{status_cbs}[0]->(undef, 'helper');
	is($st->snapshot->{status}, 'ready', 'recheck without information: the disc stays');
	$st->on_jobs_changed;
	is(scalar @{ $w->{status_cbs} }, 2, 'recheck stays after a helper error: a new check');

	# eject_pending is visible to the Plugin (the helper is paused while the eject runs)
	$w = loaded();
	ok(!$w->{state}->eject_pending, 'eject_pending 0');
	$w->{state}->eject;
	ok($w->{state}->eject_pending, 'eject_pending 1 after an eject');
	$w->{eject_done}->();
	ok(!$w->{state}->eject_pending, 'eject_pending 0 after the eject');
}

{
	# review 1: TOC error helper/drive_timeout -> the next DISC_OK (helper restarted) reads again
	my $w = world();
	$w->{async} = 1;
	my $st = $w->{state};
	$st->on_drive_status(4, undef);
	is($w->{reads}, 1, 'autoLoad: TOC request');
	$w->{toc_cbs}[0]->(undef, 'helper');
	is($st->snapshot->{status}, 'error', 'TOC helper error: error');
	$st->on_drive_status(4, undef);    # the restarted helper reports the status again
	is($w->{reads}, 2, 'after a helper error DISC_OK asks for the TOC again');
	$w->{toc_cbs}[1]->($TOC, undef);
	is($st->snapshot->{discid}, $ID, 'disc loaded after the helper restart');
	$w = world();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_drive_status(4, undef);
	$w->{toc_cbs}[0]->(undef, 'drive_timeout');
	$st->on_drive_status(4, undef);
	is($w->{reads}, 2, 'after drive_timeout DISC_OK asks for the TOC again');

	# a ready disc + load without force that fails with helper/drive_timeout: the disc stays
	for my $e (qw(helper drive_timeout)) {
		$w = loaded();
		$w->{async} = 1;
		$st = $w->{state};
		$st->on_load;
		$w->{toc_cbs}[0]->(undef, $e);
		is($st->snapshot->{status}, 'ready', "ready + load ($e): the disc stays");
		is($st->snapshot->{discid}, $ID, "ready + load ($e): discid stays");
		is($w->{cache}{stops}, 0, "ready + load ($e): cache not stopped");
	}
	# force load with a helper error: the error is shown
	$w = loaded();
	$w->{async} = 1;
	$w->{state}->on_load(force => 1);
	$w->{toc_cbs}[0]->(undef, 'helper');
	is($w->{state}->snapshot->{status}, 'error', 'force load + helper error: error');

	# review 5: a synchronous request error -> load returns the error (CLI ok:0)
	$w = world(toc_err => 'helper');
	my ($ok, $err) = $w->{state}->on_load;
	ok(!$ok, 'synchronous helper error: load is not ok');
	is($err->{error}, 'helper', 'synchronous helper error: code');
	$w = world();
	$w->{state}{d}{request_toc} = sub { die "broke\n" };
	($ok, $err) = $w->{state}->on_load;
	is($err->{error}, 'io', 'request_toc dies: load returns io');
	$w = world();
	($ok, $err, my $what) = $w->{state}->on_load;
	ok($ok, 'synchronous success: ok');

	# review 6: shutdown -> late helper answers do not create a transient 'error' state
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_load(force => 1);
	$st->begin_shutdown;
	$w->{toc_cbs}[0]->(undef, 'helper');
	isnt($st->snapshot->{status}, 'error', 'shutdown: a helper error does not change the state to error');
	$st->on_drive_status(2, undef);
	isnt($st->snapshot->{status}, 'empty', 'shutdown: a status event is ignored');
	$st->shutdown;
	is($w->{kills}, 1, 'shutdown after begin_shutdown still works');
}

{
	# cache resume: only missing tracks (resume => 1), failed ones are skipped
	my $w = loaded();
	my $st = $w->{state};
	$st->request_play('aa:bb', 1);
	$w->{cache}{done} = { 1 => 1, 3 => 1 };
	$st->eject;
	$w->{eject_done}->();
	ok($w->{cache}{forgets} >= 1, 'eject: Cache::forget_failed (errors caused by the removed disc)');
	$w->{cache}{failed} = { 2 => 1 };    # for example a bad sector after inserting again
	my $s0 = @{ $w->{cache}{starts} };
	$st->on_drive_status(4, undef);
	$w->{lookup}->last_cb->(mkresult());
	is(scalar @{ $w->{cache}{starts} }, $s0 + 1, 'resume started');
	is($w->{cache}{starts}[-1]{n}, 4, 'resume: the first track that is neither done nor failed');
	ok($w->{cache}{starts}[-1]{opt}{resume}, 'resume: resume => 1');
	# explicit Play: no resume (the Cache retries failed ones)
	$w->{cache}{busy} = 0;
	$st->request_play('aa:bb', 2);
	ok(!$w->{cache}{starts}[-1]{opt}{resume}, 'Play: no resume');
}

{
	# G2: a ready disc, a plain load, a job on the drive starts while the TOC is on its way -> a TOC error (io) does not eject the disc
	my $w = loaded();
	$w->{async} = 1;
	my $st = $w->{state};
	$st->on_load;
	$st->request_play('aa:bb', 1);    # the cache starts (drive busy) while the TOC is still read
	is($st->drive_busy, 'cache', 'G2: drive busy with the cache');
	$w->{toc_cbs}[0]->(undef, 'io');
	is($st->snapshot->{status}, 'ready', 'G2: io error during a job: the disc stays ready');
	is($st->snapshot->{discid}, $ID, 'G2: discid stays');
	is($w->{cache}{stops}, 0, 'G2: cache not stopped');
	# force load still shows the error
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_load(force => 1);
	$w->{cache}{busy} = 1;    # a job on the drive, but force load: the error is shown
	$w->{toc_cbs}[0]->(undef, 'io');
	is($st->snapshot->{status}, 'error', 'G2: force + io: error');
	# no job on the drive: an io error on a ready disc still applies (the disc is no longer readable)
	$w = loaded();
	$w->{async} = 1;
	$st = $w->{state};
	$st->on_load;
	$w->{toc_cbs}[0]->(undef, 'io');
	is($st->snapshot->{status}, 'error', 'G2: io without a job on the drive: error');
}

{
	# G4: a reinserted disc is still being read -> request_cache returns not_ready (the Waiter retries), not wrong_disc
	my $w = loaded();
	my $st = $w->{state};
	$st->eject;
	$w->{eject_done}->();
	$w->{async} = 1;
	$st->on_drive_status(4, undef);    # disc back: TOC request in progress
	is($st->snapshot->{status}, 'reading', 'G4: reading again: reading');
	my ($ok, $err) = $st->request_cache($ID, 1);
	is($err->{error}, 'not_ready', 'G4: TOC in progress -> not_ready');
	# the TOC arrived, and the drive holds ANOTHER disc (lookup still running): wrong_disc
	$w->{toc_cbs}[0]->($TOC2, undef);
	is($st->snapshot->{status}, 'reading', 'G4: another disc, lookup in progress');
	($ok, $err) = $st->request_cache($ID, 1);
	is($err->{error}, 'wrong_disc', 'G4: a known other disc -> wrong_disc');
}

{
	# G5: a disc swap hidden by the helper pause: after resume a repeated DISC_OK reads the disc (plain load)
	my $w = world();
	my $st = $w->{state};
	$st->on_drive_status(4, undef);
	$w->{lookup}->last_cb->(mkresult());
	is($st->snapshot->{status}, 'ready', 'G5: disc ready');
	my $r0 = $w->{reads};
	# a job on the drive (helper paused), meanwhile the disc is swapped; no status is reported
	$st->request_play('aa:bb', 1);
	$w->{cache}{busy} = 0;    # the cache finished (for example an error because the disc was removed)
	$w->{toc} = $TOC2;
	$st->on_drive_resumed if $st->can('on_drive_resumed');
	$st->on_drive_status(4, undef);    # after resume the helper sends the status again (no change)
	is($w->{reads}, $r0 + 1, 'G5: DISC_OK after resume -> TOC request');
	isnt($st->snapshot->{discid}, $ID, 'G5: new disc loaded');

	# the same disc: load is a no-op (state, lookup and cache stay)
	$w = world();
	$st = $w->{state};
	$st->on_drive_status(4, undef);
	$w->{lookup}->last_cb->(mkresult());
	$st->request_play('aa:bb', 1);
	$w->{cache}{busy} = 0;
	my $l0 = @{ $w->{lookup}{calls} };
	$st->on_drive_resumed if $st->can('on_drive_resumed');
	$st->on_drive_status(4, undef);
	is($st->snapshot->{status}, 'ready', 'G5: same disc after resume: ready');
	is(scalar @{ $w->{lookup}{calls} }, $l0, 'G5: same disc: no new lookup');
	is($w->{cache}{clears}, 0, 'G5: same disc: the cache is not deleted');
	is($w->{cache}{stops}, 0, 'G5: same disc: the cache is not stopped');
	# without resume (polling, same status) there is no new read
	my $r1 = $w->{reads};
	$st->on_drive_status(4, undef);
	is($w->{reads}, $r1, 'G5: repeated DISC_OK without resume: no read');
}

done_testing;
