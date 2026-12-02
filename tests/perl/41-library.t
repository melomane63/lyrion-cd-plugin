use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp ();
use File::Path ();
use POSIX ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Library') }

my $L = 'Plugins::AudioCD::Library';
binmode(Test::More->builder->$_, ':encoding(UTF-8)') for qw(output failure_output todo_output);

my $root = File::Temp::tempdir('library-XXXXXX', DIR => '.', CLEANUP => 1);
sub fs { Plugins::AudioCD::Naming::fs_bytes($_[0]) }
sub mkalbum {
	my ($rips, $rel) = @_;
	File::Path::make_path(fs("$rips/$rel/sub"));
	for my $f ("01.flac", "02.flac", "03 - Mañana ’Iguana.flac", "sub/cover.jpg") {
		open my $fh, '>:raw', fs("$rips/$rel/$f") or die $!;
		print {$fh} 'x' x (100 + length $f);
		close $fh;
	}
}
sub exists_p { -e fs($_[0]) ? 1 : 0 }

my $rips = "$root/rips";
my $lib  = "$root/lib";
File::Path::make_path($rips, $lib);
mkalbum($rips, 'Đorđe Balašević/Album Č');
my $src = "$rips/Đorđe Balašević/Album Č";

# plan_move
my ($dest, $err) = $L->can('plan_move')->($src, $lib, $rips);
is $dest, "$lib/Đorđe Balašević/Album Č", 'plan: destination mirrored';
is $err, undef, 'plan: no error';
(undef, $err) = $L->can('plan_move')->("$rips/../etc", $lib, $rips);
is $err, 'outside_rips', 'plan: ../ van rips-a';
(undef, $err) = $L->can('plan_move')->("$root/other/A", $lib, $rips);
is $err, 'outside_rips', 'plan: van rips-a';
(undef, $err) = $L->can('plan_move')->($rips, $lib, $rips);
is $err, 'outside_rips', 'plan: the rips root itself';
(undef, $err) = $L->can('plan_move')->("$rips/Missing/Album", $lib, $rips);
is $err, 'not_found', 'plan: the source does not exist';
File::Path::make_path(fs("$lib/Đorđe Balašević/Album Č"));
(undef, $err) = $L->can('plan_move')->($src, $lib, $rips);
is $err, 'exists', 'plan: the destination exists';
File::Path::remove_tree(fs("$lib/Đorđe Balašević"));

# move on the same FS: one rename
my @calls;
my ($ok, $merr) = $L->can('move')->($src, $dest, rename => sub { push @calls, [@_]; CORE::rename($_[0], $_[1]) });
ok $ok, 'move: success' or diag $merr;
is scalar(@calls), 1, 'move: one rename';
ok exists_p("$dest/01.flac") && exists_p("$dest/sub/cover.jpg"), 'move: content at the destination';
ok !exists_p($src), 'move: source gone';

# EXDEV without spawn: a synchronous move does not copy (move_async is for that)
mkalbum($rips, 'Artist/Album');
my $s2 = "$rips/Artist/Album";
($ok, $merr) = $L->can('move')->($s2, "$lib/Artist/Album", rename => sub { $! = POSIX::EXDEV(); return 0 });
ok !$ok && $merr eq 'move_failed', 'sync exdev: move_failed';
ok exists_p("$s2/01.flac") && !exists_p("$lib/Artist"), 'sync exdev: source stayed, no empty parent';

# the destination exists: exists, nothing changes
File::Path::make_path(fs("$lib/Ex/Album"));
open my $fh, '>:raw', fs("$lib/Ex/Album/keep.txt") or die $!; print {$fh} 'k'; close $fh;
mkalbum($rips, 'Ex/Album');
($ok, $merr) = $L->can('move')->("$rips/Ex/Album", "$lib/Ex/Album");
ok !$ok, 'exists: failure';
is $merr, 'exists', 'exists: code';
ok exists_p("$rips/Ex/Album/01.flac") && exists_p("$lib/Ex/Album/keep.txt") && !exists_p("$lib/Ex/Album/01.flac"), 'exists: nothing changed';

# another rename error: the source stays, no empty parents
mkalbum($rips, 'Perm/Album');
($ok, $merr) = $L->can('move')->("$rips/Perm/Album", "$lib/Perm/Album", rename => sub { $! = POSIX::EACCES(); return 0 });
is $merr, 'move_failed', 'eacces: move_failed';
ok exists_p("$rips/Perm/Album/01.flac") && !exists_p("$lib/Perm"), 'eacces: source stayed, no empty parent';

