package Plugins::AudioCD::Metadata::Lookup;

# Order of metadata sources: MusicBrainz -> GnuDB -> CD-Text -> generic.
# Pure Perl, no Slim dependencies: HTTP, process start and timers are injected (the Plugin binds them to LMS).
#
#   http_get => sub ($url, $cb_ok->($body_bytes, $status), $cb_err->($msg))
#   run_cmd  => sub (\@argv, $cb->($stdout_bytes))
#   timer    => sub ($secs, $cb)
#   now      => sub { time in seconds (can be fractional) }
#
# Requests carry no personal data: only disc ID / TOC / CDDB parameters; the getter adds the User-Agent.
# MusicBrainz requests go through a limiter (at least 1 s apart); GnuDB does not need a limiter.
# The response body arrives as bytes: the MusicBrainz parser decodes it itself (JSON::PP->utf8),
# and the GnuDB text is decoded from UTF-8 here before parsing.

use strict;
use warnings;
use utf8;

use Encode ();
use Time::HiRes ();
use Unicode::Normalize ();

use Plugins::AudioCD::DiscId;
use Plugins::AudioCD::Metadata::MusicBrainz;
use Plugins::AudioCD::Metadata::GnuDB;
use Plugins::AudioCD::Metadata::CdText;

use constant MB_INTERVAL    => 1;
use constant CDTEXT_TIMEOUT => 10;    # watchdog for cd-info
use constant LOOKUP_TIMEOUT => 60;    # watchdog for the whole lookup
use constant MB_RETRIES     => 2;     # extra MusicBrainz tries after a busy answer (503/429/5xx) or no answer
use constant MB_RETRY_DELAY => 3;     # s between them

sub new {
	my ($class, %a) = @_;
	die "http_get is required\n" unless ref $a{http_get} eq 'CODE';
	die "timer is required\n"    unless ref $a{timer} eq 'CODE';
	return bless {
		http_get => $a{http_get},
		run_cmd  => $a{run_cmd},
		timer    => $a{timer},
		now      => $a{now} || sub { Time::HiRes::time() },
		version  => defined $a{version} ? $a{version} : '0',
		device   => $a{device},    # string or sub (the Plugin reads the pref for each lookup)
		log      => ref $a{log} eq 'CODE' ? $a{log} : sub { },    # ($level, $message)
		next_mb  => undef,
	}, $class;
}

sub _device {
	my ($self) = @_;
	my $d = ref $self->{device} eq 'CODE' ? $self->{device}->() : $self->{device};
	return defined $d && length $d ? $d : '/dev/cdrom';
}

sub generic_disc {
	my ($toc) = @_;
	my @audio = Plugins::AudioCD::DiscId::audio_tracks($toc);
	my $disc = {
		discid      => undef,
		cddbid      => undef,
		source      => 'generic',
		artist      => 'Unknown Artist',
		album       => 'Audio CD',
		year        => undef,
		disc_number => 1,
		disc_total  => 1,
		compilation => 0,
		tracks      => [ map { { n => $_->{n}, title => 'Track ' . $_->{n}, artist => 'Unknown Artist', length => undef } } @audio ],
	};
	fill_lengths($disc, $toc);
	return $disc;
}

sub fill_lengths {
	my ($disc, $toc) = @_;
	my $len = Plugins::AudioCD::DiscId::track_lengths($toc);
	for my $t (@{ $disc->{tracks} || [] }) {
		$t->{length} = $len->{ $t->{n} } if !defined $t->{length} && defined $len->{ $t->{n} };
	}
	return $disc;
}

# Lower case, no accents, spaces collapsed and trimmed: for comparing album titles.
sub _norm_title {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s = Unicode::Normalize::NFD($s);
	$s =~ s/\p{Mn}//g;
	$s = lc $s;
	$s =~ s/\s+/ /g;
	$s =~ s/^ | $//g;
	return $s;
}

sub _decode_utf8 {
	my ($bytes) = @_;
	return '' unless defined $bytes;
	return Encode::decode('UTF-8', $bytes);
}

# Guard: $cb runs at most once.
sub _once {
	my ($cb) = @_;
	my $fired = 0;
	return sub { return if $fired++; return $cb->(@_) };
}

# HTTP request with a guarantee: exactly one of ok/err runs (a second call is ignored);
# an exception in the ok handler or in the getter itself becomes err.
sub _get {
	my ($self, $url, $ok, $err) = @_;
	my $fired = 0;
	my $e = sub { return if $fired++; $err->(@_) };
	my $o = sub {
		return if $fired++;
		my @a = @_;
		eval { $ok->(@a); 1 } or do { my $m = $@; $err->("handler: $m") };
	};
	eval { $self->{http_get}->($url, $o, $e); 1 } or do {
		my $m = $@;
		$e->("http_get: $m");
	};
	return;
}

