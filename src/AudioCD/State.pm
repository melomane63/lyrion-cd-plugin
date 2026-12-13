package Plugins::AudioCD::State;

# State of the disc in the drive and rules for jobs (Play cache, rip). Pure Perl, no Slim dependencies:
# everything that touches LMS, the drive or the network is injected (Plugin.pm binds it to LMS, tests to fake objects).
#
# Dependencies (new):
#   pref        => sub($key) -> value from the plugin.audiocd prefs        (required)
#   request_toc => sub($dev, $cb->($toc, $err))  TOC asynchronously (helper process) (required)
#   lookup      => object with ->lookup($toc, $cb, offline => 0|1)          (required)
#   metacache   => Plugins::AudioCD::MetaCache                             (required)
#   cache       => Plugins::AudioCD::Cache                                 (required)
#   ripper      => Plugins::AudioCD::Ripper                                (required)
#   rips_dir    => sub -> default folder for rips
#   media_dirs  => sub -> [LMS music folders] (characters); rip dir from a request only under them or rips_dir
#   fetch_cover => sub(\@urls, $dest_path, $cb->($ok))
#   play        => sub($client_id, \@urls, $start_index) -> ($ok, $err)
#   auto_player => sub -> ($client_id, undef) | (undef, $reason)   player for onInsert = play (free)
#   released    => sub($discid)   the disc is no longer in the drive: players playing it stop, the list is cleared
#   eject       => sub($was_busy, $done)    $done->() when CDROMEJECT finishes or gives up
#   missing_tools => sub -> names of missing tools
#   notify      => sub($history_entry)       end of a rip (when the notify pref is set)
#   kill_all    => sub                        shutdown: kills all processes
#   request_status => sub($dev, $cb->($code, $err))  drive status asynchronously (eject_event, recheck)
#   lookup_busy => sub -> 0|1                 whether cd-info (Lookup) is running, which holds the drive
#   kill_lookup => sub                        kills cd-info (asynchronously)
#   drive_procs => sub -> number              live processes on the drive (and those still dying)
#   on_change   => sub                        state changed
#   log         => sub($level, $message)
#
# Rules: the drive does one thing (cache, rip or cd-info from Lookup); while a rip or cd-info runs there are no
# requests to the drive (load, eject_event). Extraction for Play (cache) takes minutes, so status and TOC
# are checked then: an open tray interrupts everything, and another disc must not be read as the old one; ioctls run in the helper process (DriveHelper), never in LMS, so
# TOC and status arrive asynchronously: the answer to a superseded request (a newer load, an eject) is ignored;
# 'helper' / 'drive_timeout' errors in the status carry no information about the disc and do not eject it;
# Play during a rip only if the whole disc is in the cache;
# a second Play of the same disc uses the same cache; eject interrupts all jobs and clears the disc state,
# players stop (released), but the cache stays and is deleted only when ANOTHER disc is inserted
# (or at shutdown); the same disc inserted again resumes extracting the missing tracks;
# late answers (lookup, cover) for the old disc are ignored (generation counter).

use strict;
use warnings;
use utf8;

use Plugins::AudioCD::DiscId;
use Plugins::AudioCD::DriveOffset;
use Plugins::AudioCD::Library;
use Plugins::AudioCD::Metadata::Lookup;
use Plugins::AudioCD::Metadata::MusicBrainz;
use Plugins::AudioCD::Profiles;
use Plugins::AudioCD::Ripper;
use Plugins::AudioCD::Tools;
use Plugins::AudioCD::Url;

use constant CDS_DISC_OK => 4;
use constant CDS_NO_DISC => 1;
use constant CDS_TRAY_OPEN => 2;
# A cached result from GnuDB or CD-Text (MusicBrainz had nothing or was busy) is looked up again
# when the disc is inserted after this many seconds: the disc ID may have been added to MusicBrainz since.
use constant RELOOKUP_AFTER => 3600;

my @REQUIRED = qw(pref request_toc lookup metacache cache ripper);
my %NOOP = (
	rips_dir      => sub { undef },
	media_dirs    => sub { [] },
	fetch_cover   => sub { },
	play          => sub { (undef, { error => 'no_player' }) },
	auto_player   => sub { (undef, 'no player selected') },
	released      => sub { },
	eject         => sub { },
	missing_tools => sub { () },
	notify        => sub { },
	kill_all      => sub { },
	request_status => sub { $_[1]->(undef, 'helper') },
	lookup_busy   => sub { 0 },
	kill_lookup   => sub { },
	drive_procs   => sub { 0 },
	on_change     => sub { },
	log           => sub { },
);

sub new {
	my ($class, %d) = @_;
	for (@REQUIRED) { die "State: $_ is required\n" unless $d{$_} }
	$d{$_} ||= $NOOP{$_} for keys %NOOP;
	my $self = bless { d => \%d, gen => 0, last_drive => undef, stopped => 0, rip_dirs => {} }, $class;
	$self->_reset('empty');
	my $h = $d{ripper}->history;
	$self->{seen_rip} = @$h ? $h->[0]{id} : undef;    # old history is not reported
	return $self;
}

# ---------- helpers ----------