# move_async: same FS = rename right away, no spawn
my @res;
my $exdev = sub { $! = POSIX::EXDEV(); 0 };
my $cb = sub { push @res, [@_] };
sub parts { opendir my $dh, fs("$lib/As") or return (); return grep { /\.part-/ } readdir $dh }
mkalbum($rips, 'As/One');
$L->can('move_async')->("$rips/As/One", "$lib/As/One", spawn => sub { fail 'spawn not needed' }, on_done => $cb);
is_deeply \@res, [[1, undef]], 'async: same FS, done right away';
ok exists_p("$lib/As/One/01.flac") && !exists_p("$rips/As/One"), 'async: moved';

# EXDEV: cp -a into .part, check, rename, delete the source
my @argv;
my $fake = sub { my ($a, $c) = @_; push @argv, [@$a]; $c->(system(@$a) >> 8) };
mkalbum($rips, 'As/Two');
@res = ();
$L->can('move_async')->("$rips/As/Two", "$lib/As/Two", rename => $exdev, spawn => $fake, on_done => $cb);
is_deeply \@res, [[1, undef]], 'async exdev: done';
is_deeply [ @{ $argv[0] }[0 .. 2] ], [ 'cp', '-R', '--' ], 'async exdev: cp -R (no -a: exFAT/NTFS do not allow chown)';
ok !(grep { /^-(?:a|p)\z|^--preserve/ } @{ $argv[0] }), 'async exdev: owner and permissions are not carried over';
like $argv[0][4], qr{/\.Two\.part-\d+-\d+\z}, 'async exdev: cp into a hidden .part';
ok exists_p("$lib/As/Two/sub/cover.jpg") && !exists_p("$rips/As/Two"), 'async exdev: copied, source deleted';
is_deeply [ parts() ], [], 'async exdev: no .part leftovers';

# cp fails: the partial copy is deleted, the source stays
mkalbum($rips, 'As/Three');
@res = ();
my $failing = sub { my ($a, $c) = @_; mkdir fs($a->[-1]); $c->(1) };
$L->can('move_async')->("$rips/As/Three", "$lib/As/Three", rename => $exdev, spawn => $failing, on_done => $cb);
is_deeply \@res, [[undef, 'copy_failed']], 'async fail: copy_failed';
ok exists_p("$rips/As/Three/01.flac") && !exists_p("$lib/As/Three"), 'async fail: source stayed';
is_deeply [ parts() ], [], 'async fail: no .part leftovers';

# cp "succeeds" but the sizes do not match
mkalbum($rips, 'As/Four');
@res = ();
my $short = sub { my ($a, $c) = @_; mkdir fs($a->[-1]); $c->(0) };
$L->can('move_async')->("$rips/As/Four", "$lib/As/Four", rename => $exdev, spawn => $short, on_done => $cb);
is_deeply \@res, [[undef, 'verify_failed']], 'async verify: verify_failed';
ok exists_p("$rips/As/Four/01.flac") && !exists_p("$lib/As/Four") && !parts(), 'async verify: source stayed, no leftovers';

# the destination exists
@res = ();
$L->can('move_async')->("$rips/Ex/Album", "$lib/Ex/Album", on_done => $cb);
is_deeply \@res, [[undef, 'exists']], 'async: exists';


# the destination appears (an empty folder) during the copy: rename would silently replace it -> 'exists'
{
	mkalbum($rips, 'Race/Album');
	@res = ();
	my $racing = sub { my ($a, $c) = @_; mkdir fs("$lib/Race/Album"); $c->(system(@$a) >> 8) };
	$L->can('move_async')->("$rips/Race/Album", "$lib/Race/Album", rename => $exdev, spawn => $racing, on_done => $cb);
	is_deeply \@res, [[undef, 'exists']], 'race: exists';
	ok exists_p("$rips/Race/Album/01.flac"), 'race: source stayed';
	ok -d fs("$lib/Race/Album") && !exists_p("$lib/Race/Album/01.flac"), 'race: the foreign folder untouched';
	is_deeply [ grep { /part/ } do { opendir my $dh, fs("$lib/Race"); readdir $dh } ], [], 'race: .part deleted';
}

