use strict;
use warnings;
use utf8;
use Test::More;
use File::Basename qw(dirname);

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Metadata::MusicBrainz') }

my $MB = 'Plugins::AudioCD::Metadata::MusicBrainz';

# Disc IDs used for the fixtures (MusicBrainz API, ws/2/discid/<id>?inc=recordings+artist-credits+release-groups+labels):
#   mb-single.json        n5_jIEg0jYtxLe_N7x39y_GnJow-   Bobby McFerrin, Don't Worry Be Happy! (NL 1997), one release
#   mb-multi-release.json .MaqDLotP30XHeibu5Neig4bQNg-   The Beatles, Abbey Road (23 releases; the fixture cuts to the first 5)
#   mb-multidisc.json     uDAm7lKUREWYqiy5SA5BJ.OI6QM-   Pink Floyd, The Wall disc 2 (8 releases; the fixture cuts to the first 3)
#   mb-various.json       0jxZYvCBRZAfszZOf_kpFzV8rGM-   Now That's What I Call Music (2018) disc 2, Various Artists
#   mb-notfound.json      AAAAAAAAAAAAAAAAAAAAAAAAAAA-   404 body
#   mb-fuzzy-real.json    dBFBpdDGyUnu4ofAwN5ZrxozKwM-   real disc from the server, no exact match: toc= gives approximate results
my $dir = dirname($0) . '/fixtures';

sub slurp {
	my ($name) = @_;
	open my $fh, '<:raw', "$dir/$name" or die "$name: $!";
	local $/;
	return scalar <$fh>;
}

sub parse { return $MB->can('parse_releases')->(@_) }

# --- discid_url ---
my $toc = '1 9 194526 150 22063 38162 57206 86997 97725 115508 133129 158574';
is(
	$MB->can('discid_url')->('dBFBpdDGyUnu4ofAwN5ZrxozKwM-', $toc),
	'https://musicbrainz.org/ws/2/discid/dBFBpdDGyUnu4ofAwN5ZrxozKwM-'
		. '?toc=1+9+194526+150+22063+38162+57206+86997+97725+115508+133129+158574'
		. '&inc=recordings+artist-credits+release-groups+labels&fmt=json',
	'discid_url with toc, + instead of spaces'
);
unlike($MB->can('discid_url')->('x-'), qr/toc=/, 'without toc there is no toc parameter');

