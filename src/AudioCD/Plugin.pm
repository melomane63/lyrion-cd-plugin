package Plugins::AudioCD::Plugin;

# Veza AudioCD jedinica sa Lyrion-om: prefs, CLI komande ['audiocd', ...], audiocd:// handler,
# Jobs backend na LMS event loop-u, pomocni proces za drajv, HTTP za metapodatke i omot, obavestenja.
# Pravila stanja su u State.pm (cist Perl, testiran); ovde je samo LMS sloj.
# U LMS procesu nema ioctl-a na drajvu: status, TOC i rezervni CDROMEJECT rade u pomocnom procesu
# audiocd-drive (DriveHelper.pm, preko DriveClient.pm), jer ioctl na disku koji se zavrce blokira sekundama.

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

use constant HELPER_POLL   => 2;     # s, polling drajva u pomocnom procesu (rezerva za udev)
use constant SYNC_INTERVAL => 1;     # s, pauza pomocnika prati zauzet drajv (i odlozena provera)
use constant START_DELAY   => 3;     # s, pokretanje pomocnika posle starta
use constant HTTP_TIMEOUT  => 15;
use constant OFFSET_TIMEOUT => 60;    # s, the AccurateRip drive list is about 1.7 MB
use constant EJECT_DELAY   => 1.5;   # s, posle prekida posla pa izbacivanje
use constant RUN_CMD_LIMIT => 10;    # s, cd-info se ubija posle ovoliko (= Lookup CDTEXT_TIMEOUT)
use constant EJECT_TRIES   => 20;    # najvise toliko pokusaja (po EJECT_DELAY) da procesi oslobode drajv

my $UA = "AudioCD/$VERSION ( https://github.com/nas963/lyrion-cd-plugin )";

my $prefs = preferences('plugin.audiocd');
my $log = Slim::Utils::Log->addLogCategory({
	category     => 'plugin.audiocd',
	defaultLevel => 'INFO',
	description  => 'PLUGIN_AUDIOCD',
});

my ($STATE, $CACHE, $RIPPER, $META, $DRIVE, $SYNC, $DRIVE_START);

