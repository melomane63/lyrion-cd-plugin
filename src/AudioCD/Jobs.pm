package Plugins::AudioCD::Jobs;

# Starting low-priority external processes: fork into their own process group,
# stdout+stderr into a pipe that is read non-blocking (lines are split on both \n and \r),
# killing the whole group. Pure Perl; the LMS event loop is injected via set_io_backend().
#
# Backend: { add_read => sub($fh, $cb), remove_read => sub($fh),
#            timer => sub($seconds, $cb) -> $handle, cancel_timer => sub($handle) (optional) }
#   child => sub($pid, $cb->($wait_status)) (optional): an event loop that reaps children itself (the LMS EV
#   has a SIGCHLD handler so waitpid would return -1) reports the raw wait status; without it Jobs does waitpid.
# The default backend is a small select() loop run by run_loop_for_tests().

use strict;
use warnings;
use utf8;

use POSIX ();
use Fcntl qw(F_GETFL F_SETFL O_NONBLOCK);
use Encode ();
use Time::HiRes ();
use Plugins::AudioCD::Tools;

my %JOBS;    # pid => $job (live jobs)
my $BACKEND;

# ---------- command ----------

sub low_prio {
	my (@argv) = @_;
	my @prefix = ('nice', '-n', '10');
	push @prefix, 'ionice', '-c3' if defined Plugins::AudioCD::Tools::find('ionice');
	return (@prefix, @argv);
}

sub shell_quote {
	my ($s) = @_;
	$s = '' unless defined $s;
	$s =~ s/'/'\\''/g;
	return "'$s'";
}

# Runs "a | b" without a shell and exits like bash with pipefail: the status of the last stage that failed
# (128 + signal for a stage killed by a signal), 0 when both succeed. Arguments: count of a's argv, a's argv, b's argv.
my $PIPE_WRAPPER = <<'PERL';
my $n = shift @ARGV;
my @a = splice(@ARGV, 0, $n);
my @b = @ARGV;
pipe(my $r, my $w) or die "pipe: $!\n";
my $pa = fork() // die "fork: $!\n";
if (!$pa) { close $r; open(STDOUT, '>&', $w) or die "dup: $!\n"; close $w; exec { $a[0] } @a; die "exec $a[0]: $!\n" }
my $pb = fork() // die "fork: $!\n";
if (!$pb) { close $w; open(STDIN, '<&', $r) or die "dup: $!\n"; close $r; exec { $b[0] } @b; die "exec $b[0]: $!\n" }
close $r; close $w;
my $rc = 0;
for my $p ($pa, $pb) {
	waitpid($p, 0);
	my $c = ($? & 127) ? 128 + ($? & 127) : $? >> 8;
	$rc = $c if $c;
}
exit $rc;
PERL

# pipeline(\@a, \@b) -> argv that runs a | b and returns an error also when the first stage fails (no bash needed)
sub pipeline {
	my ($a, $b) = @_;
	return ($^X, '-e', $PIPE_WRAPPER, scalar(@$a), @$a, @$b);
}

# ---------- backend ----------

sub set_io_backend {
	my ($b) = @_;
	$BACKEND = $b;
	return;
}

sub _backend { $BACKEND ||= _default_backend() }

my (%T_READ, @T_TIMERS, $T_SEQ);

sub _default_backend {
	return {
		add_read    => sub { my ($fh, $cb) = @_; $T_READ{ fileno $fh } = [ $fh, $cb ] },
		remove_read => sub { my ($fh) = @_; my $n = fileno $fh; delete $T_READ{$n} if defined $n },
		timer       => sub {
			my ($secs, $cb) = @_;
			my $t = { id => ++$T_SEQ, due => Time::HiRes::time() + $secs, cb => $cb };
			push @T_TIMERS, $t;
			return $t;
		},
		cancel_timer => sub { my ($t) = @_; @T_TIMERS = grep { $_ != $t } @T_TIMERS },
	};
}

