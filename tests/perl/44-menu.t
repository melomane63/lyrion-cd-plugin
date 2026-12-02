use strict;
use warnings;
use utf8;
use Test::More;

binmode(Test::More->builder->$_, ":encoding(UTF-8)") for qw(output failure_output todo_output);

use Plugins::AudioCD::Menu;

my $id = 'dBFBpdDGyUnu4ofAwN5ZrxozKwM-';
my $disc = {
	artist => 'Pink Floyd', album => 'The Wall',
	tracks => [
		{ n => 1, title => 'In the Flesh?', artist => 'Pink Floyd', length => 199 },
		{ n => 2, title => 'The Thin Ice',  artist => undef,        length => 148 },
		{ n => 4, title => 'Another Brick', artist => 'Gilmour',    length => 191 },
	],
};
# track 3 is a data track (enhanced CD) and does not go into the menu
my $toc = { tracks => [ { n => 1 }, { n => 2 }, { n => 3, data => 1 }, { n => 4 } ] };

my $ready = { status => 'ready', discid => $id, metadata => $disc, toc => $toc, cover => 1,
	cover_url => "/plugins/AudioCD/cover/cd.$id.jpg", drive_busy => 'none', rip => {}, missing_tools => [] };

my @ran;
my %opts = (
	string  => sub { my ($tok, @a) = @_; return @a ? "$tok(" . join(',', @a) . ')' : $tok },
	profile => 'secure',
	run     => sub { my ($client, $cmd) = @_; push @ran, [@$cmd]; return (1, undef) },
);

sub feed {
	my ($snap, %o) = @_;
	my $res;
	Plugins::AudioCD::Menu::feed('CLIENT', sub { $res = shift }, {}, $snap, { %opts, %o });
	return $res;
}
sub names { return [ map { $_->{name} } @{ $_[0]{items} } ] }

# ---------- no disc ----------
for my $st ('empty', 'error') {
	my $r = feed({ status => $st, discid => undef, metadata => undef });
	is_deeply names($r), [ 'PLUGIN_AUDIOCD_UI_NO_DISC', 'PLUGIN_AUDIOCD_UI_LOAD_CD' ], "$st: 'No disc' + 'Load CD'";
	is $r->{items}[0]{type}, 'text', "$st: the first item is text";
}
{
	@ran = ();
	my $r = feed({ status => 'empty' });
	my $load = $r->{items}[1];
	is ref $load->{url}, 'CODE', 'Load CD is a link with an action';
	my $sub;
	$load->{url}->('CLIENT', sub { $sub = shift }, {});
	is_deeply \@ran, [ [ 'audiocd', 'load' ] ], 'Load CD sends audiocd load';
	is $sub->{items}[0]{type}, 'text', 'the answer is text';
}
is_deeply names(feed({ status => 'reading' })), ['PLUGIN_AUDIOCD_UI_READING'], 'reading: only the reading message';
is_deeply names(feed(undef)), [ 'PLUGIN_AUDIOCD_UI_NO_DISC', 'PLUGIN_AUDIOCD_UI_LOAD_CD' ], 'without a snapshot: like empty';

# ---------- has a disc ----------
{
	my $r = feed($ready);
	is $r->{name}, 'PLUGIN_AUDIOCD', 'root title: Audio CD';
	my @it = @{ $r->{items} };
	is scalar(@it), 3, 'disc + rip + eject (no "Play all")';
	my $d = $it[0];
	is $d->{name}, 'Pink Floyd – The Wall', 'disc: Artist - Album';
	is $d->{type}, 'playlist', 'the disc is a playlist item (Material: the header gets Play/Add)';
	is $d->{line2}, 'PLUGIN_AUDIOCD_MENU_TRACKS(3)', 'subtitle: number of tracks';
	is $d->{image}, "plugins/AudioCD/cover/cd.$id.jpg", 'disc cover via the plugin route';
	is_deeply $d->{itemActions}{play}{command}, [ 'audiocd', 'play' ], 'Play of the disc goes via audiocd play (cache)';
	is_deeply $d->{itemActions}{play}{fixedParams}, { track => 1 }, 'Play of the disc from the first track';
	is_deeply $d->{itemActions}{items}{command}, [ 'browselibrary', 'items' ], 'opening the disc: browselibrary items';
	is_deeply $d->{itemActions}{items}{fixedParams}, { mode => 'audiocd', item_id => '0' }, 'opening the disc: the first root item';
	ok !exists $d->{itemActions}{add}, 'Add is the default (playlist add of all tracks of the item)';
	ok !exists $d->{url}, 'the disc has no url (not added as one track)';

	my @tr = @{ $d->{items} };
	is scalar(@tr), 3, '3 audio tracks (the data track is skipped)';
	is_deeply [ map { $_->{url} } @tr ], [ "audiocd://$id/1", "audiocd://$id/2", "audiocd://$id/4" ], 'track url audiocd://<discid>/<n>';
	is_deeply [ map { $_->{type} } @tr ], [ ('audio') x 3 ], 'type audio';
	is $tr[0]{name}, '1. In the Flesh?', 'track name with its number';
	is $tr[0]{image}, "plugins/AudioCD/cover/cd.$id.jpg", 'track cover';
	is $tr[1]{line2}, 'Pink Floyd', 'disc artist when the track has none';
	is $tr[2]{line2}, 'Gilmour', 'track artist';
	is $tr[0]{secs}, 199, 'duration';
	my $pa = $tr[2]{itemActions}{play};
	is_deeply $pa->{command}, [ 'audiocd', 'play' ], 'play of a track goes via audiocd play (cache)';
	is_deeply $pa->{fixedParams}, { track => 4 }, 'play of a track carries its number';
	is scalar(grep { ref $_->{url} } @it), 2, 'root actions (rip, eject) are links with an action';

	is $it[1]{name}, 'PLUGIN_AUDIOCD_MENU_RIP(PLUGIN_AUDIOCD_UI_PROFILE_SECURE)', 'Rip (<profile>)';
	is $it[2]{name}, 'PLUGIN_AUDIOCD_UI_EJECT', 'Eject';

	@ran = ();
	my $out;
	$it[1]{url}->('CLIENT', sub { $out = shift }, {});
	is_deeply \@ran, [ [ 'audiocd', 'rip' ] ], 'Rip sends audiocd rip';
	is $out->{items}[0]{name}, 'PLUGIN_AUDIOCD_UI_RIP_STARTED', 'message about the rip start';
	@ran = ();
	$it[2]{url}->('CLIENT', sub { $out = shift }, {});
	is_deeply \@ran, [ [ 'audiocd', 'eject' ] ], 'Eject sends audiocd eject';
	is $out->{items}[0]{name}, 'PLUGIN_AUDIOCD_UI_EJECTING', 'message about the eject';
}

