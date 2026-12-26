package Plugins::AudioCD::Plugin;

# Binds the AudioCD units to Lyrion: prefs, CLI commands ['audiocd', ...], audiocd:// handler,
# Jobs backend on the LMS event loop, the drive helper process, HTTP for metadata and cover, notifications.
# The state rules are in State.pm (pure Perl, tested); here is only the LMS layer.
# There is no ioctl on the drive in the LMS process: status, TOC and fallback CDROMEJECT run in the helper process
# audiocd-drive (DriveHelper.pm, via DriveClient.pm), because an ioctl on a disc that is spinning up blocks for seconds.

use strict;
use warnings;
use utf8;
use base qw(Slim::Plugin::Base);

use EV ();
use Encode ();
use File::Path ();
use File::Spec ();
use File::Spec::Functions qw(catdir);
use JSON::PP ();
use Time::HiRes ();

use Slim::Control::Request;
use Slim::Menu::BrowseLibrary;
use Slim::Music::Import;
use Slim::Networking::Select;
use Slim::Networking::SimpleAsyncHTTP;
use Slim::Player::Client;
use Slim::Player::Playlist;
use Slim::Player::Source;
use Slim::Player::ProtocolHandlers;
use Slim::Schema;
use Slim::Utils::Log;
use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Strings ();
use Slim::Utils::Timers;
use Slim::Utils::Unicode;

use Plugins::AudioCD::Cache;
use Plugins::AudioCD::Config;
use Plugins::AudioCD::DriveClient;
use Plugins::AudioCD::DriveOffset;
use Plugins::AudioCD::Eject;
use Plugins::AudioCD::Jobs;
use Plugins::AudioCD::MaterialBridge;
use Plugins::AudioCD::MetaCache;
use Plugins::AudioCD::Metadata::Lookup;
use Plugins::AudioCD::Menu;
use Plugins::AudioCD::ProtocolHandler;
use Plugins::AudioCD::Ripper;
use Plugins::AudioCD::State;
use Plugins::AudioCD::Tools;

our $VERSION = '0.1.0';

use constant HELPER_POLL   => 2;     # s, drive polling in the helper process (fallback for udev)
use constant SYNC_INTERVAL => 1;     # s, the helper pause follows a busy drive (and the postponed check)
use constant START_DELAY   => 3;     # s, starting the helper after startup
use constant HTTP_TIMEOUT  => 15;
use constant OFFSET_TIMEOUT => 60;    # s, the AccurateRip drive list is about 1.7 MB
use constant EJECT_DELAY   => 1.5;   # s, after interrupting a job, then eject
use constant RUN_CMD_LIMIT => 10;    # s, cd-info is killed after this long (= Lookup CDTEXT_TIMEOUT)
use constant EJECT_TRIES   => 20;    # at most this many attempts (every EJECT_DELAY) for processes to release the drive
use constant CLOSE_POLL    => 1;     # s, drive status checks after the Load button closed the tray
use constant CLOSE_TRIES   => 30;    # at most this many checks until the disc is ready (spin-up)

my $UA = "AudioCD/$VERSION ( https://github.com/nas963/lyrion-cd-plugin )";

my $prefs = preferences('plugin.audiocd');
my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.audiocd',
	defaultLevel => 'INFO',
	description  => 'PLUGIN_AUDIOCD',
});

my ($STATE, $CACHE, $RIPPER, $META, $DRIVE, $SYNC, $DRIVE_START);

# Root for -I of the helper process: the folder that contains Plugins/AudioCD.
my $PLUGIN_ROOT = do {
	my $f = File::Spec->rel2abs($INC{'Plugins/AudioCD/Plugin.pm'} // __FILE__);
	$f =~ s{/Plugins/AudioCD/Plugin\.pm\z}{};
	$f;
};
my %TIMERS;      # active LMS timers of this plugin (stopped in shutdownPlugin)
my %CHILD_W;     # EV child watcher-i po pid-u
my %RUN_CMD;     # cd-info jobs: they hold the drive (the helper process is paused then)
my (%MOVING, %MOVING_JOB, %MOVE_STATE);    # moves to the library in progress (by rip id), their cp jobs and outcome (moving / last_error / warning)
use constant MOVE_LIMIT => 1800;    # s, cp is killed after this long

sub getDisplayName { return 'PLUGIN_AUDIOCD' }

# ProtocolHandler: disc metadata (current or from the MetaCache).
sub disc_info {
	my ($discid) = @_;
	return $STATE ? $STATE->disc_info($discid) : undef;
}

# ProtocolHandler: an audiocd:// track is played, and the cache is not extracting that disc -> start it (same
# busy-drive rules as Play, the player list is not touched). -> ($ok, $err)
sub ensure_cached {
	my ($discid, $n) = @_;
	return (undef, { error => 'not_available' }) unless $STATE;
	return $STATE->request_cache($discid, $n);
}

# ---------- timers and Jobs backend ----------

sub _timer {
	my ($secs, $cb) = @_;
	my $key;    # the callback keeps only the key: with the timer itself in it, the two hold each other and are never freed
	my $h = Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $secs, sub {
		delete $TIMERS{$key};
		$cb->();
	});
	$key = "$h";
	$TIMERS{$key} = $h;
	return $h;
}