sub _run_once {
	my ($max) = @_;
	my $now  = Time::HiRes::time();
	my $wait = $max;
	for my $t (@T_TIMERS) {
		my $d = $t->{due} - $now;
		$d = 0 if $d < 0;
		$wait = $d if $d < $wait;
	}
	my $rin = '';
	vec($rin, $_, 1) = 1 for keys %T_READ;
	if ($rin ne '') {
		my $n = select(my $rout = $rin, undef, undef, $wait);
		if ($n && $n > 0) {
			for my $fn (keys %T_READ) {
				next unless vec($rout, $fn, 1);
				my $e = $T_READ{$fn} or next;
				$e->[1]->($e->[0]);
			}
		}
	}
	else {
		Time::HiRes::sleep($wait) if $wait > 0;
	}
	$now = Time::HiRes::time();
	my @due = grep { $_->{due} <= $now } @T_TIMERS;
	@T_TIMERS = grep { $_->{due} > $now } @T_TIMERS;
	$_->{cb}->() for @due;
	return;
}

# Pumps reads and timers until all jobs finish or $timeout expires. Returns 1 if all are finished.
sub run_loop_for_tests {
	my ($timeout) = @_;
	$timeout = 10 unless defined $timeout;
	my $deadline = Time::HiRes::time() + $timeout;
	while (%JOBS) {
		my $left = $deadline - Time::HiRes::time();
		return 0 if $left <= 0;
		_run_once($left < 0.1 ? $left : 0.1);
	}
	return 1;
}

# ---------- jobs ----------