# --- single ---
{
	my $c = parse(slurp('mb-single.json'), 'n5_jIEg0jYtxLe_N7x39y_GnJow-', 9);
	is(scalar @$c, 1, 'single: one candidate');
	my $r = $c->[0];
	is($r->{release_id}, '4c4bbf1a-ff44-4d2e-8de7-7c21cd90ddf9', 'release_id');
	is($r->{title},      "Don't Worry Be Happy!",                'title');
	is($r->{artist},     'Bobby McFerrin',                       'candidate artist');
	is($r->{country},    'NL',                                   'country');
	is($r->{date},       '1997',                                 'date');
	is($r->{format},     'CD',                                   'format');
	is($r->{disc_count}, 1,                                      'disc_count');
	is($r->{medium_position}, 1,                                 'medium_position');
	ok(defined $r->{label} && length $r->{label}, 'label exists') or diag explain $r;

	my $d = $r->{disc};
	is($d->{discid},           'n5_jIEg0jYtxLe_N7x39y_GnJow-', 'discid');
	is($d->{source},           'musicbrainz',                  'source');
	is($d->{artist},           'Bobby McFerrin',               'artist');
	is($d->{album_artist_id},  'a996b5bd-db99-4257-b036-336f63448aa2', 'album_artist_id');
	is($d->{album},            "Don't Worry Be Happy!",        'album');
	is($d->{year},             '1997',                         'year');
	is($d->{disc_number},      1,                              'disc_number');
	is($d->{disc_total},       1,                              'disc_total');
	is($d->{compilation},      0,                              'not a compilation');
	ok($d->{release_group_id} && $d->{release_group_id} =~ /^[0-9a-f-]{36}$/, 'release_group_id is an MBID');
	is(scalar @{ $d->{tracks} }, 9, '9 tracks');
	is_deeply(
		[ map { $_->{title} } @{ $d->{tracks} } ],
		[ 'Don’t Worry, Be Happy', 'Turtle Shoes', 'Another Night in Tunisia', 'Even for Me (live)',
		  'Manana Iguana (live)', 'Drive', 'I Hear Music (live)', 'Walkin’ (live)', '’Round Midnight (live)' ],
		'titles of all tracks (decoded characters)'
	);
	is_deeply([ map { $_->{n} } @{ $d->{tracks} } ], [ 1 .. 9 ], 'track numbers');
	is($d->{tracks}[0]{recording_id}, '6b74f878-6c0b-4625-a878-cbabd81d0db2', 'recording_id of the first track');
	ok((!grep { !($_->{recording_id} && $_->{artist_id}) } @{ $d->{tracks} }), 'all tracks have recording_id and artist_id');
	is($d->{tracks}[0]{artist}, 'Bobby McFerrin', 'track artist');
	ok(!defined $d->{tracks}[0]{length}, 'length stays undef (Lookup fills it in)');
	ok(utf8::is_utf8($d->{tracks}[0]{title}), 'the string is decoded');

	is_deeply(
		[ $MB->can('cover_urls')->($r) ],
		[ 'https://coverartarchive.org/release/4c4bbf1a-ff44-4d2e-8de7-7c21cd90ddf9/front-500',
		  "https://coverartarchive.org/release-group/$d->{release_group_id}/front-500" ],
		'cover_urls'
	);
}

# --- several releases of the same disc ---
{
	my $c = parse(slurp('mb-multi-release.json'), '.MaqDLotP30XHeibu5Neig4bQNg-', 17);
	is(scalar @$c, 5, 'multi-release: 5 candidates');
	is($c->[0]{title}, 'Abbey Road', 'title');
	is($c->[0]{artist}, 'The Beatles', 'artist');
	is($c->[0]{label}, 'Parlophone', 'label');
	is($c->[0]{disc}{year}, '1987', 'year from the date');
	is_deeply([ map { $_->{country} } @$c ], [ qw(GB JP CA XE US) ], 'countries in order');
	is(scalar @{ $c->[0]{disc}{tracks} }, 17, '17 tracks');
	is($c->[0]{disc}{tracks}[0]{title}, 'Come Together', 'first track');
	my %ids = map { $_->{release_id} => 1 } @$c;
	is(scalar keys %ids, 5, 'distinct release_id');
	ok(!defined $c->[2]{disc}{year}, 'a release without a date has no year');
}

# --- several discs: the medium with that disc ID is chosen ---
{
	my $c = parse(slurp('mb-multidisc.json'), 'uDAm7lKUREWYqiy5SA5BJ.OI6QM-', 13);
	is(scalar @$c, 3, 'multidisc: 3 candidates');
	my ($wall) = grep { $_->{release_id} eq 'b13b64f6-85fc-3c1c-8aae-e5adb94d7181' } @$c;
	ok($wall, 'found the release The Wall 1994') or BAIL_OUT('fixture');
	is($wall->{disc}{disc_number}, 2, 'disc_number = 2 (the second medium, not the first with 13 tracks)');
	is($wall->{disc}{disc_total},  2, 'disc_total = 2');
	is($wall->{medium_position},   2, 'medium_position');
	is($wall->{disc_count},        2, 'disc_count');
	is(scalar @{ $wall->{disc}{tracks} }, 13, '13 tracks');
	is($wall->{disc}{tracks}[0]{title}, 'Hey You', 'tracks from the right medium (disc 2 starts with Hey You, disc 1 with In the Flesh?)');
	is($wall->{disc}{tracks}[12]{title}, 'Outside the Wall', 'last track');
	is($wall->{disc}{artist}, 'Pink Floyd', 'artist');

	my ($box) = grep { $_->{release_id} eq 'af6d5943-1b91-42bd-90bb-2b7468c5c51e' } @$c;
	is($box->{disc}{disc_number}, 13, 'box set: the same disc ID is on medium 13');
	is($box->{disc}{disc_total}, 16, 'box set: 16 media');
}

