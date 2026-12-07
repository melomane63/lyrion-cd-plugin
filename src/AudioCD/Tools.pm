package Plugins::AudioCD::Tools;

# Finding external tools (cyanrip, flac, ...). Pure Perl, no Slim dependencies.
# Order: /usr/bin, /bin, then PATH. Non-executable files and directories are skipped.

use strict;
use warnings;
use utf8;

use Cwd ();
use File::Basename ();
use POSIX ();
use Time::HiRes ();

our %PACKAGE = (
	'cyanrip'     => 'cyanrip',
	'cd-paranoia' => 'cd-paranoia',
	'flac'        => 'flac',
	'cd-info'     => 'libcdio-utils',
	'eject'       => 'eject',
);

sub default_dirs {
	my @dirs = ('/usr/bin', '/bin');
	push @dirs, grep { length } split /:/, ($ENV{PATH} // '');
	my %seen;
	return grep { !$seen{$_}++ } @dirs;
}

# find($name, dirs => [...]) -> $path | undef
sub find {
	my ($name, %opt) = @_;
	return undef unless defined $name && length $name && $name !~ m{/};
	my @dirs = $opt{dirs} ? @{ $opt{dirs} } : default_dirs();
	for my $dir (@dirs) {
		my $p = "$dir/$name";
		return $p if -f $p && -x _;
	}
	return undef;
}

# is_busybox($path) -> 1 when the path is busybox or a link to it (its applets lack options such as eject -x)
sub is_busybox {
	my ($p) = @_;
	return 0 unless defined $p && length $p;
	my $real = Cwd::abs_path($p) // $p;
	return File::Basename::basename($real) =~ /\Abusybox/ ? 1 : 0;
}

# find_full($name, dirs => [...]) -> the first match that is not busybox | undef
# By default also looks in /usr/local/bin and /usr/local/sbin (piCorePlayer extensions such as util-linux),
# which the LMS PATH may lack.
sub find_full {
	my ($name, %opt) = @_;
	my @dirs = $opt{dirs} ? @{ $opt{dirs} } : (default_dirs(), '/usr/local/bin', '/usr/local/sbin');
	my %seen;
	for my $dir (grep { !$seen{$_}++ } @dirs) {
		my $p = find($name, dirs => [$dir]);
		return $p if defined $p && !is_busybox($p);
	}
	return undef;
}

# df_free($dir, df => $path, timeout => $s) -> free bytes | undef (unknown)
# df -Pk without a shell. Reading has a deadline (DF_TIMEOUT s by default): df on a dead network mount
# hangs (even in D state, when not even kill stops it), and it is called from the LMS loop. After the deadline the child is
# killed, the pipe is closed without waiting for the process (no waitpid that would block) and undef is returned.
use constant DF_TIMEOUT => 5;

sub df_free {
	my ($dir, %o) = @_;
	return undef unless defined $dir && length $dir;
	my $df = $o{df} || find('df') || 'df';
	my $limit = $o{timeout} || DF_TIMEOUT;
	pipe(my $r, my $w) or return undef;
	my $pid = fork;
	unless (defined $pid) { close $r; close $w; return undef }
	if (!$pid) {
		# the child must never leave this block (in LMS it would continue as a copy of the server)
		eval {
			close $r;
			untie *STDOUT if tied *STDOUT;
			untie *STDERR if tied *STDERR;    # LMS ties STDERR to the logger (tie without OPEN)
			open(STDOUT, '>&', $w) or die;
			open(STDERR, '>', '/dev/null');
			local $ENV{LC_ALL} = 'C';
			exec { $df } $df, '-Pk', $dir;
		};
		POSIX::_exit(127);
	}
	close $w;
	my ($out, $deadline, $done) = ('', Time::HiRes::time() + $limit, 0);
	while (1) {
		my $left = $deadline - Time::HiRes::time();
		last if $left <= 0;
		my $rin = '';
		vec($rin, fileno($r), 1) = 1;
		my $n = select(my $rout = $rin, undef, undef, $left);
		next if $n < 0 && $!{EINTR};
		last if $n <= 0;
		my $got = sysread($r, my $buf, 4096);
		next if !defined $got && $!{EINTR};
		if (!$got) { $done = 1; last }
		$out .= $buf;
	}
	close $r;
	unless ($done) {
		kill 'KILL', $pid;
		waitpid($pid, POSIX::WNOHANG());
		return undef;
	}
	waitpid($pid, 0);    # df has closed its output, so it is already exiting (if EV has not reaped it already)
	my @lines = split /\n/, $out;
	return undef unless @lines >= 2;
	my @f = split ' ', $lines[1];
	return undef unless @f >= 4 && $f[3] =~ /^\d+\z/;
	return $f[3] * 1024;
}

# missing(@names) -> @names that are not found
sub missing {
	my (@names) = @_;
	return grep { !defined find($_) } @names;
}

1;
