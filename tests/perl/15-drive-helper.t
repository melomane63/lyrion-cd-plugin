use strict;
use warnings;
use utf8;
use Test::More;
use JSON::PP ();
use File::Spec ();

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::DriveHelper') }

my $H = 'Plugins::AudioCD::DriveHelper';
my $TOC = { first => 1, last => 2, leadout => 9000, tracks => [ { n => 1, lba => 0, data => 0 }, { n => 2, lba => 4500, data => 0 } ] };

# fake ioctl functions: record calls, return what is in $w
sub mk {
	my (%o) = @_;
	my $w = { status => [ 4, undef ], toc => [ $TOC, undef ], eject => [ 1, undef ], calls => [], out => [] };
	$w->{h} = $H->new(
		dev    => '/dev/sr0',
		poll   => $o{poll} // 2,
		paused => $o{paused},
		status => sub { push @{ $w->{calls} }, [ status => @_ ]; @{ $w->{status} } },
		toc    => sub { push @{ $w->{calls} }, [ toc => @_ ]; @{ $w->{toc} } },
		eject  => sub { push @{ $w->{calls} }, [ eject => @_ ]; @{ $w->{eject} } },
		out    => sub { push @{ $w->{out} }, $_[0] },
	);
	return $w;
}
sub events { my ($w) = @_; my @e = map { JSON::PP->new->decode($_) } @{ $w->{out} }; @{ $w->{out} } = (); return @e }
sub cmd { my ($w, $h) = @_; return $w->{h}->handle_line(JSON::PP->new->encode($h)) }

# ---- polling: status at start, then only on change ----
{
	my $w = mk();
	$w->{h}->tick;
	my @e = events($w);
	is_deeply(\@e, [ { ev => 'status', code => 4 } ], 'start: status once');
	is_deeply($w->{calls}[0], [ status => '/dev/sr0' ], 'status for the device');
	$w->{h}->tick;
	is_deeply([ events($w) ], [], 'same status: no event');
	$w->{status} = [ 2, undef ];
	$w->{h}->tick;
	is_deeply([ events($w) ], [ { ev => 'status', code => 2 } ], 'change: event');
	$w->{status} = [ undef, 'permission' ];
	$w->{h}->tick;
	is_deeply([ events($w) ], [ { ev => 'status', code => undef, err => 'permission' } ], 'drive error: code null, err');
	$w->{h}->tick;
	is_deeply([ events($w) ], [], 'same error: no event');
}

# ---- output: one line of JSON, ASCII ----
{
	my $w = mk();
	$w->{h}->tick;
	like($w->{out}[0], qr/\A\{[^\n]*\}\n\z/, 'an event is one JSON line with \n');
}

# ---- pause / resume ----
{
	my $w = mk();
	$w->{h}->tick;
	events($w);
	cmd($w, { cmd => 'pause' });
	my $n = @{ $w->{calls} };
	$w->{status} = [ 1, undef ];
	$w->{h}->tick;
	is(scalar @{ $w->{calls} }, $n, 'pause: no ioctl');
	is_deeply([ events($w) ], [], 'pause: no event');
	ok($w->{h}->paused, 'paused');
	cmd($w, { cmd => 'resume' });
	ok(!$w->{h}->paused, 'resume');
	$w->{h}->tick;
	is_deeply([ events($w) ], [ { ev => 'status', code => 1 } ], 'resume: new status');
	# resume: the status is sent even if it has not changed (an event during the job may have been missed)
	cmd($w, { cmd => 'pause' });
	cmd($w, { cmd => 'resume' });
	$w->{h}->tick;
	is_deeply([ events($w) ], [ { ev => 'status', code => 1 } ], 'resume: status repeated even without a change');
}

# ---- starting paused: the first status only after resume ----
{
	my $w = mk(paused => 1);
	$w->{h}->tick;
	is(scalar @{ $w->{calls} }, 0, 'start paused: no ioctl');
	cmd($w, { cmd => 'resume' });
	$w->{h}->tick;
	is_deeply([ events($w) ], [ { ev => 'status', code => 4 } ], 'start paused: status after resume');
}

