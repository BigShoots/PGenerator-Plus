# When the DPG solver gives up and restores its best curve, the restored
# reading is what gets charted and returned. For the legal peak / white the
# target is the patch's own Y, so it must come from that best reading, not
# from the last (discarded, worse) measurement.
use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use Test::More;
my $worker="$Bin/../usr/bin/meter_lg_autocal.pl";
do $worker; die $@ if $@;
local *main::write_state=sub {};
local *main::log_line=sub {};
local *main::cancelled=sub {0};
local *main::api_json=sub { return {status=>'ok'} };

# First read is the best one (closest to D65); every later move drifts away
# and loses light, so the solver ends on a worse reading and restores.
my @seq=([0.3140,0.3300,100],[0.3200,0.3400,90],[0.3250,0.3450,80]);
my $n=0;
local *main::read_step=sub {
 my ($x,$y,$Y)=@{$seq[$n < $#seq ? $n : $#seq]}; $n++;
 return ({x=>$x,y=>$y,Y=>$Y,X=>$x*$Y/$y,Z=>(1-$x-$y)*$Y/$y},undef);
};
my $state={};
my @dpg=map { ($_ % 1024)*32 } 0..3071;
my @ret=eval { main::lg_autocal_26_run_sdr_1d_dpg_greyscale_inner(
 {signal_mode=>'sdr',target_gamma=>'bt1886',target_delta_e=>0.5},$state,
 {name=>'100%',ire=>100,r=>940,g=>940,b=>940,input_max=>1023},1023,'100%',3,100,
 0.3127,0.329,'filmMaker',\@dpg,[],1) };
is($@,'','SDR anchor loop completes');
ok($n >= 2,'solver took more than one reading');
my $returned=$ret[1]||{};
is($returned->{Y}+0,100,'returned reading is the restored best reading');
my @readings=grep { ($_->{autocal_target_label}||"") eq "100% full peak" } @{$state->{readings}||[]};
my $charted=$readings[-1]||{};
is($charted->{Y}+0,100,'charted reading is the best one');
ok(abs(($charted->{target_luminance}//0)-100)<1e-6,'charted peak target is the best reading\'s own Y')
 or diag("target_luminance=".($charted->{target_luminance}//'undef'));

# The HDR20 white restore follows the same rule (its full white path is not
# reachable from the test harness, so check the restore expression).
open(my $fh,'<',$worker) or die $!; my $src=do { local $/; <$fh> }; close $fh;
my @hdr=$src=~/my \$_tl_restore=\$is_white \? luminance\(([^;]*?)\) :/g;
is(scalar(@hdr),1,'one HDR20 white restore target');
like($hdr[0]||"",qr/\$best_reading/,'HDR20 white restore targets the best reading');
done_testing();