sub _cancel_timer {
	my ($h) = @_;
	return unless $h && delete $TIMERS{$h};
	Slim::Utils::Timers::killSpecific($h);
	return;
}

# The LMS EV reaps children itself (SIGCHLD), so the process status arrives via EV::child.
sub _io_backend {
	return {
		add_read     => sub { my ($fh, $cb) = @_; Slim::Networking::Select::addRead($fh, sub { $cb->($fh) }) },
		remove_read  => sub { Slim::Networking::Select::removeRead($_[0]) },
		timer        => \&_timer,
		cancel_timer => \&_cancel_timer,
		child        => sub {
			my ($pid, $cb) = @_;
			$CHILD_W{$pid} = EV::child($pid, 0, sub {
				my $st = $_[0]->rstatus;
				delete $CHILD_W{$pid};
				$cb->($st);
			});
			return $CHILD_W{$pid};
		},
	};
}

# ---------- helpers ----------

sub _device { my $d = $prefs->get('device'); return defined $d && length $d ? $d : '/dev/cdrom' }

# LMS music folders (audio). getMediaDirs gives bytes (encode_locale), and prefs and the CLI are characters:
# decoded here, bytes only at the boundary with the fs (Naming::fs_bytes).
sub media_dirs {
	return [ map { Slim::Utils::Unicode::utf8decode_locale($_) } grep { defined && length } @{ Slim::Utils::Misc::getMediaDirs('audio') || [] } ];
}

sub _rips_dir { return Plugins::AudioCD::Config::rips_dir($prefs->get('ripsDir')) }

sub _base_dir {
	my $c = preferences('server')->get('cachedir');
	return catdir($c, 'AudioCD');
}

