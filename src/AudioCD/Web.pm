package Plugins::AudioCD::Web;

# Plugin web page: /plugins/AudioCD/index.html (data and commands go over JSON-RPC),
# disc cover /plugins/AudioCD/cover/<discid>.jpg and an item in the Extras menu of the classic web UI.
#
# Texts: all PLUGIN_AUDIOCD_* tokens from strings.txt go into the page as JSON (server language),
# so the JS uses t('UI_...') without any text in the code. One mechanism: the TT variable audiocdData.
# The pure part (cover_discid, cover_file, ui_tokens, html_json) is tested without LMS; LMS is loaded only in init.

use strict;
use warnings;
use utf8;

use File::Basename ();
use File::Spec ();
use JSON::PP ();

use Plugins::AudioCD::Cache;
use Plugins::AudioCD::Url;

use constant PAGE        => 'plugins/AudioCD/index.html';
use constant COVER_PREFIX => 'plugins/AudioCD/cover/';
# LMS (Slim::Web::HTTP) sends every path of the form /name_WxH[_m] to its resizer, which does not know about our covers (404),
# and Material Skin adds such a suffix to every image under /plugins/. That is why the cover URL is plugin/cover/cd.<discid>.jpg:
# the dot after "cd" breaks the name the resizer regex looks for, so the request reaches our route (with the suffix too).
# Material Skin inserts the size before the extension (_100x100_f, _50x50_o, ...); that is the only allowed suffix.
# The cover is returned in its original size (the browser scales it down), without creating new files.
use constant SIZE_SUFFIX => qr/(?:_[0-9]{1,4}x[0-9]{1,4}(?:_[a-z])?)?/;
# same shape as Cache::valid_discid: 27 characters + '-'; nothing else (../ is rejected)
use constant COVER_RE    => qr{^plugins/AudioCD/cover/(?:cd\.)?([A-Za-z0-9._-]{27}-)@{[ SIZE_SUFFIX ]}\.jpg\z};
# The generic CD (cd-generic.png) is in HTML/EN/plugins/AudioCD, so LMS serves it itself: with a size suffix
# (cd-generic_WxH[_m].png, as Material asks for it) the request is caught by the LMS resizer (Slim::Web::Graphics), which gives
# the image from the skin/plugin path, and without a suffix it goes as a static file. This route is only a fallback.
use constant GENERIC_RE  => qr{^plugins/AudioCD/cd-generic@{[ SIZE_SUFFIX ]}\.png\z};

my $DIR = File::Basename::dirname(__FILE__);
my $GENERIC = File::Spec->catfile($DIR, 'HTML', 'EN', 'plugins', 'AudioCD', 'cd-generic.png');

my $METACACHE;

# Cover URL (relative, as Material wants it); ProtocolHandler/State add the leading slash
sub cover_url { return Plugins::AudioCD::Url::cover_url(@_) }

# plugins/AudioCD/cover/[cd.]<discid>[_WxH[_x]].jpg -> discid | undef
sub cover_discid {
	my ($path) = @_;
	return undef unless defined $path;
	$path =~ s{^/+}{};
	return undef unless $path =~ COVER_RE;
	my $id = $1;
	return Plugins::AudioCD::Cache::valid_discid($id) ? $id : undef;
}

# Path -> (file, content type). No cover (or a bad path) -> generic CD.
# $cover_path: sub($discid) -> path of the jpg in the MetaCache.
sub cover_file {
	my ($path, $cover_path) = @_;
	my $id = cover_discid($path);
	if (defined $id && $cover_path) {
		my $f = eval { $cover_path->($id) };
		return ($f, 'image/jpeg') if defined $f && -f $f;
	}
	return ($GENERIC, 'image/png');
}

# PLUGIN_AUDIOCD_* tokens from strings.txt (file order).
sub ui_tokens {
	my ($file) = @_;
	$file //= File::Spec->catfile($DIR, 'strings.txt');
	open my $fh, '<:encoding(UTF-8)', $file or return ();
	my @t;
	while (my $l = <$fh>) {
		push @t, $1 if $l =~ /^(PLUGIN_AUDIOCD(?:_\w+)?)\s*$/;
	}
	close $fh;
	return @t;
}

# JSON safe for <script type="application/json">: ASCII only, no '<', '>' and '&'.
sub html_json {
	my ($data) = @_;
	my $j = JSON::PP->new->ascii->canonical->encode($data);
	$j =~ s/</\\u003c/g;
	$j =~ s/>/\\u003e/g;
	$j =~ s/&/\\u0026/g;
	return $j;
}

# Token names without the prefix (UI_PLAY, ERR_NO_DISC, TITLE for the plugin name, ...) -> text; $string: sub($token) -> text.
sub ui_strings {
	my ($string, @tokens) = @_;
	my %s;
	for my $tok (@tokens) {
		(my $key = $tok) =~ s/^PLUGIN_AUDIOCD_?//;
		$key = 'TITLE' if $key eq '';
		next if $key ne 'TITLE' && $key !~ /^(?:UI|ERR)_/;    # SET_* are only for the settings
		$s{$key} = $string->($tok);
	}
	return \%s;
}

# Cache busting for JS/CSS: LMS sends static files with a max-age of one week.
sub _stamp {
	my $m = 0;
	for my $f (qw(audiocd.js audiocd.css folderpick.js)) {
		my $t = (stat File::Spec->catfile($DIR, 'HTML', 'EN', 'plugins', 'AudioCD', $f))[9];
		$m = $t if $t && $t > $m;
	}
	return $m;
}

sub init {
	my ($class, %a) = @_;
	$METACACHE = $a{metacache};

	require Slim::Utils::Prefs;
	require Slim::Utils::Strings;
	require Slim::Web::HTTP;
	require Slim::Web::Pages;
	require Plugins::AudioCD::Config;

	my $prefs = Slim::Utils::Prefs::preferences('plugin.audiocd');

	Slim::Web::Pages->addPageFunction(PAGE, sub {
		my ($client, $params) = @_;
		my $strings = ui_strings(sub { Slim::Utils::Strings::string($_[0]) }, ui_tokens());
		$params->{audiocdData} = html_json({
			strings => $strings,
			config  => {
				ripsDir       => Plugins::AudioCD::Config::rips_dir($prefs->get('ripsDir')),
				profile       => $prefs->get('profile') // 'balanced',
				ejectAfterRip => $prefs->get('ejectAfterRip') ? 1 : 0,
				libraryDir    => $prefs->get('libraryDir') // '',
				albumFolderName => $prefs->get('albumFolderName') || 'album',
			},
		});
		$params->{audiocdStamp} = _stamp();
		($params->{audiocdLang} = lc(Slim::Utils::Strings::getLanguage() // 'en')) =~ tr/_/-/;    # en_gb -> en-gb (BCP 47)
		return Slim::Web::HTTP::filltemplatefile(PAGE, $params);
	});

	# Cover: regex over the path without the leading slash; file and content type are chosen from the same check
	my $cover_path = sub { $METACACHE ? $METACACHE->cover_path($_[0]) : undef };
	Slim::Web::Pages->addRawDownload(COVER_RE, sub { (cover_file($_[0], $cover_path))[0] },
		sub { (cover_file($_[0], $cover_path))[1] });

	# Fallback for the generic CD (see GENERIC_RE); usually LMS serves it itself (resizer or static file)
	Slim::Web::Pages->addRawDownload(GENERIC_RE, sub { $GENERIC }, 'image/png');

	Slim::Web::Pages->addPageLinks('plugins', { PLUGIN_AUDIOCD => PAGE });
	return;
}

1;