# .part is hidden and unique; old leftovers are deleted, an active one is not touched; guard per destination
{
	my $p1 = $L->can('part_path')->("$lib/Sw/Album");
	my $p2 = $L->can('part_path')->("$lib/Sw/Album");
	like $p1, qr{\A\Q$lib\E/Sw/\.Album\.part-\d+-\d+\z}, 'part_path: hidden name';
	isnt $p1, $p2, 'part_path: unique';

	File::Path::make_path(fs("$lib/Sw/.Old.part-1-1"));
	open my $o, '>:raw', fs("$lib/Sw/.Old.part-1-1/x") or die $!; close $o;
	mkalbum($rips, 'Sw/Album');
	mkalbum($rips, 'Sw/Other');
	@res = ();
	my (@busy, $active_seen, $part_seen);
	my $spawn = sub {
		my ($a, $c) = @_;
		$L->can('move_async')->("$rips/Sw/Album", "$lib/Sw/Album", on_done => sub { push @busy, [@_] });
		$part_seen = $a->[-1];
		# a second move into the same parent starts a sweep while our .part is in progress
		$L->can('move_async')->("$rips/Sw/Other", "$lib/Sw/Other");
		$active_seen = -d fs($a->[-1]) ? 0 : 1;
		$c->(system(@$a) >> 8);
	};
	# .part must exist before the sweep of the second move: we create it in spawn before cp
	my $spawn2 = sub { my ($a, $c) = @_; mkdir fs($a->[-1]); $spawn->($a, sub { }); File::Path::remove_tree(fs($a->[-1])); $c->(system(@$a) >> 8) };
	$L->can('move_async')->("$rips/Sw/Album", "$lib/Sw/Album", rename => $exdev, spawn => $spawn2, on_done => $cb);
	is_deeply \@busy, [[undef, 'busy']], 'guard: a second move to the same destination -> busy';
	like $part_seen, qr{/\.Album\.part-\d+-\d+\z}, 'async: cp writes into a hidden .part';
	is $active_seen, 0, 'sweep: the active .part not deleted';
	ok !exists_p("$lib/Sw/.Old.part-1-1"), 'sweep: the old leftover deleted';
	is_deeply \@res, [[1, undef]], 'guard: the first move succeeded';
	ok exists_p("$lib/Sw/Album/01.flac"), 'guard: content at the destination';
}

# the source cannot be deleted after the copy check: success with a warning
SKIP: {
	skip 'root deletes everything', 3 if $> == 0;
	mkalbum($rips, 'Sn/Album');
	@res = ();
	my $lock = sub { my ($a, $c) = @_; my $r = system(@$a) >> 8; chmod 0555, fs("$rips/Sn"); $c->($r) };
	$L->can('move_async')->("$rips/Sn/Album", "$lib/Sn/Album", rename => $exdev, spawn => $lock, on_done => $cb);
	chmod 0755, fs("$rips/Sn");
	is_deeply \@res, [[1, undef, 'source_not_removed']], 'warn: success with a warning';
	ok exists_p("$lib/Sn/Album/01.flac"), 'warn: copy at the destination';
	File::Path::remove_tree(fs("$rips/Sn"));
}

# an empty artist folder in rips is removed; a non-empty one and the root are not
{
	mkalbum($rips, 'Pr/One');
	mkalbum($rips, 'Pr/Two');
	$L->can('move')->("$rips/Pr/One", "$lib/Pr/One", rips_root => $rips);
	ok -d fs("$rips/Pr"), 'prune: an artist with another album stays';
	$L->can('move')->("$rips/Pr/Two", "$lib/Pr/Two", rips_root => $rips);
	ok !-e fs("$rips/Pr"), 'prune: an empty artist removed';
	ok -d fs($rips), 'prune: the root stays';
}

# an exception in on_done does not change the result of the move
{
	mkalbum($rips, 'Ex2/Album');
	my @w;
	local $SIG{__WARN__} = sub { push @w, @_ };
	my @r = $L->can('move')->("$rips/Ex2/Album", "$lib/Ex2/Album");
	ok $r[0], 'sync move succeeded';
	@w = ();
	mkalbum($rips, 'Ex3/Album');
	$L->can('move_async')->("$rips/Ex3", "$lib/Ex3x", on_done => sub { die "boom\n" });
	ok exists_p("$lib/Ex3x/Album/01.flac"), 'on_done exception: the move stays';
	like $w[0] // '', qr/boom/, 'on_done exception: recorded';
}

