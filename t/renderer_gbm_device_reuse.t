use strict;
use warnings;
use Test::More;
use FindBin qw($Bin);

# Each window setup (signal change in place, bit-depth change, standard DV)
# tears down EGL and the GBM surface. The GBM device must survive it and be
# reused: a fresh device per setup, never destroyed, strands the driver's
# buffer cache and the renderer grows by tens of MB per change.

sub read_file {
 open my $fh, '<', $_[0] or die "$_[0]: $!";
 local $/;
 return <$fh>;
}

for my $flavour (['Pi 4','ofxRPI4Window'],['Pi 5','ofxRPI4Window-pi5']) {
 my ($label,$dir)=@$flavour;
 my $src=read_file("$Bin/../src/$dir/src/ofxRPI4Window.cpp");
 my @creates=$src=~/^([^\n]*\bgbm_create_device\(device\);)/mg;
 is(scalar(@creates),3,"$label: three window setups create the device");
 my @guarded=$src=~/if \(!gbmDevice\)[^\n]*\n\s*gbmDevice = gbm_create_device\(device\);/g;
 is(scalar(@guarded),3,"$label: every creation reuses an existing device");
 my ($clean)=$src=~/(^void ofxRPI4Window::gbmClean\(\)\s*\{.*?^\})/ms;
 ok(defined $clean,"$label: gbmClean() located") or next;
 my $code=$clean=~s{/\*.*?\*/}{}gsr;
 $code=~s{//[^\n]*}{}g;
 unlike($code,qr/gbmDevice\s*=\s*NULL/,"$label: gbmClean() does not drop the device pointer");
 unlike($code,qr/gbm_device_destroy/,"$label: gbmClean() does not destroy the device the next setup reuses");
 like($code,qr/gbm_surface_destroy\(gbmSurface\)/,"$label: the surface is still destroyed per setup");
}
done_testing();
