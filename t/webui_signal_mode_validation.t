# Issue #96: webui_pattern_signal_mode strips signal_mode to [a-z0-9] but
# used to return any residue ("sdr junk" -> "sdrjunk"), which made
# webui_signal_code_policy die mid-request. The helper is the one choke
# point: unknown residue resolves like an absent mode (conf default) for
# read-only callers, and POST /api/meter/series answers a JSON error naming
# the bad mode before any launch or state write.
use FindBin qw($Bin);
use strict;
use warnings;
no warnings qw(once redefine);
use File::Temp qw(tempdir);
use Test::More;
my $WT;BEGIN{require FindBin;$WT="$FindBin::Bin/.."}
use lib "$WT/usr/share/PGenerator";
use PGAutomation ();
use threads; use threads::shared;
{ local $SIG{__WARN__}=sub{}; for my $m (qw(variables.pm command.pm)) { do "$WT/usr/share/PGenerator/$m"; die "$m: $@" if $@; } }
require "$WT/usr/share/PGenerator/webui.pm";
sub log (@) { }

my %known=map { $_=>1 } qw(sdr hdr10 dv hlg);
sub body { return PGAutomation::encode_json({signal_mode=>shift}); }
sub with_conf {
 my ($conf,$code)=@_;
 local %main::pgenerator_conf=(%main::pgenerator_conf,%$conf);
 return $code->();
}
my %sdr_conf=(dv_status=>0,is_ll_dovi=>0,is_std_dovi=>0,is_hdr=>0,eotf=>0);
my %hdr_conf=(%sdr_conf,is_hdr=>1,eotf=>2);
my %hlg_conf=(%sdr_conf,is_hdr=>1,eotf=>3);
my %std_dv_conf=(%sdr_conf,dv_status=>1,is_std_dovi=>1,is_ll_dovi=>0);
my %lldv_conf=(%sdr_conf,dv_status=>1,is_ll_dovi=>1,is_std_dovi=>0);

# ---- helper: hostile residue never escapes the known set ----
for my $raw ("sdr junk","HDR-MKMARK","sdr; reboot","sdrmkmark","x","hdr10hdr10","DV2") {
 for my $c ([sdr=>\%sdr_conf],[hdr10=>\%hdr_conf],[hlg=>\%hlg_conf],[dv=>\%std_dv_conf],[lldv=>\%lldv_conf]) {
  my ($label,$conf)=@$c;
  my $got=with_conf($conf,sub { main::webui_pattern_signal_mode(body($raw)) });
  my $default=with_conf($conf,sub { main::webui_pattern_signal_mode('{}') });
  ok($known{$got},"\"$raw\" under $label conf stays in the known set (got \"$got\")");
  is($got,$default,"\"$raw\" under $label conf resolves to the conf default");
 }
 isnt(main::webui_pattern_signal_mode_rejected(body($raw)),"","\"$raw\" is reported as rejected");
}
is(main::webui_pattern_signal_mode_rejected(body("sdr junk")),"sdrjunk",'rejected residue is the stripped token');

# ---- helper: valid modes and the hdr alias resolve exactly as before ----
with_conf(\%sdr_conf,sub {
 is(main::webui_pattern_signal_mode(body("sdr")),"sdr",'sdr');
 is(main::webui_pattern_signal_mode(body("hdr10")),"hdr10",'hdr10');
 is(main::webui_pattern_signal_mode(body("HDR10")),"hdr10",'HDR10 lowercased');
 is(main::webui_pattern_signal_mode(body("hdr")),"hdr",'hdr alias passes through for the policy to alias');
 is(main::webui_pattern_signal_mode(body("hlg")),"hlg",'hlg');
 is(main::webui_pattern_signal_mode(body("dv")),"dv",'dv without LLDV active stays dv');
 is(main::webui_pattern_signal_mode('{}'),"sdr",'absent mode -> sdr conf default');
 is(main::webui_pattern_signal_mode_rejected(body($_)),"","$_ is not rejected") for qw(sdr hdr10 hdr dv hlg);
 is(main::webui_pattern_signal_mode_rejected('{}'),"",'absent mode is not rejected');
});
with_conf(\%lldv_conf,sub {
 is(main::webui_pattern_signal_mode(body("dv")),"hdr10",'dv under LLDV resolves to hdr10');
 is(main::webui_pattern_signal_mode('{}'),"hdr10",'absent mode under LLDV resolves to hdr10');
});
with_conf(\%std_dv_conf,sub {
 is(main::webui_pattern_signal_mode('{}'),"dv",'absent mode under standard DV resolves to dv');
});
with_conf(\%hlg_conf,sub {
 is(main::webui_pattern_signal_mode('{}'),"hlg",'absent mode under HLG conf resolves to hlg');
});

# ---- write path: POST /api/meter/series with an unknown mode ----
my $tmp=tempdir(CLEANUP=>1);
$ENV{PGEN_AUTOMATION_DIR}="$tmp/automation";PGAutomation::ensure_store();
$main::_meter_series_file="$tmp/meter_series.json";
our @LAUNCH;
our @SIDE;
local *main::webui_meter_series_alive=sub {0};
local *main::webui_meter_session_alive=sub {1};
local *main::webui_meter_session_stop_only=sub { push @SIDE,'session_stop'; 1 };
local *main::webui_pattern_stop_guard_clear=sub { push @SIDE,'stop_guard_clear'; };
local *main::webui_meter_stop=sub { push @SIDE,'meter_stop'; 1 };
local *main::webui_meter_pattern_stop_guard_set=sub {};
local *main::lg_automation_guard_json=sub {''};
local *main::webui_launch_detached_root=sub { push @LAUNCH,[@_]; return 1; };
local *main::webui_meter_series_ready_cleanup=sub {};
local *main::webui_meter_series_stop_cleanup=sub {};

my $req=PGAutomation::encode_json({type=>'greyscale',points=>21,display_type=>'lcd',delay_ms=>10,signal_mode=>'sdr junk'});
my $raw=eval { main::webui_meter_series_start($req) };
is($@,'','unknown mode does not die mid-request');
my $r=eval { PGAutomation::decode_json($raw) };
ok(ref($r) eq 'HASH','answers JSON') or diag $raw;
is($r->{status},'error','answers an error');
like($r->{message}//'',qr/sdrjunk/,'error names the bad mode');
is($r->{signal_mode},'sdrjunk','error carries the bad mode');
is(scalar(@LAUNCH),0,'no launch attempted');
is_deeply(\@SIDE,[],'no meter/pattern teardown run for a rejected request');
ok(!-e $main::_meter_series_file,'no starting state written');
my @steps=glob("$tmp/*steps*");
is(scalar(@steps),0,'no steps state written');

# Positive control on the same harness: a valid mode still launches, so the
# rejection above is the validation and not a broken harness.
@SIDE=();
$req=PGAutomation::encode_json({type=>'greyscale',points=>21,display_type=>'lcd',delay_ms=>10,signal_mode=>'sdr'});
$r=eval { PGAutomation::decode_json(main::webui_meter_series_start($req)) };
diag($@) if $@;
is($r->{status},'started','valid sdr still starts') or diag explain $r;
is(scalar(@LAUNCH),1,'valid sdr launches once');

done_testing();