# ---- polling off: only the status at start, requests still work ----
{
	my $w = mk(poll => 0);
	ok(!defined $w->{h}->interval, 'poll 0: no periodic tick');
	$w->{h}->tick;
	is_deeply([ events($w) ], [ { ev => 'status', code => 4 } ], 'poll 0: status once at start');
	$w->{status} = [ 2, undef ];
	$w->{h}->tick;
	is_deeply([ events($w) ], [], 'poll 0: no periodic status');
	cmd($w, { cmd => 'pause' });
	cmd($w, { cmd => 'resume' });
	$w->{h}->tick;
	is_deeply([ events($w) ], [], 'poll 0: not after resume either');
	cmd($w, { cmd => 'status', id => 7 });
	is_deeply([ events($w) ], [ { ev => 'status', id => 7, code => 2 } ], 'poll 0: status on request');
	cmd($w, { cmd => 'config', poll => 2 });
	is($w->{h}->interval, 2, 'config: polling on');
	$w->{h}->tick;
	is_deeply([ events($w) ], [ { ev => 'status', code => 2 } ], 'config: polling reports the status again');
}

# ---- TOC on request ----
{
	my $w = mk();
	cmd($w, { cmd => 'toc', id => 3 });
	is_deeply([ events($w) ], [ { ev => 'toc', id => 3, toc => $TOC } ], 'toc: answer with the id');
	is_deeply($w->{calls}[-1], [ toc => '/dev/sr0' ], 'toc: default device');
	cmd($w, { cmd => 'toc', id => 4, dev => '/dev/sr1' });
	is_deeply($w->{calls}[-1], [ toc => '/dev/sr1' ], 'toc: device from the request');
	events($w);
	$w->{toc} = [ undef, 'no_disc' ];
	cmd($w, { cmd => 'toc', id => 5 });
	is_deeply([ events($w) ], [ { ev => 'toc', id => 5, toc => undef, err => 'no_disc' } ], 'toc: error');
	# TOC works while paused too (the Plugin sends the request only when the drive is free)
	cmd($w, { cmd => 'pause' });
	$w->{toc} = [ $TOC, undef ];
	cmd($w, { cmd => 'toc', id => 6 });
	is((events($w))[0]{id}, 6, 'toc while paused: answer');
	# an ioctl that fails (die) does not bring down the helper
	$w->{h}{toc} = sub { die "broke\n" };
	cmd($w, { cmd => 'toc', id => 8 });
	is_deeply([ events($w) ], [ { ev => 'toc', id => 8, toc => undef, err => 'io' } ], 'toc: exception -> io');
}

# ---- eject, config, bad requests, quit ----
{
	my $w = mk();
	cmd($w, { cmd => 'eject', id => 9 });
	is_deeply([ events($w) ], [ { ev => 'eject', id => 9, ok => 1 } ], 'eject: ok');
	$w->{eject} = [ undef, 'io' ];
	cmd($w, { cmd => 'eject', id => 10 });
	is_deeply([ events($w) ], [ { ev => 'eject', id => 10, ok => 0, err => 'io' } ], 'eject: error');

	cmd($w, { cmd => 'config', dev => '/dev/sr9' });
	$w->{h}->tick;
	is_deeply($w->{calls}[-1], [ status => '/dev/sr9' ], 'config: new device');
	events($w);

	$w->{h}->handle_line('not json');
	is((events($w))[0]{ev}, 'error', 'bad JSON: error event');
	cmd($w, { cmd => 'unknown' });
	is_deeply([ events($w) ], [ { ev => 'error', err => 'bad_cmd' } ], 'unknown command');
	is($w->{h}->handle_line(''), 1, 'an empty line is ignored');
	is(cmd($w, { cmd => 'quit' }), 0, 'quit: end of the loop');
}

# ---- real process: argv as in the Plugin, stdin/stdout, EOF on stdin stops the helper ----
{
	my $lib = File::Spec->rel2abs('lib');
	my $script = 'Plugins::AudioCD::DriveHelper::main()';
	my $pid = open(my $out, '-|') // die "fork: $!";
	if (!$pid) {
		# child: the shell makes the pipe for stdin, the device does not exist -> status with the error no_device
		exec('sh', '-c', q{printf '{"cmd":"toc","id":1}\n' | "$0" -I"$1" -MPlugins::AudioCD::DriveHelper -e "$2" -- --dev /missing --poll 0}, $^X, $lib, $script);
		die "exec: $!";
	}
	local $SIG{ALRM} = sub { kill 'KILL', $pid; die "timeout\n" };
	alarm 10;
	my @lines = <$out>;
	close $out;
	alarm 0;
	is($?, 0, 'the helper exits with 0 on stdin EOF');
	my @e = map { JSON::PP->new->decode($_) } @lines;
	is_deeply(\@e, [ { ev => 'status', code => undef, err => 'no_device' }, { ev => 'toc', id => 1, toc => undef, err => 'no_device' } ],
		'real process: status at start and answer to toc') or diag explain \@lines;
}

done_testing;
