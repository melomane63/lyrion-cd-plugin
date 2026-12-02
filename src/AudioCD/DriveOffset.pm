package Plugins::AudioCD::DriveOffset;

# Pure Perl, no LMS: the drive's read offset from AccurateRip's public drive list.
# The drive reports vendor and model (SCSI INQUIRY, in sysfs); AccurateRip lists drives as
# "VENDOR - MODEL" with the offset, the number of submissions and the share that agree.
# Only an exact match is used (vendor+model, or the model alone when every row with that model
# has the same offset): a wrong offset is worse than none, because cyanrip then reports
# AccurateRip mismatches for every track.

use strict;
use warnings;
use utf8;

use Cwd ();
use File::Basename ();

use constant URL       => 'http://www.accuraterip.com/driveoffsets.htm';
use constant RECHECK   => 30 * 86400;    # s, a drive that is not in the list is looked up again after this
use constant RETRY     => 86400;         # s, after a failed download

# drive_ident($device, sys => '/sys/block') -> { vendor, model } or undef.
# /dev/cdrom is usually a link to sr0: the link is followed to find the sysfs name.
sub drive_ident {
	my ($device, %opt) = @_;
	my $sys = $opt{sys} // '/sys/block';
	return undef unless defined $device && length $device;
	my $real = -l $device ? (Cwd::abs_path($device) // $device) : $device;
	my $name = File::Basename::basename($real);
	return undef unless $name =~ /^[A-Za-z0-9._-]+\z/;
	my %id;
	for my $f (qw(vendor model)) {
		my $path = "$sys/$name/device/$f";
		open my $fh, '<', $path or return undef;
		my $v = <$fh>;
		close $fh;
		$v = '' unless defined $v;
		$v =~ s/[\x00-\x1f]//g;
		$v =~ s/^\s+|\s+\z//g;
		$id{$f} = $v;
	}
	return length $id{model} ? \%id : undef;
}

sub _text {
	my ($s) = @_;
	$s =~ s/<[^>]*>//g;
	$s =~ s/&nbsp;/ /gi;
	$s =~ s/&amp;/&/gi;
	$s =~ s/&lt;/</gi;
	$s =~ s/&gt;/>/gi;
	$s =~ s/\s+/ /g;
	$s =~ s/^ | \z//g;
	return $s;
}

# parse($html) -> [ { drive, vendor, model, offset (number or undef), submitted, agree } ]
# Rows of the table: drive, offset ("+6", "-1164", "[Purged]"), submitted, percentage agreeing.
sub parse {
	my ($html) = @_;
	my @rows;
	return \@rows unless defined $html;
	while ($html =~ m{<tr[^>]*>(.*?)</tr>}gis) {
		my @td = map { _text($_) } ($1 =~ m{<td[^>]*>(.*?)</td>}gis);
		next unless @td >= 4;
		my ($drive, $off, $sub, $agree) = @td[0 .. 3];
		next unless length $drive && $sub =~ /^\d+\z/;
		my ($vendor, $model) = $drive =~ /^(.*?)\s*-\s+(.*)\z/ ? ($1, $2) : ('', $drive);
		push @rows, {
			drive     => $drive,
			vendor    => $vendor,
			model     => $model,
			offset    => $off =~ /^([+-]?\d{1,4})\z/ ? $1 + 0 : undef,
			submitted => $sub + 0,
			agree     => $agree =~ /^(\d{1,3})%\z/ ? $1 + 0 : undef,
		};
	}
	return \@rows;
}

sub _key { my ($s) = @_; $s = uc($s // ''); $s =~ s/\s+//g; return $s }

# The list names some vendors differently from what the drive reports (noted on the page itself).
our %VENDOR_ALIAS = (_key('HL-DT-ST') => _key('LG Electronics'), JLMS => _key('Lite-ON'), MATSHITA => _key('Panasonic'));

# find(\@rows, $vendor, $model) -> { offset, drive, submitted, agree, match => 'exact'|'model' } or undef
sub find {
	my ($rows, $vendor, $model) = @_;
	my ($v, $m) = (_key($vendor), _key($model));
	return undef unless length $m;
	my @ok = grep { defined $_->{offset} } @{ $rows || [] };

	my %vendors = map { $_ => 1 } $v, $VENDOR_ALIAS{$v} // ();
	my @exact = grep { $vendors{ _key($_->{vendor}) } && _key($_->{model}) eq $m } @ok;
	# rows without a vendor carry it in the model field ("- PIONEER DVD-RW DVR-221")
	push @exact, grep { !length $_->{vendor} && _key($_->{model}) eq "$v$m" } @ok if length $v;
	return _best(\@exact, 'exact') if @exact;

	my @model = grep { _key($_->{model}) eq $m } @ok;
	my %offs = map { $_->{offset} => 1 } @model;
	return keys %offs == 1 ? _best(\@model, 'model') : undef;
}

# Several rows can match (the same drive under different firmware names): the most submissions win.
sub _best {
	my ($rows, $match) = @_;
	my ($r) = sort { $b->{submitted} <=> $a->{submitted} } @$rows;
	return { offset => $r->{offset}, drive => $r->{drive}, submitted => $r->{submitted}, agree => $r->{agree}, match => $match };
}

# ident_key({vendor, model}) -> "VENDOR|MODEL" (what a cached lookup belongs to)
sub ident_key { my ($id) = @_; return $id ? "$id->{vendor}|$id->{model}" : '' }

# needs_lookup($cached, $ident, $now): is the cached result missing, for another drive, or due again?
sub needs_lookup {
	my ($c, $id, $now) = @_;
	return 0 unless $id;
	return 1 unless ref $c eq 'HASH' && ($c->{key} // '') eq ident_key($id);
	return 0 if $c->{found};
	my $wait = $c->{failed} ? RETRY : RECHECK;
	return ($now - ($c->{at} // 0)) >= $wait ? 1 : 0;
}

# result($ident, $html_or_undef, $now) -> the value stored in the driveOffsetAuto pref.
# undef html = the download failed.
sub result {
	my ($id, $html, $now) = @_;
	my %r = (key => ident_key($id), vendor => $id->{vendor}, model => $id->{model}, at => $now);
	unless (defined $html) {
		$r{failed} = 1;
		return \%r;
	}
	my $rows = parse($html);
	unless (@$rows) {    # a changed page is a failure, not "drive unknown"
		$r{failed} = 1;
		return \%r;
	}
	my $hit = find($rows, $id->{vendor}, $id->{model});
	return { %r, found => 0 } unless $hit;
	return { %r, found => 1, %$hit };
}

# offset_for($pref_value, $auto) -> (offset or undef, source 'pref'|'accuraterip'|undef)
# A value typed in the settings always wins; empty means the AccurateRip list, if it knew the drive.
sub offset_for {
	my ($pref, $auto) = @_;
	return ($pref + 0, 'pref') if defined $pref && length $pref;
	return ($auto->{offset} + 0, 'accuraterip') if ref $auto eq 'HASH' && $auto->{found} && defined $auto->{offset};
	return (undef, undef);
}

1;
