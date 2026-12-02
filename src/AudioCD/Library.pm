package Plugins::AudioCD::Library;

# Move to library: a finished rip from CD-Rips goes to a library folder (same layout
# <Artist>/<Album>), then only that folder is scanned. Pure Perl, no Slim dependencies.
# Paths are Perl character strings; for the file system they are encoded via Naming::fs_bytes.
# Nothing is ever overwritten: if the destination exists, nothing changes.

use strict;
use warnings;
use utf8;

use Encode ();
use File::Copy ();
use File::Path ();
use POSIX ();

use Plugins::AudioCD::Naming;

sub _fs { Plugins::AudioCD::Naming::fs_bytes($_[0]) }

sub _clean {
	my ($p) = @_;
	$p =~ s{/+}{/}g;
	$p =~ s{(?<=.)/\z}{};
	return $p;
}

# library_dir($from_request, $from_prefs, \@music_folders) -> ($dir, undef) | (undef, 'bad_args'|'outside_library')
# Library folder: the request, then the pref, then the first LMS music folder; absolute, without '..', inside a music folder.
sub library_dir {
	my ($req, $pref, $media) = @_;
	my @m = map { _clean($_) } grep { defined && length } @{ $media || [] };
	my $lib = defined $req && length $req ? $req : defined $pref && length $pref ? $pref : $m[0];
	return (undef, 'bad_args') unless defined $lib && $lib =~ m{^/} && $lib !~ m{(?:^|/)\.\.(?:/|\z)};
	$lib = _clean($lib);
	return (undef, 'outside_library') unless grep { $lib eq $_ || index($lib, "$_/") == 0 } @m;
	return ($lib, undef);
}

# plan_move($src_album_dir, $library_dir, $rips_root) -> ($dest, $err)
sub plan_move {
	my ($src, $lib, $rips) = @_;
	return (undef, 'outside_rips')
		unless defined $src && defined $lib && defined $rips && length $src && length $lib && length $rips;
	($src, $lib, $rips) = map { _clean($_) } ($src, $lib, $rips);
	return (undef, 'outside_rips') if $src =~ m{(?:^|/)\.\.?(?:/|\z)};
	return (undef, 'outside_rips') unless index($src, "$rips/") == 0 && length($src) > length($rips) + 1;
	my $rel = substr($src, length($rips) + 1);
	return (undef, 'not_found') unless -d _fs($src);
	my $dest = "$lib/$rel";
	return (undef, 'exists') if -e _fs($dest) || -l _fs($dest);
	return ($dest, undef);
}

# ---------- choosing the destination (browsing library folders) ----------

# The path is valid and lies inside some music folder (or is the music folder itself).
# -> cleaned path | undef
sub in_library {
	my ($path, $media) = @_;
	return undef unless defined $path && $path =~ m{^/} && $path !~ m{(?:^|/)\.\.?(?:/|\z)} && $path !~ /[\x00-\x1f]/;
	my $p = _clean($path);
	my @m = map { _clean($_) } grep { defined && length } @{ $media || [] };
	return (grep { $p eq $_ || index($p, "$_/") == 0 } @m) ? $p : undef;
}

# browse($path, \@music_folders, limit => 5000)
# -> ({ path, parent, roots => [...], dirs => [ { name, path } ], truncated }, undef) | (undef, $err)
# Without a path: the roots are the music folders. Hidden folders (.xxx) are not shown. Sorted
# case-insensitively.
sub browse {
	my ($path, $media, %o) = @_;
	my @m = map { _clean($_) } grep { defined && length } @{ $media || [] };
	return (undef, 'no_library') unless @m;
	if (!defined $path || !length $path) {
		return ({ path => '', parent => undef, roots => \@m, dirs => [ map { { name => $_, path => $_ } } grep { -d _fs($_) } @m ] }, undef);
	}
	my $p = in_library($path, \@m) or return (undef, 'outside_library');
	opendir(my $dh, _fs($p)) or return (undef, 'not_found');
	my @names;
	while (defined(my $n = readdir $dh)) {
		next if $n =~ /\A\./;
		my $full = _fs($p) . "/$n";
		next unless -d $full;
		my $dec = eval { Encode::decode('UTF-8', $n, Encode::FB_CROAK | Encode::LEAVE_SRC) };
		push @names, defined $dec ? $dec : Encode::decode('ISO-8859-1', $n);
	}
	closedir $dh;
	@names = sort { lc($a) cmp lc($b) || $a cmp $b } @names;
	my $limit = $o{limit} || 5000;
	my $trunc = @names > $limit ? 1 : 0;
	splice(@names, $limit) if $trunc;
	my $parent;
	unless (grep { $_ eq $p } @m) { ($parent = $p) =~ s{/[^/]*\z}{} }
	return ({ path => $p, parent => $parent, roots => \@m, dirs => [ map { { name => $_, path => "$p/$_" } } @names ],
		truncated => $trunc }, undef);
}

