use strict;
use warnings;
use utf8;
use Test::More;
use File::Basename qw(dirname);
use File::Temp qw(tempdir);
use JSON::PP ();

use lib dirname(__FILE__) . '/lib';
use LMSBoot;

use Plugins::AudioCD::Web;
use Plugins::AudioCD::Url;

my $dir = 'lib/Plugins/AudioCD';
my $html = "$dir/HTML/EN/plugins/AudioCD";

sub slurp { my ($f) = @_; open my $fh, '<:encoding(UTF-8)', $f or die "$f: $!"; local $/; return <$fh> }

# ---------- cover route: the discid is validated ----------
my $id = 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-';    # a real MusicBrainz disc ID (27 characters + '-')
is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/cover/$id.jpg"), $id, 'a valid discid is accepted');
is(Plugins::AudioCD::Web::cover_discid("/plugins/AudioCD/cover/$id.jpg"), $id, 'a leading slash is ok');
for my $bad ('../x', '../../etc/passwd', '..', "$id/../x", 'x', 'abc-', "${id}x", substr($id, 1), '..........................-/..', "$id\n", '%2e%2e%2fx') {
	my $p = "plugins/AudioCD/cover/$bad.jpg";
	(my $shown = $bad) =~ s/\n/\\n/g;
	is(Plugins::AudioCD::Web::cover_discid($p), undef, "refused: $shown");
}
for my $suf (qw(_100x100_f _50x50_o _300x300_f _40x40 _1200x1200_c)) {
	is(Plugins::AudioCD::Web::cover_discid("/plugins/AudioCD/cover/$id$suf.jpg"), $id, "Material size $suf is accepted");
}
for my $badsuf ('_100x100_ff', '_x100_f', '_100x100_F', '_100x100_f/..', '_10000x1_f', '_100x100_f_f', '_100_f', '-100x100', '_100x100_1') {
	is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/cover/$id$badsuf.jpg"), undef, "refused suffix: $badsuf");
}
is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/cover/../x_100x100_f.jpg"), undef, 'a bad path, also with a suffix');
is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/cover/abc-_100x100_f.jpg"), undef, 'a bad discid, also with a suffix');
# The URL the plugin itself gives: "cd." in front of the discid keeps the path away from the LMS resizer (see below)
is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/cover/cd.$id.jpg"), $id, 'cd.<discid>.jpg is accepted');
is(Plugins::AudioCD::Web::cover_discid("/plugins/AudioCD/cover/cd.${id}_100x100_f.jpg"), $id, 'cd.<discid>_100x100_f.jpg is accepted');
is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/cover/cd.cd.$id.jpg"), undef, 'a double prefix is refused');
is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/cover/xx.$id.jpg"), undef, 'another prefix is refused');
is(Plugins::AudioCD::Web::cover_url($id), "plugins/AudioCD/cover/cd.$id.jpg", 'cover_url');
{
	# LMS (Slim::Web::HTTP) sends every path of the form /name_WxH[_m] to its resizer, which does not know our covers (404).
	# "cd." before the discid breaks [\w-]+ so the path reaches our route, also with a Material suffix.
	my $lms = qr/\/[\w-]+_(X|\d+)x(X|\d+)(?:_([mpsSfFco]))?(?:_[\da-fA-F]+)?/x;
	for my $d ($id, 'a_b_c.d-e_f-g.h_i-j.k_l-m_n-', 'AAAAAAAAAAAAAAAAAAAAAAAAAAA-') {
		my $u = Plugins::AudioCD::Web::cover_url($d);
		(my $m = $u) =~ s/\.jpg$/_100x100_f.jpg/;
		unlike("/$m", $lms, "Material URL for $d does not go to the LMS resizer");
		like($m, Plugins::AudioCD::Web::COVER_RE, "...and our route accepts it");
	}
	like('/plugins/AudioCD/cover/' . $id . '_100x100_f.jpg', $lms, 'without the prefix the resizer would take it (hence the prefix)');
}
is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/cover/$id.png"), undef, 'only .jpg');
for my $g ('cd-generic.png', 'cd-generic_100x100_f.png', 'cd-generic_50x50_o.png', 'cd-generic_300x300_f.png') {
	like("plugins/AudioCD/$g", Plugins::AudioCD::Web::GENERIC_RE, "generic CD: $g");
}
for my $g ('cd-generic.jpg', 'cd-generic_x.png', 'cd-generic_100x100_ff.png', 'cd-generic/../x.png', 'cd-genericX.png') {
	unlike("plugins/AudioCD/$g", Plugins::AudioCD::Web::GENERIC_RE, "generic CD refused: $g");
}
is(Plugins::AudioCD::Web::cover_discid("plugins/AudioCD/other/$id.jpg"), undef, 'only below cover/');
is(Plugins::AudioCD::Web::cover_discid(undef), undef, 'undef');