# --- various artists ---
{
	my $c = parse(slurp('mb-various.json'), '0jxZYvCBRZAfszZOf_kpFzV8rGM-', 14);
	is(scalar @$c, 1, 'various: one candidate');
	my $d = $c->[0]{disc};
	is($d->{compilation}, 1, 'compilation => 1');
	is($d->{artist}, 'Various Artists', 'album artist');
	is($d->{album_artist_id}, '89ad4ac3-39f7-470e-963a-56509c546377', 'album_artist_id is Various Artists');
	is($d->{disc_number}, 2, 'disc_number');
	is($d->{disc_total}, 2, 'disc_total');
	is(scalar @{ $d->{tracks} }, 14, '14 tracks');
	is_deeply(
		[ map { $d->{tracks}[$_]{artist} } 0 .. 2 ],
		[ 'New Edition', 'Kajagoogoo', 'Tina Turner' ],
		'artist per track'
	);
	is($d->{tracks}[0]{title}, 'Candy Girl', 'title of the first track');
	ok($d->{tracks}[0]{artist_id}, 'artist_id per track');
	isnt($d->{tracks}[0]{artist_id}, $d->{album_artist_id}, 'the track artist_id is not Various Artists');
}

# --- fuzzy (real disc, no exact match): medium by track count ---
{
	my $c = parse(slurp('mb-fuzzy-real.json'), 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-', 9);
	is(scalar @$c, 4, 'fuzzy: 4 candidates');
	is($c->[0]{title}, "Don't Worry Be Happy", 'first candidate');
	is($c->[0]{disc}{discid}, 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-', 'discid is the requested one (not from the answer)');
	is(scalar @{ $c->[0]{disc}{tracks} }, 9, '9 tracks');
	is($c->[0]{disc}{artist}, 'Bobby McFerrin', 'artist');
	is($c->[0]{disc}{year}, '1993', 'year');
	is_deeply(parse(slurp('mb-fuzzy-real.json'), 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-', 12), [],
		'fuzzy: no medium with 12 tracks -> []');
}

# --- no match / bad input ---
is_deeply(parse(slurp('mb-notfound.json'), 'AAAAAAAAAAAAAAAAAAAAAAAAAAA-', 9), [], 'notfound -> []');
{
	my $r = eval { parse('{ this is not json', 'x-', 9) };
	is($@, '', 'bad JSON does not die');
	is_deeply($r, [], 'bad JSON -> []');
	is_deeply(parse(undef, 'x-', 9), [], 'undef -> []');
	is_deeply(parse('', 'x-', 9), [], 'empty string -> []');
	is_deeply(parse('[1,2]', 'x-', 9), [], 'JSON array -> []');
	is_deeply(parse('{"releases":"x"}', 'x-', 9), [], 'releases is not an array -> []');
}

# --- has_exact_match ---
{
	my $x = $MB->can('has_exact_match');
	ok($x->(slurp('mb-single.json'), 'n5_jIEg0jYtxLe_N7x39y_GnJow-'), 'exact: exact disc ID');
	ok(!$x->(slurp('mb-fuzzy-real.json'), 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-'), 'exact: a fuzzy answer is not exact');
	ok(!$x->(slurp('mb-notfound.json'), 'AAAAAAAAAAAAAAAAAAAAAAAAAAA-'), 'exact: 404 body');
	ok(!$x->('not json', 'x'), 'exact: bad JSON');
	ok(!$x->(undef, undef), 'exact: undef');
}

done_testing();