# MusicBrainz request through the limiter: each gets its own slot, at least MB_INTERVAL after the previous one.
sub _mb_get {
	my ($self, $url, $ok, $err) = @_;
	my $now  = $self->{now}->();
	my $slot = (defined $self->{next_mb} && $self->{next_mb} > $now) ? $self->{next_mb} : $now;
	$self->{next_mb} = $slot + MB_INTERVAL;
	my $delay = $slot - $now;
	if ($delay > 0) {
		$self->{timer}->($delay, sub { $self->_get($url, $ok, $err) });
	}
	else {
		$self->_get($url, $ok, $err);
	}
	return;
}

sub _track_count {
	my ($toc) = @_;
	return scalar(my @a = Plugins::AudioCD::DiscId::audio_tracks($toc));
}

# A disc without an album AND without an artist is a miss (parse_read returns an empty disc on error).
sub _usable {
	my ($disc) = @_;
	return 0 unless ref $disc eq 'HASH';
	return ((defined $disc->{album} && length $disc->{album}) || (defined $disc->{artist} && length $disc->{artist})) ? 1 : 0;
}

# GnuDB: query -> first match -> read. $cb->($disc|undef) exactly once. A bad/empty answer is a miss.
sub _gnudb {
	my ($self, $toc, $cddbid, $cb) = @_;
	$cb = _once($cb);
	my $v    = $self->{version};
	my $miss = sub { $cb->(undef) };
	$self->_get(
		Plugins::AudioCD::Metadata::GnuDB::query_url($toc, $cddbid, $v),
		sub {
			my ($body, $status) = @_;
			return $cb->(undef) unless defined $status && $status == 200;
			my $text = _decode_utf8($body);
			if (Plugins::AudioCD::Metadata::GnuDB::rejected($text)) {
				# Once per server run: GnuDB does not accept this client yet (registration pending).
				$self->{log}->(warn => 'GnuDB: lookups are refused until GnuDB registers this plugin; no GnuDB data for now')
					unless $self->{gnudb_rejected}++;
				return $cb->(undef);
			}
			my $m = Plugins::AudioCD::Metadata::GnuDB::parse_query($text);
			return $cb->(undef) unless @$m;
			$self->_get(
				Plugins::AudioCD::Metadata::GnuDB::read_url($m->[0]{category}, $m->[0]{id}, $v),
				sub {
					my ($b2, $s2) = @_;
					return $cb->(undef) unless defined $s2 && $s2 == 200;
					my $disc = Plugins::AudioCD::Metadata::GnuDB::parse_read(_decode_utf8($b2), _track_count($toc));
					return $cb->(undef) unless _usable($disc);
					$cb->($disc);
				},
				$miss,
			);
		},
		$miss,
	);
	return;
}

# CD-Text: watchdog CDTEXT_TIMEOUT s; a late result is ignored.
sub _cdtext {
	my ($self, $toc, $cb) = @_;
	return $cb->(undef) unless ref $self->{run_cmd} eq 'CODE';
	$cb = _once($cb);
	my @argv = ('nice', '-n', '10', 'ionice', '-c3', Plugins::AudioCD::Metadata::CdText::command($self->_device));
	$self->{timer}->(CDTEXT_TIMEOUT, sub { $cb->(undef) });
	my $ok = eval {
		$self->{run_cmd}->(\@argv, sub {
			my ($out) = @_;
			my $disc = eval {
				my $text;
				if (defined $out) {
					$text = eval { Encode::decode('UTF-8', $out, Encode::FB_CROAK) };
					$text = Encode::decode('ISO-8859-1', $out) unless defined $text;
				}
				Plugins::AudioCD::Metadata::CdText::parse($text, _track_count($toc));
			};
			$cb->(_usable($disc) ? $disc : undef);
		});
		1;
	};
	$cb->(undef) unless $ok;
	return;
}

sub _candidate_of {
	my ($disc) = @_;
	return { release_id => undef, title => $disc->{album}, artist => $disc->{artist}, disc => $disc };
}

# Assembles the result (without calling the callback); dies on error.
sub _build {
	my ($toc, $ids, $cands, $selected, $fuzzy) = @_;
	for my $c (@$cands) {
		$c->{disc}{discid} = $ids->{discid};
		$c->{disc}{cddbid} = $ids->{cddbid};
		fill_lengths($c->{disc}, $toc);
		$c->{fuzzy} = 1 if $fuzzy;
	}
	my $sel = $cands->[$selected];
	my @covers = $sel->{disc}{source} eq 'musicbrainz' ? Plugins::AudioCD::Metadata::MusicBrainz::cover_urls($sel) : ();
	return {
		discid     => $ids->{discid},
		cddbid     => $ids->{cddbid},
		candidates => $cands,
		selected   => $selected,
		fuzzy      => $fuzzy ? 1 : 0,
		disc       => $sel->{disc},
		cover_urls => \@covers,
	};
}