# Ripper::update_path: the history points to the new path (also after a reload)
{
	require Plugins::AudioCD::Ripper;
	my $hf = "$root/history.json";
	open my $h, '>:raw', $hf or die $!;
	print {$h} '[{"id":"r1","path":"/old/A","result":"ok"},{"id":"r2","path":"/old/B","result":"ok"}]';
	close $h;
	my $r = Plugins::AudioCD::Ripper->new(history_file => $hf);
	is $r->update_path('r2', '/new/B'), 1, 'update_path: found';
	is $r->update_path('missing', '/x'), 0, 'update_path: unknown id';
	my $r2 = Plugins::AudioCD::Ripper->new(history_file => $hf);
	is_deeply [ map { $_->{path} } @{ $r2->history } ], [ '/old/A', '/new/B' ], 'update_path: saved';
	is_deeply [ map { $_->{moved} ? 1 : 0 } @{ $r2->history } ], [ 0, 1 ], 'update_path: moved=1 only on the moved entry, saved';
}

# rescan_cmd
is_deeply $L->can('rescan_cmd')->('/mnt/m/CD/Đ B/Album #1'),
	[ 'rescan', 'full', 'file:///mnt/m/CD/%C4%90%20B/Album%20%231' ], 'rescan_cmd: file URL';

# library_dir: the library folder from the request / prefs / first music folder, only below the music folders
{
	my $f = $L->can('library_dir');
	my $media = [ '/mnt/m/Music/', '/srv/music' ];
	is_deeply [ $f->(undef, undef, $media) ], [ '/mnt/m/Music', undef ], 'library_dir: the first music folder by default';
	is_deeply [ $f->('', '/srv/music/CD', $media) ], [ '/srv/music/CD', undef ], 'library_dir: from the prefs';
	is_deeply [ $f->('/mnt/m/Music/CD/', 'x', $media) ], [ '/mnt/m/Music/CD', undef ], 'library_dir: from the request, no trailing /';
	is_deeply [ $f->('/mnt/m/Music/../etc', undef, $media) ], [ undef, 'bad_args' ], 'library_dir: .. refused';
	is_deeply [ $f->('/mnt/m/Music/CD/..', undef, $media) ], [ undef, 'bad_args' ], 'library_dir: trailing .. refused';
	is_deeply [ $f->('relative/CD', undef, $media) ], [ undef, 'bad_args' ], 'library_dir: a relative path refused';
	is_deeply [ $f->('/mnt/m/MusicX', undef, $media) ], [ undef, 'outside_library' ], 'library_dir: a similar prefix is not below';
	is_deeply [ $f->('/etc', undef, $media) ], [ undef, 'outside_library' ], 'library_dir: outside the music folders';
	is_deeply [ $f->(undef, undef, []) ], [ undef, 'bad_args' ], 'library_dir: no music folders';
}

# rescan_when_idle: LMS skips a rescan while another scan runs -> wait for the end (at most 30 min)
{
	my $f = $L->can('rescan_when_idle');
	ok $f, 'rescan_when_idle exists';
	my (@ran, @timers, @logs);
	my $scanning = 0;
	my %o = (
		still_scanning => sub { $scanning },
		timer          => sub { push @timers, [@_] },
		run            => sub { push @ran, $_[0] },
		log            => sub { push @logs, $_[0] },
	);
	$f->('/m/A', %o);
	is_deeply \@ran, [ [ 'rescan', 'full', 'file:///m/A' ] ], 'no scan: right away';
	is scalar(@timers), 0, 'no timer';

	@ran = ();
	$scanning = 1;
	$f->('/m/B', %o);
	is scalar(@ran), 0, 'scan in progress: does not start';
	is scalar(@timers), 1, 'waits (timer)';
	is $timers[0][0], 30, 'check every 30 s';
	ok scalar(grep { /waits/ } @logs), 'recorded in the log';
	$timers[0][1]->();
	is scalar(@ran), 0, 'still scanning: does not start';
	$scanning = 0;
	$timers[-1][1]->();
	is_deeply \@ran, [ [ 'rescan', 'full', 'file:///m/B' ] ], 'scan finished: starts once';

	# at most 30 min: after that it gives up and records it
	@ran = (); @timers = (); @logs = ();
	$scanning = 1;
	$f->('/m/C', %o);
	$timers[-1][1]->() for 1 .. 60;
	is scalar(@ran), 0, 'after 30 min: does not start';
	is scalar(@timers), 60, '60 checks, 30 s each';
	ok scalar(grep { /giving up|not started/ } @logs), 'giving up recorded';
}

done_testing;
