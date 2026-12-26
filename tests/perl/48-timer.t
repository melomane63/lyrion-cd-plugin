use strict;
use warnings;
use Test::More;
use File::Basename qw(dirname);

# _timer from Plugin.pm (which needs LMS, so only these two subs are taken from the source), with a stand-in
# for Slim::Utils::Timers that frees a timer after it ran, as LMS does. A callback that holds its own timer
# is never freed: LMS grew by 70-90 MB per hour during the Waveform scan (forum, Waveform #37).

my ($file) = grep { -e } dirname(__FILE__) . '/../../src/AudioCD/Plugin.pm', map { "$_/Plugins/AudioCD/Plugin.pm" } @INC;
die "no Plugin.pm" unless $file;
open my $fh, '<:encoding(UTF-8)', $file or die "$file: $!";
my $src = do { local $/; <$fh> };
my ($timer)  = $src =~ /^(sub _timer \{\n.*?^\})/ms or die 'no _timer';
my ($cancel) = $src =~ /^(sub _cancel_timer \{\n.*?^\})/ms or die 'no _cancel_timer';

my @QUEUE;
{
	package Slim::Utils::Timers;
	sub setTimer {
		my (undef, undef, $cb) = @_;
		my $t = bless { cb => $cb }, 'FakeTimer';
		push @QUEUE, $t;
		return $t;
	}
	sub killSpecific { my ($t) = @_; @QUEUE = grep { $_ != $t } @QUEUE; return }
}
my $freed = 0;
{ package Guard; sub DESTROY { ++$freed } }

our %TIMERS;
require Time::HiRes;
eval "$timer\n$cancel\n1" or die $@;

sub run_queue { while (my $t = shift @QUEUE) { $t->{cb}->() } }

my $ran = 0;
for (1 .. 5) {
	my $g = bless {}, 'Guard';
	_timer(1, sub { ++$ran if $g });
}
is scalar keys %TIMERS, 5, 'timers are registered';
run_queue();
is $ran, 5, 'the callbacks ran';
is scalar keys %TIMERS, 0, 'a timer that ran is no longer registered';
is $freed, 5, 'a timer that ran is freed, with its callback';

{
	my $g = bless {}, 'Guard';
	my $h = _timer(1, sub { ++$ran if $g });
	undef $g;
	_cancel_timer($h);
}
run_queue();
is $ran, 5, 'a cancelled timer does not run';
is scalar keys %TIMERS, 0, 'a cancelled timer is no longer registered';
is $freed, 6, 'a cancelled timer is freed';

done_testing;