{
	my $tmp = tempdir(CLEANUP => 1);
	open my $o, '>:raw', "$tmp/$id.jpg" or die $!;
	print {$o} "\xFF\xD8\xFF" . ('x' x 200);
	close $o;
	my $cover_path = sub { "$tmp/$_[0].jpg" };

	my ($f, $ct) = Plugins::AudioCD::Web::cover_file("plugins/AudioCD/cover/$id.jpg", $cover_path);
	is($f, "$tmp/$id.jpg", 'the cover exists: its file');
	is($ct, 'image/jpeg', '...i image/jpeg');

	my $other = 'AAAAAAAAAAAAAAAAAAAAAAAAAAA-';
	($f, $ct) = Plugins::AudioCD::Web::cover_file("plugins/AudioCD/cover/$other.jpg", $cover_path);
	like($f, qr{/cd-generic\.png\z}, 'no cover: generic CD');
	is($ct, 'image/png', '...i image/png');
	ok(-f $f, 'the generic CD exists in the package');
	open my $g, '<:raw', $f or die $!;
	read $g, my $magic, 8;
	is($magic, "\x89PNG\r\n\x1a\n", 'cd-generic.png is a PNG');
	ok(-s $f < 100_000, 'cd-generic.png is small');

	($f, $ct) = Plugins::AudioCD::Web::cover_file("plugins/AudioCD/cover/${id}_100x100_f.jpg", $cover_path);
	is($f, "$tmp/$id.jpg", 'Material size: the same cover file');
	is($ct, 'image/jpeg', '...i image/jpeg');

	($f, $ct) = Plugins::AudioCD::Web::cover_file("plugins/AudioCD/cover/cd.${id}_50x50_o.jpg", $cover_path);
	is($f, "$tmp/$id.jpg", 'cd. prefix + Material size: the same cover file');

	($f, $ct) = Plugins::AudioCD::Web::cover_file('plugins/AudioCD/cover/../x.jpg', $cover_path);
	like($f, qr{/cd-generic\.png\z}, 'a bad path reads nothing but the generic CD');
}

# ---------- texts ----------
my @tokens = Plugins::AudioCD::Web::ui_tokens("$dir/strings.txt");
ok(scalar(@tokens) > 100, 'ui_tokens reads strings.txt');
my %have = map { $_ => 1 } @tokens;

# every token has EN and SR
{
	my $text = slurp("$dir/strings.txt");
	my %lang;
	my $cur;
	for my $l (split /\n/, $text) {
		if ($l =~ /^(PLUGIN_AUDIOCD\w*)\s*$/) { $cur = $1; next }
		$lang{$cur}{$1} = $2 if defined $cur && $l =~ /^\t(EN|SR)\t(.+)$/;
	}
	my @bad = grep { !($lang{$_}{EN} && $lang{$_}{SR}) } @tokens;
	is_deeply(\@bad, [], 'every token has EN and SR') or diag "@bad";
	# {N} placeholders must be the same in EN and SR
	my @mism = grep {
		my ($e, $s) = @{ $lang{$_} }{qw(EN SR)};
		join(',', sort $e =~ /\{(\d+)\}/g) ne join(',', sort $s =~ /\{(\d+)\}/g)
	} @tokens;
	is_deeply(\@mism, [], 'EN and SR have the same {N} placeholders') or diag "@mism";
}

