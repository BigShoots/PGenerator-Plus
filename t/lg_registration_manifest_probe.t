use strict;
use warnings;
no warnings qw(once redefine);
use FindBin qw($Bin);
use File::Temp qw(tempdir);
use Test::More;
use JSON::PP ();

# Registration identity selection (oldman #69): a legacy-signed registration
# that yields a zero-permission key is probed once and re-registered under the
# generic identity on a fresh socket; the choice is remembered per ip+model.
# PGEN_LG_MANIFEST=generic or the marker file forces the generic identity.

ok(defined(do "$Bin/../usr/sbin/pgenerator-lg"), 'helper loads') or die $@;

my $tmp=tempdir(CLEANUP=>1);
$main::LG_FORCE_GENERIC_MANIFEST_MARKER="$tmp/lg_force_generic_manifest";
$main::LG_REGISTRATION_MANIFEST_DIR="$tmp/manifest";
delete $ENV{PGEN_LG_MANIFEST};

# Scripted TV: every sent message queues the reply the TV would give.
my (%tv,@queue,@sent,@logs,$opened,$closed);
sub manifest_kind {
 my $manifest=shift;
 return 'legacy_signed' if(($manifest->{signed}{appId}||'') eq 'com.lge.test');
 return 'generic' if(($manifest->{signed}{appId}||'') eq 'com.pgenerator.remote');
 return 'unsigned';
}
local *main::websocket_open=sub { $opened++; return {fake=>1}; };
local *main::websocket_close=sub { $closed++; return 1; };
local *main::diag_log_append=sub { push @logs,[@_]; };
local *PGCalibrationLog::event=sub {};
local *main::websocket_send_json=sub {
 my ($session,$message)=@_;
 push @sent,$message;
 my $type=$message->{type}||'';
 if($type eq 'hello') { push @queue,{type=>'hello',payload=>$tv{hello}||{}}; }
 elsif($type eq 'register') {
  my $kind=manifest_kind($message->{payload}{manifest});
  $tv{registered_as}=$kind;
  push @queue,$tv{register_reply}{$kind}||{type=>'registered',payload=>{'client-key'=>"key-$kind"}};
 }
 elsif(($message->{uri}||'') eq 'ssap://system/getSystemInfo') { push @queue,{type=>'response',id=>$message->{id},payload=>{modelName=>$tv{model}||'OLED65G6',returnValue=>JSON::PP::true()}}; }
 elsif(($message->{uri}||'') eq 'ssap://audio/getVolume') {
  push @queue,($tv{zero_permission}{$tv{registered_as}}
   ? {type=>'error',id=>$message->{id},error=>'401 insufficient permissions (not registered)',payload=>{}}
   : {type=>'response',id=>$message->{id},payload=>{returnValue=>JSON::PP::true(),volume=>11}});
 }
 else { push @queue,{type=>'response',id=>$message->{id},payload=>{returnValue=>JSON::PP::true()}}; }
 return 1;
};
local *main::websocket_recv_json=sub { return shift @queue; };

sub reset_tv {
 %tv=@_; @queue=(); @sent=(); @logs=(); $opened=0; $closed=0;
 %main::_lg_registration_manifest_for=();
}
sub registrations { return map { manifest_kind($_->{payload}{manifest}) } grep { ($_->{type}||'') eq 'register' } @sent; }
sub probes { return scalar grep { ($_->{uri}||'') eq 'ssap://audio/getVolume' } @sent; }
sub register { return main::lg_register_session_with_compatibility('192.0.2.10',{fake=>1},'stored-key','PROMPT',0,1,$_[0]||{},{modelName=>'OLED65G6'}); }


# 1. Healthy legacy TV: one probe, no re-registration, legacy kept.
reset_tv(hello=>{deviceOSReleaseVersion=>'9.2.0'});
my $r=register({deviceOSReleaseVersion=>'9.2.0'});
is($r->{status},'ok','legacy registration succeeds');
is($r->{registration_manifest},'legacy_signed','working legacy key keeps the certified identity');
is(probes(),1,'exactly one cheap probe after legacy registration');
is_deeply([registrations()],['legacy_signed'],'no re-registration when the probe answers');
is($opened,0,'no fresh socket for a working key');
ok(!-e "$main::LG_REGISTRATION_MANIFEST_DIR/".main::lg_ddc_token('192.0.2.10|OLED65G6').'.json','nothing persisted for a working legacy key');

# 2. Zero-permission legacy key (webOS 26 with missing release info).
reset_tv(hello=>{},zero_permission=>{legacy_signed=>1});
$r=register({});
is($r->{status},'ok','zero-permission key recovers via the generic identity');
is($r->{registration_manifest},'generic','recovered registration is generic');
is($r->{registration_manifest_reason},'zero-permission-legacy-key','reason records the probe outcome');
is_deeply([registrations()],['legacy_signed','generic'],'one bounded re-registration with the generic manifest');
is($opened,1,'re-registration uses one fresh socket');
is($closed,1,'the zero-permission socket is closed');
ok((grep { $_->[0] eq 'register:zero-permission-key' } @logs),'zero-permission detection is logged');
is(main::lg_registration_manifest_memo_load('192.0.2.10|OLED65G6'),'generic','generic choice persisted per ip+model');

