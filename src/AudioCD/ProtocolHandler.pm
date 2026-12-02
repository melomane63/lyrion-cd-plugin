package Plugins::AudioCD::ProtocolHandler;

# audiocd://<discid>/<n>: a track from the CD played from the RAM cache (<cache_dir>/<discid>/NN.flac).
#
# Findings from the LMS 9.1.1 source (Slim/Player/Protocols/File.pm, Volatile.pm, ProtocolHandlers.pm,
# Song.pm, TranscodingHelper.pm, Schema.pm, Schema/RemoteTrack.pm, Music/Info.pm):
# - Every registered scheme except file/db is "remote" (ProtocolHandlers::isValidRemoteHandler),
#   so the track is a Slim::Schema::RemoteTrack (no database). The same model is used by the built-in
#   Slim::Player::Protocols::Volatile (tmp://): inherits File, isRemote 1, pathFromFileURL
#   maps the URL to a local file, the attributes (SIZE, OFFSET, SECS, RATE, SAMPLESIZE, CHANNELS)
#   are written into the RemoteTrack from Slim::Formats->readTags($path).
# - File::open reads size, duration and offset from the RemoteTrack and opens $class->pathFromFileURL($url);
#   seeking works via FLAC findFrameBoundaries (File::canSeek -> Formats::FLAC::canSeek).
# - Type: RemoteTrack->content_type; for a new track Info::typeFromPath asks getFormatForURL -> 'flc'.
# - Song::open chooses the stream mode ['I', 'R'|'F']: 'I' is first, so handler->new opens the file, and
#   the flc->flc rule is '-' (squeezelite gets the original FLAC, bit-perfect); transcoding
#   (for example UPnPBridge flc->pcm) reads from the same handle via stdin.
# - We do NOT inherit Volatile: for Volatile Song::canDoSeek can choose a transcoder that
#   seeks from the file ('F' + $track->path), and RemoteTrack->path maps only tmp://, so it would
#   get "audiocd://..." instead of the path. As a plain remote handler canSeek is 1: seek is
#   a byte offset in the file, the same as for a local FLAC.
# - Song::getNextSong calls handler->getNextTrack($song, $ok, $fail) before open: there we wait
#   (timer) for the track to be extracted and then fill the RemoteTrack from the file.
# - canDirectStream 0 (File): LMS serves the file to the player itself.
#
# Early play (pref earlyPlay): when the .part of the current track has enough reserve, new() returns
# ProtocolHandler::Growing, which returns EINTR at the end of the growing file (LMS retries every 0.4 s)
# instead of the end of the track. Not for bridges (UPnP/Cast/AirPlay) and not for players that are not squeezelite,
# except when direct play is on (pref directPlay): then it applies to all players.
#
# The Plugin (Task 12) registers the handler and gives it the cache:
#   Slim::Player::ProtocolHandlers->registerHandler(audiocd => 'Plugins::AudioCD::ProtocolHandler');
#   Plugins::AudioCD::ProtocolHandler->set_cache($cache);
# Metadata: Plugins::AudioCD::Plugin::disc_info($discid) -> $disc|undef.
# Starting the cache for a track added outside Play: Plugins::AudioCD::Plugin::ensure_cached($discid, $n).

use strict;
use warnings;
use utf8;

use base qw(Slim::Player::Protocols::File);

use Time::HiRes ();

use Slim::Formats;
use Slim::Music::Info;
use Slim::Schema::RemoteTrack;
use Slim::Utils::Log;
use Slim::Utils::Timers;
use Slim::Player::Song;

use Plugins::AudioCD::Cache;
use Plugins::AudioCD::Url;

use constant WAIT_STEP => 0.5;    # seconds between checks whether the track is extracted

my $log = logger('plugin.audiocd');
my $CACHE;

sub set_cache { $CACHE = $_[1]; return }

sub url_for { my ($class, $discid, $n) = @_; return "audiocd://$discid/$n" }