# an action error is shown as text
{
	my $r = feed($ready, run => sub { return (undef, { error => 'drive_busy' }) });
	my $out;
	$r->{items}[1]{url}->('CLIENT', sub { $out = shift }, {});
	is $out->{items}[0]{name}, 'PLUGIN_AUDIOCD_ERR_DRIVE_BUSY', 'error -> message for the code';
	is $out->{items}[0]{type}, 'text', 'the error is text';
}

# 1.0.1: errors of the drive helper process (load ok:0) have their own message in strings.txt
{
	open my $fh, '<:encoding(UTF-8)', 'lib/Plugins/AudioCD/strings.txt' or die $!;
	my %have = map { /^(PLUGIN_AUDIOCD_\w+)\s*$/ ? ($1 => 1) : () } <$fh>;
	my %real = (string => sub { my ($tok) = @_; return $have{$tok} ? $tok : undef });
	for my $code (qw(helper drive_timeout)) {
		my $r = feed($ready, %real, run => sub { return (undef, { error => $code }) });
		my $out;
		$r->{items}[1]{url}->('CLIENT', sub { $out = shift }, {});
		is $out->{items}[0]{name}, 'PLUGIN_AUDIOCD_ERR_' . uc($code), "error $code -> its own message (not ERR_UNKNOWN)";
	}
}

# strings that do not exist: error -> ERR_UNKNOWN, profile -> the value itself
{
	my %miss = (string => sub { my ($tok, @a) = @_; return ($tok =~ /ERR_WEIRD|UI_PROFILE_/) ? undef : @a ? "$tok(" . join(",", @a) . ")" : $tok });
	my $r = feed($ready, %miss, run => sub { return (undef, { error => 'weird' }) });
	my $out;
	$r->{items}[1]{url}->('CLIENT', sub { $out = shift }, {});
	is $out->{items}[0]{name}, 'PLUGIN_AUDIOCD_ERR_UNKNOWN', 'unknown error code -> ERR_UNKNOWN';
	is $r->{items}[1]{name}, "PLUGIN_AUDIOCD_MENU_RIP(secure)", "profile without a string: the value itself is shown";
}

# no cover: generic CD; no artist/album: unknown album
{
	my $r = feed({ %$ready, cover => 0, cover_url => undef, metadata => { tracks => [ { n => 1, title => 'x' } ] }, toc => { tracks => [ { n => 1 } ] } });
	is $r->{items}[0]{image}, 'plugins/AudioCD/cd-generic.png', 'no cover -> generic CD';
	is $r->{items}[0]{items}[0]{image}, 'plugins/AudioCD/cd-generic.png', 'track: generic CD';
	is $r->{items}[0]{name}, 'PLUGIN_AUDIOCD_UI_UNTITLED', 'no metadata: unknown album';
}

# ---------- node for My Music ----------
{
	my $n = Plugins::AudioCD::Menu::node(sub { 'FEED' });
	is $n->{type}, 'link', 'node: link';
	is $n->{id}, 'audiocd', 'node: id';
	is $n->{name}, 'PLUGIN_AUDIOCD', 'node: name';
	is $n->{homeMenuText}, 'PLUGIN_AUDIOCD', 'node: homeMenuText';
	is $n->{icon}, 'plugins/AudioCD/cd-generic.png', 'node: icon';
	is $n->{jiveIcon}, 'plugins/AudioCD/cd-generic.png', 'node: jiveIcon';
	is $n->{weight}, 95, 'node: weight';
	is $n->{feed}->(), 'FEED', 'node: feed';
}

done_testing;
