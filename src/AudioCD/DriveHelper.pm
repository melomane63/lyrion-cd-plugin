package Plugins::AudioCD::DriveHelper;

# Helper process for the drive (audiocd-drive): ALL ioctls on the drive (CDROM_DRIVE_STATUS, TOC read,
# fallback CDROMEJECT) run here, never in the LMS process. Reading the TOC of a disc that is just spinning up can
# block for seconds (USB slim drive); this process blocks, and the LMS loop keeps running.
#
# Start (Plugin, via Jobs::spawn, nice 10 / ionice idle):
#   perl -I<plugins_root> -MPlugins::AudioCD::DriveHelper -e 'Plugins::AudioCD::DriveHelper::main()' \
#        -- --dev /dev/cdrom --poll 2 [--paused]
#
# Protocol: one JSON message per line (ASCII).
#   stdin (commands):  {"cmd":"pause"} {"cmd":"resume"} {"cmd":"config","dev":..,"poll":N}
#                     {"cmd":"toc","id":N[,"dev":..]} {"cmd":"status","id":N} {"cmd":"eject","id":N} {"cmd":"quit"}
#   stdout (events): {"ev":"status","code":N|null[,"err":..]}           polling: at start and on change
#                       {"ev":"status","id":N,"code":..[,"err":..]}       answer to status
#                       {"ev":"toc","id":N,"toc":{...}|null[,"err":..]}   answer to toc
#                       {"ev":"eject","id":N,"ok":0|1[,"err":..]}         answer to eject
#                       {"ev":"error","err":"bad_cmd"|"bad_json"}
# Pause (while another process reads the drive: cd-paranoia, cyanrip, cd-info, eject): no polling; after
# resume the status is sent again even without a change (a change during the job may have been missed). Poll 0:
# status only once at start, requests still work. The device is opened for each operation
# (O_RDONLY|O_NONBLOCK) and closed right away. EOF on stdin (LMS stopped or crashed) stops the helper.

use strict;
use warnings;
use utf8;

use JSON::PP ();
use Time::HiRes ();

my $JSON = JSON::PP->new->ascii->canonical;

# new(dev, poll, paused, status => sub($dev), toc => sub($dev), eject => sub($dev), out => sub($line))
sub new {
	my ($class, %o) = @_;
	my %io;
	for my $k (qw(status toc eject)) {
		next if $o{$k};
		require Plugins::AudioCD::Drive;
		%io = (status => \&Plugins::AudioCD::Drive::drive_status, toc => \&Plugins::AudioCD::Drive::read_toc,
			eject => \&Plugins::AudioCD::Drive::eject);
		last;
	}
	return bless {
		dev    => defined $o{dev} && length $o{dev} ? $o{dev} : '/dev/cdrom',
		poll   => _poll($o{poll}),
		paused => $o{paused} ? 1 : 0,
		status => $o{status} || $io{status},
		toc    => $o{toc} || $io{toc},
		eject  => $o{eject} || $io{eject},
		out    => $o{out} || sub { print STDOUT $_[0] },
		last   => undef,
		force  => 1,    # status at start
	}, $class;
}

sub _poll { my ($p) = @_; return defined $p && $p =~ /^\d+(?:\.\d+)?\z/ && $p > 0 ? $p + 0 : 0 }

sub paused { $_[0]{paused} }

# Polling interval in seconds, or undef (no periodic tick).
sub interval { my ($self) = @_; return $self->{poll} > 0 ? $self->{poll} : undef }

sub _emit {
	my ($self, %ev) = @_;
	delete $ev{err} unless defined $ev{err};
	$self->{out}->($JSON->encode(\%ev) . "\n");
	return;
}

# Calls an ioctl function: an exception (should not happen) becomes 'io', the helper does not crash.
sub _call {
	my ($self, $what, $dev) = @_;
	my @r = eval { $self->{$what}->($dev) };
	return (undef, 'io') if $@;
	return @r;
}

# Polling step: drive status, event only on change (or after start/resume).
sub tick {
	my ($self) = @_;
	return if $self->{paused};
	return unless $self->{force} || $self->{poll} > 0;
	my ($code, $err) = $self->_call(status => $self->{dev});
	$err = 'io' if !defined $code && !defined $err;
	my $key = defined $code ? "c$code" : "e$err";
	if ($self->{force} || !defined $self->{last} || $self->{last} ne $key) {
		$self->_emit(ev => 'status', code => defined $code ? $code + 0 : undef, err => defined $code ? undef : $err);
	}
	$self->{last}  = $key;
	$self->{force} = 0;
	return;
}

