package Plugins::AudioCD::MetaCache;

# JSON metadata cache per disc ID. Pure Perl, no Slim dependencies.
#   <dir>/<discid>.json         lookup result
#   <dir>/<discid>.manual.json  manual edit of the disc (wins, candidates stay)
#   <dir>/<discid>.jpg          cover (cover_path)

use strict;
use warnings;
use utf8;

use File::Path ();
use JSON::PP ();

sub new {
	my ($class, %a) = @_;
	die "dir is required\n" unless defined $a{dir} && length $a{dir};
	return bless { dir => $a{dir} }, $class;
}

sub valid_id {
	my ($id) = @_;
	return (defined $id && !ref $id && $id =~ /^[A-Za-z0-9._-]{28}\z/) ? 1 : 0;
}

sub _check { my ($id) = @_; die "invalid disc ID\n" unless valid_id($id); return $id }

sub _read {
	my ($path) = @_;
	return undef unless -f $path;
	open my $fh, '<:raw', $path or return undef;
	local $/;
	my $text = <$fh>;
	close $fh;
	my $data = eval { JSON::PP->new->utf8->decode($text) };
	return ref $data eq 'HASH' ? $data : undef;
}

sub _write {
	my ($self, $path, $data) = @_;
	File::Path::make_path($self->{dir}, { mode => 0755 }) unless -d $self->{dir};
	my $tmp = "$path.tmp$$";
	my $ok = eval {
		open my $fh, '>:raw', $tmp or die "cannot write $tmp: $!\n";
		print {$fh} JSON::PP->new->utf8->canonical->encode($data) or die "cannot write to $tmp: $!\n";
		close $fh or die "cannot close $tmp: $!\n";
		chmod 0644, $tmp;
		rename $tmp, $path or die "rename: $!\n";
		1;
	};
	unless ($ok) {
		my $err = $@;
		unlink $tmp;
		die $err;
	}
	return 1;
}

sub cover_path {
	my ($self, $id) = @_;
	return "$self->{dir}/" . _check($id) . '.jpg';
}

sub put {
	my ($self, $id, $result) = @_;
	_check($id);
	return $self->_write("$self->{dir}/$id.json", $result);
}

sub put_manual {
	my ($self, $id, $disc) = @_;
	_check($id);
	return $self->_write("$self->{dir}/$id.manual.json", $disc);
}

# Deletes the manual edit (choosing a release after it is the user's newer decision). -> 1 deleted, 0 there was none
sub delete_manual {
	my ($self, $id) = @_;
	_check($id);
	my $p = "$self->{dir}/$id.manual.json";
	return 0 unless -e $p;
	unlink $p or die "cannot delete $p: $!\n";
	return 1;
}

# Seconds since the lookup result was written (undef: no result file).
sub age {
	my ($self, $id) = @_;
	return undef unless valid_id($id);
	my @st = stat "$self->{dir}/$id.json";
	return @st ? time - $st[9] : undef;
}

sub get {
	my ($self, $id) = @_;
	return undef unless valid_id($id);
	my $result = _read("$self->{dir}/$id.json");
	my $manual = _read("$self->{dir}/$id.manual.json");
	if ($manual) {
		$result ||= { discid => $id, cddbid => $manual->{cddbid}, candidates => [], selected => 0, cover_urls => [] };
		$result->{disc} = { %$manual, source => 'manual' };
	}
	return $result;
}

1;
