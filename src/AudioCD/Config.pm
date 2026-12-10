package Plugins::AudioCD::Config;

# Pure Perl, no LMS: folder for rips and prefs default values.

use strict;
use warnings;
use utf8;

use Encode ();

use constant AUDIOOS_CONF  => '/etc/audioos/audioos.conf';
use constant DEFAULTS_CONF => '/usr/local/lib/audioos/defaults.conf';
use constant FALLBACK_RIPS => '/var/lib/squeezeboxserver/CD-Rips';

our %DEFAULTS = (
	device               => '/dev/cdrom',
	profile              => 'balanced',
	flacLevel            => 5,
	quietDrive           => 0,
	quietSpeed           => 8,
	driveOffset          => '',
	driveOffsetAuto      => {},        # AccurateRip list lookup for the current drive (DriveOffset::result)
	autoLoad             => 1,
	onInsert             => 'none',    # none | play | rip (replaces the old autoRip)
	autoPlayPlayer       => '',        # player ID for onInsert = play
	autoRipProfile       => 'balanced',
	ejectAfterRip        => 0,
	albumFolderName      => 'album',    # album | artist_album | artist_year_album | year_album (Move to library)
	replayGain           => 'metaflac',    # metaflac | cyanrip | none (who writes ReplayGain tags on a rip)
	notify               => 1,
	polling              => 1,
	secureCache          => 0,
	earlyPlay            => 1,
	directPlay           => 0,         # without loading the whole disc; applies to all players
	libraryDir           => '',
	ripsDir              => '',
	noRipWhileLocalPlays => 0,
);

our @ON_INSERT = qw(none play rip);
our @REPLAY_GAIN = qw(metaflac cyanrip none);
our @ALBUM_FOLDER_NAME = qw(album artist_album artist_year_album year_album);

# Old autoRip setting (up to 1.4.0) -> onInsert; called before prefs->init.
# migrate_on_insert($onInsert, $autoRip) -> value to write, or undef (nothing to carry over)
sub migrate_on_insert {
	my ($on, $rip) = @_;
	return !defined $on && $rip ? 'rip' : undef;
}

# Reads a KEY=value file (shell style). A missing file gives {}. Values are character strings
# (UTF-8 is decoded; invalid UTF-8 stays as it is), bytes only at the boundary with the fs (Naming::fs_bytes).
sub parse_env_file {
	my ($path) = @_;
	my %kv;
	return \%kv unless defined $path && open(my $fh, '<', $path);

	while (my $line = <$fh>) {
		$line =~ s/\r?\n\z//;
		$line =~ s/\A\s+//;
		next if $line eq '' || $line =~ /\A#/;
		$line =~ s/\Aexport\s+//;
		next unless $line =~ /\A([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)\z/;
		my ($key, $val) = ($1, $2);

		if ($val =~ /\A"([^"]*)"/ || $val =~ /\A'([^']*)'/) {
			$val = $1;
		} else {
			$val =~ s/\s+#.*\z//;    # comment at the end of the line
			$val =~ s/\s+\z//;
		}
		my $dec = eval { Encode::decode('UTF-8', $val, Encode::FB_CROAK | Encode::LEAVE_SRC) };
		$val = $dec if defined $dec;
		$kv{$key} = $val;
	}
	close $fh;
	return \%kv;
}

# audioos.conf > defaults.conf > built-in defaults.
sub default_rips_dir {
	my (%opt) = @_;
	my @files = (
		$opt{audioos_conf}  // AUDIOOS_CONF,
		$opt{defaults_conf} // DEFAULTS_CONF,
	);
	for my $file (@files) {
		my $val = parse_env_file($file)->{CD_RIPS_DIR};
		return $val if defined $val && length $val;
	}
	return FALLBACK_RIPS;
}

# A non-empty pref wins; otherwise the default.
sub rips_dir {
	my ($pref, %opt) = @_;
	return $pref if defined $pref && length $pref;
	return default_rips_dir(%opt);
}

1;