# One line from stdin. Returns 0 for quit (end of loop), otherwise 1.
sub handle_line {
	my ($self, $line) = @_;
	return 1 unless defined $line && $line =~ /\S/;
	my $m = eval { JSON::PP->new->decode($line) };
	unless (ref $m eq 'HASH') {
		$self->_emit(ev => 'error', err => 'bad_json');
		return 1;
	}
	my $cmd = $m->{cmd} // '';
	my $dev = defined $m->{dev} && !ref $m->{dev} && length $m->{dev} ? $m->{dev} : $self->{dev};
	my $id  = $m->{id};
	if ($cmd eq 'pause') {
		$self->{paused} = 1;
	}
	elsif ($cmd eq 'resume') {
		$self->{force} = 1 if $self->{paused} && $self->{poll} > 0;
		$self->{paused} = 0;
	}
	elsif ($cmd eq 'config') {
		$self->{dev} = $dev;
		if (exists $m->{poll}) {
			my $was = $self->{poll};
			$self->{poll} = _poll($m->{poll});
			$self->{force} = 1 if !$was && $self->{poll};    # polling turned on: report the current state
		}
	}
	elsif ($cmd eq 'toc') {
		my ($toc, $err) = $self->_call(toc => $dev);
		$err = 'io' if !$toc && !defined $err;
		$self->_emit(ev => 'toc', id => $id, toc => $toc, err => $toc ? undef : $err);
	}
	elsif ($cmd eq 'status') {
		my ($code, $err) = $self->_call(status => $dev);
		$err = 'io' if !defined $code && !defined $err;
		$self->_emit(ev => 'status', id => $id, code => defined $code ? $code + 0 : undef, err => defined $code ? undef : $err);
	}
	elsif ($cmd eq 'eject') {
		my ($ok, $err) = $self->_call(eject => $dev);
		$self->_emit(ev => 'eject', id => $id, ok => $ok ? 1 : 0, err => $ok ? undef : ($err // 'io'));
	}
	elsif ($cmd eq 'quit') {
		return 0;
	}
	else {
		$self->_emit(ev => 'error', err => 'bad_cmd');
	}
	return 1;
}

# Main loop of the process: select on stdin with a deadline for the next poll.
sub main {
	my %o = (dev => '/dev/cdrom', poll => 2, paused => 0);
	my @a = @ARGV;
	while (@a) {
		my $k = shift @a;
		if    ($k eq '--dev')    { $o{dev} = shift @a }
		elsif ($k eq '--poll')   { $o{poll} = shift @a }
		elsif ($k eq '--paused') { $o{paused} = 1 }
	}
	$0 = 'audiocd-drive';     # name in ps / top
	$SIG{PIPE} = 'DEFAULT';    # LMS stopped: a write to stdout stops the process
	binmode STDOUT;
	STDOUT->autoflush(1);
	my $h = __PACKAGE__->new(%o);
	$h->tick;
	my $next = Time::HiRes::time() + ($h->interval // 0);
	my $buf = '';
	while (1) {
		my $iv = $h->interval;
		my $wait;
		if (defined $iv && !$h->paused) {
			$wait = $next - Time::HiRes::time();
			$wait = 0 if $wait < 0;
		}
		my $rin = '';
		vec($rin, fileno(STDIN), 1) = 1;
		my $n = select(my $rout = $rin, undef, undef, $wait);
		if ($n && $n > 0) {
			my $r = sysread(STDIN, my $chunk, 4096);
			if (!defined $r) {
				next if $!{EINTR} || $!{EAGAIN};
				last;
			}
			last if $r == 0;    # EOF: LMS no longer exists
			$buf .= $chunk;
			while ($buf =~ s/\A([^\n]*)\n//) {
				return 0 unless $h->handle_line($1);
			}
			$h->tick if $h->{force};    # resume / polling turned on: status right away
		}
		$iv = $h->interval;
		if (defined $iv && !$h->paused && Time::HiRes::time() >= $next) {
			$h->tick;
			$next = Time::HiRes::time() + $iv;
		}
	}
	return 0;
}

1;
