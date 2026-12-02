use strict;
use warnings;
use utf8;
use Test::More;
use File::Find;
use File::Basename qw(dirname);

use lib dirname(__FILE__) . '/lib';
use LMSBoot;

my $dir = 'lib/Plugins/AudioCD';

ok -f "$dir/install.xml", 'install.xml exists';
my $read = q{import sys,xml.etree.ElementTree as E; r=E.parse(sys.argv[1]).getroot(); print(r.find('module').text, r.find('name').text, r.find('optionsURL').text)};
my $out = `python3 -c "$read" $dir/install.xml`;
is $?, 0, 'install.xml is valid XML';
like $out, qr{^Plugins::AudioCD::Plugin PLUGIN_AUDIOCD plugins/AudioCD/settings/basic\.html}, 'module, name and settings';

# The version has one source of truth: Plugin.pm $VERSION (User-Agent, hello) must match install.xml
{
	open my $x, '<', "$dir/install.xml" or die $!;
	my ($xml_ver) = do { local $/; <$x> } =~ m{<version>([^<]+)</version>};
	open my $p, '<', "$dir/Plugin.pm" or die $!;
	my ($pm_ver) = do { local $/; <$p> } =~ m{our \$VERSION = '([^']+)';};
	ok(defined $xml_ver && defined $pm_ver, 'version in install.xml and Plugin.pm');
	is($pm_ver, $xml_ver, 'Plugin.pm $VERSION == install.xml version');
}

# Cache and Lookup read device/secureCache on every use (a settings change without a restart)
{
	open my $p, '<', "$dir/Plugin.pm" or die $!;
	my $src = do { local $/; <$p> };
	ok($src !~ qr/device\s*=>\s*_device\(\)/, 'Plugin.pm: device is not frozen at startup');
	like($src, qr/speed\s*=>\s*sub \{ \$prefs->get\('quietDrive'\)/, 'Plugin.pm: the quieter drive applies to the cache too');
	ok($src !~ qr/secure\s*=>\s*\$prefs->get/, 'Plugin.pm: secureCache is not frozen at startup');
	ok($src =~ qr/device\s*=>\s*\\&_device/, 'Plugin.pm: device as a code ref');
}

# LMS gives music folders as bytes (encode_locale), while prefs are characters: they are decoded before comparing
{
	for my $f (qw(Plugin.pm Settings.pm)) {
		open my $p, '<', "$dir/$f" or die $!;
		my $src = do { local $/; <$p> };
		my @raw = $src =~ /(=>\s*Slim::Utils::Misc::getMediaDirs|,\s*\n?\s*Slim::Utils::Misc::getMediaDirs\('audio'\)\))/g;
		is(scalar @raw, 0, "$f: getMediaDirs is not passed on undecoded");
	}
	open my $p, '<', "$dir/Plugin.pm" or die $!;
	my $src = do { local $/; <$p> };
	ok($src =~ /sub media_dirs \{[^}]*utf8decode_locale/s, 'Plugin::media_dirs decodes (utf8decode_locale)');
}

# 1.0.1: no ioctl on the drive in the LMS process. Drive.pm (the ioctl library) is used only by the helper
# process (DriveHelper.pm); Plugin/State get the status and the TOC asynchronously via DriveClient.
{
	my @users;
	find({ wanted => sub {
		return unless /\.pm$/;
		open my $f, '<', $File::Find::name or die $!;
		my $src = do { local $/; <$f> };
		$src =~ s/^\s*#.*$//mg;    # comments do not count
		push @users, $File::Find::name =~ s{.*/}{}r if $src =~ /Plugins::AudioCD::Drive(?:::|;|\b(?!Helper|Client))/;
	}, no_chdir => 1 }, $dir);
	is_deeply([ sort @users ], [ 'Drive.pm', 'DriveHelper.pm' ], 'Drive.pm is used only by the helper process (DriveHelper)') or diag "@users";
	open my $p, '<', "$dir/Plugin.pm" or die $!;
	my $src = do { local $/; <$p> };
	like($src, qr/request_toc\s*=>.*DRIVE->request_toc/, 'Plugin: TOC via the helper process');
	like($src, qr/stdin|DriveClient->new/, 'Plugin: starts DriveClient');
	unlike($src, qr/\bioctl\s*\(/, 'Plugin.pm: no ioctl calls');
	open my $s, '<', "$dir/State.pm" or die $!;
	unlike(do { local $/; <$s> }, qr/\bioctl\s*\(|read_toc|drive_status\s*=>/, 'State.pm: no synchronous drive reads');
}

# 1.0.1 G3/G5: the eject also waits for helper requests in progress (TOC ioctl on a spinning disc);
# the helper's pause -> work transition is reported to State (a disc swap during a job)
{
	open my $p, '<', "$dir/Plugin.pm" or die $!;
	my $src = do { local $/; <$p> };
	my ($ej) = $src =~ /(sub _eject \{.*?\n\}\n)/s;
	like($ej // '', qr/DRIVE->pending_count/, 'Plugin::_eject waits for helper requests (pending_count)');
	like($ej // '', qr/Eject::when_drive_free/, 'Plugin::_eject: postponed via Eject::when_drive_free');
	my ($sd) = $src =~ /(sub _sync_drive \{.*?\n\}\n)/s;
	like($sd // '', qr/on_drive_resumed/, 'Plugin::_sync_drive reports resume to State');
}

open my $strings, '<', "$dir/strings.txt" or die $!;
my $text = do { local $/; <$strings> };
like $text, qr/^PLUGIN_AUDIOCD\n\tEN\t/m, 'the plugin name string';
# 1.0.1 G7: unused menu strings are removed
unlike $text, qr/^PLUGIN_AUDIOCD_MENU_(?:PLAY_ALL|PLAYING)$/m, 'no unused MENU_PLAY_ALL / MENU_PLAYING';

my @files;
find({ wanted => sub { push @files, $File::Find::name if /\.pm$/ }, no_chdir => 1 }, $dir);
ok scalar(@files), 'there are .pm files';
for my $file (sort @files) {
	my $res = LMSBoot::syntax($file);
	like $res, qr/syntax OK/, "$file: syntax OK" or diag $res;
}
done_testing;
