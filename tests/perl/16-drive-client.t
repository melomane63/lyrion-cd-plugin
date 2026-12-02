use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::DriveClient') }

my $C = 'Plugins::AudioCD::DriveClient';

{
	package FakeJob;
	my $PID = 100;
	sub new { my ($c, %a) = @_; bless { %a, pid => ++$PID, in => [], running => 1, closed => 0, killed => 0 }, $c }
	sub pid { $_[0]{pid} }
	sub write_stdin { my ($s, $d) = @_; return 0 unless $s->{running} && !$s->{closed}; push @{ $s->{in} }, $d; 1 }
	sub close_stdin { $_[0]{closed} = 1 }
	sub kill { $_[0]{killed}++ }
	sub is_running { $_[0]{running} }
	sub line { my ($s, $h) = @_; $s->{on_line}->(ref $h ? JSON::PP->new->encode($h) : $h) }
	sub die_now { my ($s, $st) = @_; $s->{running} = 0; $s->{on_exit}->($st // 1) }
	sub cmds { my ($s) = @_; return map { JSON::PP->new->decode($_) } @{ $s->{in} } }
}

sub mk {
	my (%o) = @_;
	my $w = { jobs => [], timers => [], status => [], logs => [], now => 1000, argv_paused => [] };
	$w->{c} = $C->new(
		argv => sub { push @{ $w->{argv_paused} }, $_[0]; return [ 'perl', 'helper', $_[0] ? '--paused' : () ] },
		spawn => sub {
			my %a = @_;
			die "spawn fails\n" if $w->{spawn_fail};
			my $j = FakeJob->new(%a);
			push @{ $w->{jobs} }, $j;
			return $j;
		},
		timer        => sub { my $t = { secs => $_[0], cb => $_[1] }; push @{ $w->{timers} }, $t; return $t },
		cancel_timer => sub { my ($t) = @_; $t->{cancelled} = 1 },
		on_status    => sub { push @{ $w->{status} }, [@_] },
		log          => sub { push @{ $w->{logs} }, [@_] },
		now          => sub { $w->{now} },
		%o,
	);
	return $w;
}
sub job { $_[0]{jobs}[-1] }
sub fire { my ($w, $secs) = @_; my @t = grep { !$_->{cancelled} && !$_->{fired} && (!defined $secs || $_->{secs} == $secs) } @{ $w->{timers} }; for (@t) { $_->{fired} = 1; $_->{cb}->() } return scalar @t }

# ---- start: stdin pipe, lines, status events ----
{
	my $w = mk();
	ok(!$w->{c}->running, 'not running before start');
	$w->{c}->start;
	ok($w->{c}->running, 'start: running');
	is(scalar @{ $w->{jobs} }, 1, 'one process');
	is(job($w)->{stdin}, 'pipe', 'spawn sa stdin => pipe');
	is_deeply(job($w)->{argv}, [ 'perl', 'helper' ], 'argv from the Plugin');
	is($w->{c}->pid, job($w)->pid, 'helper pid');
	job($w)->line({ ev => 'status', code => 4 });
	is_deeply($w->{status}, [ [ 4, undef ] ], 'status event -> on_status');
	job($w)->line({ ev => 'status', code => undef, err => 'permission' });
	is_deeply($w->{status}[-1], [ undef, 'permission' ], 'status error -> on_status');
	job($w)->line('Use of uninitialized value at ...');
	is($w->{logs}[-1][0], 'warn', 'a non-JSON line (helper stderr) is logged');
	$w->{c}->start;
	is(scalar @{ $w->{jobs} }, 1, 'second start while running: nothing');
}

# ---- TOC request: id, answer, late/unknown answer ----
{
	my $w = mk();
	$w->{c}->start;
	my @got;
	$w->{c}->request_toc('/dev/sr0', sub { push @got, [@_] });
	my ($m) = job($w)->cmds;
	is($m->{cmd}, 'toc', 'toc command');
	is($m->{dev}, '/dev/sr0', 'toc: device');
	ok($m->{id}, 'toc: id');
	is(scalar @got, 0, 'the answer has not arrived yet');
	my $toc = { first => 1, last => 1, leadout => 100, tracks => [ { n => 1, lba => 0, data => 0 } ] };
	job($w)->line({ ev => 'toc', id => $m->{id}, toc => $toc });
	is_deeply(\@got, [ [ $toc, undef ] ], 'toc: callback sa TOC-om');
	job($w)->line({ ev => 'toc', id => $m->{id}, toc => $toc });
	is(scalar @got, 1, 'a repeated answer is ignored');
	ok((grep { $_->{cancelled} } @{ $w->{timers} }), 'request deadline cancelled after the answer');

	$w->{c}->request_toc('/dev/sr0', sub { push @got, [@_] });
	my $id = (job($w)->cmds)[-1]{id};
	job($w)->line({ ev => 'toc', id => $id, toc => undef, err => 'no_disc' });
	is_deeply($got[-1], [ undef, 'no_disc' ], 'toc: error');
}

# ---- status and eject on request ----
{
	my $w = mk();
	$w->{c}->start;
	my (@st, @ej);
	$w->{c}->request_status('/dev/sr0', sub { push @st, [@_] });
	my $m = (job($w)->cmds)[-1];
	is($m->{cmd}, 'status', 'status command');
	job($w)->line({ ev => 'status', id => $m->{id}, code => 2 });
	is_deeply(\@st, [ [ 2, undef ] ], 'status on request -> callback');
	is(scalar @{ $w->{status} }, 0, 'an answer to a request does not go to on_status');
	$w->{c}->eject('/dev/sr0', sub { push @ej, [@_] });
	$m = (job($w)->cmds)[-1];
	is($m->{cmd}, 'eject', 'eject command');
	job($w)->line({ ev => 'eject', id => $m->{id}, ok => 0, err => 'io' });
	is_deeply(\@ej, [ [ 0, 'io' ] ], 'eject answer');
}

# ---- the helper is not running: a request gets the 'helper' error right away ----
{
	my $w = mk();
	my @got;
	$w->{c}->request_toc('/dev/sr0', sub { push @got, [@_] });
	is_deeply(\@got, [ [ undef, 'helper' ] ], 'without the helper: toc -> helper');
	$w->{c}->eject('/dev/sr0', sub { push @got, [@_] });
	is_deeply($got[-1], [ 0, 'helper' ], 'without the helper: eject -> helper');
}

# ---- request deadline: 'timeout' error and the helper is killed ----
{
	my $w = mk(timeout => 45);
	$w->{c}->start;
	my @got;
	$w->{c}->request_toc('/dev/sr0', sub { push @got, [@_] });
	is(fire($w, 45), 1, 'request deadline expired');
	is_deeply(\@got, [ [ undef, 'drive_timeout' ] ], 'timeout -> callback (drive_timeout)');
	is(job($w)->{killed}, 1, 'a stuck helper is killed');
	my $id = (job($w)->cmds)[-1]{id};
	job($w)->line({ ev => 'toc', id => $id, toc => undef, err => 'io' });
	is(scalar @got, 1, 'an answer after the deadline is ignored');
}

# ---- helper crash: requests in progress get 'helper', restart with backoff ----
{
	my $w = mk(backoff => [ 1, 5, 30 ], stable => 60);
	$w->{c}->start;
	my @got;
	$w->{c}->request_toc('/dev/sr0', sub { push @got, [@_] });
	my @w;
	job($w)->die_now(9);
	is_deeply(\@got, [ [ undef, 'helper' ] ], 'crash: the request in progress gets an error');
	ok(!$w->{c}->running, 'crash: not running');
	ok((grep { $_->[0] eq 'warn' } @{ $w->{logs} }), 'the crash is logged');
	is(fire($w, 1), 1, 'restart after 1 s');
	is(scalar @{ $w->{jobs} }, 2, 'restarted');
	job($w)->die_now(1);
	is(fire($w, 5), 1, 'second crash: restart after 5 s');
	job($w)->die_now(1);
	is(fire($w, 30), 1, 'third crash: 30 s');
	job($w)->die_now(1);
	is(fire($w, 30), 1, 'backoff stays at the last value');
	$w->{now} += 100;    # it ran stably
	job($w)->die_now(1);
	is(fire($w, 1), 1, 'after stable running the backoff starts over');

	# spawn fails: the same as a crash, a retry
	$w->{spawn_fail} = 1;
	job($w)->die_now(1);
	my $n = @{ $w->{jobs} };
	fire($w);
	is(scalar @{ $w->{jobs} }, $n, 'spawn fails: no process');
	ok(!$w->{c}->running, 'spawn fails: not running');
	$w->{spawn_fail} = 0;
	fire($w);
	ok($w->{c}->running, 'spawn works again: helper started');
}

# ---- pause: only a change is sent; a restart starts paused if the drive is busy ----
{
	my $w = mk();
	$w->{c}->start;
	$w->{c}->set_paused(1);
	$w->{c}->set_paused(1);
	is_deeply([ map { $_->{cmd} } job($w)->cmds ], ['pause'], 'pause only once');
	ok($w->{c}->paused, 'paused');
	$w->{c}->set_paused(0);
	is_deeply([ map { $_->{cmd} } job($w)->cmds ], [ 'pause', 'resume' ], 'resume');
	$w->{c}->set_paused(1);
	job($w)->die_now(1);
	fire($w);
	is($w->{argv_paused}[-1], 1, 'restart while paused: argv gets paused');
	is_deeply([ job($w)->cmds ], [], 'restart while paused: no extra command');
	$w->{c}->configure(dev => '/dev/sr1', poll => 0);
	is_deeply((job($w)->cmds)[-1], { cmd => 'config', dev => '/dev/sr1', poll => 0 }, 'config command');
}

# ---- stop: quit, EOF, kill; no restart ----
{
	my $w = mk();
	$w->{c}->start;
	my @got;
	$w->{c}->request_toc('/dev/sr0', sub { push @got, [@_] });
	$w->{c}->stop;
	my $j = job($w);
	is((($j->cmds)[-1] // {})->{cmd}, 'quit', 'stop: quit');
	ok($j->{closed}, 'stop: stdin closed');
	is($j->{killed}, 1, 'stop: kill');
	is_deeply(\@got, [ [ undef, 'helper' ] ], 'stop: the request in progress gets an error');
	$j->die_now(143);
	is(fire($w), 0, 'no restart after stop');
	ok(!$w->{c}->running, 'stop: not running');
	$w->{c}->request_toc('/dev/sr0', sub { push @got, [@_] });
	is_deeply($got[-1], [ undef, 'helper' ], 'after stop: request -> helper');
}

# ---- pending_count: requests in progress (the Plugin waits with the eject while a TOC ioctl runs) ----
{
	my $w = mk();
	my $c = $w->{c};
	ok($c->can('pending_count'), 'pending_count exists');
	my $pc = sub { $c->can('pending_count') ? $c->pending_count : -1 };
	is($pc->(), 0, 'pending_count: 0 before a request');
	$c->start;
	$c->request_toc('/dev/sr0', sub { });
	$c->request_status('/dev/sr0', sub { });
	is($pc->(), 2, 'pending_count: two requests in progress');
	my @ids = map { $_->{id} } job($w)->cmds;
	job($w)->line({ ev => 'toc', id => $ids[0], toc => undef, err => 'no_disc' });
	is($pc->(), 1, 'pending_count: after an answer');
	fire($w, 45);
	is($pc->(), 0, 'pending_count: after the deadline');
	$c->request_toc('/dev/sr0', sub { });
	job($w)->die_now(1);
	is($pc->(), 0, 'pending_count: helper died -> 0');
	$c->request_toc('/dev/sr0', sub { });    # the helper is not running: 'helper' right away, nothing waits
	is($pc->(), 0, 'pending_count: a request without the helper does not wait');
}

# ---- an exception in a callback does not bring down the client ----
{
	my $w = mk();
	$w->{c}->start;
	$w->{c}->request_toc('/dev/sr0', sub { die "boom\n" });
	my $id = (job($w)->cmds)[-1]{id};
	job($w)->line({ ev => 'toc', id => $id, toc => undef, err => 'io' });
	ok((grep { $_->[1] =~ /boom/ } @{ $w->{logs} }), 'an exception in a callback is logged');
	ok($w->{c}->running, 'the client keeps running');
}

done_testing;
