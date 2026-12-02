use strict;
use warnings;
use utf8;
use Test::More;

# Move to library with a choice of destination: browsing the library folders, a new folder, destination.

use File::Temp ();
use Plugins::AudioCD::Library;
use Plugins::AudioCD::Naming;

my $root = File::Temp::tempdir(CLEANUP => 1);
my $fs = \&Plugins::AudioCD::Naming::fs_bytes;
my $mk = sub { my $p = $fs->($_[0]); my @parts = split m{/}, $p; my $acc = ''; for (@parts) { next unless length; $acc .= "/$_"; mkdir $acc } };
my ($cd, $sacd) = ("$root/Music/CD", "$root/Music/SACD");
$mk->("$cd/$_") for ('Enigma', 'enya', 'Đorđe Balašević', 'AC-DC', '.hidden');
$mk->("$sacd/Pink Floyd");
open(my $f, '>', $fs->("$cd/notes.txt")) or die; close $f;
my @media = ($cd, $sacd);

# roots
my ($b, $e) = Plugins::AudioCD::Library::browse('', \@media);
is_deeply([ map { $_->{path} } @{ $b->{dirs} } ], \@media, 'no path: music folders');
ok(!defined $b->{parent}, 'the root has no parent');

($b) = Plugins::AudioCD::Library::browse($cd, \@media);
is_deeply([ map { $_->{name} } @{ $b->{dirs} } ], [ 'AC-DC', 'Enigma', 'enya', 'Đorđe Balašević' ], 'artists: sorted case-insensitively, without hidden ones and files');
ok(!defined $b->{parent}, 'music folder: no parent (does not go above the library)');
($b) = Plugins::AudioCD::Library::browse("$cd/Enigma", \@media);
is($b->{parent}, $cd, 'parent of the artist');
is_deeply($b->{dirs}, [], 'empty artist folder');

(undef, $e) = Plugins::AudioCD::Library::browse("$root/Music", \@media);
is($e, 'outside_library', 'above the music folder: refused');
(undef, $e) = Plugins::AudioCD::Library::browse("$cd/../..", \@media);
is($e, 'outside_library', '.. refused');
(undef, $e) = Plugins::AudioCD::Library::browse("$cd/Missing", \@media);
is($e, 'not_found', 'missing folder');
($b) = Plugins::AudioCD::Library::browse($cd, \@media, limit => 2);
ok($b->{truncated} && @{ $b->{dirs} } == 2, 'limit on the number of folders');

# nov folder
my ($nd, $ne) = Plugins::AudioCD::Library::make_dir($cd, 'Bob Marley: Live?', \@media);
is($nd, "$cd/Bob Marley- Live", 'new folder: a safe name');
ok(-d $fs->($nd), 'new folder created');
($nd) = Plugins::AudioCD::Library::make_dir($cd, 'Enigma', \@media);
is($nd, "$cd/Enigma", 'existing folder: returned');
(undef, $ne) = Plugins::AudioCD::Library::make_dir($cd, 'notes.txt', \@media);
is($ne, 'exists', 'a file name: exists');
(undef, $ne) = Plugins::AudioCD::Library::make_dir($cd, '  ', \@media);
is($ne, 'bad_name', 'empty name');
(undef, $ne) = Plugins::AudioCD::Library::make_dir("$root/x", 'A', \@media);
is($ne, 'outside_library', 'outside the library');

# move destination
my $rips = "$root/CD-Rips";
$mk->("$rips/Enigma/The Cross of Changes");
my ($dest, $err) = Plugins::AudioCD::Library::plan_move_to("$rips/Enigma/The Cross of Changes", "$cd/Enigma", undef, $rips, \@media);
is($dest, "$cd/Enigma/The Cross of Changes", 'default name = name of the rip folder');
($dest) = Plugins::AudioCD::Library::plan_move_to("$rips/Enigma/The Cross of Changes", "$cd/Enigma", 'Enigma - The Cross of Changes (1993)', $rips, \@media);
is($dest, "$cd/Enigma/Enigma - The Cross of Changes (1993)", 'given name');
$mk->("$cd/Enigma/Taken");
(undef, $err) = Plugins::AudioCD::Library::plan_move_to("$rips/Enigma/The Cross of Changes", "$cd/Enigma", 'Taken', $rips, \@media);
is($err, 'exists', 'exists: never overwritten');
(undef, $err) = Plugins::AudioCD::Library::plan_move_to("$rips/Enigma/The Cross of Changes", "$root/Music", undef, $rips, \@media);
is($err, 'outside_library', 'destination outside the library');
(undef, $err) = Plugins::AudioCD::Library::plan_move_to("$root/x/y", "$cd/Enigma", undef, $rips, \@media);
is($err, 'outside_rips', 'source outside the rip folder');
# a read-only destination (for example a network share mounted ro): not_writable before copying
$mk->("$cd/RO");
chmod 0555, "$cd/RO";
SKIP: {
	skip 'folder 0555 is still writable (root or an FS without permissions)', 1 if -w "$cd/RO";
	(undef, $err) = Plugins::AudioCD::Library::plan_move_to("$rips/Enigma/The Cross of Changes", "$cd/RO", undef, $rips, \@media);
	is($err, 'not_writable', 'read-only destination: not_writable');
}
chmod 0755, "$cd/RO";

# the whole move (same FS)
my ($ok, $merr) = Plugins::AudioCD::Library::move("$rips/Enigma/The Cross of Changes", "$cd/Enigma/The Cross of Changes", rips_root => $rips);
ok($ok, 'moved') or diag $merr;
ok(-d $fs->("$cd/Enigma/The Cross of Changes"), 'at the destination');
ok(!-d $fs->("$rips/Enigma"), 'an empty artist folder in the rip folder removed');
done_testing;
