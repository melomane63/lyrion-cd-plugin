use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Tools') }

my $T = 'Plugins::AudioCD::Tools';
my $d = tempdir(CLEANUP => 1);

open my $f, '>', "$d/exe-tool" or die; close $f; chmod 0755, "$d/exe-tool";
open $f, '>', "$d/plain-tool" or die; close $f; chmod 0644, "$d/plain-tool";
mkdir "$d/dir-tool"; chmod 0755, "$d/dir-tool";

is($T->can('find')->('exe-tool', dirs => [$d]), "$d/exe-tool", 'finds an executable file');
is($T->can('find')->('plain-tool', dirs => [$d]), undef, 'skips a non-executable');
is($T->can('find')->('dir-tool', dirs => [$d]), undef, 'skips a directory');
is($T->can('find')->('not-there', dirs => [$d]), undef, 'missing');
is($T->can('find')->('../x', dirs => [$d]), undef, 'a name with / is refused');

my $d2 = tempdir(CLEANUP => 1);
open $f, '>', "$d2/exe-tool" or die; close $f; chmod 0755, "$d2/exe-tool";
is($T->can('find')->('exe-tool', dirs => [$d2, $d]), "$d2/exe-tool", 'the first directory wins');

is($T->can('find')->('sh'), (grep { -x $_ } '/usr/bin/sh', '/bin/sh')[0], 'by default looks in /usr/bin, then /bin');
# find_full: skips busybox applets (busybox eject has no -x)
{
	my $bb = tempdir(CLEANUP => 1);
	my $ul = tempdir(CLEANUP => 1);
	open my $b, '>', "$bb/busybox" or die; close $b; chmod 0755, "$bb/busybox";
	symlink("$bb/busybox", "$bb/eject") or die "symlink: $!";
	open $b, '>', "$ul/eject" or die; close $b; chmod 0755, "$ul/eject";
	ok($T->can('is_busybox')->("$bb/eject"), 'a link to busybox is busybox');
	ok($T->can('is_busybox')->("$bb/busybox"), 'busybox itself is busybox');
	ok(!$T->can('is_busybox')->("$ul/eject"), 'a real eject is not busybox');
	ok(!$T->can('is_busybox')->(undef), 'undef is not busybox');
	is($T->can('find')->('eject', dirs => [$bb, $ul]), "$bb/eject", 'find takes the first one, busybox too');
	is($T->can('find_full')->('eject', dirs => [$bb, $ul]), "$ul/eject", 'find_full skips the busybox link');
	is($T->can('find_full')->('eject', dirs => [$bb]), undef, 'find_full: only busybox -> undef');
	is($T->can('find_full')->('eject', dirs => [$ul, $ul]), "$ul/eject", 'find_full: a repeated directory is fine');
}

is_deeply([ $T->can('missing')->('sh', 'not-there-at-all-xyz') ], ['not-there-at-all-xyz'], 'missing returns only the missing ones');

# df_free: df without a shell, with a deadline (a dead network mount must not stop LMS)
{
	my $df_free = $T->can('df_free');
	ok($df_free, 'df_free exists') or BAIL_OUT('no df_free');
	my $free = $df_free->('.');
	ok(defined $free && $free > 0, 'df_free for . returns bytes') or diag explain $free;
	is($df_free->("$d/missing/folder"), undef, 'missing folder: undef');

	open my $s, '>', "$d/slow-df" or die;
	print {$s} "#!/bin/sh\nexec sleep 20\n";
	close $s;
	chmod 0755, "$d/slow-df";
	my $t0 = time;
	is($df_free->('.', df => "$d/slow-df", timeout => 1), undef, 'slow df: undef (unknown)');
	ok(time - $t0 <= 4, 'slow df: the deadline is respected (' . (time - $t0) . ' s)');

	open $s, '>', "$d/fake-df" or die;
	print {$s} "#!/bin/sh\necho 'Filesystem 1024-blocks Used Available Capacity Mounted on'\necho \"tmpfs 1000 10 777 1% \$2\"\n";
	close $s;
	chmod 0755, "$d/fake-df";
	is($df_free->('/x', df => "$d/fake-df"), 777 * 1024, 'df -Pk: column Available * 1024');
}

is_deeply(\%Plugins::AudioCD::Tools::PACKAGE, {
	cyanrip => 'cyanrip', 'cd-paranoia' => 'cd-paranoia', flac => 'flac',
	'cd-info' => 'libcdio-utils', eject => 'eject',
}, 'package map');

done_testing;
