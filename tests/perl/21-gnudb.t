use strict;
use warnings;
use utf8;
use Test::More;
use File::Basename qw(dirname);
use JSON::PP ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Metadata::GnuDB') }
use Plugins::AudioCD::DiscId ();

my $G   = 'Plugins::AudioCD::Metadata::GnuDB';
my $dir = dirname($0) . '/fixtures';

# Fixtures (gnudb.gnudb.org, proto 6, UTF-8, recorded with curl):
#   gnudb-query-210.txt  real disc from the server (6a0a1f09): several exact matches
#   gnudb-read.txt       cddb read for the real disc (Bobby McFerrin / The Story of Jazz)
#   gnudb-read-utf8.txt  cddb read for another disc, with a non-ASCII character (UTF-8)
#   gnudb-query-211.txt  inexact match (made-up TOC)
#   gnudb-query-202.txt  no match
#   gnudb-query-200.txt  SYNTHETIC: GnuDB always returns 210 for a single match; the 200 line was written
#                        by hand per the CDDB protocol ("200 <category> <id> <artist / album>")
sub slurp {
	my ($name) = @_;
	open my $fh, '<:raw', "$dir/$name" or die "$name: $!";
	local $/;
	my $raw = <$fh>;
	utf8::decode($raw);
	return $raw;
}

my $real = do {
	open my $fh, '<:raw', "$dir/real-disc-toc.json" or die $!;
	local $/;
	JSON::PP::decode_json(<$fh>);
};
my $toc = $real->{toc};

# --- URLs ---
my $cddbid = Plugins::AudioCD::DiscId::cddb_id($toc);
is($cddbid, '6a0a1f09', 'cddb id of the real disc');
is(
	$G->can('query_url')->($toc, $cddbid, '1.2.3'),
	'https://gnudb.gnudb.org/~cddb/cddb.cgi?cmd=cddb+query+6a0a1f09+9+150+22063+38162+57206+86997+97725+115508+133129+158574+2593'
		. '&hello=nas963+gmail.com+AudioCD-for-Lyrion-Music-Server+1.2.3&proto=6',
	'query_url: offsets +150, seconds, hello with the developer contact (GnuDB rule), no user data'
);
is(
	$G->can('read_url')->('data', '6a0a1f86', '1.2.3'),
	'https://gnudb.gnudb.org/~cddb/cddb.cgi?cmd=cddb+read+data+6a0a1f86&hello=nas963+gmail.com+AudioCD-for-Lyrion-Music-Server+1.2.3&proto=6',
	'read_url'
);

# --- parse_query ---
my $m = $G->can('parse_query')->(slurp('gnudb-query-210.txt'));
is(scalar(@$m), 5, '210: five matches');
is_deeply($m->[0], { category => 'data', id => '6a0a1f86', title => 'Bobby McFerrin / The Story of Jazz' }, '210: first');
is($m->[4]{id}, '620a1e8a', '210: last (the . terminator is not read)');

$m = $G->can('parse_query')->(slurp('gnudb-query-200.txt'));
is_deeply($m, [ { category => 'data', id => '18018f85', title => 'edad del pavo / Sigue la línea morada' } ], '200: one match, UTF-8');

$m = $G->can('parse_query')->(slurp('gnudb-query-211.txt'));
is_deeply($m, [ { category => 'data', id => '17018d88', title => 'Ramaj Eroc / Angels (Thelonious Coltrane Remix)' },
	{ category => 'data', id => '18018f85', title => 'edad del pavo / Sigue la línea morada' } ], '211: list of inexact matches');

is_deeply($G->can('parse_query')->(slurp('gnudb-query-202.txt')), [], '202: no match');
is_deeply($G->can('parse_query')->(''), [], 'empty answer');
is_deeply($G->can('parse_query')->(undef), [], 'undef answer');

# GnuDB answers an unknown/unregistered client with a fake 210 match whose title is an error.
my $unreg = slurp('gnudb-query-unregistered.txt');
is_deeply($G->can('parse_query')->($unreg), [], 'unregistered client: the fake match is not a match');
ok($G->can('rejected')->($unreg), 'rejected: unregistered client recognised');
ok(!$G->can('rejected')->(slurp('gnudb-query-210.txt')), 'rejected: a real 210 list is not a rejection');
ok(!$G->can('rejected')->(undef), 'rejected: undef');

# --- parse_read ---
my $d = $G->can('parse_read')->(slurp('gnudb-read.txt'), 9);
is($d->{source}, 'gnudb', 'source');
is($d->{artist}, 'Bobby McFerrin', 'artist from DTITLE');
is($d->{album}, 'The Story of Jazz', 'album from DTITLE');
is($d->{year}, 2000, 'DYEAR');
is($d->{cddbid}, '6a0a1f09', 'cddbid from DISCID');
is($d->{disc_number}, 1, 'disc_number');
is($d->{disc_total}, 1, 'disc_total');
is($d->{compilation}, 0, 'compilation');
is(scalar(@{ $d->{tracks} }), 9, '9 tracks');
is($d->{tracks}[0]{n}, 1, 'n starts at 1');
is($d->{tracks}[0]{title}, "Don't Worry Be Happy", 'TTITLE0');
is($d->{tracks}[8]{title}, "'Round Midnight", 'TTITLE8');
is($d->{tracks}[3]{artist}, 'Bobby McFerrin', 'track artist = disc artist');
ok(!defined $d->{tracks}[0]{length}, 'length stays undef (Lookup fills it in)');

# UTF-8 stays valid
$d = $G->can('parse_read')->(slurp('gnudb-read-utf8.txt'), 3);
is($d->{album}, 'Sigue la línea morada', 'UTF-8 album');
is($d->{tracks}[1]{title}, 'Sigue la línea morada - electric', 'UTF-8 track');
ok(!defined $d->{year}, 'empty DYEAR -> undef');

# DTITLE without ' / ' -> artist = album
$d = $G->can('parse_read')->("DTITLE=Title Only\nTTITLE0=A\n", 1);
is($d->{artist}, 'Title Only', 'without " / ": artist');
is($d->{album}, 'Title Only', 'without " / ": album');

# continued lines are joined; CRLF; a missing track
$d = $G->can('parse_read')->(
	"# comment\r\nDTITLE=A Very Long Artist Na\r\nDTITLE=me / Long Album\r\nTTITLE0=First par\r\nTTITLE0=t of the track\r\nDYEAR=1999\r\n.\r\n", 2
);
is($d->{artist}, 'A Very Long Artist Name', 'DTITLE continuation');
is($d->{album}, 'Long Album', 'album after the continuation');
is($d->{tracks}[0]{title}, 'First part of the track', 'TTITLE continuation');
is($d->{tracks}[1]{title}, '', 'missing track -> empty title');
is($d->{year}, 1999, 'DYEAR');

done_testing;
