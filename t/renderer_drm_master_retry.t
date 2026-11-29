use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);

# The daemon runs root DRM helpers right after it spawns the renderer. If one
# holds DRM master when InitDRM() asks for it, a single drmSetMaster() call
# fails and the renderer used to exit ("Pattern renderer failed to start").
# Both window flavours must retry for a bounded time, reopening the node when
# the fd was opened while a helper was master, before the authorize fallback.

sub read_file {
 open my $fh, '<', $_[0] or die "$_[0]: $!";
 local $/;
 return <$fh>;
}

for my $flavour (['Pi 4','ofxRPI4Window'],['Pi 5','ofxRPI4Window-pi5']) {
 my ($label,$dir)=@$flavour;
 my $src=read_file("$Bin/../src/$dir/src/ofxRPI4Window.cpp");
 my ($init)=$src=~/(^bool ofxRPI4Window::InitDRM\(\)\s*\{.*?^\})/ms;
 ok(defined $init,"$label: InitDRM() located") or next;
 my ($block)=$init=~/(ret = drmSetMaster\(device\);.*?failed to set drm master)/s;
 ok(defined $block,"$label: drmSetMaster precedes the authorize fallback") or next;
 my @calls=$block=~/drmSetMaster\(device\)/g;
 ok(@calls>=2,"$label: drmSetMaster is retried");
 like($block,qr/for\s*\(int\s+\w+\s*=\s*\d+;[^;]*;\s*\w+\+\+\)/,"$label: retry loop is bounded");
 like($block,qr/usleep\(\d+\)/,"$label: retries are spaced");
 like($block,qr/EACCES/,"$label: EACCES (fd never granted master) is handled");
 like($block,qr/open\(/,"$label: the device node is reopened");
 like($block,qr/DRM_CLIENT_CAP_ATOMIC/,"$label: client caps are re-applied on the new fd");
}

# Pi 4 budget: 40 x 50 ms, about 2 s before falling back.
my $pi4=read_file("$Bin/../src/ofxRPI4Window/src/ofxRPI4Window.cpp");
my ($pi4block)=$pi4=~/(ret = drmSetMaster\(device\);.*?failed to set drm master)/s;
like($pi4block,qr/attempt <= 40/,'Pi 4: retry count');
like($pi4block,qr/usleep\(50000\)/,'Pi 4: retry interval');
like($pi4block,qr/EBUSY/,'Pi 4: EBUSY (helper holds master now) is retried');

done_testing();