# 3. Memo: the next registration in a new process goes straight to generic.
%main::_lg_registration_manifest_for=();
@sent=(); @queue=(); $opened=0;
$r=register({});
is($r->{registration_manifest},'generic','persisted memo selects generic directly');
is($r->{registration_manifest_reason},'memo','memo reason reported');
is_deeply([registrations()],['generic'],'no legacy attempt once memoized');
is(probes(),0,'no probe on the generic path');
# A different TV on the same address re-probes.
@sent=(); @queue=();
$r=main::lg_register_session_with_compatibility('192.0.2.10',{fake=>1},'k','PROMPT',0,1,{},{modelName=>'OLED65C3'});
is_deeply([registrations()],['legacy_signed','generic'],'memo is scoped to ip+model');
main::lg_registration_manifest_memo_clear('192.0.2.10|OLED65C3');

# 4. Persisted memo is dropped if the generic registration later fails.
reset_tv(register_reply=>{generic=>{type=>'error',error=>'register failed'}});
$r=register({});
is($r->{status},'error','memoized generic failure surfaces');
ok(!main::lg_registration_manifest_memo_load('192.0.2.10|OLED65G6'),'failed memoized registration clears the persisted choice');

# 5. Generic retry failure is bounded (no third registration).
reset_tv(zero_permission=>{legacy_signed=>1},register_reply=>{generic=>{type=>'error',error=>'cancelled'}});
$r=register({});
is($r->{status},'error','generic retry failure is reported');
ok($r->{zero_permission_key},'error flags the zero-permission key');
is_deeply([registrations()],['legacy_signed','generic'],'no further fallback after the generic retry');
ok(!main::lg_registration_manifest_memo_load('192.0.2.10|OLED65G6'),'failed retry is not memoized');

# 6. A pairing prompt has no key yet: no probe.
reset_tv(register_reply=>{legacy_signed=>{type=>'response',payload=>{pairingType=>'PROMPT'}}},zero_permission=>{legacy_signed=>1});
$r=register({});
is($r->{registration_manifest},'legacy_signed','prompt response stays legacy');
is(probes(),0,'no probe before a key exists');

# 7. Inconclusive probe (no reply) keeps the legacy identity.
reset_tv();
{
 my $orig=\&main::websocket_recv_json;
 local *main::websocket_recv_json=sub { my ($s,$t,$id)=@_; return undef if(($id||'') eq 'registration_permission_probe'); return $orig->(@_); };
 $r=register({});
}
is($r->{registration_manifest},'legacy_signed','missing probe reply does not change identity');
is_deeply([registrations()],['legacy_signed'],'no retry on an inconclusive probe');

# 8. Manual overrides force generic regardless of hello.
reset_tv();
{
 local $ENV{PGEN_LG_MANIFEST}='generic';
 $r=register({deviceOSReleaseVersion=>'6.5.3'});
}
is($r->{registration_manifest},'generic','PGEN_LG_MANIFEST=generic forces generic');
is($r->{registration_manifest_reason},'forced','forced reason reported');
is_deeply([registrations()],['generic'],'forced generic skips the legacy attempt');
reset_tv();
{
 local $ENV{PGEN_LG_MANIFEST}='legacy';
 $r=register({deviceOSReleaseVersion=>'6.5.3'});
 is($r->{registration_manifest},'legacy_signed','other env values do not force generic');
}
reset_tv();
open(my $fh,'>',$main::LG_FORCE_GENERIC_MANIFEST_MARKER) or die $!; close $fh;
$r=register({deviceOSReleaseVersion=>'6.5.3'});
is($r->{registration_manifest},'generic','marker file forces generic');
is_deeply([registrations()],['generic'],'marker file skips the legacy attempt');
unlink $main::LG_FORCE_GENERIC_MANIFEST_MARKER;
ok(!main::lg_force_generic_manifest(),'override off without env or marker');

# 9. Permission-denial classifier.
ok(main::lg_response_is_permission_denial({type=>'error',error=>'401 insufficient permissions'}),'401 envelope is a denial');
ok(main::lg_response_is_permission_denial({type=>'response',payload=>{returnValue=>JSON::PP::false(),errorCode=>401,errorText=>'x'}}),'errorCode 401 is a denial');
ok(main::lg_response_is_permission_denial({type=>'error',error=>'not registered'}),'not registered is a denial');
ok(!main::lg_response_is_permission_denial({type=>'error',error=>'500 Application error'}),'other errors are not denials');
ok(!main::lg_response_is_permission_denial({type=>'response',payload=>{returnValue=>JSON::PP::true()}}),'success is not a denial');
ok(!main::lg_response_is_permission_denial(undef),'no reply is not a denial');

done_testing();