# make_dir($parent, $name, \@music_folders) -> ($new_path, undef) | (undef, $err)
# The name goes through Naming::sanitize (safe for Windows/Samba); an existing folder is ok (it is returned).
sub make_dir {
	my ($parent, $name, $media) = @_;
	my $p = in_library($parent, $media) or return (undef, 'outside_library');
	return (undef, 'bad_name') unless defined $name && $name =~ /\S/;
	my $clean = Plugins::AudioCD::Naming::sanitize($name);
	my $dest = "$p/$clean";
	return ($dest, undef) if -d _fs($dest);
	return (undef, 'exists') if -e _fs($dest);
	return (undef, 'not_found') unless -d _fs($p);
	mkdir(_fs($dest), 0755) or return (undef, 'mkdir_failed');
	return ($dest, undef);
}

# plan_move_to($src_album_dir, $dest_folder, $name, $rips_root, \@music_folders) -> ($dest, $err)
# The destination is <chosen folder>/<name> (name defaults to the rip folder name); it is never overwritten.
sub plan_move_to {
	my ($src, $dir, $name, $rips, $media) = @_;
	return (undef, 'outside_rips') unless defined $src && defined $rips && length $src && length $rips;
	($src, $rips) = map { _clean($_) } ($src, $rips);
	return (undef, 'outside_rips') if $src =~ m{(?:^|/)\.\.?(?:/|\z)};
	return (undef, 'outside_rips') unless index($src, "$rips/") == 0 && length($src) > length($rips) + 1;
	return (undef, 'not_found') unless -d _fs($src);
	my $d = in_library($dir, $media) or return (undef, 'outside_library');
	return (undef, 'not_found') unless -d _fs($d);
	# for example music on a network share (AudioOS mounts it read-only): a clear error right away, not after copying
	return (undef, 'not_writable') unless -w _fs($d);
	(my $base = $src) =~ s{\A.*/}{};
	my $n = defined $name && $name =~ /\S/ ? Plugins::AudioCD::Naming::sanitize($name) : $base;
	my $dest = "$d/$n";
	return (undef, 'same') if $dest eq $src;
	return (undef, 'exists') if -e _fs($dest) || -l _fs($dest);
	return ($dest, undef);
}

# All files and folders under $dir (relative), folders before their content.
sub _walk {
	my ($dir, $rel, $out) = @_;
	my $here = length $rel ? "$dir/$rel" : $dir;
	opendir my $dh, _fs($here) or die "opendir: $!\n";
	# names are bytes: decode, so that _fs() is not applied twice later (invalid UTF-8 = error, the source stays)
	my @kids = sort map { Encode::decode('UTF-8', $_, Encode::FB_CROAK | Encode::LEAVE_SRC) } grep { !/^\.\.?\z/ } readdir $dh;
	closedir $dh;
	for my $k (@kids) {
		my $r = length $rel ? "$rel/$k" : $k;
		my $p = _fs("$dir/$r");
		if (-d $p && !-l $p) { push @$out, [ 'd', $r ]; _walk($dir, $r, $out) }
		else                 { push @$out, [ 'f', $r ] }
	}
	return $out;
}

