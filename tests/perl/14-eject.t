use strict;
use warnings;
use utf8;
use Test::More;

use lib 'lib';
BEGIN { use_ok('Plugins::AudioCD::Eject') }

# ---- eject_async: the eject tool via spawn; the fallback (ioctl) goes to the helper process, asynchronously ----
{
    my (@spawns, @warns, $dones, @fallback);
    my $spawn = sub { my %a = @_; push @spawns, {%a}; return bless {}, 'FakeJob' };
    my %base = (spawn => $spawn, warn => sub { push @warns, @_ }, fallback => sub { push @fallback, [@_] });
    my $run = sub { @spawns = @warns = @fallback = (); $dones = 0; Plugins::AudioCD::Eject::eject_async('/dev/sr0', %base, done => sub { $dones++ }, @_) };

    $run->(tool => '/usr/bin/eject');
    is(scalar @spawns, 1, 'eject_async: the tool is started');
    is(scalar @fallback, 0, 'eject_async: the fallback is not called when the tool exists');
    my @argv = @{ $spawns[0]{argv} };
    is_deeply([ @argv[-2, -1] ], ['/usr/bin/eject', '/dev/sr0'], 'eject_async: argv ends with the tool and the device');
    is($argv[0], 'nice', 'eject_async: low_prio (nice)');
    is($dones, 0, 'eject_async: done only after the tool exits');
    $spawns[0]{on_exit}->(0);
    is($dones, 1, 'eject_async: done after status 0');
    is_deeply(\@warns, [], 'eject_async: status 0 without a warning');
    $spawns[0]{on_exit}->(0);
    is($dones, 1, 'eject_async: done exactly once');

    $run->(tool => '/usr/bin/eject');
    $spawns[0]{on_line}->('eject: unable to eject');
    $spawns[0]{on_exit}->(1);
    is($dones, 1, 'eject_async: done on error too');
    like($warns[0], qr/status 1.*unable to eject/, 'eject_async: warning with the status and the tool output');

    # without the tool: the fallback (CDROMEJECT in the helper process), done only when it reports
    $run->(tool => undef);
    is(scalar @spawns, 0, 'eject_async: without the tool there is no spawn');
    is(scalar @fallback, 1, 'eject_async: without the tool, the fallback');
    is($fallback[0][0], '/dev/sr0', 'the fallback gets the device');
    is($dones, 0, 'fallback: done only after the answer');
    $fallback[0][1]->(0, 'io');
    is($dones, 1, 'fallback: done after the answer');
    like($warns[0], qr/eject failed \(io\)/, 'fallback: the error is logged');
    $fallback[0][1]->(1, undef);
    is($dones, 1, 'fallback: done exactly once');

    # without the tool and without the fallback: only a warning and done
    @warns = ();
    $dones = 0;
    Plugins::AudioCD::Eject::eject_async('/dev/sr0', tool => undef, warn => sub { push @warns, @_ }, done => sub { $dones++ });
    is($dones, 1, 'without tool and fallback: done');
    like($warns[0], qr/failed/, 'without tool and fallback: warning');

    $run->(tool => '/usr/bin/eject', spawn => sub { die "missing\n" });
    is($dones, 1, 'eject_async: spawn error -> done');
    like($warns[0], qr/failed/, 'eject_async: spawn error is logged');
}

# ---- when_drive_free: delayed eject while a process or a helper request (TOC) holds the drive ----
{
    ok(Plugins::AudioCD::Eject->can('when_drive_free'), 'when_drive_free exists');
    if (Plugins::AudioCD::Eject->can('when_drive_free')) {
        my (@timers, $runs, $gaveup);
        my @busy = (1, 1, 0);
        my %o = (busy => sub { shift @busy }, timer => sub { push @timers, [@_] }, delay => 1.5, tries => 5,
            run => sub { $runs++ }, give_up => sub { $gaveup++ });
        Plugins::AudioCD::Eject::when_drive_free(%o);
        is(scalar @timers, 1, 'when_drive_free: first check after the pause');
        is($timers[0][0], 1.5, 'when_drive_free: pause delay');
        $timers[-1][1]->() for 1 .. 3;
        is($runs, 1, 'when_drive_free: run when the drive is free');
        ok(!$gaveup, 'when_drive_free: no giving up');
        is(scalar @timers, 3, 'when_drive_free: no new checks after run');

        (@timers, $runs, $gaveup) = ();
        %o = (%o, busy => sub { 1 }, tries => 3);
        Plugins::AudioCD::Eject::when_drive_free(%o);
        $timers[-1][1]->() for 1 .. 4;
        ok(!$runs, 'when_drive_free: busy drive: no run');
        is($gaveup, 1, 'when_drive_free: gives up after tries attempts');
    }
}

# Drive.pm (ioctl library) is not used in the LMS process for ejecting
ok(!Plugins::AudioCD::Eject->can('ioctl'), 'Eject does no ioctl');
ok(!$INC{'Plugins/AudioCD/Drive.pm'}, 'Eject does not load Drive.pm');

done_testing;