# parse_url($url) -> ($discid, $n) | ()
sub parse_url {
	my ($class, $url) = @_;
	return () unless defined $url && $url =~ m{^audiocd://([^/]+)/(\d+)\z};
	my ($discid, $n) = ($1, $2 + 0);
	return () unless Plugins::AudioCD::Cache::valid_discid($discid);
	return ($discid, $n);
}

# disc_indexes($discid, \@list) -> ascending indexes of that disc's tracks; items are objects or URLs
sub disc_indexes {
	my ($class, $discid, $list) = @_;
	return grep {
		my $e = $list->[$_];
		my ($id) = $class->parse_url(ref $e ? $e->url : $e);
		defined $id && $id eq $discid;
	} 0 .. $#{ $list || [] };
}

sub _disc_info {
	my ($discid) = @_;
	my $f = Plugins::AudioCD::Plugin->can('disc_info') or return undef;
	return eval { $f->($discid) };
}

sub _track_meta {
	my ($discid, $n) = @_;
	my $disc = _disc_info($discid);
	return undef unless ref $disc eq 'HASH';
	my ($t) = grep { ref $_ eq 'HASH' && defined $_->{n} && $_->{n} == $n } @{ $disc->{tracks} || [] };
	return { disc => $disc, track => $t || {} };
}

sub cover_url { my ($class, $discid) = @_; return "/" . Plugins::AudioCD::Url::cover_url($discid) }

# ---------- LMS handler API ----------

sub isRemote        { 1 }
sub canDirectStream { 0 }
sub getFormatForURL { 'flc' }

sub pathFromFileURL {
	my ($class, $url) = @_;
	my ($discid, $n) = $class->parse_url($url);
	my $p = $CACHE && defined $n ? $CACHE->path($discid, $n) : undef;
	return defined $p ? $p : '';
}

# LMS opens the track: the finished file (also when the track was filled from the growing one) or a .part that is still growing.
sub new {
	my ($class, $args) = @_;
	my $track = $args->{song} ? $args->{song}->currentTrack : undef;
	my ($discid, $n) = $track ? $class->parse_url($track->url) : ();
	if (defined $n && $CACHE) {
		if (defined(my $p = $CACHE->path($discid, $n))) {
			unless ($track->audio_size) {
				eval { $class->_fill_track($track, $p, $discid, $n); 1 } or $log->warn($track->url . ": reading tags: $@");
			}
		}
		elsif (my $rec = $CACHE->growing($discid, $n)) {
			return Plugins::AudioCD::ProtocolHandler::Growing->open_growing($args, $rec);
		}
	}
	return $class->SUPER::new($args);
}

# While the track grows, its size and the position of its end are unknown: no seeking.
sub canSeek {
	my ($class, $client, $song) = @_;
	my ($discid, $n) = $class->parse_url($song->currentTrack->url);
	return 0 unless $CACHE && defined $n && defined $CACHE->path($discid, $n);
	return $class->SUPER::canSeek($client, $song);
}

# The CLI/JSON "time" does not ask canSeek but asks for seekdata: without this, seeking outside the loaded
# part would play the track from the start with a wrong time. undef = LMS does not touch playback.
sub getSeekData {
	my ($class, $client, $song, $time) = @_;
	my ($discid, $n) = $class->parse_url($song->currentTrack->url);
	return undef unless $CACHE && defined $n && defined $CACHE->path($discid, $n);
	return $class->SUPER::getSeekData($client, $song, $time);
}

# Is early play allowed on all players of the group?
sub _early_ok {
	my ($song) = @_;
	my $ok = eval {
		for my $c ($song->master->syncGroupActiveMembers) {
			return 0 unless ($c->model // '') eq 'squeezelite' && ($c->modelName // '') !~ /bridge/i;
		}
		1;
	};
	return $ok ? 1 : 0;
}

sub getMetadataFor {
	my ($class, $client, $url) = @_;
	my ($discid, $n) = $class->parse_url($url);
	return {} unless defined $n;
	my $m = _track_meta($discid, $n) or return { type => 'FLAC', tracknum => $n };
	my ($d, $t) = ($m->{disc}, $m->{track});
	my $cover = $class->cover_url($discid);
	return {
		title    => $t->{title},
		artist   => Plugins::AudioCD::Cache::track_artist($t, $d),
		album    => $d->{album},
		tracknum => $n,
		duration => $t->{length},
		cover    => $cover,
		icon     => $cover,
		type     => 'FLAC',
	};
}

sub getIcon {
	my ($class, $url) = @_;
	my ($discid) = $class->parse_url($url);
	return defined $discid ? $class->cover_url($discid) : 'html/images/cover.png';
}

# Fills the RemoteTrack from the cached file (size, duration, format) and from the disc metadata.
sub _fill_track {
	my ($class, $track, $path, $discid, $n) = @_;
	my $attr = Slim::Formats->readTags($path) || {};
	my $m = _track_meta($discid, $n);
	if ($m) {
		my ($d, $t) = ($m->{disc}, $m->{track});
		$attr->{TITLE}    = $t->{title} if defined $t->{title};
		my $artist = Plugins::AudioCD::Cache::track_artist($t, $d);
		$attr->{ARTIST}   = $artist if defined $artist;
		$attr->{ALBUM}    = $d->{album} if defined $d->{album};
		$attr->{TRACKNUM} = $n;
	}
	$attr->{CT} = 'flc';
	Slim::Schema::RemoteTrack->updateOrCreate($track, $attr);
	return;
}

# Fills the RemoteTrack for a track that is still growing: duration from the TOC, size unknown.
sub _fill_growing {
	my ($class, $track, $discid, $n) = @_;
	my %attr = (CT => 'flc', SECS => $CACHE->track_secs($discid, $n), RATE => 44100, SAMPLESIZE => 16,
		CHANNELS => 2, SIZE => undef, OFFSET => undef, TRACKNUM => $n);
	if (my $m = _track_meta($discid, $n)) {
		my ($d, $t) = ($m->{disc}, $m->{track});
		$attr{TITLE} = $t->{title} if defined $t->{title};
		my $artist = Plugins::AudioCD::Cache::track_artist($t, $d);
		$attr{ARTIST} = $artist if defined $artist;
		$attr{ALBUM}  = $d->{album} if defined $d->{album};
	}
	Slim::Schema::RemoteTrack->updateOrCreate($track, \%attr);
	return;
}

# Is LMS still waiting for exactly this track: status READY and it is first in the StreamingController queue
# (_getNextTrack puts it at the start of songqueue before getNextSong; skipping puts the new one in front).
sub _song_active {
	my ($song) = @_;
	my $ok = eval {
		return 0 unless $song->status == Slim::Player::Song::STATUS_READY();
		my $owner = $song->owner;
		return 1 unless $owner && $owner->can('streamingSong');
		my $s = $owner->streamingSong;
		return defined $s && $s == $song ? 1 : 0;
	};
	return $ok // 1;
}

# Waits for the track to be extracted, then plays; the track goes to the front of the cache queue. The decision is made by
# Cache::Waiter (one waiter per player, deadline 120 s, extended while .part grows, at most 600 s).
sub getNextTrack {
	my ($class, $song, $successCb, $errorCb) = @_;
	my $track = $song->currentTrack;
	my $url   = $track->url;
	my ($discid, $n) = $class->parse_url($url);

	my $fail = sub {
		my ($why) = @_;
		$log->warn("$url: $why");
		$errorCb->('PLUGIN_AUDIOCD_TRACK_NOT_READY', $url);
	};
	return $fail->('invalid URL') unless defined $n;
	return $fail->('cache not set up') unless $CACHE;

	my $key = eval { $song->master->id } // '';
	# A track added outside audiocd play (list after a restart, Add / Play next, disc inserted again):
	# the Waiter starts the cache via ensure if that disc is in the drive, and for another disc reports an error right away.
	my $ensure = Plugins::AudioCD::Plugin->can('ensure_cached');
	my $w = $CACHE->waiter(key => $key, discid => $discid, n => $n, $ensure ? (ensure => $ensure) : (),
		$CACHE->direct || _early_ok($song) ? (early => $CACHE->early_bytes) : ());
	my $check;
	$check = sub {
		my ($what, $arg) = $w->poll(_song_active($song));
		if ($what eq 'wait') {
			Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + WAIT_STEP, $check);
			return;
		}
		undef $check;
		if ($what eq 'early') {
			eval { $class->_fill_growing($track, $discid, $n); 1 } or return $fail->("early play: $@");
			main::INFOLOG && $log->is_info && $log->info("$url: playing while extracting");
			return $successCb->();
		}
		if ($what eq 'ready') {
			eval { $class->_fill_track($track, $arg, $discid, $n); 1 }
				or $log->warn("$url: reading tags: $@");
			return $successCb->();
		}
		return $fail->($arg) if $what eq 'fail';
		main::INFOLOG && $log->is_info && $log->info("$url: wait cancelled (track skipped)");
		return;
	};
	$check->();
	return;
}

package Plugins::AudioCD::ProtocolHandler::Growing;

# Opened .part of a track still being extracted. The end of the file is not the end of the track while rec->{state} is 'part'.

use strict;
use warnings;

use Errno ();

our @ISA = ('Plugins::AudioCD::ProtocolHandler');

sub open_growing {
	my ($class, $args, $rec) = @_;
	local $Plugins::AudioCD::ProtocolHandler::Growing::PART = $rec->{part};
	my $self = Slim::Player::Protocols::File::new($class, $args) or return undef;
	my $song = $args->{song};
	$song->streamLength(undef);    # unknown: no resuming by bytes (getSeekDataByPosition)
	$song->totalbytes(0);
	${*$self}{audiocd_rec} = $rec;
	Plugins::AudioCD::Cache::add_reader($rec, eval { $args->{client}->master->id } // '', $self);
	return $self;
}

our $PART;
sub pathFromFileURL { return defined $PART ? $PART : '' }

sub sysread {
	my $self = $_[0];
	my $rec  = ${*$self}{audiocd_rec};
	my $state = $rec->{state};    # before reading: after 'done' nothing more arrives
	my $got = CORE::sysread($self, $_[1], $_[2], $_[3] || 0);
	return undef unless defined $got;
	if ($got > 0) {
		${*$self}{position} += $got;
	}
	elsif ($state eq 'part') {
		$! = Errno::EINTR();
		return undef;
	}
	elsif ($state eq 'gone' && !${*$self}{audiocd_warned}++) {
		$log->warn(${*$self}{url} . ': extraction interrupted, the track ends early');
	}
	# the track is complete: seeking is possible from now on (Song remembers the earlier answer)
	if ($state eq 'done' && !${*$self}{audiocd_seekable}++) {
		my $song = ${*$self}{song};
		$song->_canSeek(undef) if $song && $song->can('_canSeek');
	}
	return $got;
}

1;
