use strict;
use warnings;
use utf8;
use Test::More;

use Plugins::AudioCD::MaterialBridge;

my $um = <<'JS';
// UnifiedMusic start
(function () {
    var script = document.createElement("script");
    script.src = "/plugins/UnifiedMusic/material/unified-material.js?v=" + Math.floor(Date.now() / 3600000);
    document.body.appendChild(script);
})();
// UnifiedMusic end
JS

sub count { my ($t, $re) = @_; my $n = () = $t =~ /$re/g; return $n }

# empty custom.js
my $m = Plugins::AudioCD::MaterialBridge::merge_custom_js('');
is count($m, qr{^// AudioCD start$}m), 1, 'empty: start marker once';
is count($m, qr{^// AudioCD end$}m), 1, 'empty: end marker once';
like $m, qr{/plugins/AudioCD/material/audiocd-material\.js\?v=" \+ Math\.floor\(Date\.now\(\) / 3600000\)}, 'the block loads the script with an hourly version';

# text that already has a Unified Music block
my $both = Plugins::AudioCD::MaterialBridge::merge_custom_js($um);
is count($both, qr{^// UnifiedMusic start$}m), 1, 'UM block present';
is count($both, qr{^// UnifiedMusic end$}m), 1, 'UM end present';
is count($both, qr{^// AudioCD start$}m), 1, 'our block exactly once';
is index($both, $um), 0, 'UM block untouched (byte for byte, at the start)';

# a repeated merge is idempotent
my $again = Plugins::AudioCD::MaterialBridge::merge_custom_js($both);
is $again, $both, 'a repeated merge does not change the text';
is count($again, qr{^// AudioCD start$}m), 1, 'still once';

# user code in front stays
my $user = "// my code\nvar x = 1;\n";
my $mixed = Plugins::AudioCD::MaterialBridge::merge_custom_js($user . $um);
like $mixed, qr/\A\Q$user$um\E/, 'user code and UM stay in front of our block';
is Plugins::AudioCD::MaterialBridge::merge_custom_js($mixed), $mixed, 'idempotent also with user code';

# our block in the middle of the text (code after it): stays exactly once
my $mid = Plugins::AudioCD::MaterialBridge::merge_custom_js($both . "// later\n");
is count($mid, qr{^// AudioCD start$}m), 1, 'our block once even with code after it';
like $mid, qr{// later\n}, 'code after the block stays';
is count($mid, qr{^// UnifiedMusic start$}m), 1, 'UM once';

# remove removes only ours
is Plugins::AudioCD::MaterialBridge::remove_custom_js($both), $um, 'remove: only the UM block stays, byte for byte';
is Plugins::AudioCD::MaterialBridge::remove_custom_js($m), '', 'remove: empty remainder';
is Plugins::AudioCD::MaterialBridge::remove_custom_js($um), $um, 'remove: without our block nothing changes';
is Plugins::AudioCD::MaterialBridge::remove_custom_js(undef), '', 'remove: undef -> empty';
is Plugins::AudioCD::MaterialBridge::remove_custom_js($user . $both . "// end\n"), $user . $um . "// end\n", 'remove in the middle of the text';

# reverse order: our block, then UM
my $rev = Plugins::AudioCD::MaterialBridge::merge_custom_js('') . $um;
is Plugins::AudioCD::MaterialBridge::remove_custom_js($rev), $um, 'remove: our block in front of UM';

# install/uninstall on a real folder
{
	use File::Temp qw(tempdir);
	my $d = tempdir(CLEANUP => 1) . '/material-skin';
	sub slurp { open my $f, '<:raw', $_[0] or die "$_[0]: $!"; local $/; return <$f> }
	sub spew { open my $f, '>:raw', $_[0] or die "$_[0]: $!"; print {$f} $_[1]; close $f }

	is Plugins::AudioCD::MaterialBridge::uninstall($d), 0, 'uninstall without a file: nothing, does not create a file';
	ok !-e "$d/custom.js", 'file not created';
	is Plugins::AudioCD::MaterialBridge::install($d), 1, 'install creates the folder and the file';
	is count(slurp("$d/custom.js"), qr{^// AudioCD start$}m), 1, 'block in the file';
	is Plugins::AudioCD::MaterialBridge::install($d), 0, 'a repeated install does not change the file';

	spew("$d/custom.js", $um);
	Plugins::AudioCD::MaterialBridge::install($d);
	my $f = slurp("$d/custom.js");
	is index($f, $um), 0, 'install: UM block untouched';
	is count($f, qr{^// AudioCD start$}m), 1, 'install: our block once';
	is Plugins::AudioCD::MaterialBridge::uninstall($d), 1, 'uninstall changes the file';
	is slurp("$d/custom.js"), $um, 'uninstall: only the UM block stays';

	spew("$d/custom.js", "var no_trailing_newline = 1;");
	Plugins::AudioCD::MaterialBridge::install($d);
	like slurp("$d/custom.js"), qr{^// AudioCD start$}m, 'the block starts on a new line even when the file has no trailing newline';
}

# marker robustness
{
	my $crlf = $um;
	$crlf =~ s/\n/\r\n/g;
	my $mc = Plugins::AudioCD::MaterialBridge::merge_custom_js($crlf);
	is count($mc, qr{^// AudioCD start\r?$}m), 1, 'CRLF: our block once';
	my $our = Plugins::AudioCD::MaterialBridge::merge_custom_js('');
	(my $our_crlf = $our) =~ s/\n/\r\n/g;
	is Plugins::AudioCD::MaterialBridge::remove_custom_js($crlf . $our_crlf), $crlf, 'CRLF: remove removes our block';
	is count(Plugins::AudioCD::MaterialBridge::merge_custom_js($crlf . $our_crlf), qr{// AudioCD start}), 1, 'CRLF: merge does not duplicate';

	# start marker without an end (for example a file broken by hand)
	(my $iife_only = $our) =~ s{\A// AudioCD start\n}{};
	$iife_only =~ s{// AudioCD end\n\z}{};
	my $dangling = "// AudioCD start\n" . $iife_only;
	is Plugins::AudioCD::MaterialBridge::remove_custom_js($user . $dangling . $um), $user . $um, 'start without an end: removed with its code, UM stays';
	my $mg = Plugins::AudioCD::MaterialBridge::merge_custom_js($user . $dangling . $um);
	is count($mg, qr{// AudioCD start}), 1, 'start without an end: merge does not duplicate';
	is count($mg, qr{^// UnifiedMusic start$}m), 1, 'start without an end: UM once';
	is Plugins::AudioCD::MaterialBridge::remove_custom_js($user . "// AudioCD start\n" . $um), $user . $um, 'a bare marker without code: only the marker is removed';
	is Plugins::AudioCD::MaterialBridge::remove_custom_js($user . "// AudioCD end\n"), $user, 'end without a start: the marker is removed';
	is count(Plugins::AudioCD::MaterialBridge::merge_custom_js($user . "// AudioCD start"), qr{// AudioCD start}), 1, 'start at the end without a newline';
}

# safe write
SKIP: {
	use File::Temp qw(tempdir);
	skip 'root bypasses permissions', 10 if $> == 0;
	my $d = tempdir(CLEANUP => 1);
	my $file = "$d/custom.js";
	my $slurp = sub { open my $f, '<:raw', $_[0] or die "$_[0]: $!"; local $/; return <$f> };
	my $spew = sub { open my $f, '>:raw', $_[0] or die "$_[0]: $!"; print {$f} $_[1]; close $f };

	# an unreadable existing file: exception, file untouched
	$spew->($file, $um);
	chmod 0000, $file;
	ok !eval { Plugins::AudioCD::MaterialBridge::install($d); 1 }, 'install over an unreadable file throws an exception';
	like $@, qr/custom\.js/, 'the message mentions the file';
	ok !eval { Plugins::AudioCD::MaterialBridge::uninstall($d); 1 }, 'uninstall over an unreadable file throws an exception';
	chmod 0644, $file;
	is $slurp->($file), $um, 'unreadable file: content (UM block) untouched';
	is_deeply [ glob("$d/*.audiocd.*") ], [], 'no temporary files';

	# a failed write (a folder without write permission): the original stays
	chmod 0555, $d;
	ok !eval { Plugins::AudioCD::MaterialBridge::install($d); 1 }, 'a failed write throws an exception';
	chmod 0755, $d;
	is $slurp->($file), $um, 'failed write: original untouched';
	is_deeply [ glob("$d/*.audiocd.*") ], [], 'failed write: no temporary files';

	# the mode is kept
	chmod 0640, $file;
	Plugins::AudioCD::MaterialBridge::install($d);
	is sprintf('%04o', (stat $file)[2] & 07777), '0640', 'the mode of an existing file is kept';
	like $slurp->($file), qr{^// AudioCD start$}m, 'write succeeded';
}

# JS script
my $js = 'lib/Plugins/AudioCD/HTML/EN/plugins/AudioCD/material/audiocd-material.js';
ok -f $js, 'audiocd-material.js exists';
open my $fh, '<:encoding(UTF-8)', $js or die "$js: $!";
my $src = do { local $/; <$fh> };
like $src, qr{/plugins/AudioCD/index\.html}, 'the script opens the plugin page';
like $src, qr{homeScreenItems}, 'the script hooks into the Material home';
unlike $src, qr{UnifiedMusic|unified}i, 'the script does not touch Unified Music';

# Material 6.5.1 and newer loads the script itself; an older one through custom.js
{
	no warnings 'once';
	my $dir = tempdir(CLEANUP => 1);
	my $read = sub { open my $in, '<:raw', "$dir/custom.js" or return undef; local $/; return scalar <$in> };
	my $load = Plugins::AudioCD::MaterialBridge->can('load');
	$load->($dir);
	ok !-e "$dir/custom.js", 'no Material: nothing is written';
	*Plugins::MaterialSkin::Plugin::initPlugin = sub {};
	$load->($dir);
	like $read->(), qr{AudioCD start.*audiocd-material\.js}s, 'an older Material: the block in custom.js';
	my @got;
	*Plugins::MaterialSkin::Plugin::registerPluginJS = sub { push @got, @_ };
	open my $out, '>>:raw', "$dir/custom.js" or die $!;
	print $out "// mine\n";
	close $out;
	$load->($dir);
	is scalar @got, 1, 'a new Material: registered once';
	like $got[0], qr{\Aplugins/AudioCD/material/audiocd-material\.js\?v=[1-9]\d+\z}, 'with the time of the file';
	is $read->(), "// mine\n", 'the old block is gone, the rest stays';
}

done_testing;
