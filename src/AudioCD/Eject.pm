package Plugins::AudioCD::Eject;

# Disc eject without blocking LMS: the `eject` tool via Jobs (low_prio, asynchronous); USB slim
# drives ignore the CDROMEJECT ioctl. Only if the tool is missing, the fallback is CDROMEJECT in the helper process
# (DriveClient::eject): there is no ioctl on the drive in the LMS process.

use strict;
use warnings;
use utf8;

# eject_async($dev, done => sub, [tool => $path|undef, spawn => sub(%a),
#             fallback => sub($dev, $cb->($ok, $err)), warn => sub($msg)])
# $done is called exactly once: when the tool exits (status != 0 is warned with the tool output),
# when spawn fails, or when the fallback reports a result.
sub eject_async {
	my ($dev, %o) = @_;
	my $fired = 0;
	my $warn = sub { $o{warn}->(@_) if $o{warn} };
	my $finish = sub { return if $fired++; eval { $o{done}->() if $o{done}; 1 } or $warn->("eject done: $@") };
	my $tool = exists $o{tool} ? $o{tool} : do { require Plugins::AudioCD::Tools; Plugins::AudioCD::Tools::find('eject') };
	unless ($tool) {
		unless ($o{fallback}) {
			$warn->('eject failed: the eject tool is not installed');
			return $finish->();
		}
		my $ok = eval {
			$o{fallback}->($dev, sub {
				my ($r, $err) = @_;
				$warn->('eject failed (' . ($err // 'ioctl') . '), the eject tool is not installed') unless $r;
				$finish->();
			});
			1;
		};
		unless ($ok) {
			$warn->("eject failed: $@");
			$finish->();
		}
		return;
	}
	require Plugins::AudioCD::Jobs;
	my $spawn = $o{spawn} || sub { Plugins::AudioCD::Jobs->spawn(@_) };
	my @tail;
	my $job = eval {
		$spawn->(
			argv    => [ Plugins::AudioCD::Jobs::low_prio($tool, $dev) ],
			on_line => sub { push @tail, $_[0]; shift @tail while @tail > 5 },
			on_exit => sub {
				my ($st) = @_;
				$warn->("eject $dev: status $st" . (@tail ? ': ' . join(' | ', @tail) : '')) if $st;
				$finish->();
			},
		);
	};
	unless ($job) {
		$warn->("eject $dev: starting the eject tool failed" . ($@ ? ": $@" : ''));
		$finish->();
	}
	return;
}

# when_drive_free(busy => sub -> 0|1, timer => sub($s, $cb), delay => $s, tries => N,
#                 run => sub, give_up => sub)
# Delayed eject: a check every $delay s (the first after a pause, because stopped processes die
# asynchronously); run when nobody holds the drive anymore (processes, helper request in progress), give_up after tries.
sub when_drive_free {
	my (%o) = @_;
	my $tries = 0;
	my $wait;
	$wait = sub {
		unless ($o{busy}->()) { undef $wait; return $o{run}->() }
		if (++$tries > $o{tries}) { undef $wait; return $o{give_up}->() }
		$o{timer}->($o{delay}, $wait);
	};
	$o{timer}->($o{delay}, $wait);
	return;
}

1;