sub _http_get {
	my ($url, $ok, $err) = @_;
	Slim::Networking::SimpleAsyncHTTP->new(
		sub { my ($http) = @_; $ok->($http->content, $http->code) },
		sub { my ($http, $error) = @_; $err->($error // 'http error') },
		{ timeout => HTTP_TIMEOUT },
	)->get($url, 'User-Agent' => $UA);
	return;
}

# Lookup run_cmd: cd-info via Jobs. Lookup already adds nice/ionice (Ruling 12); here only
# /usr/bin/cd-info is replaced with the tool from Tools::find (Ruling 11). The output is returned as UTF-8 bytes.
# cd-info on a disc without CD-Text can run for a few minutes and holds the drive the whole time: it is killed after
# RUN_CMD_LIMIT s, and the helper process stays idle (paused) while cd-info holds the drive.
sub _run_cmd {
	my ($argv, $cb) = @_;
	my @a = @$argv;
	for (@a) {
		next unless $_ eq '/usr/bin/cd-info';
		my $p = Plugins::AudioCD::Tools::find('cd-info') or return $cb->(undef);
		$_ = $p;
	}
	my (@out, $pid);
	my $job = Plugins::AudioCD::Jobs->spawn(
		argv    => \@a,
		on_line => sub { push @out, $_[0] },
		on_exit => sub {
			delete $RUN_CMD{$pid} if defined $pid;
			$cb->(join '', map { Encode::encode('UTF-8', $_) . "\n" } @out);
			$STATE->on_lookup_idle if $STATE && !%RUN_CMD;    # postponed automatic rip
			$STATE->on_jobs_changed if $STATE;
		},
	);
	$pid = $job->pid;
	$RUN_CMD{$pid} = $job;
	_sync_drive();
	_timer(RUN_CMD_LIMIT, sub { $job->kill if $job->is_running });
	return;
}

# Drive offset from AccurateRip's drive list: looked up once per drive (vendor and model from sysfs),
# kept in the driveOffsetAuto pref and used by rips while the Drive offset setting is empty.
# Cheap when nothing is due (two small sysfs reads), so it runs at start, on a device change and on drive status.
my $OFFSET_BUSY;
sub _offset_lookup {
	return if $OFFSET_BUSY;
	my $id = Plugins::AudioCD::DriveOffset::drive_ident(_device()) or return;
	return unless Plugins::AudioCD::DriveOffset::needs_lookup($prefs->get('driveOffsetAuto'), $id, time);
	$OFFSET_BUSY = 1;
	my $done = sub {
		my ($html) = @_;
		$OFFSET_BUSY = 0;
		my $r = Plugins::AudioCD::DriveOffset::result($id, $html, time);
		$prefs->set('driveOffsetAuto', $r);
		if ($r->{found}) {
			$log->info(sprintf('drive offset: %s %s is "%s" in the AccurateRip list: %+d (%d submissions, %s%% agree)',
				$id->{vendor}, $id->{model}, $r->{drive}, $r->{offset}, $r->{submitted}, $r->{agree} // '?'));
		}
		elsif ($r->{failed}) { $log->warn('drive offset: AccurateRip drive list not available, trying again later') }
		else { $log->info("drive offset: $id->{vendor} $id->{model} is not in the AccurateRip list") }
	};
	Slim::Networking::SimpleAsyncHTTP->new(
		sub { my ($http) = @_; $done->(($http->code // 0) == 200 ? $http->content : undef) },
		sub { $done->(undef) },
		{ timeout => OFFSET_TIMEOUT },
	)->get(Plugins::AudioCD::DriveOffset::URL, 'User-Agent' => $UA);
	return;
}

# Cover: URLs in order, the first successful one is written to $dest (via .tmp + rename).
sub _fetch_cover {
	my ($urls, $dest, $cb) = @_;
	my @todo = @$urls;
	my $next;
	$next = sub {
		my $url = shift @todo;
		if (!defined $url) { undef $next; return $cb->(0) }
		_http_get($url, sub {
			my ($body, $code) = @_;
			return $next->() unless defined $code && $code == 200 && defined $body && length $body > 100;
			my $tmp = "$dest.tmp$$";
			my $ok = eval {
				(my $dir = $dest) =~ s{/[^/]*\z}{};
				File::Path::make_path($dir, { mode => 0755 }) unless -d $dir;
				open my $fh, '>:raw', $tmp or die "$tmp: $!\n";
				print {$fh} $body or die "$tmp: $!\n";
				close $fh or die "$tmp: $!\n";
				chmod 0644, $tmp;
				rename $tmp, $dest or die "rename: $!\n";
				1;
			};
			unless ($ok) {
				unlink $tmp;
				$log->warn("cover not saved: $@");
				return $next->();
			}
			undef $next;
			$cb->(1);
		}, sub {
			main::INFOLOG && $log->is_info && $log->info("cover $url: $_[0]");
			$next->();
		});
	};
	$next->();
	return;
}

# Player for automatic playback: connected and not playing right now.
sub _auto_player {
	my $id = $prefs->get('autoPlayPlayer');
	return (undef, 'no player selected') unless defined $id && length $id;
	my $client = Slim::Player::Client::getClient($id);
	return (undef, "player $id is not connected") unless $client && $client->connected;
	return (undef, 'player ' . $client->name . ' is already playing') if $client->isPlaying;
	return ($client->id, undef);
}

# Play: the whole disc list on the player, starting from the chosen track.
sub _play {
	my ($client_id, $urls, $idx) = @_;
	my $client = defined $client_id ? Slim::Player::Client::getClient($client_id) : undef;
	return (undef, { error => 'no_player' }) unless $client;
	my @tracks;
	for my $url (@$urls) {
		my ($discid, $n) = Plugins::AudioCD::ProtocolHandler->parse_url($url);
		my $meta = Plugins::AudioCD::ProtocolHandler->getMetadataFor($client, $url);
		my %attr = (CT => 'flc', TRACKNUM => $n);
		$attr{TITLE}  = $meta->{title}    if defined $meta->{title};
		$attr{ARTIST} = $meta->{artist}   if defined $meta->{artist};
		$attr{ALBUM}  = $meta->{album}    if defined $meta->{album};
		$attr{SECS}   = $meta->{duration} if defined $meta->{duration};
		my $t = Slim::Schema->updateOrCreate({ url => $url, attributes => \%attr });
		push @tracks, $t if $t;
	}
	return (undef, { error => 'play_failed' }) unless @tracks == @$urls;
	$client->execute(['power', 1]) unless $client->power;
	$client->execute(['playlist', 'playtracks', 'listRef', \@tracks, undef, $idx]);
	return (1, undef);
}

# The disc is no longer in the drive: players stop if they are playing (or paused on) its track, and that disc's tracks
# are removed from the list. Other tracks stay.
sub _released {
	my ($discid) = @_;
	my %seen;
	for my $c (map { $_->master } Slim::Player::Client::clients()) {
		next if $seen{ $c->id }++;
		my @idx = Plugins::AudioCD::ProtocolHandler->disc_indexes($discid, Slim::Player::Playlist::playList($c)) or next;
		my $cur = Slim::Player::Source::playingSongIndex($c);
		$c->execute(['stop']) if defined $cur && !$c->isStopped && grep { $_ == $cur } @idx;
		if (@idx == Slim::Player::Playlist::count($c)) { $c->execute([ 'playlist', 'clear' ]) }
		else { $c->execute([ 'playlist', 'delete', $_ ]) for reverse @idx }
	}
	return;
}

# Live processes that can hold the drive (cd-info, cd-paranoia, cyanrip, eject, and those still
# dying after a kill); moves to the library (cp) and the drive helper process do not count.
sub _drive_procs {
	my $helper = $DRIVE && $DRIVE->job && $DRIVE->job->is_running ? 1 : 0;
	my $n = Plugins::AudioCD::Jobs::running_count() - scalar(keys %MOVING_JOB) - $helper;
	return $n > 0 ? $n : 0;
}

# The helper process stays idle while another process reads the drive (cyanrip, cd-info, eject; not cd-paranoia for Play) or
# an eject is still in progress; called on every job change and by a timer (SYNC_INTERVAL).
# The pause is asynchronous (a message on the helper's stdin) and is sent only AFTER the job starts, and it stops
# only polling, not a request the helper is already working on. Polling (ioctl CDROM_DRIVE_STATUS) takes milliseconds,
# but a TOC request on a disc that is just spinning up takes seconds. Therefore:
# - eject (_eject) waits while the helper has a request in progress (DriveClient::pending_count), so the eject
#   tool does not start in the middle of a TOC ioctl;
# - cd-paranoia/cyanrip can start while the TOC is still in progress (Play during a re-read); that is harmless:
#   the device is opened with O_NONBLOCK and shared (not O_EXCL), all only read, and if the TOC fails because of it,
#   State keeps the loaded disc (plain load while the drive is busy with a job).
# If anything waits, it is the helper process, not LMS.
# Transition pause -> work: State forgets the last drive status, so the DISC_OK that the helper reports again
# after resume reads the TOC (the disc may have been replaced during the job; same disc: load is a no-op).
sub _sync_drive {
	return unless $DRIVE && $STATE;
	# extraction for Play does not pause: a disc removed or replaced in the middle of extraction must be seen right away
	my $busy = $STATE->drive_busy !~ /^(?:none|cache)\z/ || $STATE->eject_pending ? 1 : 0;
	$STATE->on_drive_resumed if $DRIVE->paused && !$busy;
	$DRIVE->set_paused($busy);
	return;
}

sub _sync_tick {
	_sync_drive();
	eval { $STATE->on_jobs_changed if $STATE; 1 } or $log->error("deferred check: $@");    # for example the end of the eject tool
	$SYNC = _timer(SYNC_INTERVAL, \&_sync_tick);
	return;
}

# The track waveform (Wave.pm) is computed in a separate perl process, from the finished file in the cache.
sub _wave_helper {
	my $perl = defined $^X && -x $^X ? $^X : '/usr/bin/perl';
	return [ $perl, '-I', $PLUGIN_ROOT, '-MPlugins::AudioCD::Wave', '-e', 'Plugins::AudioCD::Wave::main()' ];
}

sub _helper_argv {
	my ($paused) = @_;
	my $perl = defined $^X && -x $^X ? $^X : '/usr/bin/perl';
	return [ Plugins::AudioCD::Jobs::low_prio($perl, '-I', $PLUGIN_ROOT, '-MPlugins::AudioCD::DriveHelper',
		'-e', 'Plugins::AudioCD::DriveHelper::main()', '--',
		'--dev', _device(), '--poll', ($prefs->get('polling') ? HELPER_POLL : 0), ($paused ? '--paused' : ())) ];
}

# Eject: the `eject` tool via Jobs (USB slim drives ignore the CDROMEJECT ioctl); if the tool is
# missing, the helper process does CDROMEJECT (Eject::eject_async + DriveClient::eject).
# $done->() is called exactly once when the eject was tried or abandoned (State: eject_pending).
sub _eject {
	my ($was_busy, $done) = @_;
	my $fired = 0;
	my $finish = sub { return if $fired++; eval { $done->() if $done; 1 } or $log->warn("eject done: $@"); _sync_drive() };
	my $dev = _device();
	my $do = sub {
		Plugins::AudioCD::Eject::eject_async($dev, done => $finish, warn => sub { $log->warn($_[0]) },
			fallback => sub { my ($d, $cb) = @_; $DRIVE ? $DRIVE->eject($d, $cb) : $cb->(0, 'helper') });
		_sync_drive();
	};
	_sync_drive();    # eject_pending: helper into pause (no new polling) before the eject tool touches the drive
	# A process holds the drive (cd-info, cd-paranoia, cyanrip die asynchronously after an interrupt) or a request
	# to the helper is still running (a TOC ioctl on a disc that is spinning up can take seconds; the pause does not interrupt it).
	my $busy = sub { _drive_procs() > 0 || ($DRIVE && $DRIVE->pending_count) ? 1 : 0 };
	return $do->() unless $was_busy || $busy->();
	Plugins::AudioCD::Eject::when_drive_free(
		busy    => $busy,
		timer   => sub { _timer(@_); return },
		delay   => EJECT_DELAY,
		tries   => EJECT_TRIES,
		run     => $do,
		give_up => sub {
			$log->warn("eject given up: processes or a helper request still hold the drive");
			$finish->();
		},
	);
	return;
}

# Load button: closes the tray (eject -t, drives with a tray motor), then waits for the disc and loads it.
sub _close_tray {
	my $dev = _device();
	Plugins::AudioCD::Eject::close_async($dev, warn => sub { $log->warn($_[0]) }, done => sub {
		_sync_drive();
		Plugins::AudioCD::Eject::wait_disc(
			status  => sub { my ($cb) = @_; $DRIVE ? $DRIVE->request_status($dev, $cb) : $cb->(undef, 'helper') },
			timer   => sub { _timer(@_); return },
			delay   => CLOSE_POLL,
			tries   => CLOSE_TRIES,
			ready   => sub { $STATE->on_load if $STATE },
			give_up => sub { $log->info("close tray: the drive did not report a disc ready") },
		);
	});
	return;
}

# End of a rip: a short message on all players that are on.
sub _notify {
	my ($e) = @_;
	my $res = $e->{result} // '';
	my $key = $res eq 'ok' ? 'PLUGIN_AUDIOCD_RIP_DONE'
		: $res eq 'accurip_mismatch' ? 'PLUGIN_AUDIOCD_RIP_WARNING' : 'PLUGIN_AUDIOCD_RIP_FAILED';
	my $what = join ' - ', grep { defined && length } $e->{artist}, $e->{album};
	for my $client (Slim::Player::Client::clients()) {
		next unless $client->power;
		my $title = $client->string('PLUGIN_AUDIOCD');
		my $msg   = $client->string($key) . (length $what ? ": $what" : '');
		$client->showBriefly({ line => [ $title, $msg ], jive => { type => 'popupinfo', text => [ $title, $msg ] } },
			{ duration => 5 });
	}
	return;
}

sub _missing_tools { return Plugins::AudioCD::Tools::missing('cyanrip', 'cd-paranoia', 'flac') }

# The Play cache belongs to the plugin: at startup everything left over is deleted.
sub _clear_dir {
	my ($dir) = @_;
	opendir(my $dh, $dir) or return;
	my @kids = grep { $_ ne '.' && $_ ne '..' } readdir $dh;
	closedir $dh;
	for my $k (@kids) {
		my $p = "$dir/$k";
		if (-d $p && !-l $p) { File::Path::remove_tree($p, { error => \my $err }) }
		else                 { unlink $p }
	}
	return;
}

# ---------- menu (My Music) and Material ----------

# "Audio CD" node in My Music (apps, Material); tracks/actions are in Menu.pm.
sub _register_menu {
	Slim::Menu::BrowseLibrary->registerNode(Plugins::AudioCD::Menu::node(sub {
		my ($client, $cb, $args) = @_;
		Plugins::AudioCD::Menu::feed($client, $cb, $args, $STATE ? $STATE->snapshot : undef, {
			string  => sub { my ($token, @a) = @_; my $s = Slim::Utils::Strings::cstring($client, $token, @a); return defined $s && $s ne $token ? $s : undef },
			profile => $prefs->get('profile'),
		});
	}));
	return;
}

# Block in <prefs>/material-skin/custom.js that loads audiocd-material.js; the Unified Music block is not touched.
sub _install_material_bridge {
	my $dir = catdir(Slim::Utils::Prefs::dir(), 'material-skin');
	eval { Plugins::AudioCD::MaterialBridge::install($dir); 1 } or $log->error("Material Skin block not installed: $@");
	return;
}

# ---------- init / shutdown ----------

sub initPlugin {
	my $class = shift;
	$class->SUPER::initPlugin(@_);

	my $on = Plugins::AudioCD::Config::migrate_on_insert($prefs->get('onInsert'), $prefs->get('autoRip'));
	$prefs->set('onInsert', $on) if defined $on;
	$prefs->init({ %Plugins::AudioCD::Config::DEFAULTS });
	Plugins::AudioCD::Jobs::set_io_backend(_io_backend());

	my $base = _base_dir();
	$META = Plugins::AudioCD::MetaCache->new(dir => catdir($base, 'meta'));

	my $play = catdir($base, 'play');
	# /run is a small tmpfs: for each new disc Cache chooses the first candidate with enough space (df with a deadline)
	my @cand = ('/run/audiocd', '/dev/shm/audiocd', $play);
	my $cdir = Plugins::AudioCD::Cache::cache_dir(candidates => \@cand);
	unless ($cdir) {
		$log->error("no writable folder for the cache; using $play");
		$cdir = $play;
	}
	-d $_ && _clear_dir($_) for @cand;
	$CACHE = Plugins::AudioCD::Cache->new(dir => $cdir, candidates => \@cand,
		device => \&_device, secure => sub { $prefs->get('secureCache') },
		early => sub { $prefs->get('earlyPlay') },
		direct => sub { $prefs->get('directPlay') },
		on_mismatch => sub { $STATE->on_load if $STATE },
		speed => sub { $prefs->get('quietDrive') ? $prefs->get('quietSpeed') : undef },
		wave_helper => _wave_helper(),
		on_change => sub { _sync_drive(); $STATE->on_jobs_changed if $STATE });

	$RIPPER = Plugins::AudioCD::Ripper->new(
		history_file => catdir($base, 'history.json'),
		metaflac     => Plugins::AudioCD::Tools::find('metaflac'),
		eject        => Plugins::AudioCD::Tools::find_full('eject'),    # eject -x: busybox eject has no -x
		replaygain   => sub { $prefs->get('replayGain') },    # live: a settings change applies to the next rip
		on_change    => sub { return unless $STATE; _sync_drive(); $STATE->on_rip_change; $STATE->on_jobs_changed },
	);
	my $n = $RIPPER->recover_interrupted(_rips_dir());
	$log->warn("removed $n leftovers of interrupted rips") if $n;

	my $lookup = Plugins::AudioCD::Metadata::Lookup->new(
		http_get => \&_http_get,
		run_cmd  => \&_run_cmd,
		timer    => sub { _timer(@_); return },
		version  => $VERSION,
		device   => \&_device,    # live: a settings change applies without a restart
		log      => sub { my ($lvl, $msg) = @_; $lvl eq 'warn' ? $log->warn($msg) : $log->info($msg) },
	);

	my $last_status = '';
	$STATE = Plugins::AudioCD::State->new(
		pref          => sub { $prefs->get($_[0]) },
		request_toc   => sub { my ($dev, $cb) = @_; $DRIVE ? $DRIVE->request_toc($dev, $cb) : $cb->(undef, 'helper') },
		lookup        => $lookup,
		metacache     => $META,
		cache         => $CACHE,
		ripper        => $RIPPER,
		rips_dir      => \&_rips_dir,
		media_dirs    => \&media_dirs,
		fetch_cover   => \&_fetch_cover,
		play          => \&_play,
		auto_player   => \&_auto_player,
		released      => \&_released,
		eject         => \&_eject,
		missing_tools => \&_missing_tools,
		notify        => \&_notify,
		kill_all      => \&Plugins::AudioCD::Jobs::kill_all,
		request_status => sub { my ($dev, $cb) = @_; $DRIVE ? $DRIVE->request_status($dev, $cb) : $cb->(undef, 'helper') },
		lookup_busy   => sub { %RUN_CMD ? 1 : 0 },
		drive_procs   => \&_drive_procs,
		kill_lookup   => sub { $_->kill for values %RUN_CMD },
		log           => sub { my ($lvl, $m) = @_; $lvl eq 'warn' ? $log->warn($m) : $log->info($m) },
		on_change     => sub {
			_sync_drive();
			my $s = $STATE or return;
			return if $s->status eq $last_status;
			$last_status = $s->status;
			main::INFOLOG && $log->is_info && $log->info("disc status: $last_status");
		},
	);

	Slim::Player::ProtocolHandlers->registerHandler(audiocd => 'Plugins::AudioCD::ProtocolHandler');
	Plugins::AudioCD::ProtocolHandler->set_cache($CACHE);

	_register_menu();
	_install_material_bridge();

	# Web page (cover, item in Extras) and settings
	require Plugins::AudioCD::Web;
	Plugins::AudioCD::Web->init(metacache => $META);
	require Plugins::AudioCD::Settings;
	Plugins::AudioCD::Settings->new;

	my %cmd = (
		load           => [ 0, 0, 1, \&_cli_load ],
		eject_event    => [ 0, 0, 1, \&_cli_eject_event ],
		status         => [ 0, 1, 1, \&_cli_status ],
		play           => [ 0, 0, 1, \&_cli_play ],
		rip            => [ 0, 0, 1, \&_cli_rip ],
		cancel         => [ 0, 0, 1, \&_cli_cancel ],
		eject          => [ 0, 0, 1, \&_cli_eject ],
		select_release => [ 0, 0, 1, \&_cli_select_release ],
		edit           => [ 0, 0, 1, \&_cli_edit ],
		move           => [ 0, 0, 1, \&_cli_move ],
		browse         => [ 0, 1, 1, \&_cli_browse ],
		mkdir          => [ 0, 0, 1, \&_cli_mkdir ],
		history        => [ 0, 1, 1, \&_cli_history ],
		wave           => [ 0, 1, 1, \&_cli_wave ],
		history_clear  => [ 0, 0, 1, \&_cli_history_clear ],
	);
	Slim::Control::Request::addDispatch([ 'audiocd', $_ ], $cmd{$_}) for keys %cmd;

	# Drive helper process (status, TOC, fallback CDROMEJECT): the first status arrives after startup
	# (auto-load if a disc is inside), then only changes; the LMS process does no ioctl.
	$DRIVE = Plugins::AudioCD::DriveClient->new(
		argv         => \&_helper_argv,
		spawn        => sub { Plugins::AudioCD::Jobs->spawn(@_) },
		timer        => \&_timer,
		cancel_timer => \&_cancel_timer,
		on_status    => sub {
			eval { $STATE->on_drive_status(@_) if $STATE; 1 } or $log->error("drive status: $@");
			eval { _offset_lookup(); 1 } or $log->error("drive offset: $@");
		},
		log          => sub { my ($lvl, $m) = @_; $lvl eq 'warn' ? $log->warn($m) : $log->info($m) },
	);
	$prefs->setChange(sub {
		return unless $DRIVE;
		$DRIVE->configure(dev => _device(), poll => ($prefs->get('polling') ? HELPER_POLL : 0));
	}, 'polling', 'device');
	$prefs->setChange(sub { $prefs->set('driveOffsetAuto', {}); _offset_lookup() }, 'device');
	$DRIVE_START = _timer(START_DELAY, sub { $DRIVE->start if $DRIVE });
	$SYNC = _timer(SYNC_INTERVAL, \&_sync_tick);

	$log->info("AudioCD $VERSION: device " . _device() . ", cache $cdir, rips " . _rips_dir());
	return;
}

sub shutdownPlugin {
	Slim::Menu::BrowseLibrary->deregisterNode('audiocd');
	_cancel_timer($SYNC);
	_cancel_timer($DRIVE_START);
	$STATE->begin_shutdown if $STATE;    # 'helper' answers from DriveClient::stop are ignored (no transient 'error')
	$DRIVE->stop if $DRIVE;    # quit + EOF + kill pre Jobs::kill_all
	undef $DRIVE;
	_cancel_timer($_) for values %TIMERS;
	%TIMERS = ();
	$STATE->shutdown if $STATE;    # Jobs::kill_all, Cache::clear, rip leftovers
	%CHILD_W = ();
	%RUN_CMD = ();
	%MOVING = %MOVING_JOB = %MOVE_STATE = ();
	return;
}

# ---------- CLI ----------

sub _done {
	my ($request, $ok, $err, %extra) = @_;
	if ($ok) {
		$request->addResult(ok => 1);
		$request->addResult($_ => $extra{$_}) for sort keys %extra;
	}
	else {
		$err ||= { error => 'failed' };
		$request->addResult(error => $err->{error});
		$request->addResult($_ => $err->{$_}) for grep { $_ ne 'error' } sort keys %$err;
	}
	$request->setStatusDone;
	return;
}

sub _param {
	my ($request, $name) = @_;
	my $v = $request->getParam($name);
	return defined $v && length $v ? $v : undef;
}

sub _cli_load {
	my ($request) = @_;
	# Load button (close:1): with no disc loaded and the drive free, the tray is closed first (eject -t); the disc
	# is loaded when the drive reports it ready (udev usually loads it earlier; the same disc again is a no-op).
	if (_param($request, 'close') && $STATE && $STATE->drive_busy eq 'none' && !$STATE->eject_pending
		&& ($STATE->snapshot->{status} // '') !~ /^(?:ready|reading)\z/) {
		_close_tray();
		return _done($request, 1, undef, status => $STATE->snapshot->{status}, started => 1, closing => 1);
	}
	# The helper process reads the TOC: answer right away (started), state 'reading', the result arrives later
	my ($ok, $err, $what) = $STATE->on_load(offline => _param($request, 'offline') ? 1 : 0, force => _param($request, 'force') ? 1 : 0);
	_done($request, $ok, $err, status => $STATE->snapshot->{status}, ($what // '') eq 'started' ? (started => 1) : ());
}

# udev: disc removed. The rules (drive check only when it is free, asynchronously via the helper process;
# an eject_after rip is not interrupted) are in State.
sub _cli_eject_event {
	my ($request) = @_;
	my ($ok, $err, $what) = $STATE->on_eject_event;
	_done($request, $ok, $err, result => $what);
}

sub _cli_status {
	my ($request) = @_;
	my $s = $STATE->snapshot;
	$request->addResult(version => $VERSION);
	$request->addResult($_ => $s->{$_}) for sort keys %$s;
	$request->setStatusDone;
}

sub _cli_play {
	my ($request) = @_;
	my $client = $request->client;
	if (my $pid = _param($request, 'player')) {
		$client = Slim::Player::Client::getClient($pid);
	}
	return _done($request, undef, { error => 'no_player' }) unless $client;
	my ($ok, $err) = $STATE->request_play($client->id, _param($request, 'track') // 1);
	_done($request, $ok, $err);
}

sub _cli_rip {
	my ($request) = @_;
	# 'flac' (level) is accepted and ignored: cyanrip has no option for the level (Ruling 15)
	my ($id, $err) = $STATE->request_rip(
		profile => _param($request, 'profile'),
		dir     => _param($request, 'dir'),
		eject   => _param($request, 'eject'),
		stop_cache => _param($request, 'stop_cache') ? 1 : 0,    # first interrupt extraction for listening
	);
	_done($request, $id, $err, id => $id);
}

sub _cli_cancel {
	my ($request) = @_;
	my $id = _param($request, 'id');
	my $ok = defined $id && $RIPPER->cancel($id);
	_done($request, $ok, { error => 'not_found' });
}

sub _cli_eject {
	my ($request) = @_;
	my ($ok, $err) = $STATE->eject;
	_done($request, $ok, $err);
}

sub _cli_select_release {
	my ($request) = @_;
	my ($ok, $err) = $STATE->select_release(_param($request, 'index'));
	_done($request, $ok, $err);
}

sub _decode_json {
	my ($text) = @_;
	return undef unless defined $text;
	my $data = utf8::is_utf8($text)
		? eval { JSON::PP->new->decode($text) }
		: (eval { JSON::PP->new->utf8->decode($text) } // eval { JSON::PP->new->decode($text) });
	return $data;
}

sub _cli_edit {
	my ($request) = @_;
	my $data = _decode_json(_param($request, 'json'));
	return _done($request, undef, { error => 'bad_args', field => 'json' }) unless ref $data eq 'HASH';
	my ($ok, $err) = $STATE->edit($data);
	_done($request, $ok, $err);
}

sub _cli_history {
	my ($request) = @_;
	$request->addResult(history => [ map { my $m = $MOVE_STATE{ $_->{id} // '' }; $m ? { %$_, move => { %$m } } : $_ } @{ $RIPPER->history } ]);
	$request->setStatusDone;
}

# audiocd wave discid:<id> track:<n> -> points, peak [...], rms [...] (0..1000), or error not_ready
# (the track is not in the cache yet or the waveform is not computed; then it goes first in the computation queue).
sub _cli_wave {
	my ($request) = @_;
	my ($discid, $n) = (_param($request, 'discid'), _param($request, 'track'));
	return _done($request, undef, { error => 'bad_args' }) unless defined $discid && defined $n && $n =~ /^\d{1,3}\z/;
	my $w = $CACHE ? $CACHE->wave($discid, $n + 0) : undef;
	unless ($w) {
		$CACHE->wave_first($n + 0) if $CACHE;
		return _done($request, undef, { error => 'not_ready' });
	}
	_done($request, 1, undef, %$w);
}

# Clears the rip history (not the albums on disk); an entry whose move to the library is still in progress stays.
sub _cli_history_clear {
	my ($request) = @_;
	my $n = $RIPPER->clear_history(keep => sub { $MOVING{ $_[0]{id} // '' } ? 1 : 0 });
	my %ids = map { ($_->{id} // '') => 1 } @{ $RIPPER->history };
	delete $MOVE_STATE{$_} for grep { !$ids{$_} } keys %MOVE_STATE;
	_done($request, 1, undef, removed => $n);
}

# Move to library (Library.pm from Task 13): only under LMS music folders.
sub _cli_move {
	my ($request) = @_;
	my $id = _param($request, 'id');
	my ($e) = grep { defined $id && defined $_->{id} && $_->{id} eq $id } @{ $RIPPER->history };
	return _done($request, undef, { error => 'not_found' })
		unless $e && defined $e->{path} && ($e->{result} // '') =~ /^(?:ok|accurip_mismatch)\z/;

	return _done($request, undef, { error => 'not_available' }) unless eval { require Plugins::AudioCD::Library; 1 };
	my ($dest, $err);
	if (defined(my $dir = _param($request, 'dir'))) {
		# chosen folder (for example <Music>/CD/<Artist>) + album folder name
		($dest, $err) = Plugins::AudioCD::Library::plan_move_to($e->{path}, $dir, _param($request, 'name'), _rips_dir(), media_dirs());
	}
	else {
		my ($lib, $lerr) = Plugins::AudioCD::Library::library_dir(_param($request, 'dest'), $prefs->get('libraryDir'), media_dirs());
		return _done($request, undef, { error => $lerr, $lerr eq 'bad_args' ? (field => 'dest') : () }) if $lerr;
		($dest, $err) = Plugins::AudioCD::Library::plan_move($e->{path}, $lib, _rips_dir());
	}
	return _done($request, undef, { error => $err }) if $err;
	return _done($request, undef, { error => 'busy' }) if $MOVING{$id};

	# Asynchronous: copying to another disk (EXDEV) runs in an external process (cp), the LMS loop does not block.
	# The CLI answers right away; the end of the move updates the history and state, then scans only that folder.
	$MOVING{$id} = 1;
	$MOVE_STATE{$id} = { moving => 1 };
	my ($timed_out, @sync, @cp_out);
	Plugins::AudioCD::Library::move_async($e->{path}, $dest,
		rips_root => _rips_dir(),
		spawn     => sub {
			my ($argv, $on_exit) = @_;
			my $job = Plugins::AudioCD::Jobs->spawn(
				argv    => [ Plugins::AudioCD::Jobs::low_prio(@$argv) ],
				on_line => sub { push @cp_out, $_[0]; shift @cp_out if @cp_out > 5 },    # cp messages for the log
				on_exit => sub { delete $MOVING_JOB{$id}; $on_exit->(@_) },
			);
			$MOVING_JOB{$id} = $job;
			_timer(MOVE_LIMIT, sub { $timed_out = 1; $job->kill if $job->is_running });
		},
		on_done => sub {
			my ($ok, $merr, $warn) = @_;
			@sync = @_;
			delete $MOVING{$id};
			unless ($ok) {
				$merr = 'timeout' if $timed_out;
				$MOVE_STATE{$id} = { last_error => $merr || 'move_failed' };
				$log->error("move to library: " . ($merr || 'move_failed') . (@cp_out ? ' | ' . join(' | ', @cp_out) : ''));
				$STATE->on_rip_change if $STATE;
				return;
			}
			# success (with a warning too): history, state and a scan of only that folder
			$MOVE_STATE{$id} = $warn ? { warning => $warn } : {};
			delete $MOVE_STATE{$id} unless %{ $MOVE_STATE{$id} };
			$log->warn("move to library: $warn") if $warn;
			$RIPPER->update_path($id, $dest);
			$STATE->on_rip_change if $STATE;
			# LMS skips a rescan while another scan runs: it waits for the end (at most 30 min)
			Plugins::AudioCD::Library::rescan_when_idle($dest,
				still_scanning => sub { eval { Slim::Music::Import->stillScanning } ? 1 : 0 },
				timer          => sub { _timer(@_); return },
				run            => sub { Slim::Control::Request::executeRequest(undef, $_[0]) },
				log            => sub { $log->warn($_[0]) },
			);
		},
	);
	# an error that happened right away (busy, exists, mkdir...) goes into the answer
	return _done($request, undef, { error => $sync[1] || 'move_failed' }) if @sync && !$sync[0];
	_done($request, 1, undef, started => 1, dest => $dest, $sync[2] ? (warning => $sync[2]) : ());
}

# Browsing library folders to choose the destination (empty path = music folders).
sub _cli_browse {
	my ($request) = @_;
	require Plugins::AudioCD::Library;
	my ($b, $err) = Plugins::AudioCD::Library::browse(_param($request, 'path'), media_dirs());
	return _done($request, undef, { error => $err }) unless $b;
	$request->addResult($_ => $b->{$_}) for grep { defined $b->{$_} } qw(path parent roots dirs truncated);
	$request->addResult(libraryDir => $prefs->get('libraryDir')) if $prefs->get('libraryDir');
	$request->setStatusDone;
	return;
}

sub _cli_mkdir {
	my ($request) = @_;
	require Plugins::AudioCD::Library;
	my ($dir, $err) = Plugins::AudioCD::Library::make_dir(_param($request, 'path'), _param($request, 'name'), media_dirs());
	_done($request, $dir ? 1 : undef, $dir ? undef : { error => $err }, $dir ? (path => $dir) : ());
}

1;
