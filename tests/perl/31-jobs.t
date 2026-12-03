use strict;
use warnings;
use utf8;
use Test::More;
use POSIX ();
use Time::HiRes ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Jobs') }

my $J = 'Plugins::AudioCD::Jobs';
my @LEFTOVER;    # pids that END must kill if a test fails

END { kill 'KILL', @LEFTOVER if @LEFTOVER }

# ---- low_prio ----
my @lp = $J->can('low_prio')->('cyanrip', '-d', '/dev/cdrom');
if (Plugins::AudioCD::Tools::find('ionice')) {
	is_deeply(\@lp, [qw(nice -n 10 ionice -c3 cyanrip -d /dev/cdrom)], 'low_prio sa ionice');
}
else {
	is_deeply(\@lp, [qw(nice -n 10 cyanrip -d /dev/cdrom)], 'low_prio without ionice');
}

# ---- shell_quote / pipeline ----
is($J->can('shell_quote')->("it's"), q{'it'\''s'}, 'shell_quote apostrophe');
is($J->can('shell_quote')->(''), "''", 'shell_quote empty');

my @pl = $J->can('pipeline')->(['printf', '%s\n', 'Dvořák é "x" $HOME'], ['cat']);
is($pl[0], $^X, 'pipeline runs perl, not bash');
is($pl[1], '-e', 'pipeline -e');
is($pl[3], 3, 'pipeline: argv count of the first stage');
ok(!grep({ /bash/ } @pl), 'pipeline: no bash anywhere');

sub run_job {
	my (%a) = @_;
	my (@lines, $status);
	my $job = $J->spawn(%a, on_line => sub { push @lines, $_[0] }, on_exit => sub { $status = $_[0] });
	push @LEFTOVER, $job->pid;
	ok($J->can('run_loop_for_tests')->(10), 'job finished in time') or diag 'timeout';
	@LEFTOVER = grep { $_ != $job->pid } @LEFTOVER;
	return (\@lines, $status, $job);
}

# a non-ASCII argument passes through the pipeline intact
{
	my ($lines, $status) = run_job(argv => \@pl);
	is_deeply($lines, ['Dvořák é "x" $HOME'], 'pipeline: non-ASCII and metacharacters intact');
	is($status, 0, 'pipeline status 0');
}

# pipefail: a failing first stage gives a non-zero status
{
	my (undef, $status) = run_job(argv => [ $J->can('pipeline')->(['sh', '-c', 'echo x; exit 4'], ['cat']) ]);
	is($status, 4, 'pipefail: status of the first stage');
}

# the last failing stage wins (like pipefail), and a failing second stage counts too
{
	my (undef, $status) = run_job(argv => [ $J->can('pipeline')->(['sh', '-c', 'exit 4'], ['sh', '-c', 'cat >/dev/null; exit 5']) ]);
	is($status, 5, 'pipefail: status of the last failing stage');
	(undef, $status) = run_job(argv => [ $J->can('pipeline')->(['true'], ['sh', '-c', 'exit 6']) ]);
	is($status, 6, 'pipefail: status of the second stage');
	(undef, $status) = run_job(argv => [ $J->can('pipeline')->(['/nonexistent/prog'], ['cat']) ]);
	isnt($status, 0, 'pipeline: a missing program is an error');
}

# ---- spawn: \r splits lines, status 3 ----
{
	my ($lines, $status) = run_job(argv => ['sh', '-c', q{printf 'a\rb\nc\n'; exit 3}]);
	is_deeply($lines, [qw(a b c)], 'lines split on \\r and \\n');
	is($status, 3, 'exit code 3');
}

# last line without a newline; stderr is captured; \r\n gives no empty lines
{
	my ($lines, $status) = run_job(argv => ['sh', '-c', q{echo err >&2; printf 'x\r\ny'}]);
	is_deeply([ sort @$lines ], [qw(err x y)], 'stderr and the last line without \\n');
	is($status, 0, 'status 0');
}

# failed exec -> 127
{
	my ($lines, $status) = run_job(argv => ['/no/such/tool']);
	is($status, 127, 'a failed exec gives 127');
	ok(scalar(@$lines), 'the error message arrived as a line');
}

# cwd i umask
{
	my ($lines) = run_job(argv => ['sh', '-c', 'pwd; umask; touch f$$; ls -l f$$ | cut -c1-10; rm -f f$$'], cwd => '/tmp', umask => 022);
	is($lines->[0], '/tmp', 'cwd');
	is($lines->[1], '0022', 'umask');
	is($lines->[2], '-rw-r--r--', 'file 0644 under umask 022');
}

# no zombies: after the end waitpid does not find the child
{
	my ($lines, $status, $job) = run_job(argv => ['true']);
	is(waitpid($job->pid, POSIX::WNOHANG()), -1, 'the child is reaped (no zombie)');
	is($J->can('running_count')->(), 0, 'no live jobs');
}

# ---- kill: the process and the grandchild disappear in <= 6 s ----
sub _zombie {
	my $p = shift;
	open my $fh, '<', "/proc/$p/stat" or return 0;
	my $s = <$fh>;
	return $s =~ /\) Z /;
}
sub alive { my $p = shift; return kill(0, $p) && !_zombie($p) }

{
	my ($grandchild, $status);
	my $job = $J->spawn(
		argv    => ['sh', '-c', 'sleep 60 & echo $!; wait'],
		on_line => sub { $grandchild //= $_[0] },
		on_exit => sub { $status = $_[0] },
	);
	push @LEFTOVER, $job->pid;
	my $t0 = time;
	$J->can('run_loop_for_tests')->(0.5);    # so the grandchild gets to report its pid
	ok($grandchild && $grandchild =~ /^\d+$/, 'grandchild reported its pid') or diag "got: " . ($grandchild // 'nothing');
	push @LEFTOVER, $grandchild if $grandchild;
	ok($job->is_running, 'the job is still running');
	$job->kill;
	ok($J->can('run_loop_for_tests')->(6), 'kill: the job finished within 6 s');
	ok(time - $t0 <= 7, 'kill is fast');
	is($status, 128 + 15, 'status 143 (SIGTERM)');
	my $gone = 0;
	for (1 .. 20) { if (!alive($grandchild)) { $gone = 1; last } select(undef, undef, undef, 0.1) }
	ok($gone, 'grandchild (sleep 60) gone');
	@LEFTOVER = ();
}

# kill: a process that ignores TERM gets SIGKILL after 5 s
{
	my $status;
	my $job = $J->spawn(argv => ['sh', '-c', q{trap '' TERM; while :; do sleep 1; done}], on_exit => sub { $status = $_[0] });
	push @LEFTOVER, $job->pid;
	$J->can('run_loop_for_tests')->(0.3);
	my $t0 = time;
	$job->kill;
	ok($J->can('run_loop_for_tests')->(8), 'kill of an ignored TERM finished');
	ok(time - $t0 >= 4, 'SIGKILL only after ~5 s');
	is($status, 128 + 9, 'status 137 (SIGKILL)');
	@LEFTOVER = ();
}

# ---- kill_all ----
{
	my @jobs = map { $J->spawn(argv => ['sh', '-c', 'sleep 60 & wait']) } 1 .. 3;
	push @LEFTOVER, map { $_->pid } @jobs;
	is($J->can('running_count')->(), 3, '3 live jobs');
	$J->can('kill_all')->();
	is($J->can('running_count')->(), 0, 'kill_all: no live jobs');
	for my $j (@jobs) {
		is(waitpid($j->pid, POSIX::WNOHANG()), -1, 'kill_all: child reaped');
		ok(!kill(0, -$j->pid), 'kill_all: group gone');
	}
	@LEFTOVER = ();
}

# kill_all: a grandchild that ignores TERM must not stay an orphan (SIGKILL to all groups)
{
	my $gc;
	my $job = $J->spawn(
		argv    => ['sh', '-c', q{(trap '' TERM; exec sleep 60) & echo $!; wait}],
		on_line => sub { $gc //= $_[0] },
	);
	push @LEFTOVER, $job->pid;
	$J->can('run_loop_for_tests')->(0.5);
	ok($gc && $gc =~ /^\d+$/, 'grandchild (ignores TERM) reported its pid');
	push @LEFTOVER, $gc if $gc;
	my $t0 = time;
	$J->can('kill_all')->();
	ok(time - $t0 <= 4, 'kill_all limited in time');
	my $gone = 0;
	for (1 .. 20) { if (!alive($gc)) { $gone = 1; last } select(undef, undef, undef, 0.1) }
	ok($gone, 'kill_all: the grandchild that ignores TERM is killed');
	@LEFTOVER = ();
}

# waitpid -1 (SIGCHLD=IGNORE) is not a success: status 255
{
	local $SIG{CHLD} = 'IGNORE';
	my (undef, $status) = run_job(argv => ['true']);
	is($status, 255, 'an unknown status is 255, not 0');
}

# the child gets the default SIGPIPE even though the parent ignores it: yes | head -n1 -> yes dies of SIGPIPE (141)
{
	local $SIG{PIPE} = 'IGNORE';
	my ($lines, $status) = run_job(argv => [ $J->can('pipeline')->(['yes'], ['head', '-n', '1']) ]);
	is_deeply($lines, ['y'], 'pipeline yes | head');
	is($status, 141, 'default SIGPIPE in the child (pipefail gives 141)');
}

# an exception in a callback does not leave the job stuck in %JOBS
{
	my @warn;
	local $SIG{__WARN__} = sub { push @warn, @_ };
	my $exited;
	my $job = $J->spawn(
		argv    => ['sh', '-c', 'echo a; echo b'],
		on_line => sub { die "on_line boom\n" },
		on_exit => sub { $exited = $_[0]; die "on_exit boom\n" },
	);
	push @LEFTOVER, $job->pid;
	ok($J->can('run_loop_for_tests')->(5), 'a callback that throws does not leave the job stuck');
	is($exited, 0, 'on_exit called anyway');
	is($J->can('running_count')->(), 0, 'no live jobs');
	is(waitpid($job->pid, POSIX::WNOHANG()), -1, 'child reaped despite the exceptions');
	ok((grep { /on_line boom/ } @warn) && (grep { /on_exit boom/ } @warn), 'exceptions reported with a warning');
	@LEFTOVER = ();
}

# a NUL in an argument is removed, it does not cut the argument
{
	my ($lines) = run_job(argv => ['printf', "%s\n", "ab\0cd"]);
	is_deeply($lines, ['abcd'], 'NUL dropped from the argument');
}

# pipeline: apostrophe, backtick, $(...), newline in an argument
{
	for my $arg ("it's", 'a`echo X`b', 'a$(echo X)b', "l1\nl2", q{"dq" \\ $HOME ; | &}) {
		my ($lines, $status) = run_job(argv => [ $J->can('pipeline')->(['printf', '%s', $arg], ['cat']) ]);
		is(join("\n", @$lines), join("\n", grep { length } split /[\r\n]/, $arg), "pipeline intact: " . ($arg =~ s/\n/\\n/gr));
		is($status, 0, 'pipeline status 0');
	}
}

# ---- injecting a backend ----
{
	my (@added, @removed, @timers);
	my $orig = $J->can('_backend')->();
	$J->can('set_io_backend')->({
		add_read     => sub { push @added, $_[0]; $orig->{add_read}->(@_) },
		remove_read  => sub { push @removed, $_[0]; $orig->{remove_read}->(@_) },
		timer        => sub { push @timers, $_[0]; $orig->{timer}->(@_) },
		cancel_timer => $orig->{cancel_timer},
	});
	my ($lines) = run_job(argv => ['echo', 'hi']);
	is_deeply($lines, ['hi'], 'jobs run through the injected backend');
	is(scalar @added, 1, 'add_read called');
	is(scalar @removed, 1, 'remove_read called');
	$J->can('set_io_backend')->($orig);
}

# ---- stdin => 'pipe': writing to the child's stdin (non-blocking) ----
{
	my (@lines, $status);
	my $job = $J->spawn(argv => ['cat'], stdin => 'pipe', on_line => sub { push @lines, $_[0] }, on_exit => sub { $status = $_[0] });
	push @LEFTOVER, $job->pid;
	ok($job->write_stdin("first\n"), 'write_stdin accepts a message');
	ok($job->write_stdin("Dvořák\n"), 'write_stdin: characters are sent as UTF-8');
	$J->can('_run_once')->(0.2) for 1 .. 3;
	ok($job->is_running, 'cat waits for more input (stdin open)');
	is_deeply(\@lines, [ 'first', 'Dvořák' ], 'the child gets the lines from stdin');
	$job->close_stdin;
	ok($J->can('run_loop_for_tests')->(5), 'close_stdin: the child gets EOF and exits');
	is($status, 0, 'cat status 0');
	ok(!$job->write_stdin("late\n"), 'write_stdin after exit returns 0');
	@LEFTOVER = ();
}
{
	# more than the pipe capacity (64 KB): the rest (up to 64 KB) is buffered and sent when the child reads;
	# close_stdin waits for it to drain
	my (@lines, $status);
	my $job = $J->spawn(argv => ['sh', '-c', 'sleep 0.3; wc -c'], stdin => 'pipe',
		on_line => sub { push @lines, $_[0] }, on_exit => sub { $status = $_[0] });
	push @LEFTOVER, $job->pid;
	my $t0 = Time::HiRes::time();
	ok($job->write_stdin('x' x 100_000), 'a write larger than the pipe accepted (the rest in the buffer)');
	ok(Time::HiRes::time() - $t0 < 0.2, 'a large write does not block');
	$job->close_stdin;
	ok($J->can('run_loop_for_tests')->(10), 'large write: the child finished');
	is(($lines[0] // '') =~ s/\s+//gr, '100000', 'all bytes arrived');
	@LEFTOVER = ();
}
{
	# the buffer is limited (64 KB): a child that does not read -> the write returns 0, the pipe is closed, a warning
	my @warn;
	local $SIG{__WARN__} = sub { push @warn, @_ };
	my $status;
	my $job = $J->spawn(argv => ['sh', '-c', 'sleep 0.5; cat >/dev/null'], stdin => 'pipe', on_exit => sub { $status = $_[0] });
	push @LEFTOVER, $job->pid;
	ok(!$job->write_stdin('x' x 300_000), 'over the buffer limit: write_stdin returns 0');
	like("@warn", qr/stdin/, 'over the buffer limit: warning');
	ok(!$job->write_stdin("x\n"), 'pipe closed: further writes return 0');
	ok($J->can('run_loop_for_tests')->(5), 'the child gets EOF and finishes');
	is($status, 0, 'the child finished normally');
	@LEFTOVER = ();
}
{
	# the child closed stdin and is still alive (not reaped): the write gets EPIPE, not a SIGPIPE that would bring down the parent
	local $SIG{PIPE} = 'DEFAULT';
	my @lines;
	my $job = $J->spawn(argv => ['sh', '-c', 'exec <&-; echo closed; sleep 5'], stdin => 'pipe', on_line => sub { push @lines, $_[0] });
	push @LEFTOVER, $job->pid;
	my $t0 = time;
	$J->can('_run_once')->(0.1) while !@lines && time - $t0 < 5;
	is_deeply(\@lines, ['closed'], 'the child closed stdin');
	ok($job->is_running, 'the child is still alive (not reaped)');
	ok(!$job->write_stdin("x\n"), 'write into a closed pipe: 0 (EPIPE), the parent lives');
	ok(!$job->write_stdin("y\n"), 'after EPIPE the pipe is closed');
	$job->kill;
	ok($J->can('run_loop_for_tests')->(7), 'child killed');
	# without a stdin pipe: stdin is /dev/null, write_stdin returns 0
	my ($lines, $status, $j2) = run_job(argv => ['cat']);
	is($status, 0, 'without a pipe: cat gets EOF right away (/dev/null)');
	ok(!$j2->write_stdin("x\n"), 'without a pipe: write_stdin returns 0');
	@LEFTOVER = ();
}
{
	# kill_all closes the stdin pipe too
	my $job = $J->spawn(argv => ['cat'], stdin => 'pipe');
	push @LEFTOVER, $job->pid;
	$J->can('kill_all')->();
	ok(!$job->write_stdin("x\n"), 'after kill_all: write_stdin returns 0');
	is($J->can('running_count')->(), 0, 'kill_all: no live jobs');
	@LEFTOVER = ();
}

# ---- LMS ties STDOUT/STDERR to its logger (Slim::Utils::Log::Trapper without OPEN) ----
{
	package TiedNoOpen;
	sub TIEHANDLE { bless {}, shift }
	sub PRINT { 1 }
	sub PRINTF { 1 }
	package main;
	tie *STDERR, 'TiedNoOpen';
	tie *STDOUT, 'TiedNoOpen';
	my ($lines, $status) = run_job(argv => ['sh', '-c', 'echo out; echo err >&2']);
	untie *STDOUT;
	untie *STDERR;
	is($status, 0, 'tied STDERR/STDOUT: the child runs (status 0)');
	is_deeply([ sort @$lines ], [ 'err', 'out' ], 'tied STDERR/STDOUT: the output reaches the pipe');
}

# ---- backend with a child hook (LMS/EV reaps children itself, waitpid would give -1) ----
{
	my $orig = $J->can('_backend')->();
	my @watch;
	$J->can('set_io_backend')->({ %$orig, child => sub { push @watch, [@_]; return 'h' } });
	my ($status, @lines);
	my $job = $J->spawn(argv => ['sh', '-c', 'echo x; exit 3'], on_line => sub { push @lines, $_[0] }, on_exit => sub { $status = $_[0] });
	is(scalar @watch, 1, 'child hook called once');
	is($watch[0][0], $job->pid, 'child hook gets the pid');
	# EOF arrives, but without a status from the hook the job is not done yet
	my $t0 = time;
	$J->can('_run_once')->(0.1) while !grep({ $_ eq 'x' } @lines) && time - $t0 < 5;
	$J->can('_run_once')->(0.2) for 1 .. 3;
	ok($job->is_running, 'after EOF it waits for the status from the child hook');
	ok(!defined $status, 'on_exit not called yet');
	# "EV" reaps the child and reports the raw wait status
	waitpid($job->pid, 0);
	$watch[0][1]->($?);
	is($status, 3, 'status from the child hook');
	ok(!$job->is_running, 'job done');
	is_deeply(\@lines, ['x'], 'output read');

	# the status arrives before EOF: the job finishes only at EOF (all output read)
	@watch = ();
	my @l2;
	my $st2;
	my $j2 = $J->spawn(argv => ['sh', '-c', 'echo y; exit 0'], on_line => sub { push @l2, $_[0] }, on_exit => sub { $st2 = $_[0] });
	waitpid($j2->pid, 0);
	$watch[0][1]->($?);
	ok(!defined $st2, 'status before EOF: the output is still being read');
	ok($J->can('run_loop_for_tests')->(5), 'the job finished after EOF');
	is($st2, 0, 'status 0');
	is_deeply(\@l2, ['y'], 'output before the end');
	$J->can('set_io_backend')->($orig);
}

done_testing;
