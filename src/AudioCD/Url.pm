package Plugins::AudioCD::Url;

# Disc cover URL: one place for Menu, State, ProtocolHandler and Web (no LMS, so it can be loaded anywhere).
# "cd." in front of the discid keeps the path out of the LMS resizer (see the comment in Web.pm).

use strict;
use warnings;
use utf8;

# plugins/AudioCD/cover/cd.<discid>.jpg (relative, as Material wants it)
sub cover_url { my ($discid) = @_; return "plugins/AudioCD/cover/cd.$discid.jpg" }

1;