sub _pref   { my ($self, $k) = @_; return $self->{d}{pref}->($k) }
sub _device { my ($self) = @_; my $d = $self->_pref('device'); return defined $d && length $d ? $d : '/dev/cdrom' }
sub _log    { my ($self, $lvl, $msg) = @_; eval { $self->{d}{log}->($lvl, $msg); 1 }; return }
sub _err    { my ($code, %x) = @_; return (undef, { error => $code, %x }) }

sub _changed {
	my ($self) = @_;
	eval { $self->{d}{on_change}->(); 1 } or $self->_log(warn => "on_change: $@");
	return;
}

sub _reset {
	my ($self, $status, @errors) = @_;
	$self->{status}      = $status;
	$self->{toc}         = undef;
	$self->{discid}      = undef;
	$self->{cddbid}      = undef;
	$self->{candidates}  = [];
	$self->{release_idx} = 0;
	$self->{fuzzy}       = 0;
	$self->{disc}        = undef;
	$self->{cover_urls}  = [];
	$self->{errors}      = [@errors];
	return;
}

sub status { return $_[0]{status} }

sub _ready { my ($self) = @_; return $self->{status} eq 'ready' && $self->{disc} && $self->{toc} ? 1 : 0 }

sub _audio { my ($self) = @_; return map { $_->{n} } Plugins::AudioCD::DiscId::audio_tracks($self->{toc}) }

sub _missing {
	my ($self, @want) = @_;
	my %m = map { $_ => 1 } $self->{d}{missing_tools}->();
	return grep { $m{$_} } @want;
}

sub _cover_file {
	my ($self) = @_;
	return undef unless defined $self->{discid};
	my $p = eval { $self->{d}{metacache}->cover_path($self->{discid}) };
	return defined $p && -f $p ? $p : undef;
}

sub _cache_complete {
	my ($self) = @_;
	my $c = $self->{d}{cache};
	my $id = $c->discid;
	return 0 unless defined $id && defined $self->{discid} && $id eq $self->{discid} && $self->{toc};
	for my $n ($self->_audio) { return 0 unless $c->ready($n) }
	return 1;
}

# 'rip' | 'cache' | 'lookup' (cd-info) | 'process' (a process on the drive is still dying) | 'none'
sub drive_busy {
	my ($self) = @_;
	return 'rip'    if $self->{d}{ripper}->busy;
	return 'cache'  if $self->{d}{cache}->busy;
	return 'lookup' if $self->{d}{lookup_busy}->();
	return 'process' if $self->{d}{drive_procs}->() > 0;
	return 'none';
}

# The drive is free or only extracting tracks for Play: status and TOC may be read.
sub _checkable { my ($self) = @_; return $self->drive_busy =~ /^(?:none|cache)\z/ ? 1 : 0 }

# The disc is no longer in the drive: before stopping the cache, so the player stops and does not go on to the next track.
sub _release {
	my ($self) = @_;
	my $id = $self->{discid};
	return unless defined $id;
	eval { $self->{d}{released}->($id); 1 } or $self->_log(warn => "releasing the player: $@");
	return;
}

sub _kill_lookup {
	my ($self) = @_;
	return unless $self->{d}{lookup_busy}->();
	eval { $self->{d}{kill_lookup}->(); 1 } or $self->_log(warn => "cd-info: $@");
	return;
}

# Interrupts jobs on a disc that is no longer in the drive. Cache: extraction stops, and finished tracks stay
# (disc ejected); clear_cache => 1 only when another disc is in the drive (or a disc without audio tracks).
sub _drop_disc {
	my ($self, %o) = @_;
	$self->_kill_lookup;
	delete @$self{qw(pending_autorip pending_autoplay)};
	my $c = $self->{d}{cache};
	# tracks that failed because the disc was removed are not "failed": resuming extracts them when the disc comes back
	eval { $c->stop; $c->forget_failed if $c->can('forget_failed'); $c->clear if $o{clear_cache}; 1 } or $self->_log(warn => "cache: $@");
	my $r = $self->{d}{ripper};
	if ($r->busy) { eval { $r->abort_all('ejected'); 1 } or $self->_log(warn => "rip: $@") }
	return;
}

# ---------- disc ----------

