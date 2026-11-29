#!/usr/bin/perl
# oldman #70: the Auto Cal worker's reset loops stop on an LG
# calibration-permission refusal instead of repeating it three times.
use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use Test::More;

my $rc=do "$Bin/../usr/bin/meter_lg_autocal.pl";
ok(defined $rc,'worker loads') or diag($@);

my $refusal={status=>'error',error_code=>'lg-calibration-permission',permission_cause=>'webos26-calibration-policy',
 message=>'LG TV is paired and accepts normal commands, but CAL_START returned 401: blocked.'};
ok(main::lg_calibration_permission_refusal($refusal),'permission refusal recognised');
ok(!main::lg_calibration_permission_refusal({status=>'error',error_code=>'lg-calibration-start-rejected'}),'driver rejection is not a permission refusal');
ok(!main::lg_calibration_permission_refusal(undef),'no reply is not a permission refusal');

my ($calls,$reply)=(0,$refusal);
local *main::api_json=sub { $calls++; return $reply; };
local *main::end_calibration_mode=sub { {status=>'ok'} };
local *main::write_state=sub {};
local *main::log_line=sub {};
local *main::cancelled=sub { 0 };
local *main::autocal_ddc_reset_diag_log=sub {};
local *main::autocal_config_is_touchup=sub { 0 };
local *CORE::GLOBAL::sleep=sub { 0 };
my $message=main::reset_ddc_baseline_for_autocal({reset_ddc_baseline=>1,signal_mode=>'sdr',picture_mode=>'expert1'},{});
is($calls,1,'DDC reset stops after a permission refusal');
is($message,$refusal->{message},'the refusal message is reported');

$reply={status=>'error',message=>'timeout'};$calls=0;
main::reset_ddc_baseline_for_autocal({reset_ddc_baseline=>1,signal_mode=>'sdr',picture_mode=>'expert1'},{});
is($calls,3,'other failures still retry');

open(my $fh,'<',"$Bin/../usr/bin/meter_lg_autocal.pl") or die $!;
my $src=do { local $/; <$fh> };
is(scalar(() = $src =~ /last if\(lg_calibration_permission_refusal\(\$response\)\);/g),3,'factory-level, HDR baseline and DDC reset loops all stop on a permission refusal');
done_testing();
