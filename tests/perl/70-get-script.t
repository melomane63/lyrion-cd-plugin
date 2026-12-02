use strict;
use warnings;
use utf8;
use Test::More;
use File::Temp qw(tempdir);
use FindBin qw($Bin);

my $pk = -d "$Bin/../packaging" ? "$Bin/../packaging" : "$Bin/../../packaging";

for my $f (qw(get.sh install.sh uninstall.sh)) {
	ok -f "$pk/$f", "$f exists" or BAIL_OUT("no packaging/$f");
	is system('bash', '-n', "$pk/$f"), 0, "bash -n $f";
}

# get.sh: unknown action
{
	my $out = `bash $pk/get.sh bogus 2>&1`;
	isnt $? >> 8, 0, 'get.sh refuses an unknown action';
	like $out, qr/Usage/, 'get.sh: usage';
}

# get.sh: an unavailable package stops the run and starts nothing
{
	my $dir = tempdir(CLEANUP => 1);
	my $out = `AUDIOCD_BASE_URL=file://$dir bash $pk/get.sh 2>&1`;
	isnt $? >> 8, 0, 'get.sh: an unavailable package stops the run';
	like $out, qr/download/i, 'get.sh: a message about the download';
}

# get.sh: wrong checksum
{
	my $dir = tempdir(CLEANUP => 1);
	my $build = tempdir(CLEANUP => 1);
	mkdir "$build/audiocd-9.9.9";
	open my $fh, '>', "$build/audiocd-9.9.9/install.sh" or die $!;
	print {$fh} "echo RAN-install\n";
	close $fh;
	system("cd $build && python3 -m zipfile -c $dir/audiocd.zip audiocd-9.9.9") == 0 or die 'zip';
	open my $sh, '>', "$dir/audiocd.zip.sha256" or die $!;
	print {$sh} ('0' x 64) . "  audiocd.zip\n";
	close $sh;
	my $out = `AUDIOCD_BASE_URL=file://$dir bash $pk/get.sh 2>&1`;
	isnt $? >> 8, 0, 'get.sh: a wrong checksum stops the run';
	unlike $out, qr/RAN-/, 'get.sh: nothing starts';

	# a correct checksum: runs install.sh from the package
	system("cd $dir && sha256sum audiocd.zip > audiocd.zip.sha256") == 0 or die 'sha';
	$out = `AUDIOCD_BASE_URL=file://$dir bash $pk/get.sh 2>&1`;
	is $? >> 8, 0, 'get.sh: a valid package';
	like $out, qr/RAN-install/, 'get.sh: runs install.sh';
}

# install.sh: the ERR message does not point to the temporary package folder (get.sh deletes it on exit)
{
	open my $fh, '<', "$pk/install.sh" or die $!;
	my ($trap) = grep { /^\s*trap .* ERR\s*$/ } <$fh>;
	ok defined $trap, 'install.sh: ERR trap exists';
	unlike $trap // '', qr/\$STAGE/, 'ERR trap: no $STAGE path';
	like $trap // '', qr{curl -fsSL https://github\.com/nas963/lyrion-cd-plugin/releases/latest/download/get\.sh \| sudo bash -s uninstall},
		'ERR trap: rollback via get.sh uninstall';
}

# install.sh and uninstall.sh without root
SKIP: {
	skip 'running as root', 4 if $> == 0;
	for my $f (qw(install.sh uninstall.sh)) {
		my $out = `bash $pk/$f 2>&1`;
		isnt $? >> 8, 0, "$f without root exits with an error";
		like $out, qr/root/, "$f: a message about root";
	}
}

