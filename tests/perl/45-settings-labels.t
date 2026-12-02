use strict;
use warnings;
use utf8;
use Test::More;
use File::Basename qw(dirname);
use JSON::PP ();

use lib dirname(__FILE__) . '/lib';
use LMSBoot;

my $dir  = 'lib/Plugins/AudioCD';
my $tpl  = "$dir/HTML/EN/plugins/AudioCD/settings/basic.html";
sub slurp { my ($f) = @_; open my $fh, '<:encoding(UTF-8)', $f or die "$f: $!"; local $/; return <$fh> }

my $html = slurp($tpl);
unlike($html, qr/\|\s*string\b/, 'the template does not use the joined "| string" pattern');
unlike($html, qr/PLUGIN_AUDIOCD_UI_PROFILE_'/, 'the template does not join the profile token name');
like($html, qr/p\.label \| html/, 'the template shows p.label');

# the handler gives non-empty labels for all profiles (string() is faked: returns token => proof of what is asked)
my $code = q{
	require JSON::PP; require Plugins::AudioCD::Settings;
	no warnings 'redefine';
	local *Slim::Utils::Strings::string = sub { "L:$_[0]" };
	local *Slim::Utils::Strings::clientString = sub { "C:$_[1]" };
	my $o = Plugins::AudioCD::Settings::profile_options(undef);
	my $c = Plugins::AudioCD::Settings::profile_options(bless {}, 'X');
	print JSON::PP->new->canonical->encode({ names => [@Plugins::AudioCD::Profiles::NAMES], srv => $o, cli => $c });
};
my $out = LMSBoot::run($code);
my $r = eval { JSON::PP->new->decode($out) };
ok($r, 'profile_options runs') or diag $out;
$r ||= { names => [], srv => [], cli => [] };
is(scalar @{ $r->{srv} }, scalar @{ $r->{names} }, 'one option for each profile');
ok(scalar @{ $r->{names} } >= 3, 'there are profiles');

my $strings = slurp("$dir/strings.txt");
for my $i (0 .. $#{ $r->{srv} }) {
	my $o = $r->{srv}[$i];
	is($o->{value}, $r->{names}[$i], "value: $o->{value}");
	like($o->{label}, qr/^L:PLUGIN_AUDIOCD_UI_PROFILE_[A-Z]+$/, "the label asks for a token ($o->{value})");
	(my $tok = $o->{label}) =~ s/^L://;
	like($strings, qr/^\Q$tok\E\n\tEN\t\S/m, "token $tok has EN text in strings.txt");
	is($r->{cli}[$i]{label}, "C:$tok", "the client language is used when there is a client");
}
done_testing;
