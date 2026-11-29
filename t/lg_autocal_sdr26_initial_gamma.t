# The SDR26 DPG solver seeds its damping gamma from the
# lg_autocal_sdr26_dpg_initial_gamma config key. The seed used to be set to
# 2.2 and then only replaced "if undefined", so the key had no effect.
use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use Test::More;
my $worker="$Bin/../usr/bin/meter_lg_autocal.pl";
do $worker; die $@ if $@;
ok(defined(&main::lg_autocal_sdr26_dpg_initial_gamma),'seed helper exists') or do { done_testing(); exit; };
my $g=\&main::lg_autocal_sdr26_dpg_initial_gamma;
is($g->({}),2.2,'unset key keeps 2.2');
is($g->(undef),2.2,'no config keeps 2.2');
is($g->({lg_autocal_sdr26_dpg_initial_gamma=>2.4}),2.4,'configured 2.4 is honoured');
is($g->({lg_autocal_sdr26_dpg_initial_gamma=>"1.9"}),1.9,'string value is honoured');
is($g->({lg_autocal_sdr26_dpg_initial_gamma=>""}),2.2,'empty value keeps 2.2');
is($g->({lg_autocal_sdr26_dpg_initial_gamma=>"abc"}),2.2,'non-numeric value keeps 2.2');
is($g->({lg_autocal_sdr26_dpg_initial_gamma=>0.8}),1.5,'clamped low');
is($g->({lg_autocal_sdr26_dpg_initial_gamma=>4}),3.0,'clamped high');
# The solver must take its seed from the helper.
open(my $fh,'<',$worker) or die $!; my $src=do { local $/; <$fh> }; close $fh;
my ($body)=$src=~/^sub lg_autocal_26_run_sdr_1d_dpg_greyscale_inner \{(.*?)^\}/ms;
like($body,qr/my \$gamma_effective=lg_autocal_sdr26_dpg_initial_gamma\(\$config\);/,'SDR26 solver seeds gamma from the config helper');
done_testing();