# lookup($toc, $cb, offline => 1): offline skips MusicBrainz and GnuDB (only CD-Text or generic).
sub lookup {
	my ($self, $toc, $cb, %opt) = @_;
	my $ids = {
		discid => Plugins::AudioCD::DiscId::musicbrainz_id($toc),
		cddbid => Plugins::AudioCD::DiscId::cddb_id($toc),
	};
	my $count = _track_count($toc);
	my $done  = 0;

	# Delivery: exactly once; if assembling fails, it goes on to the next source.
	my $deliver = sub {
		my ($cands, $sel, $fuzzy, $next) = @_;
		return if $done;
		my $res = eval { _build($toc, $ids, $cands, $sel, $fuzzy) };
		if (!$res) { return $next ? $next->() : undef }
		$done = 1;
		$cb->($res);
		return;
	};

	my $fallback_generic = sub {
		return if $done;
		my $res = eval { _build($toc, $ids, [ _candidate_of(generic_disc($toc)) ], 0, 0) }
			|| { discid => $ids->{discid}, cddbid => $ids->{cddbid}, candidates => [], selected => 0, fuzzy => 0,
				disc => generic_disc($toc), cover_urls => [] };
		$done = 1;
		$cb->($res);
		return;
	};
	my $try_cdtext = sub {
		return if $done;
		$self->_cdtext($toc, sub {
			my ($d) = @_;
			return if $done;
			return $fallback_generic->() unless $d;
			$deliver->([ _candidate_of($d) ], 0, 0, $fallback_generic);
		});
	};
	my $try_gnudb = sub {
		return if $done;
		$self->_gnudb($toc, $ids->{cddbid}, sub {
			my ($d) = @_;
			return if $done;
			return $try_cdtext->() unless $d;
			$deliver->([ _candidate_of($d) ], 0, 0, $try_cdtext);
		});
	};

	# Overall watchdog: whatever hangs, the lookup ends generic.
	$self->{timer}->(LOOKUP_TIMEOUT, sub { $fallback_generic->() });

	if ($opt{offline}) { $try_cdtext->(); return }

	my $mb_url = Plugins::AudioCD::Metadata::MusicBrainz::discid_url($ids->{discid}, Plugins::AudioCD::DiscId::mb_toc_string($toc));
	my $mb_tries = 0;
	my $mb_try;
	# MusicBrainz busy (503/429/5xx): try again a few times before GnuDB. Not after 404 (the disc is not there)
	# or a timeout / network error (a retry would only make the wait longer).
	my $mb_retry = sub {
		return if $done;
		if ($mb_tries++ >= MB_RETRIES) { undef $mb_try; return $try_gnudb->() }
		$self->{timer}->(MB_RETRY_DELAY, sub { $mb_try->() unless $done });
	};
	my $mb_done = sub {
		my ($body, $status) = @_;
		return $mb_retry->() if defined $status && ($status == 429 || $status >= 500);
		undef $mb_try;    # no more tries: breaks the closure cycle
		return $try_gnudb->() unless $status == 200;
		my $cands = Plugins::AudioCD::Metadata::MusicBrainz::parse_releases($body, $ids->{discid}, $count);
		return $try_gnudb->() unless @$cands;

		my $exact = Plugins::AudioCD::Metadata::MusicBrainz::has_exact_match($body, $ids->{discid});
		return $deliver->($cands, 0, 0, $try_gnudb) if $exact;
		# One approximate candidate: marked fuzzy, GnuDB is not needed.
		return $deliver->($cands, 0, 1, $try_gnudb) if @$cands < 2;

		# Approximate match with several releases: GnuDB helps to preselect the right release.
		$self->_gnudb($toc, $ids->{cddbid}, sub {
			my ($g) = @_;
			return if $done;
			my $sel = 0;
			if ($g) {
				my $want = _norm_title($g->{album});
				for my $i (0 .. $#$cands) {
					if (length $want && _norm_title($cands->[$i]{title}) eq $want) { $sel = $i; last }
				}
			}
			$deliver->($cands, $sel, 1, $try_gnudb);
		});
	};

	# The LMS getter reports an HTTP error status as an error message ("503 Service Unavailable" ...).
	my $mb_err = sub {
		my ($msg) = @_;
		return $mb_retry->() if defined $msg && $msg =~ /\b(?:429|5\d\d)\b/;
		undef $mb_try;
		$try_gnudb->();
	};
	$mb_try = sub { $self->_mb_get($mb_url, $mb_done, $mb_err) };
	$mb_try->();
	return;
}

1;
