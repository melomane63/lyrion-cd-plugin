package LMSBoot;

# For tests that load Slim::* (Ruling 6): LMS -I paths and boot code (constants from
# slimserver in main:: + OSDetect). Slim is loaded in a separate perl process, because the LMS CPAN
# carries an old Test::More that would shadow the system one.

use strict;
use warnings;
use utf8;

my $LMS = '/usr/share/squeezeboxserver';

sub inc {
	my $v = sprintf('%d.%d', $^V->{version}[0], $^V->{version}[1]);
	return ('lib', "$LMS/CPAN/arch/$v", "$LMS/CPAN/arch/$v/x86_64-linux-thread-multi", "$LMS/CPAN",
		"$LMS/lib", $LMS, '/usr/share/perl5');
}

# Perl code (for -e) that prepares main:: and OSDetect, then runs $code.
sub boot {
	my ($code) = @_;
	return q{BEGIN { require constant; constant->import({ SCANNER => 0, RESIZER => 0, ISWINDOWS => 0, ISMAC => 0, TRANSCODING => 1, PERFMON => 0, DEBUGLOG => 1, INFOLOG => 1, STATISTICS => 1, SB1SLIMP3SYNC => 0, WEBUI => 1, NOMYSB => 1, LOCALFILE => 0, NOBROWSECACHE => 0, SLIM_SERVICE => 0, NOUPNP => 0, ISACTIVEPERL => 0, HAS_AIO => 0 }) } require Slim::Utils::OSDetect; Slim::Utils::OSDetect::init(); } . $code;
}

sub _q { my ($s) = @_; $s =~ s/'/'\\''/g; return "'$s'" }    # ' -> '\'' (in the replacement \\ is one backslash)

# run($code, @args) -> output (stdout+stderr) of a perl process with the LMS paths and boot code.
sub run {
	my ($code, @args) = @_;
	my $cmd = join ' ', 'perl', (map { '-I ' . _q($_) } inc()), '-e', _q(boot($code)), map { _q($_) } @args;
	return scalar `$cmd 2>&1`;
}

# Checks that the module loads in the LMS environment; returns the output ("<file> syntax OK" on success).
sub syntax {
	my ($file) = @_;
	return run(q{my $f = shift; require "./$f"; print qq{$f syntax OK\n};}, $file);
}

1;