# Koren za -I pomocnog procesa: folder koji sadrzi Plugins/AudioCD.
my $PLUGIN_ROOT = do {
	my $f = File::Spec->rel2abs($INC{'Plugins/AudioCD/Plugin.pm'} // __FILE__);
	$f =~ s{/Plugins/AudioCD/Plugin\.pm\z}{};
	$f;
};
my %TIMERS;      # aktivni LMS tajmeri ovog plugina (gase se u shutdownPlugin)
my %CHILD_W;     # EV child watcher-i po pid-u
my %RUN_CMD;     # cd-info poslovi: drze drajv (pomocni proces je tada u pauzi)
my (%MOVING, %MOVING_JOB, %MOVE_STATE);    # premestanja u biblioteku u toku (po id-u rip-a), njihovi cp poslovi i ishod (moving / last_error / warning)
use constant MOVE_LIMIT => 1800;    # s, cp se ubija posle ovoliko

sub getDisplayName { return 'PLUGIN_AUDIOCD' }

# ProtocolHandler: metapodaci diska (trenutni ili iz MetaCache-a).
sub disc_info {
	my ($discid) = @_;
	return $STATE ? $STATE->disc_info($discid) : undef;
}

# ProtocolHandler: audiocd:// pesma se pusta, a kes ne izvlaci taj disk -> pokreni ga (ista
# pravila zauzetog drajva kao Play, lista plejera se ne dira). -> ($ok, $err)
sub ensure_cached {
	my ($discid, $n) = @_;
	return (undef, { error => 'not_available' }) unless $STATE;
	return $STATE->request_cache($discid, $n);
}

# ---------- tajmeri i Jobs backend ----------

sub _timer {
	my ($secs, $cb) = @_;
	my $h;
	$h = Slim::Utils::Timers::setTimer(undef, Time::HiRes::time() + $secs, sub {
		delete $TIMERS{$h};
		$cb->();
	});
	$TIMERS{$h} = $h;
	return $h;
}

sub _cancel_timer {
	my ($h) = @_;
	return unless $h && delete $TIMERS{$h};
	Slim::Utils::Timers::killSpecific($h);
	return;
}

# LMS-ov EV sam pokuplja decu (SIGCHLD), pa status procesa stize preko EV::child.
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

# ---------- pomocne ----------

sub _device { my $d = $prefs->get('device'); return defined $d && length $d ? $d : '/dev/cdrom' }

# LMS muzicki folderi (audio). getMediaDirs daje bajtove (encode_locale), a prefs i CLI su karakteri:
# dekodira se ovde, bajtovi samo na granici sa fs (Naming::fs_bytes).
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

# Lookup run_cmd: cd-info preko Jobs-a. Lookup vec dodaje nice/ionice (Ruling 12); ovde se samo
# /usr/bin/cd-info zamenjuje alatom iz Tools::find (Ruling 11). Izlaz se vraca kao UTF-8 bajtovi.
# cd-info na disku bez CD-Text-a zna da radi i par minuta i sve vreme drzi drajv: ubija se posle
# RUN_CMD_LIMIT s, a pomocni proces miruje (pauza) dok cd-info drzi drajv.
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
			$STATE->on_lookup_idle if $STATE && !%RUN_CMD;    # odlozeni automatski rip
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

# Omot: URL-ovi redom, prvi uspesan se upisuje u $dest (preko .tmp + rename).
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

# Plejer za automatsko pustanje: povezan i trenutno ne svira.
sub _auto_player {
	my $id = $prefs->get('autoPlayPlayer');
	return (undef, 'no player selected') unless defined $id && length $id;
	my $client = Slim::Player::Client::getClient($id);
	return (undef, "player $id is not connected") unless $client && $client->connected;
	return (undef, 'player ' . $client->name . ' is already playing') if $client->isPlaying;
	return ($client->id, undef);
}

# Play: cela lista diska na plejeru, start od izabrane pesme.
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

# Disk vise nije u drajvu: plejeri staju ako sviraju (ili pauziraju) njegovu pesmu, a pesme tog diska
# se uklanjaju iz liste. Ostale pesme ostaju.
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

# Zivi procesi koji mogu da drze drajv (cd-info, cd-paranoia, cyanrip, eject, i oni koji jos
# umiru posle kill-a); premestanja u biblioteku (cp) i pomocni proces za drajv se ne racunaju.
sub _drive_procs {
	my $helper = $DRIVE && $DRIVE->job && $DRIVE->job->is_running ? 1 : 0;
	my $n = Plugins::AudioCD::Jobs::running_count() - scalar(keys %MOVING_JOB) - $helper;
	return $n > 0 ? $n : 0;
}

# Pomocni proces miruje dok drajv cita drugi proces (cyanrip, cd-info, eject; ne i cd-paranoia za Play) ili
# izbacivanje jos traje; poziva se na svaku promenu posla i tajmerom (SYNC_INTERVAL).
# Pauza je asinhrona (poruka na stdin pomocnika) i salje se tek POSLE pokretanja posla, i zaustavlja
# samo polling, ne zahtev koji pomocnik vec radi. Polling (ioctl CDROM_DRIVE_STATUS) traje milisekunde,
# ali TOC zahtev na disku koji se tek zavrce traje sekundama. Zato:
# - izbacivanje (_eject) ceka dok pomocnik ima zahtev u toku (DriveClient::pending_count), pa alat
#   eject ne krece usred TOC ioctl-a;
# - cd-paranoia/cyanrip mogu da krenu dok TOC jos traje (Play tokom ponovnog citanja); to je bezopasno:
#   uredjaj je otvoren sa O_NONBLOCK i deljeno (ne O_EXCL), svi samo citaju, a ako TOC zbog toga pukne,
#   State zadrzava ucitan disk (obican load dok drajv radi posao).
# Ceka se, ako ista, pomocni proces, ne LMS.
# Prelaz pauza -> rad: State zaboravlja poslednji status drajva, pa DISC_OK koji pomocnik ponovo javi
# posle resume cita TOC (disk je mozda zamenjen tokom posla; isti disk: load je no-op).
sub _sync_drive {
	return unless $DRIVE && $STATE;
	# izvlacenje za Play ne pauzira: disk izvadjen ili zamenjen usred izvlacenja mora da se vidi odmah
	my $busy = $STATE->drive_busy !~ /^(?:none|cache)\z/ || $STATE->eject_pending ? 1 : 0;
	$STATE->on_drive_resumed if $DRIVE->paused && !$busy;
	$DRIVE->set_paused($busy);
	return;
}

sub _sync_tick {
	_sync_drive();
	eval { $STATE->on_jobs_changed if $STATE; 1 } or $log->error("deferred check: $@");    # npr. kraj eject alata
	$SYNC = _timer(SYNC_INTERVAL, \&_sync_tick);
	return;
}

# Talasni oblik pesme (Wave.pm) racuna se u posebnom perl procesu, iz gotovog fajla u kesu.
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

# Izbacivanje: alat `eject` preko Jobs-a (USB slim drajvovi ignorisu CDROMEJECT ioctl); ako alata
# nema, CDROMEJECT radi pomocni proces (Eject::eject_async + DriveClient::eject).
# $done->() se zove tacno jednom kad je izbacivanje pokusano ili napusteno (State: eject_pending).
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
	_sync_drive();    # eject_pending: pomocnik u pauzu (bez novog polling-a) pre nego sto eject alat dotakne drajv
	# Drajv drzi proces (cd-info, cd-paranoia, cyanrip umiru asinhrono posle prekida) ili zahtev
	# pomocniku jos traje (TOC ioctl na disku koji se zavrce zna da traje sekundama; pauza ga ne prekida).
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

# Kraj ripa: kratka poruka na svim ukljucenim plejerima.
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

# Kes za Play pripada pluginu: pri startu se brise sve sto je ostalo.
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

# ---------- meni (My Music) i Material ----------

# Cvor "Audio CD" u My Music (aplikacije, Material); pesme/akcije su u Menu.pm.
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

# Blok u <prefs>/material-skin/custom.js koji ucitava audiocd-material.js; Unified Music blok se ne dira.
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
	# /run je mali tmpfs: za svaki novi disk Cache bira prvi kandidat sa dovoljno mesta (df sa rokom)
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
		on_change    => sub { return unless $STATE; _sync_drive(); $STATE->on_rip_change; $STATE->on_jobs_changed },
	);
	my $n = $RIPPER->recover_interrupted(_rips_dir());
	$log->warn("removed $n leftovers of interrupted rips") if $n;

	my $lookup = Plugins::AudioCD::Metadata::Lookup->new(
		http_get => \&_http_get,
		run_cmd  => \&_run_cmd,
		timer    => sub { _timer(@_); return },
		version  => $VERSION,
		device   => \&_device,    # zivo: promena podesavanja vazi bez restarta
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

	# Web stranica (omot, stavka u Extras) i podesavanja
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

	# Pomocni proces za drajv (status, TOC, rezervni CDROMEJECT): prvi status stize posle starta
	# (auto-load ako je disk unutra), pa samo promene; LMS proces ne radi ioctl.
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
	$STATE->begin_shutdown if $STATE;    # odgovori 'helper' iz DriveClient::stop se ignorisu (bez prolaznog 'error')
	$DRIVE->stop if $DRIVE;    # quit + EOF + kill pre Jobs::kill_all
	undef $DRIVE;
	_cancel_timer($_) for values %TIMERS;
	%TIMERS = ();
	$STATE->shutdown if $STATE;    # Jobs::kill_all, Cache::clear, ostaci rip-ova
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
	# TOC cita pomocni proces: odgovor odmah (started), stanje 'reading', rezultat stize kasnije
	my ($ok, $err, $what) = $STATE->on_load(offline => _param($request, 'offline') ? 1 : 0, force => _param($request, 'force') ? 1 : 0);
	_done($request, $ok, $err, status => $STATE->snapshot->{status}, ($what // '') eq 'started' ? (started => 1) : ());
}

# udev: disk izvadjen. Pravila (provera drajva samo kad je slobodan, asinhrono preko pomocnog procesa;
# eject_after rip se ne prekida) su u State.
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
	# 'flac' (nivo) se prihvata i ignorise: cyanrip nema opciju za nivo (Ruling 15)
	my ($id, $err) = $STATE->request_rip(
		profile => _param($request, 'profile'),
		dir     => _param($request, 'dir'),
		eject   => _param($request, 'eject'),
		stop_cache => _param($request, 'stop_cache') ? 1 : 0,    # prvo prekini izvlacenje za slusanje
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

# audiocd wave discid:<id> track:<n> -> points, peak [...], rms [...] (0..1000), ili error not_ready
# (pesma jos nije u kesu ili talas nije izracunat; tada ide prva u red za racunanje).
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

# Brise istoriju ripova (ne albume na disku); unos cije premestanje u biblioteku jos traje ostaje.
sub _cli_history_clear {
	my ($request) = @_;
	my $n = $RIPPER->clear_history(keep => sub { $MOVING{ $_[0]{id} // '' } ? 1 : 0 });
	my %ids = map { ($_->{id} // '') => 1 } @{ $RIPPER->history };
	delete $MOVE_STATE{$_} for grep { !$ids{$_} } keys %MOVE_STATE;
	_done($request, 1, undef, removed => $n);
}

# Premesti u biblioteku (Library.pm iz Task 13): samo ispod LMS muzickih foldera.
sub _cli_move {
	my ($request) = @_;
	my $id = _param($request, 'id');
	my ($e) = grep { defined $id && defined $_->{id} && $_->{id} eq $id } @{ $RIPPER->history };
	return _done($request, undef, { error => 'not_found' })
		unless $e && defined $e->{path} && ($e->{result} // '') =~ /^(?:ok|accurip_mismatch)\z/;

	return _done($request, undef, { error => 'not_available' }) unless eval { require Plugins::AudioCD::Library; 1 };
	my ($dest, $err);
	if (defined(my $dir = _param($request, 'dir'))) {
		# izabrani folder (npr. <Muzika>/CD/<Izvodjac>) + ime foldera albuma
		($dest, $err) = Plugins::AudioCD::Library::plan_move_to($e->{path}, $dir, _param($request, 'name'), _rips_dir(), media_dirs());
	}
	else {
		my ($lib, $lerr) = Plugins::AudioCD::Library::library_dir(_param($request, 'dest'), $prefs->get('libraryDir'), media_dirs());
		return _done($request, undef, { error => $lerr, $lerr eq 'bad_args' ? (field => 'dest') : () }) if $lerr;
		($dest, $err) = Plugins::AudioCD::Library::plan_move($e->{path}, $lib, _rips_dir());
	}
	return _done($request, undef, { error => $err }) if $err;
	return _done($request, undef, { error => 'busy' }) if $MOVING{$id};

	# Asinhrono: kopiranje na drugi disk (EXDEV) ide u spoljnom procesu (cp), LMS petlja ne blokira.
	# CLI odmah odgovara; kraj premestanja azurira istoriju i stanje, pa skenira samo taj folder.
	$MOVING{$id} = 1;
	$MOVE_STATE{$id} = { moving => 1 };
	my ($timed_out, @sync, @cp_out);
	Plugins::AudioCD::Library::move_async($e->{path}, $dest,
		rips_root => _rips_dir(),
		spawn     => sub {
			my ($argv, $on_exit) = @_;
			my $job = Plugins::AudioCD::Jobs->spawn(
				argv    => [ Plugins::AudioCD::Jobs::low_prio(@$argv) ],
				on_line => sub { push @cp_out, $_[0]; shift @cp_out if @cp_out > 5 },    # poruke cp-a za log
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
			# uspeh (i sa upozorenjem): istorija, stanje i skeniranje samo tog foldera
			$MOVE_STATE{$id} = $warn ? { warning => $warn } : {};
			delete $MOVE_STATE{$id} unless %{ $MOVE_STATE{$id} };
			$log->warn("move to library: $warn") if $warn;
			$RIPPER->update_path($id, $dest);
			$STATE->on_rip_change if $STATE;
			# LMS preskace rescan dok traje drugo skeniranje: ceka se kraj (najvise 30 min)
			Plugins::AudioCD::Library::rescan_when_idle($dest,
				still_scanning => sub { eval { Slim::Music::Import->stillScanning } ? 1 : 0 },
				timer          => sub { _timer(@_); return },
				run            => sub { Slim::Control::Request::executeRequest(undef, $_[0]) },
				log            => sub { $log->warn($_[0]) },
			);
		},
	);
	# greska koja je nastala odmah (busy, exists, mkdir...) ide u odgovor
	return _done($request, undef, { error => $sync[1] || 'move_failed' }) if @sync && !$sync[0];
	_done($request, 1, undef, started => 1, dest => $dest, $sync[2] ? (warning => $sync[2]) : ());
}

# Pregled foldera biblioteke za izbor odredista (path prazan = muzicki folderi).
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