# Every file from the source must exist at the destination with the same size.
sub _verify_tree {
	my ($src, $dest) = @_;
	my $items = _walk($src, '', []);
	for my $it (grep { $_->[0] eq 'f' } @$items) {
		my $r = $it->[1];
		my ($a, $b) = ((-s _fs("$src/$r")), (-s _fs("$dest/$r")));
		die "verify $r\n" unless defined $a && defined $b && $a == $b;
	}
	return 1;
}

sub _rmdirs { rmdir _fs($_) for reverse @_; return }

# Parent folders of the destination; returns \@created (for cleanup) or empty on error.
sub _make_parents {
	my ($dest) = @_;
	(my $parent = $dest) =~ s{/[^/]*\z}{};
	my @missing;
	for (my $p = $parent; length $p && !-d _fs($p); $p =~ s{/[^/]*\z}{}) { unshift @missing, $p }
	my @made;
	for my $p (@missing) {
		unless (mkdir _fs($p), 0755) { _rmdirs(@made); return }
		push @made, $p;
	}
	return \@made;
}

my %ACTIVE;    # destinations in progress (guard) -> 1
my %PART;      # .part folders in progress (sweep does not touch them) -> 1
my $SEQ = 0;

# Hidden, unique copy name: <parent>/.<Album>.part-<pid>-<counter> (the scanner skips hidden ones).
sub part_path {
	my ($dest) = @_;
	my ($parent, $name) = $dest =~ m{\A(.*)/([^/]*)\z} ? ($1, $2) : ('', $dest);
	return "$parent/.$name.part-$$-" . ++$SEQ;
}

# Deletes leftover .part folders (old interrupted transfers) in $parent, except those in progress.
sub sweep_parts {
	my ($parent) = @_;
	my $pb = _fs($parent);
	opendir my $dh, $pb or return 0;
	my @old = grep { /\A\..*\.part-\d+-\d+\z/ } readdir $dh;
	closedir $dh;
	my $n = 0;
	for my $name (@old) {
		my $full = "$pb/$name";
		next if $PART{$full};
		next unless -d $full && !-l $full;
		File::Path::remove_tree($full, { error => \my $e });
		$n++;
	}
	return $n;
}

# After moving: an empty artist folder in CD-Rips is removed (rmdir, never recursive;
# never the rips root itself).
sub _prune_empty {
	my ($src, $rips) = @_;
	return unless defined $rips && length $rips;
	($src, $rips) = map { _clean($_) } ($src, $rips);
	my $p = $src;
	while ($p =~ s{/[^/]*\z}{} && length($p) > length($rips) && index($p, "$rips/") == 0) {
		last unless rmdir _fs($p);
	}
	return;
}

