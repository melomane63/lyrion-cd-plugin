use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::MetaCache') }

my $dir = tempdir(CLEANUP => 1);
my $c   = Plugins::AudioCD::MetaCache->new(dir => "$dir/cache");
my $id  = 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-';

is($c->get($id), undef, 'empty cache');
my $res = { discid => $id, candidates => [ { title => 'A' }, { title => 'B' } ], selected => 1,
	disc => { source => 'musicbrainz', album => "\x{10c}apek", tracks => [] }, cover_urls => [] };
$c->put($id, $res);
is_deeply($c->get($id), $res, 'put/get, and UTF-8');

$c->put_manual($id, { album => 'Mine', tracks => [], source => 'musicbrainz' });
my $g = $c->get($id);
is($g->{disc}{album}, 'Mine', 'the manual edit wins');
is($g->{disc}{source}, 'manual', 'source manual');
is(scalar @{ $g->{candidates} }, 2, 'candidates stay');

my $id2 = 'AAAAAAAAAAAAAAAAAAAAAAAAAAA-';
$c->put_manual($id2, { album => 'By hand only', tracks => [] });
is($c->get($id2)->{disc}{source}, 'manual', 'only a manual edit, without a result');

is($c->cover_path($id), "$dir/cache/$id.jpg", 'cover_path');

for my $bad ('../x', '../../etc/passwd', '', undef, 'a' x 29) {
	my $b = defined $bad ? $bad : 'undef';
	is($c->get($bad), undef, "get invalid '$b' -> undef");
	ok(!eval { $c->put($bad, {}); 1 }, "put invalid '$b' dies");
	ok(!eval { $c->cover_path($bad); 1 }, "cover_path invalid '$b' dies");
}
ok(!-e "$dir/x.json" && !-e "$dir/../x.json", 'nothing outside the folder');

open my $fh, '>', "$dir/cache/$id2.json" or die; print $fh '{ broken'; close $fh;
open $fh, '>', "$dir/cache/$id2.manual.json" or die; print $fh 'xx'; close $fh;
is($c->get($id2), undef, 'damaged JSON -> undef');

# --- failed write: the old file stays, tmp is deleted ---
{
	$c->put($id, $res);
	my $before = $c->get($id);
	my $bad = { x => sub { 1 } };    # JSON::PP cannot encode CODE
	ok(!eval { $c->put($id, $bad); 1 }, 'a failed put dies');
	is_deeply($c->get($id), $before, 'the old file stays');
	opendir my $dh, "$dir/cache" or die;
	my @tmp = grep { /\.tmp/ } readdir $dh;
	is(scalar @tmp, 0, 'no leftover tmp files');
}

# --- delete_manual: choosing a release after a manual edit (the user's last choice wins) ---
{
	$c->put($id, $res);
	$c->put_manual($id, { %{ $res->{disc} }, album => 'Manual' });
	is($c->get($id)->{disc}{source}, 'manual', 'before: the manual edit wins');
	ok($c->delete_manual($id), 'delete_manual');
	ok(!-e "$dir/cache/$id.manual.json", '.manual.json deleted');
	isnt($c->get($id)->{disc}{source} // '', 'manual', 'after: the lookup result');
	ok(!$c->delete_manual($id), 'delete_manual without a file: 0');
	ok(!eval { $c->delete_manual('../x'); 1 }, 'delete_manual: an invalid ID dies');
}

# age: seconds since the result was written
{
	cmp_ok($c->age($id), '<=', 5, 'age: just written');
	my $t = time - 7200;
	utime $t, $t, "$dir/cache/$id.json";
	cmp_ok($c->age($id), '>=', 7200, 'age: old file');
	is($c->age('BBBBBBBBBBBBBBBBBBBBBBBBBBB-'), undef, 'age: no result file -> undef');
	is($c->age('../x'), undef, 'age: invalid ID -> undef');
}

done_testing();
