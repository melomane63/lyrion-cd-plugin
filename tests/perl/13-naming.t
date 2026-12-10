use strict;
use warnings;
use utf8;
use Test::More;
use Encode ();

binmode(Test::More->builder->output,         ':encoding(UTF-8)');
binmode(Test::More->builder->failure_output, ':encoding(UTF-8)');
binmode(Test::More->builder->todo_output,    ':encoding(UTF-8)');

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Naming') }

my $N = 'Plugins::AudioCD::Naming';

is($N->can('sanitize')->('AC/DC: Live?'), 'AC-DC- Live', 'colon and slash');
is($N->can('sanitize')->('a*b"c<d>e|f\g'), 'abcdefg', 'forbidden characters are deleted');
is($N->can('sanitize')->("a\x00b\x1fc\x7fd"), 'abcd', 'control characters removed');
is($N->can('sanitize')->('Album. '), 'Album', 'dots and spaces at the end');
is($N->can('sanitize')->('CON'), 'CON_', 'reserved name');
is($N->can('sanitize')->('nul'), 'nul_', 'reserved name, lower case');
is($N->can('sanitize')->('COM1'), 'COM1_', 'COM1');
is($N->can('sanitize')->('LPT9.txt'), 'LPT9_.txt', 'reserved name with an extension');
is($N->can('sanitize')->('CONSOLE'), 'CONSOLE', 'not reserved');
is($N->can('sanitize')->(''), 'Unknown', 'empty');
is($N->can('sanitize')->('...'), 'Unknown', 'only dots');
is($N->can('sanitize')->(undef), 'Unknown', 'undef');
is($N->can('sanitize')->('.hack'), '_hack', 'dot at the start -> _ (hidden folder in Samba/LMS)');
is($N->can('sanitize')->('...And Justice for All'), '___And Justice for All', 'every dot at the start -> _');
is($N->can('sanitize')->(' .x'), '_x', 'space, then a dot at the start');
is($N->can('sanitize')->('a.b'), 'a.b', 'a dot in the middle stays');
is($N->can('sanitize')->('Đorđe Balašević – Čovek'), 'Đorđe Balašević – Čovek', 'unicode stays');

my $jp = "\x{65e5}" x 120;    # 360 bytes
my $s = $N->can('sanitize')->($jp);
my $bytes = Encode::encode('UTF-8', $s);
cmp_ok(length($bytes), '<=', 200, 'at most 200 bytes');
my $ok = eval { Encode::decode('UTF-8', $bytes, Encode::FB_CROAK); 1 };
ok($ok, 'valid UTF-8');
is(length($s), 66, 'cut at a character boundary');

is($N->can('album_dir')->('/r', { artist => 'A', album => 'B', compilation => 0, disc_total => 1 }),
    '/r/A/B', 'album_dir');
is($N->can('album_dir')->('/r', { artist => 'A', album => 'B', compilation => 1, disc_total => 1 }),
    '/r/Various Artists/B', 'album_dir compilation');

my $af = $N->can('album_folder_name');
is($af->('album', 'A', '2007', 'B'), 'B', 'album_folder_name album');
is($af->('artist_album', ' A ', '2007', 'B'), 'A - B', 'album_folder_name artist_album (artist trimmed)');
is($af->('artist_year_album', 'A', '2007-03-01', 'B'), 'A - (2007) B', 'album_folder_name artist_year_album');
is($af->('artist_year_album', 'A', '', 'B'), 'A - B', 'artist_year_album without a year');
is($af->('artist_year_album', '', '2007', 'B'), '(2007) B', 'artist_year_album without an artist');
is($af->('year_album', 'A', '2007', 'B'), '2007 - B', 'album_folder_name year_album');
is($af->('year_album', 'A', undef, 'B'), 'B', 'year_album without a year');
is($af->(undef, 'A', '2007', 'B'), 'B', 'no mode: album');
is($af->('bogus', 'A', '2007', 'B'), 'B', 'unknown mode: album');
my $ad = $N->can('album_dir');
my %d = (artist => 'A', album => 'B', year => '2007', compilation => 0, disc_total => 1);
is($ad->('/r', {%d}, 'album'), '/r/A/B', 'album_dir mode album');
is($ad->('/r', {%d}, 'artist_album'), '/r/A - B', 'album_dir artist_album: one level');
is($ad->('/r', {%d}, 'artist_year_album'), '/r/A - (2007) B', 'album_dir artist_year_album: one level');
is($ad->('/r', {%d}, 'year_album'), '/r/A/2007 - B', 'album_dir year_album: under the artist');
is($ad->('/r', {%d, compilation => 1}, 'artist_album'), '/r/Various Artists - B', 'album_dir compilation artist_album');
is($ad->('/r', {%d, artist => 'AC/DC'}, 'artist_album'), '/r/AC-DC - B', 'album_dir: slash in the artist sanitized');
is($ad->('/r', {%d, artist => ''}, 'artist_album'), '/r/Unknown/B', 'album_dir: no artist, two levels');

is($N->can('track_file')->({ artist => 'A', compilation => 0 }, { n => 3, title => 'Title' }),
    '03 - Title.flac', 'track_file');
is($N->can('track_file')->({ artist => 'A', compilation => 1 }, { n => 3, title => 'Title', artist => 'Artiste Émile' }),
    '03 - Artiste Émile - Title.flac', 'track_file compilation');
is($N->can('track_file')->({ compilation => 0 }, { n => 12, title => 'A/B' }),
    '12 - A-B.flac', 'title sanitizing');

is($N->can('disc_subdir')->({ disc_number => 2, disc_total => 2 }), 'Disc 2', 'disc_subdir');
is($N->can('disc_subdir')->({ disc_number => 1, disc_total => 1 }), '', 'one disc');

is($N->can('unique_dir')->('/r/A/B', sub { $_[0] eq '/r/A/B' || $_[0] eq '/r/A/B (2)' }),
    '/r/A/B (3)', 'unique_dir');
is($N->can('unique_dir')->('/r/A/B', sub { 0 }), '/r/A/B', 'unique_dir free');

is($N->can('fs_bytes')->('Č'), "\xc4\x8c", 'fs_bytes');

my $cjk = "\x{65e5}" x 120;
my $valid = sub { eval { Encode::decode('UTF-8', Encode::encode('UTF-8', $_[0]), Encode::FB_CROAK); 1 } };
for my $comp (0, 1) {
    my $f = $N->can('track_file')->({ artist => $cjk, compilation => $comp }, { n => 3, title => $cjk, artist => $cjk });
    cmp_ok(length(Encode::encode('UTF-8', $f)), '<=', 200, "track_file whole length <= 200 (compilation=$comp)");
    ok($valid->($f), "track_file valid UTF-8 (compilation=$comp)");
    like($f, qr/\.flac\z/, "extension stays (compilation=$comp)");
}
my $cf = $N->can('track_file')->({ compilation => 1 }, { n => 3, title => $cjk, artist => 'X' });
like($cf, qr/\A03 - X - \x{65e5}+\.flac\z/, 'a short artist is not cut');
my $long = '/r/A/' . ("\x{65e5}" x 66);    # 198 bytes
my $u = $N->can('unique_dir')->($long, sub { $_[0] eq $long });
my ($ucomp) = $u =~ m{([^/]+)\z};
cmp_ok(length(Encode::encode('UTF-8', $ucomp)), '<=', 200, 'unique_dir component <= 200');
ok($valid->($ucomp), 'unique_dir valid UTF-8');
like($u, qr/ \(2\)\z/, 'unique_dir suffix');

done_testing;