my $strings = Plugins::AudioCD::Web::ui_strings(sub { "<$_[0]>" }, @tokens);
ok(exists $strings->{UI_PLAY} && exists $strings->{ERR_NO_DISC} && exists $strings->{TITLE}, 'ui_strings: UI_, ERR_ and the title');
ok(!(grep { /^SET_/ } keys %$strings), 'SET_* texts do not go into the page');

my $json = Plugins::AudioCD::Web::html_json({ a => "</script><b>&\x{10d}" });
unlike($json, qr/[<>&]/, 'html_json: no <, > or &');
unlike($json, qr/[^\x00-\x7f]/, 'html_json: ASCII only');
is(JSON::PP->new->decode($json)->{a}, "</script><b>&\x{10d}", 'html_json: the value comes back unchanged');

# JS uses only existing tokens (no text in the code)
my $js = slurp("$html/audiocd.js");
my $page = slurp("$html/index.html");
{
	my %used = map { $_ => 1 } $js =~ /\bt\('([A-Z_]+)'\s*[,)]/g;
	my @missing = grep { !$have{"PLUGIN_AUDIOCD_$_"} && !($_ eq 'TITLE') } sort keys %used;
	is_deeply(\@missing, [], 'every t(KEY) in JS exists in strings.txt') or diag "@missing";
	ok(scalar(keys %used) > 40, 'JS uses texts from strings.txt');
	my @s = $js =~ /\bS\['([A-Z_]+)'\]/g;    # direct access
	is_deeply([ grep { !$have{"PLUGIN_AUDIOCD_$_"} } @s ], [], 'direct S[...] keys exist');

	# dynamic keys: all values the server can return
	my %dyn = (
		UI_BUSY_      => [qw(rip cache lookup process)],
		UI_PROFILE_   => [qw(fast balanced secure)],
		UI_RESULT_    => [qw(ok accurip_mismatch error cancelled)],
		UI_REASON_    => [qw(ejected aborted)],
		UI_SOURCE_    => [qw(musicbrainz gnudb cdtext generic manual)],
		ERR_WARN_     => [qw(source_not_removed)],
		UI_NOTE_      => [qw(check_offset no_speed)],
	);
	like($js, qr/'UI_NOTE_'/, 'JS shows history notes (check_offset, no_speed)');
	for my $p (sort keys %dyn) {
		my @m = grep { !$have{ 'PLUGIN_AUDIOCD_' . $p . uc $_ } } @{ $dyn{$p} };
		is_deeply(\@m, [], "dynamic keys $p* exist") or diag "@m";
	}
	# every error code that CLI/State/Library/Drive return (Task 12/13) has a message
	my @codes = qw(bad_args bad_index bad_track busy busy_disc cache_failed cache_no_space rip_dir_outside drive_busy eject eject_pending failed
		missing_tools move_failed copy_failed verify_failed mkdir_failed not_writable no_audio no_disc no_device no_player no_space
		not_available not_found play_failed rips_dir rip_failed save_failed stopped exists outside_library outside_rips
		timeout permission io helper drive_timeout);
	my @nomsg = grep { !$have{ 'PLUGIN_AUDIOCD_ERR_' . uc $_ } } @codes;
	is_deeply(\@nomsg, [], 'every error code has a message') or diag "@nomsg";
	ok($have{PLUGIN_AUDIOCD_ERR_UNKNOWN}, 'there is a message for an unknown code');
}