# on_load(offline => 0|1, force => 0|1) -> ($ok, $err, 'started')
# The TOC is requested from the helper process; the answer arrives later (_on_toc). The state becomes 'reading' right away
# (except for a load without force/offline on a disc that is already loaded: it stays until the TOC shows the same disc).
sub on_load {
	my ($self, %o) = @_;
	return _err('stopped') if $self->{stopped};
	return _err('eject_pending') if $self->{eject_pending};
	# busy drive: no requests to the drive (the helper is paused); the disc is checked when the job finishes.
	# Extraction for Play: a plain load only compares the TOC (same disc: nothing, another: replacement).
	my $busy = $self->drive_busy;
	return _err('drive_busy', busy => $busy) if $busy ne 'none' && !($busy eq 'cache' && !$o{force} && !$o{offline});
	my $req = ++$self->{toc_seq};
	$self->{toc_pending} = $req;
	my %opt = (offline => $o{offline} ? 1 : 0, force => $o{force} ? 1 : 0);
	if ($opt{force} || $opt{offline} || $self->{status} !~ /^(?:ready|reading)\z/) {
		$self->{status} = 'reading';
		$self->{errors} = [];
		$self->_changed;
	}
	# An error that arrives right away (the request fails, the helper is not running) is returned to the caller (CLI ok:0).
	my ($in_call, $sync_err) = (1, undef);
	my $sent = eval {
		$self->{d}{request_toc}->($self->_device, sub {
			my ($toc, $err) = @_;
			$sync_err = ref $toc eq 'HASH' ? undef : ($err // 'io') if $in_call;
			$self->_on_toc($req, \%opt, @_);
		});
		1;
	};
	$in_call = 0;
	unless ($sent) {
		$self->_log(warn => "TOC request: $@");
		$sync_err = 'io';
		$self->_on_toc($req, \%opt, undef, 'io');
	}
	return _err($sync_err) if defined $sync_err;
	return (1, undef, 'started');
}

# TOC (or error) from the helper process for request $req; a stale request is ignored.
sub _on_toc {
	my ($self, $req, $opt, $toc, $err) = @_;
	return if $self->{stopped} || !defined $self->{toc_pending} || $self->{toc_pending} != $req;
	delete $self->{toc_pending};
	return if $self->{eject_pending};
	my %o = %$opt;
	$toc = undef unless ref $toc eq 'HASH';
	$err = 'io' if !$toc && !defined $err;

	if (!$toc) {
		# an answer without information about the disc: the helper is not running / did not answer, or the drive in the meantime
		# started a job (for example Play while the TOC is being read), so the TOC ioctl failed because of that, not because of the disc
		my $no_info = $err =~ /^(?:helper|drive_timeout)\z/ ? 1 : 0;
		my $busy = $self->drive_busy;
		if ($no_info || ($busy ne 'none' && !($busy eq 'cache' && $err eq 'no_disc'))) {
			# the next DISC_OK (restarted helper, end of a job) reads again
			$self->{last_drive} = 0;
			# a loaded disc stays when a plain load (without force/offline) fails
			if (!$o{force} && !$o{offline} && $self->_ready) {
				$self->_log(warn => "TOC not read ($err" . ($no_info ? '' : ", drive busy: $busy") . "); the disc stays loaded");
				return;
			}
		}
		if ($err eq 'no_disc') {
			$self->_release;
			$self->{seen_empty} = 1 if defined $self->{discid};
		}
		$self->_drop_disc if defined $self->{discid};
		$self->{gen}++;
		$self->_reset($err eq 'no_disc' ? 'empty' : 'error', { code => $err });
		$self->_changed;
		return;
	}
	my @audio = Plugins::AudioCD::DiscId::audio_tracks($toc);
	if (!@audio) {
		$self->_release;
		$self->_drop_disc(clear_cache => 1);    # another (non-audio) disc: the cache of the ejected disc is no longer needed
		$self->{gen}++;
		$self->_reset('empty', { code => 'no_audio' });
		$self->_changed;
		return;
	}

	my $id = Plugins::AudioCD::DiscId::musicbrainz_id($toc);
	my $same = defined $self->{discid} && $self->{discid} eq $id;
	return if $same && !$o{force} && !$o{offline} && $self->{status} =~ /^(?:reading|ready)\z/;

	# a disc actually inserted (the drive was empty / tray open, or the disc was replaced): onInsert = play.
	# The first read after LMS start and reading the same disc again do not count.
	my $inserted = delete $self->{seen_empty} || (defined $self->{discid} && !$same) ? 1 : 0;
	if (defined $self->{discid} && !$same) {    # replaced disc
		$self->_release;
		$self->_drop_disc(clear_cache => 1);
	}
	$self->{pending_autoplay} = $id if $inserted;
	# the cache of the ejected disc (State is empty) is deleted only when another disc is in the drive
	my $cid = $self->{d}{cache}->discid;
	if (defined $cid && $cid ne $id) {
		eval { $self->{d}{cache}->clear; 1 } or $self->_log(warn => "cache: $@");
	}
	my $gen = ++$self->{gen};
	$self->_reset('reading');
	$self->{toc}    = $toc;
	$self->{discid} = $id;
	$self->{cddbid} = Plugins::AudioCD::DiscId::cddb_id($toc);

	unless ($o{offline} || $o{force}) {
		my $cached = eval { $self->{d}{metacache}->get($id) };
		if (ref $cached eq 'HASH' && ref $cached->{disc} eq 'HASH' && !$self->_relookup($id, $cached)) {
			$self->_apply($cached);
			return;
		}
	}
	$self->_changed;

	my $offline = $o{offline} ? 1 : 0;
	my $ok = eval {
		$self->{d}{lookup}->lookup($toc, sub {
			my ($res) = @_;
			return if $self->{stopped} || $gen != $self->{gen};
			$self->on_lookup_done($res, offline => $offline);
		}, $offline ? (offline => 1) : ());
		1;
	};
	unless ($ok) {
		$self->_log(warn => "lookup: $@");
		my $disc = Plugins::AudioCD::Metadata::Lookup::generic_disc($toc);
		$disc->{discid} = $id;
		$disc->{cddbid} = $self->{cddbid};
		$self->on_lookup_done({ discid => $id, cddbid => $self->{cddbid}, candidates => [], selected => 0, disc => $disc, cover_urls => [] }, offline => 1);
	}
	return;
}

# Cached result without MusicBrainz data (GnuDB, CD-Text) and older than RELOOKUP_AFTER: look it up again.
# A manual edit is the user's decision and stays (it also wins over a new result).
sub _relookup {
	my ($self, $id, $cached) = @_;
	my $src = $cached->{disc}{source} // '';
	return 0 unless $src eq 'gnudb' || $src eq 'cdtext';
	my $mc = $self->{d}{metacache};
	my $age = $mc->can('age') ? eval { $mc->age($id) } : undef;
	return defined $age && $age >= RELOOKUP_AFTER ? 1 : 0;
}

# Lookup (or cache) result. Generic and offline results are not cached; a manual edit wins.
sub on_lookup_done {
	my ($self, $res, %o) = @_;
	return if $self->{stopped};
	return unless ref $res eq 'HASH' && ref $res->{disc} eq 'HASH' && defined $self->{discid};
	return if defined $res->{discid} && $res->{discid} ne $self->{discid};

	unless ($o{offline}) {
		my $mc = $self->{d}{metacache};
		if (($res->{disc}{source} // '') ne 'generic') {
			eval { $mc->put($self->{discid}, $res); 1 } or $self->_log(warn => "MetaCache: $@");
		}
		my $merged = eval { $mc->get($self->{discid}) };
		$res = $merged if ref $merged eq 'HASH' && ref $merged->{disc} eq 'HASH';
	}
	$self->_kill_lookup;    # the result arrived: cd-info is no longer needed (releases the drive)
	$self->_apply($res);
	return;
}

sub _apply {
	my ($self, $res) = @_;
	my $c = ref $res->{candidates} eq 'ARRAY' ? $res->{candidates} : [];
	my $sel = $res->{selected} // 0;
	$sel = 0 unless $sel =~ /^\d+\z/ && ($sel < @$c || !@$c);
	$self->{candidates}  = $c;
	$self->{release_idx} = $sel + 0;
	$self->{fuzzy}       = $res->{fuzzy} ? 1 : 0;
	$self->{disc}        = $res->{disc};
	$self->{cover_urls}  = ref $res->{cover_urls} eq 'ARRAY' ? $res->{cover_urls} : [];
	$self->{status}      = 'ready';
	$self->{errors}      = [];
	$self->_fetch_cover;
	$self->_changed;
	$self->_auto_rip;
	$self->_auto_play;
	$self->_resume_cache;
	return;
}

# The same disc inserted again after an eject: resumes extracting the missing tracks (finished ones are not touched).
# Does not run if the drive is busy (for example autoRip has just started) or the cache is complete. Failed tracks
# (for example a bad sector) are not retried on every _apply: only on an explicit Play/ensure of that track.
sub _resume_cache {
	my ($self) = @_;
	return if $self->{stopped} || $self->{eject_pending} || !$self->_ready;
	my $c = $self->{d}{cache};
	return unless $c->can('resumable') && $c->resumable($self->{discid});
	return if $self->drive_busy ne 'none';
	my %failed = map { $_ => 1 } @{ $c->status->{failed} || [] };
	my ($first) = grep { !$c->ready($_) && !$failed{$_} } $self->_audio;
	return unless defined $first;
	my ($ok, $err) = $self->_start_cache($first, resume => 1);
	$self->_log(warn => 'cache resume not started: ' . ($err->{error} // '?')) unless $ok;
	return;
}

sub _fetch_cover {
	my ($self) = @_;
	return if $self->_cover_file || !@{ $self->{cover_urls} };
	my $dest = eval { $self->{d}{metacache}->cover_path($self->{discid}) } or return;
	my $gen = $self->{gen};
	eval {
		$self->{d}{fetch_cover}->([ @{ $self->{cover_urls} } ], $dest, sub {
			return if $self->{stopped} || $gen != $self->{gen};
			$self->_changed;
		});
		1;
	} or $self->_log(warn => "cover: $@");
	return;
}

sub _auto_rip {
	my ($self) = @_;
	return if $self->{eject_pending};
	return unless ($self->_pref('onInsert') // '') eq 'rip';
	my $id = $self->{discid};
	# The same disc after a restart or after being inserted again is not ripped again.
	return if grep { defined $_->{discid} && $_->{discid} eq $id && ($_->{result} // '') =~ /^(?:ok|accurip_mismatch)\z/ }
		@{ $self->{d}{ripper}->history };
	if ($self->{d}{lookup_busy}->()) {    # cd-info still holds the drive: rip when it finishes (on_lookup_idle)
		$self->{pending_autorip} = $id;
		return;
	}
	delete $self->{pending_autorip};
	my ($ok, $err) = $self->request_rip(profile => $self->_pref('autoRipProfile'));
	$self->_log(warn => "automatic rip not started: $err->{error}") unless $ok;
	return;
}

# Disc just inserted (pending_autoplay): plays it on the chosen player, if the player is not playing.
# While cd-info or a dying process holds the drive it stays postponed (on_lookup_idle, on_jobs_changed).
sub _auto_play {
	my ($self) = @_;
	return if $self->{stopped} || $self->{eject_pending} || !$self->_ready;
	my $id = $self->{pending_autoplay};
	return unless defined $id;
	if ($id ne $self->{discid} || ($self->_pref('onInsert') // '') ne 'play') {
		delete $self->{pending_autoplay};
		return;
	}
	return if $self->drive_busy =~ /^(?:lookup|process)\z/;
	delete $self->{pending_autoplay};
	my ($client, $why) = $self->{d}{auto_player}->();
	unless (defined $client) {
		$self->_log(warn => "automatic play skipped: $why");
		return;
	}
	my ($first) = $self->_audio;
	my ($ok, $err) = $self->request_play($client, $first);
	$self->_log(warn => "automatic play not started: $err->{error}") unless $ok;
	return;
}

# The Plugin reports that cd-info has finished: the postponed automatic rip or playback.
sub on_lookup_idle {
	my ($self) = @_;
	$self->_auto_play;
	my $id = delete $self->{pending_autorip};
	return if $self->{stopped} || !defined $id || !defined $self->{discid} || $id ne $self->{discid} || !$self->_ready;
	$self->_auto_rip;
	return;
}

sub on_eject {
	my ($self) = @_;
	$self->_release;
	$self->_drop_disc;
	$self->{gen}++;
	delete $self->{toc_pending};    # a TOC still in flight belongs to the ejected disc
	$self->{last_drive} = 0;    # the next DISC_OK reads the disc again
	delete $self->{recheck};
	$self->_reset('empty');
	$self->_changed;
	return (1, undef);
}

sub eject_pending { return $_[0]{eject_pending} ? 1 : 0 }

# The helper process resumes polling after a pause (job on the drive finished): a disc change during the pause
# was not reported, so the last status is forgotten. A DISC_OK that the helper sends again reads the TOC
# (plain load: the same disc stays as it is, another disc is loaded).
sub on_drive_resumed {
	my ($self) = @_;
	$self->{last_drive} = undef;
	return;
}

# Eject command: interrupts jobs, then ejects the disc.
sub eject {
	my ($self) = @_;
	my $was_busy = $self->drive_busy ne 'none' ? 1 : 0;
	$self->on_eject;
	# Until the postponed CDROMEJECT finishes, the disc does not come back into the state (polling, load, autoRip are idle).
	my $token = ++$self->{eject_seq};
	$self->{eject_pending} = $token;
	my $done = sub {
		delete $self->{eject_pending} if ($self->{eject_pending} // 0) == $token;
		return;
	};
	eval { $self->{d}{eject}->($was_busy, $done); 1 } or do {
		my $e = $@;
		$done->();
		return _err('eject', message => "$e");
	};
	return (1, undef);
}

# Drive status from the helper process (asynchronous); an exception in the request = an answer without information.
sub _request_status {
	my ($self, $cb) = @_;
	my $sent = eval { $self->{d}{request_status}->($self->_device, $cb); 1 };
	unless ($sent) {
		$self->_log(warn => "status request: $@");
		$cb->(undef, 'helper');
	}
	return;
}

# End or change of a job (Cache, Ripper, cd-info): the postponed eject_event check runs even without polling.
# At most one check in flight; the answer goes through on_drive_status (which checks the busy drive again).
sub on_jobs_changed {
	my ($self) = @_;
	$self->_auto_play;
	return unless $self->{recheck};
	return if $self->{stopped} || $self->{eject_pending} || $self->{recheck_inflight} || !$self->_checkable;
	$self->{recheck_inflight} = 1;
	$self->_request_status(sub {
		delete $self->{recheck_inflight};
		$self->on_drive_status(@_);
	});
	return;
}

# Status without information about the disc: the helper is not running or did not answer in time.
sub _no_info { my ($code, $err) = @_; return !defined $code && defined $err && $err =~ /^(?:helper|drive_timeout)\z/ ? 1 : 0 }

# The drive is reliably without a disc: the next disc read was really inserted. "Not ready" (spinning up) does not count.
sub _note_empty {
	my ($self, $code) = @_;
	$self->{seen_empty} = 1 if defined $code && ($code == CDS_NO_DISC || $code == CDS_TRAY_OPEN);
	return;
}

# Is there anything to eject: a loaded disc or a TOC still being read.
sub _has_disc { my ($self) = @_; return defined $self->{discid} || defined $self->{toc_pending} }

# Polling (a helper process event, only on change) or the answer to a check: drive status (CDS_*)
# or an error. Does nothing while a rip or cd-info runs.
sub on_drive_status {
	my ($self, $code, $err) = @_;
	return if $self->{stopped} || $self->{eject_pending} || !$self->_checkable;
	$self->_note_empty($code);
	if ($self->drive_busy eq 'cache' && !_no_info($code, $err)) {
		# Extraction for Play: only a reliably empty drive interrupts; "not ready" and errors are transient,
		# but after them DISC_OK compares the TOC again (the disc may have been replaced).
		if (defined $code && ($code == CDS_NO_DISC || $code == CDS_TRAY_OPEN)) {
			return $self->on_eject;
		}
		my $check = delete $self->{recheck} || !$self->{last_drive};
		my $ok = defined $code && $code == CDS_DISC_OK ? 1 : 0;
		$self->{last_drive} = $ok;
		$self->on_load if $ok && $check;
		return;
	}
	return if _no_info($code, $err);    # recheck stays: it is checked again when the helper works again
	my $ok   = defined $code && $code == CDS_DISC_OK ? 1 : 0;
	my $prev = $self->{last_drive};
	$self->{last_drive} = $ok;
	if (delete $self->{recheck}) {    # postponed eject_event: the job has finished, now it is checked
		return $self->on_load if $ok;
		return $self->on_eject if $self->_has_disc;
	}
	if ($ok) {
		$self->on_load if !$prev && $self->_pref('autoLoad');
		return;
	}
	if (defined $err && $err eq 'permission') {
		return if $self->{status} eq 'error';
		$self->_drop_disc if defined $self->{discid};
		$self->{gen}++;
		delete $self->{toc_pending};
		$self->_reset('error', { code => 'permission' });
		$self->_changed;
		return;
	}
	$self->on_eject if $self->_has_disc;
	return;
}

# udev: disc removed. Without a job the helper process is asked for the status (asynchronous -> 'checking', and
# 'ignored'/'ejected' only if the answer arrives right away); during a job there are no requests to the drive: a rip with
# eject_after (cyanrip -Q opens the tray itself) is not interrupted, and otherwise the check is postponed to the end of the job
# (a disc removed in the middle of a job brings down cd-paranoia/cyanrip, so the job ends anyway).
sub on_eject_event {
	my ($self) = @_;
	return _err('stopped') if $self->{stopped};
	my $busy = $self->drive_busy;
	if ($busy ne 'none' && $busy ne 'cache') {
		my $cur = $busy eq 'rip' ? $self->{d}{ripper}->status->{current} : undef;
		if ($cur && $cur->{eject_after}) {
			$self->{last_drive} = 1;    # after the rip polling sees the open tray
			return (1, undef, 'eject_after');
		}
		$self->{recheck} = 1;
		return (1, undef, 'deferred');
	}
	my $what = 'checking';
	$self->_request_status(sub {
		my ($code, $err) = @_;
		return if $self->{stopped};
		if ($self->{eject_pending} || !$self->_checkable || _no_info($code, $err)) {
			$self->{recheck} = 1;    # the job has started (or there is no answer): checked when the drive is free
			$what = 'deferred';
			return;
		}
		my $caching = $self->drive_busy eq 'cache';
		if (defined $code && $code == CDS_DISC_OK) {
			$what = 'ignored';
			$self->on_load if $caching;    # non-audio or another disc while extracting: compare the TOC
			return;
		}
		if ($caching && !(defined $code && ($code == CDS_NO_DISC || $code == CDS_TRAY_OPEN))) {
			$self->{last_drive} = 0;    # transient state: the next DISC_OK compares the TOC
			$what = 'ignored';
			return;
		}
		$self->_note_empty($code);
		$self->on_eject;
		$what = 'ejected';
	});
	return (1, undef, $what);
}

# ---------- metadata ----------

sub select_release {
	my ($self, $i) = @_;
	return _err('no_disc') unless $self->_ready;
	my $c = $self->{candidates};
	return _err('bad_index') unless defined $i && $i =~ /^\d+\z/ && $i < @$c;
	my $cand = $c->[$i];
	$self->{release_idx} = $i + 0;
	$self->{disc} = $cand->{disc};
	my @urls = ($cand->{disc}{source} // '') eq 'musicbrainz' ? Plugins::AudioCD::Metadata::MusicBrainz::cover_urls($cand) : ();
	if (@urls) {
		my $old = $self->_cover_file;
		unlink $old if defined $old;
		$self->{cover_urls} = \@urls;
	}
	eval {
		$self->{d}{metacache}->put($self->{discid}, {
			discid => $self->{discid}, cddbid => $self->{cddbid}, candidates => $c, selected => $i + 0,
			fuzzy => $self->{fuzzy}, disc => $cand->{disc}, cover_urls => $self->{cover_urls},
		});
		$self->{d}{metacache}->delete_manual($self->{discid});    # the release choice is newer than the manual edit
		1;
	} or $self->_log(warn => "MetaCache: $@");
	$self->_fetch_cover;
	$self->_changed;
	return (1, undef);
}

# edit({ artist, album, year, tracks => [ { n, title, artist } ] }): manual edit, saved in the MetaCache.
sub edit {
	my ($self, $in) = @_;
	return _err('no_disc') unless $self->_ready;
	return _err('bad_args') unless ref $in eq 'HASH';
	my $old = $self->{disc};
	my %new = %$old;
	$new{tracks} = [ map { {%$_} } @{ $old->{tracks} || [] } ];
	for my $k (qw(artist album year)) {
		next unless exists $in->{$k};
		return _err('bad_args', field => $k) if ref $in->{$k};
		$new{$k} = $in->{$k};
	}
	if (exists $in->{tracks}) {
		return _err('bad_args', field => 'tracks') unless ref $in->{tracks} eq 'ARRAY';
		for my $t (@{ $in->{tracks} }) {
			next unless ref $t eq 'HASH' && defined $t->{n} && !ref $t->{n} && $t->{n} =~ /^\d+\z/;
			my ($dst) = grep { $_->{n} == $t->{n} } @{ $new{tracks} };
			next unless $dst;
			for my $k (qw(title artist)) {
				$dst->{$k} = $t->{$k} if defined $t->{$k} && !ref $t->{$k};
			}
		}
	}
	$new{source} = 'manual';
	$new{discid} = $self->{discid};
	eval { $self->{d}{metacache}->put_manual($self->{discid}, \%new); 1 } or return _err('save_failed', message => "$@");
	$self->{disc} = \%new;
	$self->_changed;
	return (1, undef);
}

sub disc_info {
	my ($self, $id) = @_;
	return undef unless defined $id;
	return $self->{disc} if defined $self->{discid} && $self->{discid} eq $id && $self->{disc};
	my $r = eval { $self->{d}{metacache}->get($id) };
	return ref $r eq 'HASH' && ref $r->{disc} eq 'HASH' ? $r->{disc} : undef;
}

# ---------- jobs ----------

# cd-info still holds the drive: kill it and refuse the request (two processes never read the drive); retry in a moment.
sub _lookup_busy_err {
	my ($self) = @_;
	$self->_kill_lookup;
	return _err('drive_busy', busy => 'lookup');
}

# Starts the cache from track $n (the disc is ready, the track exists). The busy-drive rules are the same for Play
# and for an audiocd:// track played without Play: a rip or a process still dying -> drive_busy,
# cd-info is killed, then drive_busy (retry in a moment); the same disc continues the existing cache.
sub _start_cache {
	my ($self, $n, %opt) = @_;
	return (1, undef) if $self->_cache_complete;
	my $busy = $self->drive_busy;
	return _err('drive_busy', busy => $busy) if $busy eq 'rip' || $busy eq 'process';
	return $self->_lookup_busy_err if $busy eq 'lookup';
	my @miss = $self->_missing('cd-paranoia', 'flac');
	return _err('missing_tools', tools => \@miss) if @miss;
	my $c = $self->{d}{cache};
	unless ($c->start($self->{disc}, $self->{toc}, $n + 0, $opt{resume} ? (resume => 1) : ())) {
		my $e = $c->can('last_error') ? $c->last_error : undef;    # for example { error => 'cache_no_space', needed }
		return (undef, { %$e }) if ref $e eq 'HASH' && defined $e->{error};
		return _err('cache_failed');
	}
	return (1, undef);
}

sub request_play {
	my ($self, $client_id, $n) = @_;
	return _err('no_disc') unless $self->_ready;
	my @audio = $self->_audio;
	return _err('bad_track') unless defined $n && $n =~ /^\d+\z/ && grep { $_ == $n } @audio;

	my ($started, $serr) = $self->_start_cache($n);
	return (undef, $serr) unless $started;
	my ($idx) = grep { $audio[$_] == $n } 0 .. $#audio;
	my @urls = map { "audiocd://$self->{discid}/$_" } @audio;
	my ($ok, $err) = $self->{d}{play}->($client_id, \@urls, $idx);
	$self->_changed;
	return $ok ? (1, undef) : (undef, $err || { error => 'play_failed' });
}

# request_cache($discid, $n): an audiocd:// track played outside request_play (list restored after
# an LMS restart, Add / Play next, disc inserted again) -> the cache starts, the player list is not touched.
# Errors: wrong_disc (that disc is not in the drive: fail right away), not_ready (the disc is still being read),
# bad_track, drive_busy (busy => rip|process|lookup), missing_tools, cache_no_space, cache_failed.
sub request_cache {
	my ($self, $discid, $n) = @_;
	return _err('stopped') if $self->{stopped};
	unless (defined $discid && defined $self->{discid} && $discid eq $self->{discid}) {
		# the disc is being read (again): it is not yet known which one it is (TOC in progress) -> not_ready, the Waiter retries;
		# wrong_disc only when the drive is empty or another disc is known to be in it
		return _err('not_ready') if defined $self->{toc_pending} || ($self->{status} eq 'reading' && !defined $self->{discid});
		return _err('wrong_disc');
	}
	return _err('not_ready') unless $self->_ready;
	return _err('bad_track') unless defined $n && $n =~ /^\d+\z/ && grep { $_ == $n } $self->_audio;
	my ($ok, $err) = $self->_start_cache($n);
	$self->_changed if $ok;
	return ($ok, $err);
}

# request_rip(profile, dir, eject[, stop_cache => 1]) -> ($job_id, undef) | (undef, $err). The FLAC level is not passed on (Ruling 15).
# The drive is extracting tracks for listening (the cache is not complete): without stop_cache -> drive_busy (busy => 'cache').
# With stop_cache (page: "first stop listening to the CD") extraction is interrupted only after all other
# checks (finished tracks stay), and while the interrupted cd-paranoia is still dying -> drive_busy (busy => 'process');
# the page then repeats the request in a moment.
sub request_rip {
	my ($self, %a) = @_;
	return _err('no_disc') unless $self->_ready;
	my $caching = $self->drive_busy eq 'cache' && !$self->_cache_complete;
	return _err('drive_busy', busy => 'cache') if $caching && !$a{stop_cache};
	return $self->_lookup_busy_err if $self->{d}{lookup_busy}->();
	my @miss = $self->_missing('cyanrip');
	return _err('missing_tools', tools => \@miss) if @miss;

	my $profile = defined $a{profile} && length $a{profile} ? $a{profile} : ($self->_pref('profile') // 'balanced');
	return _err('bad_args', field => 'profile') unless grep { $_ eq $profile } @Plugins::AudioCD::Profiles::NAMES;
	my $def = $self->{d}{rips_dir}->();
	my $dir = defined $a{dir} && length $a{dir} ? $a{dir} : $def;
	return _err('bad_args', field => 'dir') unless defined $dir && $dir =~ m{^/} && $dir !~ m{(?:^|/)\.\.(?:/|\z)};
	if (defined $a{dir} && length $a{dir}) {
		# folder from the request: only under the rips folder or an LMS music folder (rule from Library)
		my $media = eval { $self->{d}{media_dirs}->() };
		my @roots = grep { defined && length } $def, @{ ref $media eq 'ARRAY' ? $media : [] };
		my ($clean, $lerr) = Plugins::AudioCD::Library::library_dir($dir, undef, \@roots);
		return _err($lerr eq 'bad_args' ? 'bad_args' : 'rip_dir_outside', field => 'dir') if $lerr;
		$dir = $clean;
	}
	my $eject = defined $a{eject} && length $a{eject} ? ($a{eject} ? 1 : 0) : ($self->_pref('ejectAfterRip') ? 1 : 0);
	# empty setting: the offset AccurateRip lists for this drive (Plugin looks it up), else none
	my ($offset, $offset_src) = Plugins::AudioCD::DriveOffset::offset_for($self->_pref('driveOffset'), $self->_pref('driveOffsetAuto'));
	$self->_log(info => "rip: drive offset $offset ($offset_src)") if defined $offset;

	if ($caching) {    # stop_cache: only now, when the request is otherwise valid
		eval { $self->{d}{cache}->stop; 1 } or $self->_log(warn => "cache: $@");
		$self->_changed;
	}
	return _err('drive_busy', busy => 'process') if $a{stop_cache} && $self->drive_busy eq 'process';

	my ($id, $err) = $self->{d}{ripper}->enqueue(
		disc        => $self->{disc},
		toc         => $self->{toc},
		device      => $self->_device,
		profile     => $profile,
		rips_dir    => $dir,
		quiet_speed => $self->_pref('quietDrive') ? $self->_pref('quietSpeed') : undef,
		offset      => $offset,
		eject_after => $eject,
		cover_src   => $self->_cover_file,
		folder_name => $self->_pref('albumFolderName') || 'album',
	);
	return (undef, $err || { error => 'rip_failed' }) unless defined $id;
	$self->{rip_dirs}{$dir} = 1;
	$self->_changed;
	return ($id, undef);
}

# The Ripper reports a change: new finished history entries -> notification (except cancelled ones).
sub on_rip_change {
	my ($self) = @_;
	my $h = $self->{d}{ripper}->history;
	my @new;
	for my $e (@$h) {
		last if defined $self->{seen_rip} && defined $e->{id} && $e->{id} eq $self->{seen_rip};
		push @new, $e;
	}
	$self->{seen_rip} = $h->[0]{id} if @$h;
	if (@new && $self->_pref('notify')) {
		for my $e (reverse @new) {
			next if ($e->{result} // '') eq 'cancelled';
			eval { $self->{d}{notify}->($e); 1 } or $self->_log(warn => "notification: $@");
		}
	}
	$self->_changed;
	return;
}

# Start of shutdown (the Plugin calls it before DriveClient::stop): answers and events that arrive after it
# (for example 'helper' errors of requests in progress) are ignored, so there is no transient 'error' state.
sub begin_shutdown {
	my ($self) = @_;
	$self->{stopped} = 1;
	return;
}

# Plugin shutdown: kill processes, delete the cache and rip leftovers; late callbacks have no effect.
sub shutdown {
	my ($self) = @_;
	$self->{stopped} = 1;
	$self->{gen}++;
	$self->_kill_lookup;
	eval { $self->{d}{ripper}->shutdown('shutdown'); 1 } or $self->_log(warn => "rip shutdown: $@");
	eval { $self->{d}{kill_all}->(); 1 } or $self->_log(warn => "kill_all: $@");
	eval { $self->{d}{cache}->clear; 1 } or $self->_log(warn => "cache: $@");
	my %dirs = (%{ $self->{rip_dirs} });
	my $def = eval { $self->{d}{rips_dir}->() };
	$dirs{$def} = 1 if defined $def && length $def;
	Plugins::AudioCD::Ripper::cleanup_stale($_) for keys %dirs;
	return;
}

# ---------- snapshot ----------

sub snapshot {
	my ($self) = @_;
	my $cover = $self->_cover_file;
	my $i = 0;
	my @rel = map { my %c = %$_; delete $c{disc}; $c{index} = $i++; \%c } @{ $self->{candidates} };
	my $cs = $self->{d}{cache}->status;
	return {
		status        => $self->{status},
		device        => $self->_device,
		toc           => $self->{toc},
		discid        => $self->{discid},
		cddbid        => $self->{cddbid},
		releases      => \@rel,
		release_idx   => $self->{release_idx},
		fuzzy         => $self->{fuzzy},
		metadata      => $self->{disc},
		cover         => defined $cover ? 1 : 0,
		cover_url     => defined $cover ? "/" . Plugins::AudioCD::Url::cover_url($self->{discid}) : undef,
		drive_busy    => $self->drive_busy,
		cache         => { %$cs, discid => $self->{d}{cache}->discid },
		rip           => $self->{d}{ripper}->status,
		errors        => [ @{ $self->{errors} } ],
		missing_tools => [ map { { tool => $_, package => $Plugins::AudioCD::Tools::PACKAGE{$_} // $_ } } $self->{d}{missing_tools}->() ],
	};
}

1;
