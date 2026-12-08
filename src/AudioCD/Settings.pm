package Plugins::AudioCD::Settings;

# Settings page (Slim::Web::Settings). All settings from Config::DEFAULTS are prefs of this class,
# but saving goes through validate(): either everything is saved, or nothing (errors are shown next to the input).
# The FLAC level is not shown (cyanrip ignores it, Ruling 15): the flacLevel pref stays in DEFAULTS and
# is not touched; the same goes for noRipWhileLocalPlays (not in the spec list of settings).

use strict;
use warnings;
use utf8;
use base qw(Slim::Web::Settings);

use File::Spec ();

use Slim::Utils::Misc;
use Slim::Utils::Prefs;
use Slim::Utils::Strings;

use Plugins::AudioCD::Config;
use Plugins::AudioCD::Library;
use Plugins::AudioCD::Profiles;

my @CHECKBOX = qw(quietDrive autoLoad ejectAfterRip notify polling secureCache earlyPlay directPlay);
my @SHOWN    = (qw(device ripsDir libraryDir profile quietSpeed driveOffset onInsert autoPlayPlayer autoRipProfile replayGain albumFolderName), @CHECKBOX);

# The folder exists (so it can be written to) or can be created: the first existing ancestor is the folder that is written to.
sub _creatable {
	my ($dir) = @_;
	my $p = $dir;
	while (length $p && !-e $p) {
		$p =~ s{/[^/]*\z}{};
	}
	$p = '/' unless length $p;
	return -d $p && -w _ ? 1 : 0;
}

sub _abs_clean {
	my ($v) = @_;
	return 0 unless defined $v && $v =~ m{^/} && $v !~ m{(?:^|/)\.\.(?:/|\z)} && $v !~ /[\x00-\x1f]/;
	return 1;
}

