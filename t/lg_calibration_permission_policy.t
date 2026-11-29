use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use Test::More;
use JSON::PP ();

# CAL_START 401 messaging (oldman #70): a zero-permission key (clearing the
# LG Connect Apps entry and re-pairing helps) is reported differently from the
# webOS 26 third-party calibration policy (re-pairing cannot help).

ok(defined(do "$Bin/../usr/sbin/pgenerator-lg"), 'helper loads') or die $@;

my (@requests,$ordinary_reply,$closed);
local *main::diag_log_append=sub {};
local *PGCalibrationLog::event=sub {};
local *main::websocket_close=sub { $closed++; 1 };
local *main::lg_request=sub {
 my ($session,$id,$uri)=@_;
 push @requests,$uri;
 return $ordinary_reply;
};
my $volume_ok={type=>'response',payload=>{returnValue=>JSON::PP::true(),volume=>12}};
my $denied={type=>'error',error=>'401 insufficient permissions',payload=>{}};

my %g6=(platform_year=>2026,platform_model=>'HE_DTV_W26G_AFABATAA',series=>'G6',model_name=>'OLED65G6',webos_release=>'11.0.0',product_name=>'webOSTV 26',generation_id=>'lg2022plus_oled');
my %c6=(platform_year=>2026,platform_model=>'HE_DTV_W26O_AFABATAA',series=>'C6',model_name=>'OLED65C6',generation_id=>'lg2022plus_oled');
my %g3=(platform_year=>2023,platform_model=>'HE_DTV_W23O_AFABATAA',series=>'G3',model_name=>'OLED55G36LA',webos_release=>'9.2.2',product_name=>'webOSTV 23',generation_id=>'lg2022plus_oled');

# webOS 26 markers.
ok(main::lg_generation_is_webos26(\%g6),'W26 platform year is webOS 26');
ok(main::lg_generation_is_webos26({webos_release=>'11.1.0'}),'release 11 is webOS 26');
ok(main::lg_generation_is_webos26({product_name=>'webOSTV 26'}),'year-form product name is webOS 26');
ok(main::lg_generation_is_webos26({product_name=>'webOSTV 11.0'}),'release-form product name is webOS 26');
ok(!main::lg_generation_is_webos26(\%g3),'2023 G3 is not webOS 26');
ok(!main::lg_generation_is_webos26({product_name=>'webOSTV 23'}),'webOSTV 23 product name is not webOS 26');
ok(!main::lg_generation_is_webos26({product_name=>'webOSTV 6.0',webos_release=>'6.5.3'}),'webOS 6 is not webOS 26');
ok(!main::lg_generation_is_webos26({}),'no evidence is not webOS 26');

# TV library note on the G6/M6 profile.
my $g6_profile=main::lg_generation_profile(\%g6);
my $session_policy=$g6_profile->{calibration_capabilities}{session};
is($session_policy->{known_policy},'webos26-third-party-calibration-denied','G6 profile carries the known-policy marker');
like($session_policy->{note},qr/re-pairing does not change it/i,'G6 policy note says re-pairing will not help');
ok(grep({ $_ eq 'lg/model/2026-alpha11-gallery-oled' } @{$g6_profile->{capability_applied_profiles}}),'policy comes from the 2026 gallery profile');
ok(!main::lg_generation_profile(\%g3)->{calibration_capabilities}{session}{known_policy},'G3 has no calibration policy note');
is(main::lg_generation_calibration_policy(\%g6),'webos26-third-party-calibration-denied','G6 policy resolved from the library');
is(main::lg_generation_calibration_policy(\%c6),'webos26-third-party-calibration-denied','other webOS 26 sets fall back to the release markers');
is(main::lg_generation_calibration_policy(\%g3),'','older sets have no policy');

# Direct classifier.
@requests=(); $ordinary_reply=$volume_ok;
my $r=main::lg_calibration_permission_error({},\%g6,1,{active_picture_mode=>'cinema'});
is($r->{status},'error','policy outcome is an error');
is($r->{error_code},'lg-calibration-permission','stable error code retained');
is($r->{permission_cause},'webos26-calibration-policy','webOS 26 with working ordinary command is the policy case');
is_deeply(\@requests,['audio/getVolume'],'one ordinary command checks the key');
like($r->{message},qr/Re-pairing will not help; LG firmware blocks third-party calibration/,'message says re-pairing will not help');
like($r->{repair_hint},qr/^Re-pairing will not help\./,'hint leads with re-pairing will not help');
unlike($r->{repair_hint},qr/LG Connect Apps|pair from Display/i,'policy hint does not send the user into a repair loop');
ok(!$r->{needs_repair},'policy case does not request repair');
is($r->{active_picture_mode},'cinema','caller context preserved');