# spawn(argv => [...], on_line => sub($line), on_exit => sub($status), cwd => $dir, umask => 022,
#       stdin => 'pipe') -> $job
# $status is the exit code, 128+signal if the process was killed by a signal, and 255 if the status cannot
# be found out (waitpid returned -1, for example ECHILD because of SIGCHLD=IGNORE).
# stdin => 'pipe': the child's stdin is a pipe written with $job->write_stdin($text) (non-blocking,
# the rest is buffered), $job->close_stdin sends EOF; without it stdin is /dev/null.
sub spawn {
	my ($class, %a) = @_;
	my @argv = @{ $a{argv} || [] };
	die "Jobs->spawn: argv is empty\n" unless @argv;
	for (@argv) {
		$_ = '' unless defined $_;
		utf8::encode($_) if utf8::is_utf8($_);    # otherwise exec would downgrade characters < 256 to latin-1
		s/\0//g;                                  # a NUL would silently cut the argument in exec
	}
	my $be = _backend();

	STDOUT->flush;    # so the child does not duplicate an unflushed buffer
	STDERR->flush;
	pipe(my $rd, my $wr) or die "pipe: $!\n";
	my ($in_r, $in_w);
	if (($a{stdin} // '') eq 'pipe') {
		pipe($in_r, $in_w) or die "pipe: $!\n";    # Perl sets FD_CLOEXEC: other jobs do not inherit it
	}
	my $pid = fork();
	die "fork: $!\n" unless defined $pid;

	if (!$pid) {
		# child: own group, stdin /dev/null (or pipe), stdout+stderr into the pipe
		eval {
			POSIX::setpgid(0, 0);
			$SIG{PIPE} = 'DEFAULT';    # LMS may ignore them, and ignoring is inherited through exec
			$SIG{CHLD} = 'DEFAULT';
			# LMS ties STDOUT/STDERR to its logger (tie without OPEN): open on them would fail
			for my $h (\*STDIN, \*STDOUT, \*STDERR) { untie *$h if tied *$h }
			close $rd;
			if ($in_r) {
				close $in_w;
				open(STDIN, '<&', $in_r) or die "dup stdin: $!\n";
				close $in_r;
			}
			else {
				open(STDIN, '<', '/dev/null');
			}
			open(STDOUT, '>&', $wr) or die "dup stdout: $!\n";
			open(STDERR, '>&', $wr) or die "dup stderr: $!\n";
			close $wr;
			chdir $a{cwd} or die "chdir: $!\n" if defined $a{cwd};
			umask($a{umask}) if defined $a{umask};
			exec { $argv[0] } @argv;
			die "exec $argv[0]: $!\n";
		};
		print STDERR $@ if $@;
		POSIX::_exit(127);
	}

	POSIX::setpgid($pid, $pid);    # race with the child: a kill right after spawn must hit the group
	close $wr;
	my $fl = fcntl($rd, F_GETFL, 0);
	fcntl($rd, F_SETFL, $fl | O_NONBLOCK) if defined $fl;

	my $job = bless {
		pid     => $pid,
		fh      => $rd,
		buf     => '',
		on_line => $a{on_line},
		on_exit => $a{on_exit},
		eof     => 0,
		done    => 0,
		wbuf    => '',
	}, $class;
	if ($in_w) {
		close $in_r;
		my $wfl = fcntl($in_w, F_GETFL, 0);
		fcntl($in_w, F_SETFL, $wfl | O_NONBLOCK) if defined $wfl;
		$job->{in} = $in_w;
	}
	$JOBS{$pid} = $job;
	$be->{add_read}->($rd, sub { $job->_on_readable });
	if ($be->{child}) {
		$job->{child_watch} = 1;
		$be->{child}->($pid, sub { $job->_on_child($_[0]) });
	}
	return $job;
}

sub pid { $_[0]{pid} }

# ---------- stdin (spawn sa stdin => 'pipe') ----------

use constant STDIN_BUF_MAX => 64 * 1024;    # bytes waiting in the buffer (beyond the pipe)

# write_stdin($text) -> 1 if accepted, 0 if there is no pipe (closed, child dead, without stdin => 'pipe').
# Never blocks: what does not fit into the pipe waits in the buffer and is sent by a timer. The buffer is limited
# (STDIN_BUF_MAX): a child that does not read (stuck) gets EOF instead of LMS memory growing.
sub write_stdin {
	my ($self, $data) = @_;
	return 0 unless $self->{in} && !$self->{in_closing} && !$self->{done};
	$data = '' unless defined $data;
	utf8::encode($data) if utf8::is_utf8($data);
	$self->{wbuf} .= $data;
	$self->_flush_stdin;
	if ($self->{in} && length $self->{wbuf} > STDIN_BUF_MAX) {
		warn "Jobs: stdin pid $self->{pid} is not reading (buffer " . length($self->{wbuf}) . " B); closing the pipe\n";
		$self->_close_in;
		return 0;
	}
	return $self->{in} ? 1 : 0;
}

# EOF for the child when the buffer is drained.
sub close_stdin {
	my ($self) = @_;
	return unless $self->{in};
	$self->{in_closing} = 1;
	$self->_flush_stdin;
	return;
}

sub _flush_stdin {
	my ($self) = @_;
	my $fh = $self->{in} or return;
	local $SIG{PIPE} = 'IGNORE';    # child died: EPIPE instead of a SIGPIPE that would bring LMS down
	while (length $self->{wbuf}) {
		my $n = syswrite($fh, $self->{wbuf});
		if (!defined $n) {
			next if $!{EINTR};
			if ($!{EAGAIN} || $!{EWOULDBLOCK}) {
				$self->{flush_timer} ||= _backend()->{timer}->(0.05, sub {
					delete $self->{flush_timer};
					$self->_flush_stdin;
				});
				return;
			}
			$self->_close_in;
			return;
		}
		substr($self->{wbuf}, 0, $n, '');
	}
	$self->_close_in if $self->{in_closing};
	return;
}

sub _close_in {
	my ($self) = @_;
	my $t = delete $self->{flush_timer};
	my $be = _backend();
	$be->{cancel_timer}->($t) if $t && $be->{cancel_timer};
	my $fh = delete $self->{in} or return;
	close $fh;
	$self->{wbuf} = '';
	return;
}

sub _emit {
	my ($self, $line) = @_;
	return unless length $line && $self->{on_line};
	eval { $self->{on_line}->(Encode::decode('UTF-8', $line)); 1 } or warn "Jobs on_line: $@";
	return;
}

sub _on_readable {
	my ($self) = @_;
	return if $self->{eof};
	while (1) {
		my $n = sysread($self->{fh}, my $chunk, 65536);
		if (!defined $n) {
			last if $!{EAGAIN} || $!{EWOULDBLOCK};
			next if $!{EINTR};
			$self->_on_eof;
			return;
		}
		if ($n == 0) {
			$self->_on_eof;
			return;
		}
		$self->{buf} .= $chunk;
		while ($self->{buf} =~ s/\A([^\r\n]*)[\r\n]//) {
			$self->_emit($1);
		}
	}
	return;
}

sub _on_eof {
	my ($self) = @_;
	return if $self->{eof}++;
	_backend()->{remove_read}->($self->{fh});
	close $self->{fh};
	$self->_emit(delete $self->{buf});
	$self->{buf} = '';
	$self->_try_reap;
	return;
}

# Status from the child hook; the job finishes when the output has also been read to the end (EOF).
sub _on_child {
	my ($self, $raw) = @_;
	return if $self->{done};
	$self->{exit_raw} = defined $raw ? $raw : -1;
	$self->_try_reap if $self->{eof};
	return;
}

# A pipe EOF does not mean the process is done (it can close stdout and go on): we check with a timer
sub _try_reap {
	my ($self) = @_;
	return if $self->{done};
	if ($self->{child_watch}) {
		$self->_finish($self->{exit_raw} < 0 ? 255 : _status($self->{exit_raw})) if defined $self->{exit_raw};
		return;    # the status arrives from the child hook
	}
	my $r = waitpid($self->{pid}, POSIX::WNOHANG());
	if ($r == $self->{pid}) {
		$self->_finish(_status($?));
	}
	elsif ($r == -1) {
		$self->_finish(255);    # status unknown: must not pass as success
	}
	else {
		$self->{reap_timer} = _backend()->{timer}->(0.05, sub { $self->_try_reap });
	}
	return;
}

sub _status {
	my ($st) = @_;
	return 128 + ($st & 127) if $st & 127;
	return $st >> 8;
}

sub _cancel_timers {
	my ($self) = @_;
	my $be = _backend();
	for my $k (qw(kill_timer reap_timer)) {
		my $t = delete $self->{$k};
		$be->{cancel_timer}->($t) if $t && $be->{cancel_timer};
	}
	return;
}

sub _finish {
	my ($self, $status) = @_;
	return if $self->{done}++;
	$self->_cancel_timers;
	$self->_close_in;
	delete $JOBS{ $self->{pid} };
	my $cb = delete $self->{on_exit};
	if ($cb) { eval { $cb->($status); 1 } or warn "Jobs on_exit: $@" }
	return;
}

sub is_running { !$_[0]{done} }

# SIGTERM to the group, SIGKILL after 5 s
sub kill {
	my ($self) = @_;
	return if $self->{done} || $self->{killed}++;
	CORE::kill('TERM', -$self->{pid});
	$self->{kill_timer} = _backend()->{timer}->(5, sub {
		delete $self->{kill_timer};
		CORE::kill('KILL', -$self->{pid}) unless $self->{done};
	});
	return;
}

# Reap as many children as possible ($alive shrinks), for at most $secs; never a blocking waitpid.
sub _reap_some {
	my ($alive, $secs) = @_;
	my $deadline = Time::HiRes::time() + $secs;
	while (@$alive && Time::HiRes::time() < $deadline) {
		@$alive = grep { my $r = waitpid($_->{pid}, POSIX::WNOHANG()); !($r == $_->{pid} || $r == -1) } @$alive;
		Time::HiRes::sleep(0.02) if @$alive;
	}
	return;
}

# For shutdownPlugin: kill all groups, clean them up without calling callbacks. Limited to ~2 s
# (a process in D state on a bad disk must not hang the LMS shutdown).
sub kill_all {
	my @jobs = values %JOBS;
	return unless @jobs;
	my $be = _backend();
	for my $j (@jobs) {
		$j->{on_line} = $j->{on_exit} = undef;
		CORE::kill('TERM', -$j->{pid});
	}
	my @alive = @jobs;
	_reap_some(\@alive, 1);
	# SIGKILL to ALL groups (ESRCH is ignored), even when the leader is gone: a grandchild that ignores TERM would stay an orphan
	CORE::kill('KILL', -$_->{pid}) for @jobs;
	_reap_some(\@alive, 1);
	warn sprintf("Jobs::kill_all: pids not reaped: %s\n", join(',', map { $_->{pid} } @alive)) if @alive;
	for my $j (@jobs) {
		unless ($j->{eof}) {
			$be->{remove_read}->($j->{fh});
			close $j->{fh};
		}
		$j->{eof} = $j->{done} = 1;
		$j->_cancel_timers;
		$j->_close_in;
		delete $JOBS{ $j->{pid} };
	}
	return;
}

sub running_count { scalar keys %JOBS }

1;
