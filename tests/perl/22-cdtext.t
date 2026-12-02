use strict;
use warnings;
use utf8;
use Test::More;
use File::Basename qw(dirname);

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Metadata::CdText') }

my $C   = 'Plugins::AudioCD::Metadata::CdText';
my $dir = dirname($0) . '/fixtures';

# Fixture-i:
#   cdinfo-none.txt    REAL output of /usr/bin/cd-info for the disc in the drive (no CD-Text)
#   cdinfo-cdtext.txt  SYNTHETIC: the real disc has no CD-Text, so the example was made by hand per the format that
#                      libcdio cd-info prints ("CD-TEXT for Disc:" / "CD-TEXT for Track  N:" + TAB fields)
sub slurp {
	my ($name) = @_;
	open my $fh, '<:raw', "$dir/$name" or die "$name: $!";
	local $/;
	my $raw = <$fh>;
	utf8::decode($raw);
	return $raw;
}

is_deeply(
	[ $C->can('command')->('/dev/cdrom') ],
	[ '/usr/bin/cd-info', '--no-header', '--no-device-info', '--no-disc-mode', '--no-cddb', '--no-vcd', '--no-ioctl', '--no-analyze', '-C', '/dev/cdrom' ],
	'command: options and an explicit path'
);

ok(!defined $C->can('parse')->(slurp('cdinfo-none.txt'), 9), 'real disc without CD-Text -> undef');
ok(!defined $C->can('parse')->('No CD-TEXT on Disc.', 3), 'explicit message -> undef');
ok(!defined $C->can('parse')->('', 3), 'empty output -> undef');
ok(!defined $C->can('parse')->(undef, 3), 'undef -> undef');

my $d = $C->can('parse')->(slurp('cdinfo-cdtext.txt'), 3);
is($d->{source}, 'cdtext', 'source');
is($d->{artist}, 'Björk', 'disc artist (UTF-8)');
is($d->{album}, 'Vespertine', 'album');
ok(!defined $d->{year}, 'no year in CD-Text');
is($d->{disc_number}, 1, 'disc_number');
is($d->{disc_total}, 1, 'disc_total');
is($d->{compilation}, 0, 'compilation');
is(scalar(@{ $d->{tracks} }), 3, '3 tracks');
is_deeply([ map { $_->{n} } @{ $d->{tracks} } ], [ 1, 2, 3 ], 'track numbers');
is($d->{tracks}[0]{title}, 'Hidden Place', 'title 1');
is($d->{tracks}[1]{artist}, 'Björk feat. Matmos', 'artist of track 2');
is($d->{tracks}[2]{title}, "It's Not Up to You", 'title 3');
is($d->{tracks}[2]{artist}, 'Björk', 'a track without PERFORMER inherits the disc artist');
ok(!defined $d->{tracks}[0]{length}, 'length undef');

# first language only
my $multi = "Language 0 'English':\nCD-TEXT for Disc:\n\tTITLE: One\nCD-TEXT for Track  1:\n\tTITLE: A\n"
	. "Language 1 'German':\nCD-TEXT for Disc:\n\tTITLE: Eins\nCD-TEXT for Track  1:\n\tTITLE: B\n";
$d = $C->can('parse')->($multi, 1);
is($d->{album}, 'One', 'first language: album');
is($d->{tracks}[0]{title}, 'A', 'first language: track');

done_testing;