@requests=(); $ordinary_reply=$volume_ok;
$r=main::lg_calibration_permission_error({},\%g3,1,{});
is($r->{permission_cause},'zero-permission-key','older TV: zero-permission key');
is_deeply(\@requests,[],'no extra request on a TV without the policy');
like($r->{message},qr/CAL_START returned 401/,'zero-permission message keeps the 401 detail');
like($r->{repair_hint},qr/Clear the existing LG Connect Apps entry.*pair from Display again/,'zero-permission hint says clearing and re-pairing helps');
unlike($r->{repair_hint},qr/webOS 26/,'no webOS 26 caveat on an older TV');

@requests=(); $ordinary_reply=$denied;
$r=main::lg_calibration_permission_error({},\%g6,1,{});
is($r->{permission_cause},'zero-permission-key','webOS 26 key that also fails ordinary commands is a zero-permission key');
like($r->{repair_hint},qr/LG Connect Apps.*webOS 26, which may still deny calibration/,'hint adds the webOS 26 caveat');
ok(!$r->{ordinary_command_ok},'ordinary command failure recorded');

@requests=(); $ordinary_reply=undef;
$r=main::lg_calibration_permission_error({},\%g6,1,{});
is($r->{permission_cause},'zero-permission-key','an unanswered ordinary command is not evidence of the policy');

# Calibration-mode workflow (AutoCal CAL_START entry).
my ($generation,$start_reply);
local *main::lg_authenticated_session=sub { {status=>'ok',session=>{live=>1},client_key=>'k'} };
local *main::lg_generation_info=sub { $generation };
local *main::lg_calibration_profile_guard=sub { undef };
local *main::lg_3d_lut_resolve_mode=sub { ('expert1','expert1') };
local *main::lg_calibration_start_with_retry=sub { ($start_reply,1,'expert1') };
$generation=\%g6; $start_reply=$denied; $ordinary_reply=$volume_ok; $closed=0; @requests=();
$r=main::lg_calibration_mode_workflow('192.0.2.5','k',1,1,'expert1','sdr');
is($r->{error_code},'lg-calibration-permission','CAL_START 401 in the workflow is a permission outcome');
is($r->{permission_cause},'webos26-calibration-policy','G6 workflow reports the webOS 26 policy');
is($r->{start_attempts},1,'attempt count retained');
is($closed,1,'session closed after classification');
is_deeply(\@requests,['audio/getVolume'],'ordinary check runs before the session closes');

$generation=\%g3; @requests=();
$r=main::lg_calibration_mode_workflow('192.0.2.5','k',1,1,'expert1','sdr');
is($r->{permission_cause},'zero-permission-key','older TV workflow reports a zero-permission key');

$generation=\%g6; $start_reply={type=>'error',error=>'500 Application error',payload=>{errorText=>'Driver error'}}; @requests=();
$r=main::lg_calibration_mode_workflow('192.0.2.5','k',1,1,'expert1','sdr');
is($r->{error_code},'lg-calibration-start-rejected','non-permission rejection keeps its code');
is_deeply(\@requests,[],'no permission probe for a driver rejection');

# DDC 1D white-balance path.
local *main::lg_ddc_has_22pt_rgb=sub { 1 };
local *main::lg_picture_mode_for_calibration=sub { 'expert1' };
local *main::lg_calibration_request=sub { $denied };
$ordinary_reply=$volume_ok;
my ($handled,$err)=main::lg_ddc_1d_white_balance_set({},'192.0.2.5','expert1',{},1,0,0,0,0,\%g6);
ok($handled,'DDC path handles the rejection');
is($err->{error_code},'lg-calibration-permission','DDC CAL_START 401 keeps its error code');
is($err->{permission_cause},'webos26-calibration-policy','DDC path reports the webOS 26 policy on G6');
($handled,$err)=main::lg_ddc_1d_white_balance_set({},'192.0.2.5','expert1',{},1,0,0,0,0,\%g3);
is($err->{permission_cause},'zero-permission-key','DDC path reports a zero-permission key on G3');
like($err->{repair_hint},qr/LG Connect Apps/,'DDC zero-permission hint says to re-pair');

# The WebUI keeps the helper's cause-specific hint.
open(my $fh,'<',"$Bin/../usr/share/PGenerator/lg.pm") or die $!;
my $lg_pm=do { local $/; <$fh> }; close $fh;
like($lg_pm,qr/eq "lg-calibration-permission"\) \{.*?if\(\(\$result->\{"repair_hint"\}\|\|""\) eq ""\);/s,'lg.pm only fills a missing calibration-permission hint');

done_testing();
