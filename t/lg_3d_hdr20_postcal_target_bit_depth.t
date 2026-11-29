# The HDR20 post-cal shadow probe target must decode the probe code at the
# step's own depth. With Limited black/span fixed at the 10-bit 64/876, an
# 8-bit Limited probe (5% = code 27) decoded below black and the correction
# chased a 0-nit target.
use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use Test::More;
do "$Bin/../usr/bin/meter_lg_3d_autocal.pl"; die $@ if $@;
my $t=\&main::hdr20_postcal_target5_for_step;
my $ten=$t->({r=>108,g=>108,b=>108,input_max=>1023,pattern_signal_range=>"1"},1000);
my $eight=$t->({r=>27,g=>27,b=>27,input_max=>255,pattern_signal_range=>"1"},1000);
my $twelve=$t->({r=>432,g=>432,b=>432,input_max=>4095,pattern_signal_range=>"1"},1000);
ok($ten > 0,'10-bit Limited 5% target is above zero');
ok($eight > 0,'8-bit Limited 5% target is above zero') or diag("8-bit target=$eight");
ok(abs($eight-$ten)/$ten < 0.02,'8-bit and 10-bit Limited 5% codes give the same target')
 or diag("8-bit=$eight 10-bit=$ten");
ok(abs($twelve-$ten)/$ten < 0.02,'12-bit Limited 5% code gives the same target')
 or diag("12-bit=$twelve 10-bit=$ten");
is($t->({r=>16,input_max=>255,pattern_signal_range=>"1"},1000),0,'8-bit Limited black is 0 nits');
my $ten_full=$t->({r=>51,input_max=>1023,pattern_signal_range=>"2"},1000);
my $ten_full_ref=main::st2084_pq_to_linear(51/1023)*10000;
ok(abs($ten_full-$ten_full_ref)<1e-9,'Full range decoding is unchanged');
done_testing();
