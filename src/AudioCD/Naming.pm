package Plugins::AudioCD::Naming;

# File and folder names safe for Windows/Samba. Pure Perl, no Slim dependencies.
# All inputs are Perl character strings; fs_bytes gives UTF-8 bytes for the file system.

use strict;
use warnings;
use utf8;

use Encode ();

use constant MAX_BYTES => 200;

my %RESERVED = map { (uc($_) => 1) } (qw(CON PRN AUX NUL), (map { ("COM$_", "LPT$_") } 1 .. 9));

sub sanitize {
    my ($str) = @_;
    $str = '' unless defined $str;

    $str =~ s{[:/]}{-}g;
    $str =~ s/[?*"<>|\\]//g;
    $str =~ s{[\x00-\x1f\x7f]}{}g;

    $str = _trim($str);
    $str = _cut($str);
    $str = _trim($str);
    return 'Unknown' if $str eq '';

    # A dot at the start gives a hidden folder/file (Samba, the LMS scanner skips it): each -> '_'
    $str =~ s/\A(\.+)/'_' x length $1/e;

    # A reserved name applies with an extension too: CON.txt -> CON_.txt
    if ($str =~ /\A([^.]*)(.*)\z/s && $RESERVED{ uc $1 }) {
        $str = $1 . '_' . $2;
    }
    return $str;
}

# Strips spaces and dots from the end (Windows does not allow them) and spaces from the start.
sub _trim {
    my ($s) = @_;
    $s =~ s{\A\s+}{};
    $s =~ s{[\s.]+\z}{};
    return $s;
}

# At most $limit UTF-8 bytes (MAX_BYTES by default), cut at a character boundary.
sub _cut {
    my ($s, $limit) = @_;
    $limit = MAX_BYTES unless defined $limit;
    return $s if _blen($s) <= $limit;
    my $out = '';
    my $len = 0;
    for my $ch (split //, $s) {
        my $l = _blen($ch);
        last if $len + $l > $limit;
        $out .= $ch;
        $len += $l;
    }
    return $out;
}

sub _blen { return length(Encode::encode('UTF-8', $_[0])) }

# Cut to the limit and strip dots/spaces from the end again; empty -> Unknown.
sub _fit {
    my ($s, $limit) = @_;
    $s = _trim(_cut($s, $limit));
    return $s eq '' ? 'Unknown' : $s;
}

# album_folder_name(mode, artist, year, album): the same rule as albumFolderName() in audiocd.js.
# A missing artist or year is left out; an unknown mode gives the album alone.
sub album_folder_name {
    my ($mode, $artist, $year, $album) = @_;
    $mode  = 'album' unless defined $mode;
    $album = '' unless defined $album;
    my $a = defined $artist ? $artist : '';
    $a =~ s/\A\s+|\s+\z//g;
    my ($y) = (defined $year ? $year : '') =~ /\b(\d{4})\b/;
    $y = '' unless defined $y;
    return "$a - $album" if $mode eq 'artist_album' && length $a;
    return "$a - " . (length $y ? "($y) " : '') . $album if $mode eq 'artist_year_album' && length $a;
    return "($y) $album" if $mode eq 'artist_year_album' && length $y;
    return "$y - $album" if $mode eq 'year_album' && length $y;
    return $album;
}

# album_dir(root, disc, mode): <root>/<artist>/<album folder name>, or one level <root>/<name>
# when the name already holds the artist (artist_album, artist_year_album). Idea and first patch: melomane13.
sub album_dir {
    my ($root, $disc, $mode) = @_;
    my $artist = $disc->{compilation} ? 'Various Artists' : $disc->{artist};
    my $name = album_folder_name($mode, $artist, $disc->{year}, $disc->{album});
    my $has_artist = defined $mode && ($mode eq 'artist_album' || $mode eq 'artist_year_album')
        && defined $artist && $artist =~ /\S/;
    return join('/', $root, sanitize($name)) if $has_artist;
    return join('/', $root, sanitize($artist), sanitize($name));
}

# The whole file name (with "NN - " and ".flac") fits in MAX_BYTES bytes.
sub track_file {
    my ($disc, $track) = @_;
    my $nn  = sprintf('%02d - ', $track->{n} || 0);
    my $ext = '.flac';
    my $title = sanitize($track->{title});
    if ($disc->{compilation}) {
        my $artist = defined $track->{artist} && length $track->{artist} ? $track->{artist} : $disc->{artist};
        $artist = sanitize($artist);
        my $avail = MAX_BYTES - _blen($nn) - _blen($ext) - 3;    # 3 = " - "
        if (_blen($artist) + _blen($title) > $avail) {
            my $alimit = int($avail / 2);
            my $room   = $avail - _blen($title);
            $alimit = $room if $room > $alimit;
            $artist = _fit($artist, $alimit);
            $title  = _fit($title, $avail - _blen($artist));
        }
        return $nn . "$artist - $title" . $ext;
    }
    $title = _fit($title, MAX_BYTES - _blen($nn) - _blen($ext));
    return $nn . $title . $ext;
}

sub disc_subdir {
    my ($disc) = @_;
    return '' if !$disc->{disc_total} || $disc->{disc_total} <= 1;
    return 'Disc ' . ($disc->{disc_number} || 1);
}

# Appends " (N)" to the last component; the component stays within MAX_BYTES bytes.
sub unique_dir {
    my ($path, $exists_cb) = @_;
    return $path unless $exists_cb->($path);
    my ($dir, $comp) = $path =~ m{\A(.*/)?([^/]*)\z}s;
    $dir = '' unless defined $dir;
    my $i = 2;
    while (1) {
        my $suffix = " ($i)";
        my $cand = $dir . _fit($comp, MAX_BYTES - _blen($suffix)) . $suffix;
        return $cand unless $exists_cb->($cand);
        $i++;
    }
}

sub fs_bytes {
    my ($str) = @_;
    return Encode::encode('UTF-8', defined $str ? $str : '');
}

1;
