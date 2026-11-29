use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use MIME::Base64 qw(encode_base64);
use Test::More;
use JSON::PP ();

# Every LG calibration workflow entry point (oldman #70): a 401 refusal of a
# calibration command, or a webOS 26 key-level refusal of calibration picture
# keys, is reported through the one shared classification in pgenerator-lg
# whichever workflow hits it. The requests run end to end through main()
# against a scripted TV, so only the socket is simulated.

ok(defined(do "$Bin/../usr/sbin/pgenerator-lg"), 'helper loads') or die $@;

my $tmp=tempdir(CLEANUP=>1);
$main::LG_FORCE_GENERIC_MANIFEST_MARKER="$tmp/none";
$main::LG_REGISTRATION_MANIFEST_DIR="$tmp/manifest";
$main::LG_DDC_DIR="$tmp/ddc";
$main::CALIBRATION_START_RETRY_DELAY=0;
$main::LG_3D_LUT_UPLOAD_RETRY_DELAY=0;
delete $ENV{PGEN_LG_MANIFEST};

my %TVS=(
 G6 => { model=>'OLED65G6PUA', platform=>'HE_DTV_W26G_AFABATAA', product=>'webOSTV 26', release=>'11.0.0', firmware=>'43.00.92' },
 G3 => { model=>'OLED55G36LA', platform=>'HE_DTV_W23O_AFABATAA', product=>'webOSTV 23', release=>'9.2.2', firmware=>'23.25.55' },
);
my ($tv,%behaviour,@queue,@uris);
sub ok_reply { my ($id,$payload)=@_; return {type=>'response',id=>$id,payload=>{returnValue=>JSON::PP::true(),%{$payload||{}}}}; }
local *main::websocket_open=sub { return {fake=>1}; };
local *main::websocket_close=sub { 1 };
local *main::diag_log_append=sub {};
local *PGCalibrationLog::event=sub {};
local *main::websocket_send_json=sub {
 my ($session,$m)=@_;
 my $type=$m->{type}||''; my $id=$m->{id}; my $uri=$m->{uri}||'';
 push @uris,$uri if($uri ne '');
 if($type eq 'hello') { push @queue,{type=>'hello',payload=>{deviceOSReleaseVersion=>$tv->{release},pairingTypes=>['PROMPT','PIN']}}; return 1; }
 if($type eq 'register') { push @queue,{type=>'registered',payload=>{'client-key'=>'key'}}; return 1; }
 if($uri eq 'ssap://system/getSystemInfo') { push @queue,ok_reply($id,{modelName=>$tv->{model}}); return 1; }
 if($uri =~ m{com\.webos\.service\.update/getCurrentSWInformation}) { push @queue,ok_reply($id,{model_name=>$tv->{platform},product_name=>$tv->{product},firmware=>$tv->{firmware},major_ver=>(split /\./,$tv->{firmware})[0],minor_ver=>(split /\./,$tv->{firmware})[1]}); return 1; }
 if($uri eq 'ssap://audio/getVolume') { push @queue,$behaviour{volume}||ok_reply($id,{volume=>10}); return 1; }
 if($uri =~ m{externalpq/(?:set|get)ExternalPqData}) {
  push @queue,{type=>'error',id=>$id,error=>'401 insufficient permissions',payload=>{returnValue=>JSON::PP::false(),errorCode=>401,errorText=>'insufficient permissions'}}; return 1;
 }
 if($uri =~ m{setSystemSettings}) {
  my $keys=join(',',sort keys %{$m->{payload}{settings}||{}});
  if($behaviour{deny_keys} && $keys =~ $behaviour{deny_keys}) {
   push @queue,{type=>'error',id=>$id,error=>'500 Application error',payload=>{returnValue=>JSON::PP::false(),errorText=>'Some keys are not allowed for the request.'}}; return 1;
  }
  push @queue,ok_reply($id,{}); return 1;
 }
 if($uri =~ m{getSystemSettings}) {
  my %settings=map { ($_=>($_ eq 'pictureMode' ? 'expert1' : '50')) } @{$m->{payload}{keys}||[]};
  push @queue,ok_reply($id,{settings=>\%settings}); return 1;
 }
 if($uri =~ m{createAlert}) { push @queue,ok_reply($id,{alertId=>'a1'}); return 1; }
 push @queue,ok_reply($id,{});
 return 1;
};
local *main::websocket_recv_json=sub { return shift(@queue); };

sub run_action {
 my ($tv_name,$request,%b)=@_;
 $tv=$TVS{$tv_name}; %behaviour=%b; @queue=(); @uris=();
 local $ENV{PGEN_LG_REQUEST_B64}=encode_base64(JSON::PP->new->encode({ip=>'192.0.2.40',client_key=>'key',connect_timeout=>1,%{$request}}),'');
 my $out='';
 open(my $fh,'>',\$out) or die $!;
 my $old=select($fh);
 eval { main::main(); 1 } or diag("main died: $@");
 select($old); close($fh);
 return eval { JSON::PP->new->decode($out) } || {status=>'unparsed',raw=>$out};
}

