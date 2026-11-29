# HLG colour and saturation targets follow the ITU-R BT.2100 reference
# display: the OOTF acts on the scene luminance of the whole R'G'B' triplet
# (BT.2020 container), so a coloured patch's target is not the per-channel
# curve, nor the scene/authoring luminance the series builders stamp.
use strict;
use warnings;
no warnings qw(once redefine);
BEGIN { *CORE::GLOBAL::system = sub { return 0; }; }
use File::Temp qw(tempdir);
use Test::More;
my $WT; BEGIN { require FindBin; $WT="$FindBin::Bin/.."; }
use lib "$WT/usr/share/PGenerator";
use PGAutomation ();
use PGCalibrationMath qw(hlg_display_rgb_relative hlg_system_gamma standard_gamut_records);
use threads; use threads::shared;

sub close_to { my ($got,$want,$tol,$label)=@_; ok(defined($got) && abs($got-$want)<=$tol,$label) or diag("got ".($got//'undef')." want $want"); }

# Independent BT.2100 HLG reference.
my ($A,$B,$C)=(0.17883277,0.28466892,0.55991073);
sub inv_oetf { my $v=shift; $v=0 if $v<0; $v=1 if $v>1; return $v<=0.5 ? $v*$v/3 : (exp(($v-$C)/$A)+$B)/12; }
sub ref_display {
 my ($rgb,$lw,$lb)=@_;
 my $g=1.2+0.42*log($lw/1000)/log(10);
 my $beta=sqrt(3*(($lb/$lw)**(1/$g)));
 my @e=map { inv_oetf((1-$beta)*$_+$beta) } @$rgb;
 my $ys=0.2627*$e[0]+0.6780*$e[1]+0.0593*$e[2];
 return [map { ($ys**($g-1))*$_ } @e];
}

# 1. Module helper against the reference.
close_to(hlg_system_gamma(1000),1.2,1e-12,'system gamma at 1000');
close_to(hlg_system_gamma(600),1.2+0.42*log(0.6)/log(10),1e-12,'system gamma at 600');
for my $case ([1000,0],[1000,0.05],[600,0.1],[1500,0.005]) {
 my ($lw,$lb)=@$case;
 for my $rgb ([1,0,0],[0.75,0.25,0.1],[0.3,0.6,0.9],[0.5,0.5,0.5]) {
  my $got=hlg_display_rgb_relative($rgb,$lw,$lb);
  my $want=ref_display($rgb,$lw,$lb);
  close_to($got->[$_],$want->[$_],1e-12,"display [@$rgb] ch$_ Lw=$lw Lb=$lb") for 0..2;
 }
}
# Neutral triplets sit on the greyscale curve E^gamma; full red displays
# Ys^gamma = 0.2627^1.2 of white, not 0.2627.
close_to(hlg_display_rgb_relative([0.75,0.75,0.75],1000,0)->[1],inv_oetf(0.75)**1.2,1e-12,'neutral on greyscale curve');
close_to(0.2627*hlg_display_rgb_relative([1,0,0],1000,0)->[0],0.2627**1.2,1e-6,'full red luminance');

# 2. Page-side behaviour (triplet decoders, steps, live codes, levels).
my $node=`sh -c 'command -v node || command -v nodejs' 2>/dev/null`;chomp $node;
SKIP: {
 skip('Node is not installed',2) if !$node;
 my $output=`"$node" "$WT/t/js/hlg_bt2100_colour_targets.js" 2>&1`;
 is($?,0,'page HLG colour targets follow ITU-R BT.2100') or diag $output;
 like($output,qr/^PASS HLG BT\.2100 colour/m,'page HLG colour checks exercised');
}

# 3. Server series: every HLG colour and saturation step's target_Yn is the
#    BT.2100 display of its codes relative to white, xy follows the codes for
#    coloured patches, and neutral patches keep the target white.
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
my $M=standard_gamut_records()->{bt2020}{RGB_TO_XYZ};
for my $type (qw(colors saturations)) {
 my $r=run_series({max_bpc=>10,color_format=>0,eotf=>3,is_hdr=>1,max_luma=>1000},
  {type=>$type,display_type=>'lcd',signal_mode=>'hlg',target_gamma=>'bt1886',signal_range=>"2",
   max_luma=>1000,delay_ms=>1000,patch_size=>10});
 is($r->{status},'started',"HLG $type series starts");
 my ($checked,$coloured,$neutral)=(0,0,0);
 my ($min,$span)=(0,1023);
 for my $step (@{$r->{steps}||[]}) {
  next unless(defined $step->{target_Yn} && defined $step->{r} && !$step->{autocal_reference_only} && !$step->{reference_only});
  my @s=map { ($step->{$_}-$min)/$span } qw(r g b);
  my $d=ref_display(\@s,1000,0);
  my @xyz=map { my $row=$M->[$_]; $row->[0]*$d->[0]+$row->[1]*$d->[1]+$row->[2]*$d->[2] } 0..2;
  my $ok=abs($step->{target_Yn}-$xyz[1])<1e-6;
  my $is_neutral=($step->{r}==$step->{g} && $step->{g}==$step->{b});
  if(!$is_neutral) {
   my $sum=$xyz[0]+$xyz[1]+$xyz[2];
   $ok&&=abs($step->{target_x}-$xyz[0]/$sum)<1e-6 && abs($step->{target_y}-$xyz[1]/$sum)<1e-6;
   $coloured++;
  } else { $neutral++; }
  ok($ok,"HLG $type '$step->{name}' target follows the BT.2100 display of its codes")
   or diag("codes $step->{r}/$step->{g}/$step->{b} target_Yn=$step->{target_Yn} want $xyz[1] xy=$step->{target_x},$step->{target_y}");
  $checked++;
 }
 ok($coloured>=6,"HLG $type has coloured patches checked ($coloured)");
 ok($neutral>=1,"HLG $type has neutral patches checked ($neutral)");
}
done_testing();