# uninstall.sh: removing the AudioCD block does not touch the Unified Music block
{
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/custom.js";
	my $unified = "// UnifiedMusic start\n(function () { var a = 1; })();\n// UnifiedMusic end\n";
	my $audio = "// AudioCD start\n(function () {\n    var s = 1;\n})();\n// AudioCD end\n";
	my $other = "console.log('x');\n";

	my $write = sub { open my $fh, '>:raw', $file or die $!; print {$fh} $_[0]; close $fh };
	my $read = sub { open my $fh, '<:raw', $file or die $!; local $/; my $t = <$fh>; close $fh; $t };
	my $run = sub { system('bash', '-c', 'source "$1"; remove_audiocd_block "$2"', 'x', "$pk/uninstall.sh", $file) };

	$write->($other . $unified . $audio);
	is $run->(), 0, 'remove_audiocd_block exits with 0';
	is $read->(), $other . $unified, 'AudioCD block removed, Unified Music and the rest untouched';

	$write->($audio . $unified);
	$run->();
	is $read->(), $unified, 'block at the start removed';

	$write->($other . $unified);
	$run->();
	is $read->(), $other . $unified, 'without an AudioCD block the file is the same';

	$write->("a\r\n// AudioCD start\r\nx\r\n// AudioCD end\r\nb\r\n");
	$run->();
	is $read->(), "a\r\nb\r\n", 'CRLF file';

	chmod 0640, $file;
	$write->($other . $audio);
	chmod 0640, $file;
	$run->();
	is((stat $file)[2] & 07777, 0640, 'file permissions stay');
	my @left = glob("$dir/*.audiocd.*");
	is scalar(@left), 0, 'no temporary files';
}

# lms-repo.py: writing the plugin and the repository into Lyrion extensions.prefs (and back)
SKIP: {
	skip 'no python3', 7 unless system('python3 -c 1 2>/dev/null') == 0;
	my $dir = tempdir(CLEANUP => 1);
	my $file = "$dir/extensions.prefs";
	my $orig = "---\n_version: 4\nauto: '1'\nplugin:\n  CastNowPlaying: 1\n  MaterialSkin: 1\nrepos:\n- https://x/cast.xml\nuseUnsupported: 0\n";
	open my $fh, '>', $file or die $!; print {$fh} $orig; close $fh;
	my $url = 'https://nas963.github.io/lyrion-cd-plugin/repo.xml';
	my $read = sub { open my $fh, '<', $file or die $!; local $/; <$fh> };
	is system('python3', "$pk/lms-repo.py", 'add', $file, 'AudioCD', $url), 0, 'lms-repo.py add';
	system('python3', "$pk/lms-repo.py", 'add', $file, 'AudioCD', $url);
	my $t = $read->();
	like $t, qr/^plugin:\n  AudioCD: 1\n  CastNowPlaying: 1\n  MaterialSkin: 1\n/m, 'plugin written once, the others stay';
	like $t, qr/^repos:\n- https:\/\/x\/cast\.xml\n- \Q$url\E\n/m, 'repository added once';
	like $t, qr/^auto: '1'\nplugin:/m, 'other lines untouched';
	is system('python3', "$pk/lms-repo.py", 'remove', $file, 'AudioCD', $url), 0, 'lms-repo.py remove';
	is $read->(), $orig, 'after remove the file is as before';
	unlink $file;
	system('python3', "$pk/lms-repo.py", 'add', $file, 'AudioCD', $url);
	like $read->(), qr/plugin:\n  AudioCD: 1\nrepos:\n- \Q$url\E/, 'a new file when there is none';
}

# install.sh: the plugin goes into InstalledPlugins (Lyrion updates it) and the old manual copy is deleted
{
	open my $fh, '<', "$pk/install.sh" or die $!;
	my $src = do { local $/; <$fh> };
	like $src, qr{INSTALLED="\$LMS/cache/InstalledPlugins/Plugins"}, 'install.sh: InstalledPlugins';
	like $src, qr{rm -rf "\$OLD_PLUGIN"}, 'install.sh: deletes the old manual copy';
	like $src, qr{lms-repo\.py" add "\$EXT_PREFS" AudioCD "\$REPO_URL"}, 'install.sh: writes to extensions.prefs';
	like $src, qr{REPO_URL=https://nas963\.github\.io/lyrion-cd-plugin/repo\.xml}, 'install.sh: repository address';
	like $src, qr{systemctl stop lyrionmusicserver.*lms-repo\.py.*systemctl start lyrionmusicserver}s, 'install.sh: Lyrion is stopped while the prefs change';
}

done_testing;