# validate(\%input, media => \@music_folders) -> (\%to_save, \%errors)
# %errors: pref => error token (SET_ERR_*); %to_save only when there are no errors.
sub validate {
	my ($in, %opt) = @_;
	my (%clean, %err);
	my $s = sub { my $v = $in->{ $_[0] }; defined $v ? do { (my $t = $v) =~ s/^\s+|\s+$//g; $t } : '' };

	my $device = $s->('device');
	if ($device =~ m{^/dev/[A-Za-z0-9._/-]+\z} && _abs_clean($device)) { $clean{device} = $device }
	else { $err{device} = 'PLUGIN_AUDIOCD_SET_ERR_DEVICE' }

	my $rips = $s->('ripsDir');
	if ($rips eq '' || (_abs_clean($rips) && _creatable($rips))) { $clean{ripsDir} = $rips }
	else { $err{ripsDir} = 'PLUGIN_AUDIOCD_SET_ERR_RIPS_DIR' }

	my $lib = $s->('libraryDir');
	if ($lib eq '') { $clean{libraryDir} = '' }
	else {
		my ($dir, $e) = Plugins::AudioCD::Library::library_dir($lib, undef, $opt{media} || []);
		if (!$e && _creatable($dir)) { $clean{libraryDir} = $dir }
		else { $err{libraryDir} = 'PLUGIN_AUDIOCD_SET_ERR_LIBRARY_DIR' }
	}

	for my $k (qw(profile autoRipProfile)) {
		my $v = $s->($k);
		if (grep { $_ eq $v } @Plugins::AudioCD::Profiles::NAMES) { $clean{$k} = $v }
		else { $err{$k} = 'PLUGIN_AUDIOCD_SET_ERR_PROFILE' }
	}

	my $on = $s->('onInsert');
	if (grep { $_ eq $on } @Plugins::AudioCD::Config::ON_INSERT) { $clean{onInsert} = $on }
	else { $err{onInsert} = 'PLUGIN_AUDIOCD_SET_ERR_ON_INSERT' }

	my $rg = $s->('replayGain');
	$rg = 'metaflac' if $rg eq '';    # not sent (a page from before 1.7.3): the default
	if (grep { $_ eq $rg } @Plugins::AudioCD::Config::REPLAY_GAIN) { $clean{replayGain} = $rg }
	else { $err{replayGain} = 'PLUGIN_AUDIOCD_SET_ERR_REPLAY_GAIN' }

	my $af = $s->('albumFolderName');
	$af = 'album' if $af eq '';    # not sent (a page from before 1.7.6): the default
	if (grep { $_ eq $af } @Plugins::AudioCD::Config::ALBUM_FOLDER_NAME) { $clean{albumFolderName} = $af }
	else { $err{albumFolderName} = 'PLUGIN_AUDIOCD_SET_ERR_ALBUM_FOLDER' }

	my $player = $s->('autoPlayPlayer');
	if ($player eq '' ? $on ne 'play' : $player =~ /^[0-9A-Fa-f]{2}(?::[0-9A-Fa-f]{2}){5}\z/) { $clean{autoPlayPlayer} = $player }
	else { $err{autoPlayPlayer} = 'PLUGIN_AUDIOCD_SET_ERR_AUTO_PLAY_PLAYER' }

	my $speed = $s->('quietSpeed');
	if ($speed =~ /^\d{1,2}\z/ && $speed >= 1 && $speed <= 52) { $clean{quietSpeed} = $speed + 0 }
	else { $err{quietSpeed} = 'PLUGIN_AUDIOCD_SET_ERR_QUIET_SPEED' }

	my $off = $s->('driveOffset');
	if ($off eq '') { $clean{driveOffset} = '' }
	elsif ($off =~ /^[+-]?\d{1,4}\z/ && abs($off) <= 3000) { $clean{driveOffset} = $off + 0 }
	else { $err{driveOffset} = 'PLUGIN_AUDIOCD_SET_ERR_DRIVE_OFFSET' }

	# an unchecked checkbox is not sent: absence = 0
	$clean{$_} = $in->{$_} ? 1 : 0 for @CHECKBOX;

	return (\%clean, \%err);
}

# Options of the profile dropdowns: names are built here (not in the template), in the client's language if there is one.
sub profile_options {
	my ($client) = @_;
	return [ map {
		my $tok = 'PLUGIN_AUDIOCD_UI_PROFILE_' . uc $_;
		my $label = $client ? Slim::Utils::Strings::clientString($client, $tok) : Slim::Utils::Strings::string($tok);
		{ value => $_, label => $label }
	} @Plugins::AudioCD::Profiles::NAMES ];
}

sub on_insert_options {
	my ($client) = @_;
	return [ map {
		my $tok = 'PLUGIN_AUDIOCD_SET_ON_INSERT_' . uc $_;
		my $label = $client ? Slim::Utils::Strings::clientString($client, $tok) : Slim::Utils::Strings::string($tok);
		{ value => $_, label => $label }
	} @Plugins::AudioCD::Config::ON_INSERT ];
}

sub replay_gain_options {
	my ($client) = @_;
	return [ map {
		my $tok = 'PLUGIN_AUDIOCD_SET_REPLAY_GAIN_' . uc $_;
		my $label = $client ? Slim::Utils::Strings::clientString($client, $tok) : Slim::Utils::Strings::string($tok);
		{ value => $_, label => $label }
	} @Plugins::AudioCD::Config::REPLAY_GAIN ];
}

sub album_folder_options {
	my ($client) = @_;
	return [ map {
		my $tok = 'PLUGIN_AUDIOCD_SET_ALBUM_FOLDER_' . uc $_;
		my $label = $client ? Slim::Utils::Strings::clientString($client, $tok) : Slim::Utils::Strings::string($tok);
		{ value => $_, label => $label }
	} @Plugins::AudioCD::Config::ALBUM_FOLDER_NAME ];
}

# Known players by name; a saved player that is not connected now stays in the list (ID).
sub player_options {
	my ($saved) = @_;
	my @p = map { { value => $_->id, label => $_->name } } Slim::Player::Client::clients();
	@p = sort { lc $a->{label} cmp lc $b->{label} } @p;
	push @p, { value => $saved, label => $saved } if defined $saved && length $saved && !grep { $_->{value} eq $saved } @p;
	return [ { value => '', label => '-' }, @p ];
}

# offset_note($auto, $client) -> (placeholder for the empty field, line under it) from the AccurateRip lookup.
sub offset_note {
	my ($auto, $client) = @_;
	return ('0', '') unless ref $auto eq 'HASH' && length($auto->{key} // '');
	my $str = sub { $client ? Slim::Utils::Strings::clientString($client, $_[0]) : Slim::Utils::Strings::string($_[0]) };
	my $drive = join ' ', grep { length } $auto->{vendor} // '', $auto->{model} // '';
	if ($auto->{found}) {
		my $off = sprintf('%+d', $auto->{offset});
		return ($off, sprintf($str->('PLUGIN_AUDIOCD_SET_DRIVE_OFFSET_FOUND'), $drive, $off, $auto->{submitted} // '?', $auto->{agree} // '?'));
	}
	return ('0', sprintf($str->('PLUGIN_AUDIOCD_SET_DRIVE_OFFSET_FAILED'), $drive)) if $auto->{failed};
	return ('0', sprintf($str->('PLUGIN_AUDIOCD_SET_DRIVE_OFFSET_UNKNOWN'), $drive));
}

# ---------- Slim::Web::Settings ----------

sub name { return Slim::Web::HTTP::CSRF->protectName('PLUGIN_AUDIOCD') }

sub page { return Slim::Web::HTTP::CSRF->protectURI('plugins/AudioCD/settings/basic.html') }

sub prefs {
	return (Slim::Utils::Prefs::preferences('plugin.audiocd'), sort keys %Plugins::AudioCD::Config::DEFAULTS);
}

sub handler {
	my ($class, $client, $params, @rest) = @_;
	my $prefs = Slim::Utils::Prefs::preferences('plugin.audiocd');
	my %view = map { $_ => $prefs->get($_) } @SHOWN;

	if ($params->{saveSettings}) {
		my %in = map { $_ => $params->{"pref_$_"} } @SHOWN;
		my ($clean, $err) = validate(\%in, media => Plugins::AudioCD::Plugin::media_dirs());
		if (%$err) {
			%view = (%view, %in);    # what the user entered is shown
			$view{$_} = $in{$_} ? 1 : 0 for @CHECKBOX;
			$params->{warning} = join '<br/>', map { Slim::Utils::Strings::string($err->{$_}) } grep { $err->{$_} } @SHOWN;
			$params->{audiocdErrors} = $err;
		}
		else {
			$prefs->set($_, $clean->{$_}) for @SHOWN;
			%view = (%view, %$clean);
			$params->{warning} = Slim::Utils::Strings::string('PLUGIN_AUDIOCD_SET_SAVED');
		}
	}

	$params->{audiocd} = \%view;
	$params->{audiocdProfiles} = profile_options($client);
	$params->{audiocdOnInsert} = on_insert_options($client);
	$params->{audiocdReplayGain} = replay_gain_options($client);
	$params->{audiocdAlbumFolder} = album_folder_options($client);
	$params->{audiocdPlayers} = player_options($view{autoPlayPlayer});
	$params->{audiocdRipsDefault} = Plugins::AudioCD::Config::default_rips_dir();
	@{$params}{qw(audiocdOffsetPlaceholder audiocdOffsetNote)} = offset_note($prefs->get('driveOffsetAuto'), $client);

	# the base handler only displays: saving is above (without saveSettings it does not set prefs from the form)
	delete $params->{saveSettings};
	return $class->SUPER::handler($client, $params, @rest);
}

1;
