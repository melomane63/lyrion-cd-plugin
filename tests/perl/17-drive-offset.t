use strict;
use warnings;
use utf8;
use Test::More;
use File::Basename qw(dirname);
use File::Path qw(make_path);
use File::Temp qw(tempdir);

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::DriveOffset') }

my $D = 'Plugins::AudioCD::DriveOffset';
my $fx = dirname(__FILE__) . '/fixtures/accuraterip-driveoffsets.htm';
my $html = do { open my $fh, '<', $fx or die "$fx: $!"; local $/; <$fh> };

# ---- parse ----
my $rows = Plugins::AudioCD::DriveOffset::parse($html);
is(scalar @$rows, 10, 'all drive rows, header skipped');
my ($asus) = grep { $_->{model} eq 'SDRW-08U7M-U' } @$rows;
is_deeply($asus, { drive => 'ASUS - SDRW-08U7M-U', vendor => 'ASUS', model => 'SDRW-08U7M-U',
	offset => 6, submitted => 734, agree => 100 }, 'row parsed (&nbsp; and font tags removed)');
my ($purged) = grep { $_->{model} eq 'PURGED-1' } @$rows;
ok(!defined $purged->{offset}, '[Purged] has no offset');
my ($novendor) = grep { $_->{drive} eq '- ASUS BC-12D1S' } @$rows;
is($novendor->{vendor}, '', 'row without vendor');
is($novendor->{model}, 'ASUS BC-12D1S', '...the vendor stays in the model');
is_deeply(Plugins::AudioCD::DriveOffset::parse('<html>nothing</html>'), [], 'page without a table');
is_deeply(Plugins::AudioCD::DriveOffset::parse(undef), [], 'undef');

# ---- find ----
my $f = sub { Plugins::AudioCD::DriveOffset::find($rows, @_) };
my $r = $f->('ASUS', 'SDRW-08U7M-U');
is($r->{offset}, 6, 'exact: ASUS SDRW-08U7M-U +6');
is($r->{match}, 'exact', '...exact match');
is($f->('asus', 'sdrw-08u7m-u')->{offset}, 6, 'case does not matter');
is($f->('ASUS', 'DRW-24B1ST')->{submitted}, 742, 'two rows: the one with most submissions');
is($f->('HL-DT-ST', 'DVDRAM GH24NSD1')->{match}, 'exact', 'HL-DT-ST is listed as LG Electronics');
is($f->('ASUS', 'BC-12D1S')->{offset}, 667, 'row without vendor: vendor+model in the model field');
is($f->('Other', 'SDRW-08U7M-U')->{match}, 'model', 'unknown vendor: same model, one offset');
ok(!$f->('X', 'SPLIT-1'), 'same model, different offsets: no answer');
ok(!$f->('TEST', 'PURGED-1'), '[Purged] drive: no answer');
ok(!$f->('ASUS', 'SDRW-08U7M'), 'no prefix match');
ok(!$f->('ASUS', ''), 'empty model');

# ---- drive_ident ----
my $tmp = tempdir(CLEANUP => 1);
make_path("$tmp/sys/sr0/device");
sub put { my ($p, $s) = @_; open my $fh, '>', $p or die $!; print $fh $s; close $fh }
put("$tmp/sys/sr0/device/vendor", "ASUS    \n");
put("$tmp/sys/sr0/device/model", "SDRW-08U7M-U    \n");
put("$tmp/sr0", '');
is_deeply(Plugins::AudioCD::DriveOffset::drive_ident("$tmp/sr0", sys => "$tmp/sys"),
	{ vendor => 'ASUS', model => 'SDRW-08U7M-U' }, 'vendor and model from sysfs, trimmed');
SKIP: {
	skip 'no symlinks', 1 unless eval { symlink("$tmp/sr0", "$tmp/cdrom") } && -l "$tmp/cdrom";
	is(Plugins::AudioCD::DriveOffset::drive_ident("$tmp/cdrom", sys => "$tmp/sys")->{model}, 'SDRW-08U7M-U', '/dev/cdrom link is followed');
}
ok(!Plugins::AudioCD::DriveOffset::drive_ident("$tmp/sr1", sys => "$tmp/sys"), 'no sysfs entry');
ok(!Plugins::AudioCD::DriveOffset::drive_ident('', sys => "$tmp/sys"), 'no device');

# ---- result / needs_lookup ----
my $id = { vendor => 'ASUS', model => 'SDRW-08U7M-U' };
my $res = Plugins::AudioCD::DriveOffset::result($id, $html, 1000);
is($res->{key}, 'ASUS|SDRW-08U7M-U', 'result: key');
is($res->{found}, 1, 'result: found');
is($res->{offset}, 6, 'result: offset');
is($res->{at}, 1000, 'result: time');
my $miss = Plugins::AudioCD::DriveOffset::result({ vendor => 'X', model => 'Y' }, $html, 1000);
is($miss->{found}, 0, 'result: drive not in the list');
ok(!$miss->{failed}, '...not a failure');
ok(Plugins::AudioCD::DriveOffset::result($id, undef, 1000)->{failed}, 'result: download failed');
ok(Plugins::AudioCD::DriveOffset::result($id, '<html>changed</html>', 1000)->{failed}, 'result: page without rows is a failure');

my $need = sub { Plugins::AudioCD::DriveOffset::needs_lookup(@_) };
ok($need->({}, $id, 1000), 'nothing cached: look up');
ok($need->(undef, $id, 1000), 'undef cached: look up');
ok(!$need->($res, $id, 10**9), 'found: never again for the same drive');
ok($need->($res, { vendor => 'LG', model => 'Z' }, 1000), 'other drive: look up');
ok(!$need->($res, undef, 1000), 'no drive: nothing to do');
ok(!$need->($miss, { vendor => 'X', model => 'Y' }, 1000 + 86400), 'not listed: not again the next day');
ok($need->($miss, { vendor => 'X', model => 'Y' }, 1000 + 31 * 86400), '...but after 30 days');
my $fail = Plugins::AudioCD::DriveOffset::result($id, undef, 1000);
ok(!$need->($fail, $id, 1000 + 3600), 'failed: not again within the hour');
ok($need->($fail, $id, 1000 + 86400), '...again after a day');

# ---- offset_for ----
my @o = Plugins::AudioCD::DriveOffset::offset_for('', $res);
is_deeply(\@o, [6, 'accuraterip'], 'empty setting: AccurateRip offset');
is_deeply([Plugins::AudioCD::DriveOffset::offset_for('0', $res)], [0, 'pref'], 'setting 0 wins');
is_deeply([Plugins::AudioCD::DriveOffset::offset_for('-12', $res)], [-12, 'pref'], 'setting wins');
is_deeply([Plugins::AudioCD::DriveOffset::offset_for(undef, $miss)], [undef, undef], 'not listed: none');
is_deeply([Plugins::AudioCD::DriveOffset::offset_for('', {})], [undef, undef], 'nothing looked up: none');

done_testing;
