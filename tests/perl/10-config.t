use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use Encode ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Config') }

my $dir = tempdir(CLEANUP => 1);

sub write_conf {
	my ($name, $text) = @_;
	my $path = "$dir/$name";
	open my $fh, '>', $path or die "$path: $!";
	print $fh $text;
	close $fh;
	return $path;
}

# parse_env_file
is_deeply(Plugins::AudioCD::Config::parse_env_file("$dir/missing-file"), {}, 'missing file gives {}');

my $p = write_conf('a.conf', "CD_RIPS_DIR=/data/CD-Rips # comment\n");
is(Plugins::AudioCD::Config::parse_env_file($p)->{CD_RIPS_DIR}, '/data/CD-Rips', 'comment at the end of the line is dropped');

$p = write_conf('b.conf', qq{CD_RIPS_DIR="/data/My Rips"\n});
is(Plugins::AudioCD::Config::parse_env_file($p)->{CD_RIPS_DIR}, '/data/My Rips', 'double quotes are stripped');

$p = write_conf('c.conf', "CD_RIPS_DIR='/x'\n");
is(Plugins::AudioCD::Config::parse_env_file($p)->{CD_RIPS_DIR}, '/x', 'single quotes are stripped');

$p = write_conf('d.conf', "\n# only a comment\n   \nexport A=1\nB=2\n");
is_deeply(Plugins::AudioCD::Config::parse_env_file($p), { A => 1, B => 2 }, 'empty and # lines are ignored, export is accepted');

# UTF-8 values are decoded (characters), so that Naming::fs_bytes does not encode twice
{
	my $path = "$dir/u.conf";
	open my $fh, '>:raw', $path or die;
	print $fh Encode::encode('UTF-8', "CD_RIPS_DIR=\"/srv/Music Đorđe\"\n");
	close $fh;
	my $v = Plugins::AudioCD::Config::parse_env_file($path)->{CD_RIPS_DIR};
	is($v, '/srv/Music Đorđe', 'UTF-8 value decoded');
	is(length($v), 16, 'length in characters');
	require Plugins::AudioCD::Naming;
	is(Plugins::AudioCD::Naming::fs_bytes($v), Encode::encode('UTF-8', '/srv/Music Đorđe'), 'fs_bytes: encoded once');

	open $fh, '>:raw', "$dir/l.conf" or die;
	print $fh "CD_RIPS_DIR=/srv/\xe9\n";    # Latin-1, not UTF-8: stays as it is
	close $fh;
	is(Plugins::AudioCD::Config::parse_env_file("$dir/l.conf")->{CD_RIPS_DIR}, "/srv/\xe9", 'invalid UTF-8: value unchanged');
}

# default_rips_dir
my $audioos  = "$dir/audioos.conf";
my $defaults = "$dir/defaults.conf";
my %opt = (audioos_conf => $audioos, defaults_conf => $defaults);

is(Plugins::AudioCD::Config::default_rips_dir(%opt), '/var/lib/squeezeboxserver/CD-Rips', 'without both files: built-in default');

write_conf('defaults.conf', "CD_RIPS_DIR=/from/defaults\n");
is(Plugins::AudioCD::Config::default_rips_dir(%opt), '/from/defaults', 'defaults.conf is used');

write_conf('audioos.conf', "CD_RIPS_DIR=/from/audioos\n");
is(Plugins::AudioCD::Config::default_rips_dir(%opt), '/from/audioos', 'audioos.conf has priority over defaults.conf');

write_conf('audioos.conf', "OTHER=1\n");
is(Plugins::AudioCD::Config::default_rips_dir(%opt), '/from/defaults', 'audioos.conf without the key: falls back to defaults.conf');

# rips_dir
is(Plugins::AudioCD::Config::rips_dir('/mine', %opt), '/mine', 'a non-empty pref wins');
is(Plugins::AudioCD::Config::rips_dir('', %opt), '/from/defaults', 'an empty pref gives the default');
is(Plugins::AudioCD::Config::rips_dir(undef, %opt), '/from/defaults', 'an undef pref gives the default');

# DEFAULTS
my %d = %Plugins::AudioCD::Config::DEFAULTS;
is_deeply(\%d, {
	device => '/dev/cdrom', profile => 'balanced', flacLevel => 5,
	quietDrive => 0, quietSpeed => 8, driveOffset => '', driveOffsetAuto => {},
	autoLoad => 1, onInsert => 'none', autoPlayPlayer => '', autoRipProfile => 'balanced',
	ejectAfterRip => 0, albumFolderName => 'album', replayGain => 'metaflac', notify => 1, polling => 1, secureCache => 0, earlyPlay => 1, directPlay => 0,
	libraryDir => '', ripsDir => '', noRipWhileLocalPlays => 0,
}, 'DEFAULTS as in the spec');

is(Plugins::AudioCD::Config::migrate_on_insert(undef, 1), 'rip', 'migration: autoRip on -> rip');
is(Plugins::AudioCD::Config::migrate_on_insert(undef, 0), undef, 'migration: autoRip off -> default');
is(Plugins::AudioCD::Config::migrate_on_insert('none', 1), undef, 'migration: an existing choice does not change');

done_testing;