# move_async($src, $dest, spawn => sub(\@argv, $on_exit->($status)), on_done => sub($ok, $err, $warn),
#            rename => sub, rips_root => $dir)
# Same FS: rename right away (one directory operation). On EXDEV copying runs in an external
# process (cp -R into a hidden .part), so the LMS loop does not block while hundreds of MB are written to a disk that is
# waking up. After cp: size check, another destination check (rename would silently replace an empty folder),
# rename .part -> $dest, delete the source. On error the partial copy is deleted, the source stays.
# If the source cannot be deleted after the copy check: success with the warning 'source_not_removed'.
# on_done is called exactly once; an exception in it never changes the outcome of the move.
sub move_async {
	my ($src, $dest, %o) = @_;
	my $cb = $o{on_done} || sub { };
	my ($called, $owned, $made_ref);
	my $done = sub {
		return if $called++;
		delete $ACTIVE{$dest} if $owned;
		eval { $cb->(@_); 1 } or warn "Library on_done: $@";
		return;
	};
	my $rename = $o{rename} || sub { CORE::rename($_[0], $_[1]) };
	my ($s, $d) = (_fs($src), _fs($dest));
	return $done->(undef, 'busy') if $ACTIVE{$dest};
	return $done->(undef, 'not_found') unless -d $s;
	return $done->(undef, 'exists') if -e $d || -l $d;
	$ACTIVE{$dest} = $owned = 1;
	$made_ref = _make_parents($dest) or do { $done->(undef, 'mkdir_failed'); return };
	(my $parent = $dest) =~ s{/[^/]*\z}{};
	sweep_parts($parent);

	$! = 0;
	if ($rename->($s, $d)) {
		_prune_empty($src, $o{rips_root});
		return $done->(1, undef);
	}
	my $errno = $! + 0;
	my $spawn = $o{spawn};
	unless ($errno == POSIX::EXDEV() && $spawn) {
		_rmdirs(@$made_ref);
		return $done->(undef, 'move_failed');
	}

	my $part = part_path($dest);
	my $pb   = _fs($part);
	$PART{$pb} = 1;
	my $fail = sub {
		my ($code) = @_;
		File::Path::remove_tree($pb, { error => \my $e }) if -e $pb || -l $pb;
		delete $PART{$pb};
		_rmdirs(@$made_ref);
		return $done->(undef, $code);
	};
	my $started = eval {
		# cp -R without -a/-p: owner and permissions are not carried over. On exFAT/NTFS (AudioOS music disk, mounted with
		# uid=/umask=) chown is not allowed, so cp -a ended with an error ("failed to preserve ownership")
		# even though the files were copied -> copy_failed. The copy gets the destination's permissions (process umask).
		$spawn->([ 'cp', '-R', '--', $s, $pb ], sub {
			my ($status) = @_;
			return $fail->('copy_failed') if $status;
			return $fail->('verify_failed') unless eval { _verify_tree($src, $part); 1 };
			return $fail->('exists') if -e $d || -l $d;
			return $fail->('move_failed') unless CORE::rename($pb, $d);
			delete $PART{$pb};
			File::Path::remove_tree($s, { error => \my $e });
			if (-e $s) { return $done->(1, undef, 'source_not_removed') }
			_prune_empty($src, $o{rips_root});
			return $done->(1, undef);
		});
		1;
	};
	return $fail->('copy_failed') unless $started;
	return;
}

# move($src, $dest, rename => sub, rips_root => $dir) -> ($ok, $err, $warn)
# Synchronous, same file system only (one rename); across an FS boundary it reports 'move_failed' (for that
# there is move_async).
sub move {
	my ($src, $dest, %o) = @_;
	my @r;
	move_async($src, $dest, %o, spawn => undef, on_done => sub { @r = @_ });
	return @r;
}

# CLI for scanning only that folder: Slim::Control::Commands::rescanCommand takes 'full' + a file URL
# (_target) as singledir. The URL is UTF-8 percent-encoded.
sub rescan_cmd {
	my ($dest) = @_;
	my $url = _fs($dest);
	$url =~ s{([^A-Za-z0-9_.~/-])}{sprintf '%%%02X', ord $1}ge;
	return [ 'rescan', 'full', "file://$url" ];
}

use constant RESCAN_STEP => 30;      # s between checks whether LMS is still scanning
use constant RESCAN_MAX  => 1800;    # s, longest wait

# rescan_when_idle($dest, still_scanning => sub, timer => sub($s, $cb), run => sub(\@cmd), log => sub($msg))
# LMS skips a rescan (without a message) while another scan runs: then it waits for the scan to finish
# (a check every RESCAN_STEP s, at most RESCAN_MAX s), then only that folder is scanned; after the deadline it gives up.
sub rescan_when_idle {
	my ($dest, %o) = @_;
	my $cmd = rescan_cmd($dest);
	my $log = $o{log} || sub { };
	my $waited = 0;
	my $try;
	$try = sub {
		unless ($o{still_scanning}->()) {
			undef $try;
			return $o{run}->($cmd);
		}
		if ($waited >= RESCAN_MAX) {
			undef $try;
			return $log->("scan of $dest not started: LMS has been scanning for more than " . RESCAN_MAX . " s, giving up");
		}
		$log->("scan of $dest waits for the current LMS scan to finish") unless $waited;
		$waited += RESCAN_STEP;
		$o{timer}->(RESCAN_STEP, $try);
	};
	$try->();
	return;
}

1;