# Ruling 15: no FLAC level anywhere
unlike($js . $page, qr/flac/i, 'the page and JS have no FLAC level (Ruling 15)');
unlike(slurp("$html/settings/basic.html"), qr/flac/i, 'the settings have no FLAC level');

# page: no external libraries, light/dark theme, narrow page
unlike($page . $js, qr{(?:src|href)\s*=\s*["']https?://}i, 'no external resources');
my $css = slurp("$html/audiocd.css");
like($css, qr/prefers-color-scheme:\s*dark/, 'dark theme via prefers-color-scheme');
like($css, qr/max-width:\s*480px/, 'rules for a narrow page');
like($page, qr/name="viewport"/, 'viewport meta');
like($js, qr{/jsonrpc\.js}, 'JSON-RPC');
like($js, qr/cmd\('load', 'force:1'\)/, 'Try again sends load force:1');
like($js, qr/missing_tools \|\| \[\]\)\.length/, 'Rip is disabled when tools are missing');
like($js, qr/e\.moved \? t\('UI_MOVED_TO'/, 'library label by e.moved');
unlike($js, qr/\brun\(cmd\(/, 'run() gets a function, not a ready request');
like($js, qr/name: e\.folder_name \? base : albumFolderName\(/, 'Move to library keeps a rip folder that already has the album folder name');
like($js, qr/catch \(e\)/, 'localStorage u try/catch');

# Pause/Resume/Stop for a CD playing on the chosen player; Rip offers to stop listening first
unlike($page, qr/id="btn-pause"/, 'Play and Pause are one button');
like($page, qr/id="rip-stop-box"[^>]*hidden/, 'rip dialog: the stop option hidden');
like($js, qr/\['status', '-', 1, 'tags:u'\]/, 'player state via ["status","-",1,"tags:u"]');
like($js, qr/audiocd:\\\/\\\//, 'the CD is recognized by the audiocd:// URL');
like($js, qr/transport\(\['stop'\]\)/, 'Stop sends ["stop"]');
like($js, qr/\['pause', $_\]/, "Play\/Pause sends [pause, $_]") for 0, 1;
like($page, qr/id="$_" class="icon[^"]*" disabled><svg/, "$_: icon, disabled until the CD plays") for qw(btn-prev btn-play btn-next btn-stop);
like($page, qr/id="$_"/, "display: $_") for qw(display lcd-track lcd-time lcd-mode lcd-text lcd-cal lcd-total);
like($js, qr/iconText\('$_'/, "$_: name for screen readers") for qw(btn-prev btn-play btn-next btn-stop);
like($js, qr/\['playlist', 'index', '\Q$_\E1'\]/, "previous/next: $_") for '-', '+';
like($js, qr/'stop_cache:1'/, 'rip with stopping sends stop_cache:1');
like($js, qr/res\.busy === 'process'/, 'rip retries while the stopped process dies');
like($css, qr/\.field\[hidden\] \{ display: none; \}/, 'a hidden .field.check field is not shown');
for my $k (qw(UI_PAUSE UI_RESUME UI_STOP UI_NOW_PLAYING UI_NOW_PAUSED UI_RIP_STOP_PLAYBACK)) {
	ok($have{"PLUGIN_AUDIOCD_$k"}, "text $k exists");
	like($js, qr/'\Q$k\E'/, "JS uses $k");
}
# Clear history: a button next to the title, confirmation, the history_clear command (registered in Plugin.pm)
like($page, qr/id="hist-clear"[^>]*hidden/, 'Clear history: hidden while the history is empty');
like($js, qr/window\.confirm\(t\('UI_HISTORY_CLEAR_CONFIRM'\)\)/, 'Clear history asks for confirmation');
like(slurp("$dir/Plugin.pm"), qr/history_clear\s*=>\s*\[ 0, 0, 1, \\&_cli_history_clear \]/, 'CLI audiocd history_clear');
for my $k (qw(UI_HISTORY_CLEAR UI_HISTORY_CLEAR_CONFIRM UI_HISTORY_CLEARED)) {
	ok($have{"PLUGIN_AUDIOCD_$k"}, "text $k exists");
	like($js, qr/'\Q$k\E'/, "JS uses $k");
}
for my $cmdname (qw(status history history_clear load play rip cancel eject select_release edit move)) {
	like($js, qr/\Q'$cmdname'\E/, "JS calls audiocd $cmdname");
}
like($js, qr/\['players', 0, 99\]/, 'players via ["players",0,99]');

# Material: theme, fixed player, Settings only in a new tab
like($js, qr/params\.get\('player'\)|get\('player'\)/, 'JS reads ?player=');
like($js, qr/'--background-color'/, 'JS reads Material colors (--background-color)');
like($js, qr/'--primary-color'/, 'JS reads the Material accent (--primary-color)');
like($js, qr/window\.parent/, 'JS detects the Material iframe');
like($js, qr/stopImmediatePropagation\(\)/, 'a Settings click does not reach the Material handler');
like($js, qr/closest\('#settings-link'\)[\s\S]*?\}, true\);/, 'Settings: capture listener on the document');
like($js, qr/\^\[0-9a-f\]\{2\}\(:\[0-9a-f\]\{2\}\)\{5\}\$\/i/, '?player= is validated (MAC)');
ok(index($js, '/^[\w.:-]{1,64}$/.test(v)') >= 0, '?player= is validated (safe id)');
is(Plugins::AudioCD::Url::cover_url($id), "plugins/AudioCD/cover/cd.$id.jpg", 'Url::cover_url');
for my $f (qw(ProtocolHandler Menu)) {
	like(slurp("$dir/$f.pm"), qr/Plugins::AudioCD::Url::cover_url/, "$f uses Url::cover_url");
	unlike(slurp("$dir/$f.pm"), qr{AudioCD/cover/}, "$f does not build the cover URL by hand");
}
like($js, qr/window\.open\(.*'_blank', 'noopener'\)/, 'Settings in Material without openServerSettings: window.open(_blank, noopener)');
like($js, qr{window\.parent\.openServerSettings\(undefined, 0, MATERIAL_SETTINGS\)}, 'Settings in Material: Material settings dialog (has Apply)');
like($js, qr{MATERIAL_SETTINGS = '/material/plugins/AudioCD/settings/basic\.html'}, 'Settings: Material path of the plugin page');
like($page, qr/id="settings-link"[^>]*target="_blank"[^>]*rel="noopener"/, 'Settings link: target=_blank rel=noopener');
like($css, qr/\.embedded/, 'CSS has a look for the Material iframe');
like($css, qr/\.player-pick\[hidden\]|fixed-player/, 'CSS: hidden player choice');
# Theme from Material: decided by the background (not by the OS), text from --light/--dark-text-color, cards from the popup color
like($js, qr/function materialTheme\(/, 'a pure function materialTheme');
like($js, qr/luma\(bg\) < 0\.5/, 'dark theme = dark background from Material');
like($js, qr/dark \? v\['--light-text-color'\] : v\['--dark-text-color'\]/, 'text: --light-text-color on dark, --dark-text-color on light');
like($js, qr/--std-popup-background-color/, 'cards from --std-popup-background-color');
like($js, qr/setAttribute\('data-theme', th\.dark/, 'data-theme from Material, not from prefers-color-scheme');
like($js, qr/Roboto, "Segoe UI", system-ui, sans-serif/, 'a fallback font when the parent is serif/Times');
like($css, qr/\.link \{ color: var\(--link/, 'links: --link (Material accent)');
unlike($js, qr/innerHTML/, 'JS without innerHTML');

# ---------- Settings::validate (LMS environment) ----------
{
	my $tmp = tempdir(CLEANUP => 1);
	mkdir "$tmp/music" or die $!;
	mkdir "$tmp/rips" or die $!;
	mkdir "$tmp/other" or die $!;
	my $code = q{
		require JSON::PP; require Plugins::AudioCD::Settings;
		my ($tmp) = @ARGV;
		my %ok = (device => '/dev/cdrom', ripsDir => "$tmp/rips", libraryDir => "$tmp/music/Rips", profile => 'secure',
			quietSpeed => '8', driveOffset => '-6', onInsert => 'play', autoPlayPlayer => 'dc:a6:32:56:a8:04', autoRipProfile => 'fast', autoLoad => 1, notify => 1);
		my %cases;
		my $run = sub { my ($name, %over) = @_;
			my %in = (%ok, %over);
			delete $in{$_} for grep { !defined $in{$_} } keys %in;
			my ($c, $e) = Plugins::AudioCD::Settings::validate(\%in, media => ["$tmp/music"]);
			$cases{$name} = { clean => $c, err => $e };
		};
		$run->('ok');
		$run->('flac9', flacLevel => 9);
		$run->('rel_rips', ripsDir => 'relative/dir');
		$run->('dotdot_rips', ripsDir => "$tmp/rips/../x");
		$run->('creatable_rips', ripsDir => "$tmp/rips/new/deeper");
		$run->('uncreatable_rips', ripsDir => "/proc/nope/x");
		$run->('empty_rips', ripsDir => '');
		$run->('lib_outside', libraryDir => "$tmp/other/x");
		$run->('lib_rel', libraryDir => 'music/x');
		$run->('lib_empty', libraryDir => '');
		$run->('rg_cyanrip', replayGain => 'cyanrip');
		$run->('rg_none', replayGain => 'none');
		$run->('rg_bad', replayGain => 'x');
		$run->('af_artist_year', albumFolderName => 'artist_year_album');
		$run->('af_bad', albumFolderName => 'x');
		$run->('ins_bad', onInsert => 'x');
		$run->('ins_noplayer', autoPlayPlayer => '');
		$run->('ins_rip', onInsert => 'rip', autoPlayPlayer => '');
		$run->('ins_badplayer', autoPlayPlayer => 'x');
		$run->('speed0', quietSpeed => 0);
		$run->('speed1', quietSpeed => 1);
		$run->('speed52', quietSpeed => 52);
		$run->('speed53', quietSpeed => 53);
		$run->('speedx', quietSpeed => 'abc');
		$run->('speedneg', quietSpeed => '-3');
		$run->('profile_bad', profile => 'ultra');
		$run->('dev_bad', device => 'cdrom');
		$run->('dev_dotdot', device => '/dev/../etc/passwd');
		$run->('offset_bad', driveOffset => 'x');
		$run->('offset_big', driveOffset => 99999);
		$run->('offset_empty', driveOffset => '');
		$run->('offset_plus', driveOffset => '+6');
		print JSON::PP->new->canonical->encode(\%cases);
	};
	my $out = LMSBoot::run($code, $tmp);
	my $r = eval { JSON::PP->new->decode($out) };
	ok($r, 'validate runs without warnings') or diag $out;
	$r ||= {};

	my $err = sub { $r->{ $_[0] }{err} || {} };
	is_deeply($err->('ok'), {}, 'valid input: no errors');
	is($r->{ok}{clean}{quietSpeed}, 8, 'the speed is saved as a number');
	is($r->{ok}{clean}{libraryDir}, "$tmp/music/Rips", 'libraryDir below a music folder');
	is($r->{ok}{clean}{replayGain}, 'metaflac', 'replayGain not sent = metaflac');
	is($r->{rg_cyanrip}{clean}{replayGain}, 'cyanrip', 'replayGain cyanrip is saved');
	is($r->{rg_none}{clean}{replayGain}, 'none', 'replayGain none is saved');
	ok($err->('rg_bad')->{replayGain}, 'replayGain: an unknown value is refused');
	is($r->{ok}{clean}{albumFolderName}, 'album', 'albumFolderName not sent = album');
	is($r->{af_artist_year}{clean}{albumFolderName}, 'artist_year_album', 'albumFolderName is saved');
	ok($err->('af_bad')->{albumFolderName}, 'albumFolderName: an unknown value is refused');
	ok($err->('ins_bad')->{onInsert}, 'onInsert: an unknown value is refused');
	ok($err->('ins_noplayer')->{autoPlayPlayer}, 'play without a player is refused');
	is_deeply($err->('ins_rip'), {}, 'rip without a player is ok');
	ok($err->('ins_badplayer')->{autoPlayPlayer}, 'an invalid player ID is refused');
	is($r->{ok}{clean}{notify}, 1, 'checked = 1');
	is($r->{ok}{clean}{polling}, 0, 'unchecked (not sent) = 0');
	ok(!exists $r->{ok}{clean}{flacLevel}, 'flacLevel is neither validated nor saved (Ruling 15)');
	is_deeply($err->('flac9'), {}, 'flacLevel 9 is ignored, not an error (Ruling 15)');
	ok(!exists $r->{flac9}{clean}{flacLevel}, '...and does not reach the prefs');

	ok($err->('rel_rips')->{ripsDir}, 'a relative rips folder path is refused');
	ok($err->('dotdot_rips')->{ripsDir}, 'a path with .. is refused');
	is_deeply($err->('creatable_rips'), {}, 'a folder that can be created is ok');
	ok($err->('uncreatable_rips')->{ripsDir}, 'a folder that cannot be created is refused');
	is_deeply($err->('empty_rips'), {}, 'empty ripsDir = default');
	ok($err->('lib_outside')->{libraryDir}, 'libraryDir outside the music folders is refused');
	ok($err->('lib_rel')->{libraryDir}, 'a relative libraryDir is refused');
	is_deeply($err->('lib_empty'), {}, 'empty libraryDir = the first music folder');
	ok($err->('speed0')->{quietSpeed}, 'speed 0 is refused');
	is_deeply($err->('speed1'), {}, 'speed 1 is ok');
	is_deeply($err->('speed52'), {}, 'speed 52 is ok');
	ok($err->('speed53')->{quietSpeed}, 'speed 53 is refused');
	ok($err->('speedx')->{quietSpeed}, 'speed "abc" is refused');
	ok($err->('speedneg')->{quietSpeed}, 'a negative speed is refused');
	ok($err->('profile_bad')->{profile}, 'an unknown profile is refused');
	ok($err->('dev_bad')->{device}, 'a relative device is refused');
	ok($err->('dev_dotdot')->{device}, 'a device with .. is refused');
	ok($err->('offset_bad')->{driveOffset}, 'offset "x" is refused');
	ok($err->('offset_big')->{driveOffset}, 'a too large offset is refused');
	is_deeply($err->('offset_empty'), {}, 'an empty offset is ok');
	is($r->{offset_empty}{clean}{driveOffset}, '', '...and it is saved empty');
	is($r->{offset_plus}{clean}{driveOffset}, 6, 'offset "+6" is accepted as 6');
	like($err->('speed0')->{quietSpeed}, qr/^PLUGIN_AUDIOCD_SET_ERR_/, 'the error is a token from strings.txt');
	my @errtok = map { $_ } grep { /^SET_ERR_/ } map { (my $x = $_) =~ s/^PLUGIN_AUDIOCD_//; $x } @tokens;
	ok(scalar(@errtok) >= 6, 'SET_ERR_* tokens exist');
}

# ---------- Web.pm and Settings.pm load in LMS ----------
for my $f ("$dir/Web.pm", "$dir/Settings.pm") {
	like(LMSBoot::syntax($f), qr/syntax OK/, "$f: syntax OK");
}

done_testing;