my $policy_text=qr/Re-pairing will not help; LG firmware blocks third-party calibration on this TV\./;
my @dpg=map { $_ % 1024 * 64 } 0..3071;
my %entry=(
 calibration_mode    => {action=>'calibration_mode',enable=>JSON::PP::true(),picture_mode=>'expert1',signal_mode=>'sdr'},
 picture_reset_ddc   => {action=>'picture_set',picture_mode=>'expert1',signal_mode=>'sdr',force_ddc_white_balance=>JSON::PP::true(),
                         settings=>{whiteBalanceMethod=>'22',whiteBalanceIre=>'100',whiteBalanceRed=>[(0)x22],whiteBalanceGreen=>[(0)x22],whiteBalanceBlue=>[(0)x22],adjustingLuminance=>[(0)x22]}},
 '3d_lut_probe'      => {action=>'3d_lut_probe',picture_mode=>'expert1',signal_mode=>'sdr'},
 '3d_lut_reset'      => {action=>'3d_lut_reset',picture_mode=>'expert1',signal_mode=>'sdr'},
 hdr_calman_reset    => {action=>'hdr_calman_reset',picture_mode=>'hdrCinema'},
 dv_calman_reset     => {action=>'dv_calman_reset',picture_mode=>'dolbyVisionCinema'},
 sdr_calman_reset    => {action=>'sdr_calman_reset',picture_mode=>'expert1'},
 hdr_tone_map_upload => {action=>'hdr_tone_map_upload',picture_mode=>'hdrCinema',peak_luminance=>800},
 '1d_dpg_read'       => {action=>'1d_dpg_read',picture_mode=>'hdrCinema'},
 '1d_dpg_upload'     => {action=>'1d_dpg_upload',picture_mode=>'hdrCinema',signal_mode=>'hdr10',dpg_data=>\@dpg},
 dv_profile_upload   => {action=>'dv_profile_upload',picture_mode=>'dolbyVisionCinema',measurements=>{white_luminance=>700,black_luminance=>0.001,red_x=>0.68,red_y=>0.32,green_x=>0.265,green_y=>0.69,blue_x=>0.15,blue_y=>0.06}},
);

# Whatever each workflow did before the refusal, it must reach a
# calibration command and report the shared classification.
for my $name (sort keys %entry) {
 my $r=run_action('G6',$entry{$name});
 ok((grep { m{externalpq/} } @uris),"$name reaches a calibration command") or diag($r->{message}||'');
 {
  is($r->{error_code},'lg-calibration-permission',"$name: 401 uses the shared error code");
  is($r->{permission_cause},'webos26-calibration-policy',"$name: webOS 26 G6 is the policy case");
  like($r->{message},$policy_text,"$name: policy message");
  like($r->{repair_hint},qr/^Re-pairing will not help\./,"$name: policy hint");
 }
 $r=run_action('G3',$entry{$name});
 {
  is($r->{error_code},'lg-calibration-permission',"$name: 401 on G3 uses the shared error code");
  is($r->{permission_cause},'zero-permission-key',"$name: G3 is a zero-permission key");
  like($r->{repair_hint},qr/Clear the existing LG Connect Apps entry/,"$name: G3 hint says to re-pair");
 }
 $r=run_action('G6',$entry{$name},volume=>{type=>'error',error=>'401 insufficient permissions'});
 {
  is($r->{permission_cause},'zero-permission-key',"$name: webOS 26 key that fails ordinary commands is a zero-permission key");
 }
}

# The ordinary-command check runs once per run, and retry wrappers stop.
my $r=run_action('G6',$entry{'1d_dpg_upload'});
is(scalar(grep { $_ eq 'ssap://audio/getVolume' } @uris),1,'one ordinary-command check per run');
is(scalar(grep { m{setExternalPqData} } @uris),1,'1D DPG upload does not retry a permission refusal');

# Panel-light / calibration picture keys refused with 500 on webOS 26.
my $panel={action=>'picture_set',picture_mode=>'expert1',signal_mode=>'sdr',settings=>{oledLight=>80},readback_keys=>['oledLight']};
$r=run_action('G6',$panel,deny_keys=>qr/oledLight/);
is($r->{status},'error','G6 panel-light refusal is an error');
is($r->{error_code},'lg-calibration-permission','G6 key refusal uses the shared error code');
is($r->{permission_cause},'webos26-calibration-policy','G6 key refusal is the webOS 26 policy');
like($r->{message},qr/refused the calibration picture keys.*$policy_text/,'G6 key refusal message');
like($r->{original_message}||'',qr/./,'the workflow\'s own message is kept for diagnostics');
$r=run_action('G3',$panel,deny_keys=>qr/oledLight/);
is($r->{status},'error','G3 panel-light refusal is still an error');
ok(!$r->{permission_cause},'G3 key refusal is not attributed to the webOS 26 policy');
unlike($r->{message}||'',$policy_text,'G3 key refusal keeps its own message');

# A successful run is never rewritten.
$r=run_action('G6',{action=>'picture_set',picture_mode=>'expert1',signal_mode=>'sdr',settings=>{contrast=>80},readback_keys=>['contrast']});
ok(!$r->{permission_cause},'successful or unrelated results are untouched');

done_testing();
