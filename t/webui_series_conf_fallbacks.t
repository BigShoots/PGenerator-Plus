# webui_meter_series_start: settings the request leaves out must fall back
# to the conf (colour format, colorimetry), and the LG AutoCal 26 target for
# a Limited YCbCr link must normalise to the 109% super-white peak.
use strict;
use warnings;
no warnings qw(once redefine);
BEGIN { *CORE::GLOBAL::system = sub { return 0; }; }
use File::Temp qw(tempdir);
use Test::More;
my $WT; BEGIN { require FindBin; $WT="$FindBin::Bin/.."; }
use lib "$WT/usr/share/PGenerator";
use PGAutomation ();
use threads; use threads::shared;
{ local $SIG{__WARN__}=sub{}; for my $m (qw(variables.pm command.pm)) { do "$WT/usr/share/PGenerator/$m"; die "$m: $@" if $@; } }
require "$WT/usr/share/PGenerator/webui.pm";
my $tmp=tempdir(CLEANUP=>1);
$main::_meter_series_file="$tmp/meter_series.json";
{
 local $SIG{__WARN__}=sub{};
 *main::webui_meter_series_alive=sub {0};
 *main::webui_meter_session_alive=sub {0};
 *main::webui_meter_session_stop_only=sub {1};
 *main::lg_automation_guard_json=sub {''};
 *main::webui_launch_detached_root=sub { return 1; };
}

sub run_series {
 my ($conf,$req)=@_;
 %main::pgenerator_conf=(%main::pgenerator_conf,%$conf);
 my %before=map { $_=>1 } glob("/tmp/meter_series_steps_*.json");
 my $r=eval { PGAutomation::decode_json(main::webui_meter_series_start(PGAutomation::encode_json($req))) };
 diag($@) if $@;
 unlink(grep { !$before{$_} } glob("/tmp/meter_series_steps_*.json"));
 return $r||{};
}
sub step_named { my ($r,$n)=@_; my ($s)=grep { $_->{name} eq $n } @{$r->{steps}||[]}; return $s||{}; }

my %lg26=(type=>'greyscale',points=>26,lg_autocal_26=>\1,display_type=>'lcd',
 signal_mode=>'sdr',target_gamma=>'2.4',signal_range=>"1",delay_ms=>1000,patch_size=>10);
my $ycc_peak_yn=(100/109)**2.4;

# Explicit YCbCr Limited: white is below the 109% peak, so its target is < 1.
my $r=run_series({max_bpc=>10,color_format=>0},{%lg26,color_format=>1});
is($r->{status},'started','LG26 YCbCr limited series starts');
my $w=step_named($r,"100%");
ok(abs(($w->{target_Yn}//-1)-$ycc_peak_yn)<1e-6,'YCbCr Limited white target uses the 109 divisor')
 or diag("target_Yn=".($w->{target_Yn}//'undef'));

# RGB Limited keeps the 100 divisor.
$r=run_series({max_bpc=>10,color_format=>0},{%lg26,color_format=>0});
$w=step_named($r,"100%");
ok(abs(($w->{target_Yn}//-1)-1)<1e-6,'RGB Limited white target stays at 1');

# Colour format omitted from the request: the conf value (YCbCr) applies, so
# the 109% headroom step goes above legal white and the 109 divisor is used.
$r=run_series({max_bpc=>10,color_format=>1},{%lg26});
is($r->{status},'started','LG26 series without color_format starts');
my $s109=step_named($r,"109%");
ok(($s109->{r}//0) > 940,'conf YCbCr fallback: 109% step uses super-white headroom')
 or diag("109% code=".($s109->{r}//'undef'));
$w=step_named($r,"100%");
ok(abs(($w->{target_Yn}//-1)-$ycc_peak_yn)<1e-6,'conf YCbCr fallback: white target uses the 109 divisor');

# Colorimetry omitted from the request: conf BT.2020 (9) selects the BT.2020
# container for an SDR saturation sweep.
$r=run_series({max_bpc=>10,color_format=>0,colorimetry=>9},
 {type=>'saturations',display_type=>'lcd',signal_mode=>'sdr',target_gamma=>'2.4',signal_range=>"2",delay_ms=>1000,patch_size=>10});
is($r->{status},'started','saturation series without colorimetry starts');
my ($red)=grep { ($_->{name}||"") eq "Red 100%" } @{$r->{steps}||[]};
ok($red && abs(($red->{target_x}//0)-0.708)<0.002,'conf colorimetry fallback: red targets BT.2020')
 or diag("red=".PGAutomation::encode_json($red||{}));
done_testing();
