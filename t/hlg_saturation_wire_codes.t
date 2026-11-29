# HLG saturation sweep codes are scene light through the BT.2100 OETF, solved
# in the BT.2020 container. The OOTF scales all three channels of a triplet by
# one factor, so OETF codes display exactly the chromaticity the step was
# solved for, whatever the analysis gamut and whatever Target Gamma says.
# Codes written with Target Gamma (a 1/2.4 power) displayed a different
# chromaticity at every mid saturation, and the page, which solved in the
# analysis gamut, sent different codes from the server.
use strict;
use warnings;
no warnings qw(once redefine);
BEGIN { *CORE::GLOBAL::system = sub { return 0; }; }
use File::Temp qw(tempdir);
use Test::More;
my $WT; BEGIN { require FindBin; $WT="$FindBin::Bin/.."; }
use lib "$WT/usr/share/PGenerator";
use PGAutomation ();
use PGCalibrationMath qw(hlg_display_rgb_relative hlg_oetf hlg_inverse_oetf standard_gamut_records);
use threads; use threads::shared;

# OETF and inverse round trip, both segments.
for my $e (0,0.01,1/12,0.2,0.5,1) {
 ok(abs(hlg_inverse_oetf(hlg_oetf($e))-$e)<1e-12,"hlg_oetf round trip at $e");
}
ok(abs(hlg_oetf(1/12)-0.5)<1e-12,'hlg_oetf knee at 0.5');
ok(abs(hlg_oetf(1)-1)<1e-6,'hlg_oetf peak at 1');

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
 my ($req)=@_;
 %main::pgenerator_conf=(%main::pgenerator_conf,max_bpc=>10,color_format=>0,eotf=>3,is_hdr=>1,max_luma=>1000);
 my %before=map { $_=>1 } glob("/tmp/meter_series_steps_*.json");
 my $r=eval { PGAutomation::decode_json(main::webui_meter_series_start(PGAutomation::encode_json($req))) };
 diag($@) if $@;
 unlink(grep { !$before{$_} } glob("/tmp/meter_series_steps_*.json"));
 return $r||{};
}

my $G=standard_gamut_records();
my $M2020=$G->{bt2020}{RGB_TO_XYZ};
my ($min,$span)=(0,1023);
my %mix=(Red=>[1,0,0],Green=>[0,1,0],Blue=>[0,0,1],Cyan=>[0,1,1],Magenta=>[1,0,1],Yellow=>[1,1,0]);
sub mul { my ($m,$v)=@_; return [map { my $r=$m->[$_]; $r->[0]*$v->[0]+$r->[1]*$v->[1]+$r->[2]*$v->[2] } 0..2]; }
my $node=`sh -c 'command -v node || command -v nodejs' 2>/dev/null`;chomp $node;

for my $gamut (qw(bt2020 bt709 p3d65)) {
 my %codes_by_gamma;
 for my $gamma (qw(bt1886 2.2)) {
  my $r=run_series({type=>'saturations',display_type=>'lcd',signal_mode=>'hlg',target_gamma=>$gamma,
   target_gamut=>$gamut,signal_range=>"2",max_luma=>1000,delay_ms=>1000,patch_size=>10});
  is($r->{status},'started',"HLG saturations start ($gamut, $gamma)");
  my ($wx,$wy)=@{$G->{$gamut}{WHITE}};
  my $checked=0;
  for my $step (@{$r->{steps}||[]}) {
   next unless($step->{series_color} && defined $step->{sat_pct});
   $codes_by_gamma{$gamma}{$step->{name}}=[map { $step->{$_} } qw(r g b)];
   my $axis=mul($G->{$gamut}{RGB_TO_XYZ},$mix{$step->{series_color}});
   my $sum=$axis->[0]+$axis->[1]+$axis->[2];
   my $f=$step->{sat_pct}/100;
   my ($tx,$ty)=($wx+$f*($axis->[0]/$sum-$wx),$wy+$f*($axis->[1]/$sum-$wy));
   # What a BT.2100 display shows for the codes that go on the wire.
   my @s=map { ($step->{$_}-$min)/$span } qw(r g b);
   my $xyz=mul($M2020,hlg_display_rgb_relative(\@s,1000,0));
   my $dsum=$xyz->[0]+$xyz->[1]+$xyz->[2];
   my ($dx,$dy)=($xyz->[0]/$dsum,$xyz->[1]/$dsum);
   my $err=sqrt(($dx-$tx)**2+($dy-$ty)**2);
   ok($err<1.5e-3,"$gamut/$gamma '$step->{name}' displays its nominal xy")
    or diag(sprintf("codes %d/%d/%d display %.4f,%.4f want %.4f,%.4f",@{$step}{qw(r g b)},$dx,$dy,$tx,$ty));
   # In the container gamut the strongest channel carries the 75% sweep
   # level (other gamuts set the level on their own RGB axes).
   if($gamut eq "bt2020") {
   my $top=(sort { $b <=> $a } map { $step->{$_} } qw(r g b))[0];
   ok(abs($top-int(0.75*$span+.5))<=1,"$gamut/$gamma '$step->{name}' peaks at the 75% level code ($top)");
   }
   $checked++;
  }
  is($checked,24,"$gamut/$gamma checks every saturation step");
 }
 is_deeply($codes_by_gamma{'2.2'},$codes_by_gamma{bt1886},"$gamut: HLG codes do not depend on Target Gamma");

 SKIP: {
  skip('Node is not installed',1) if !$node;
  my %gamuts=map { $_=>{xyzToRgb=>$G->{$_}{M},rgbToXyz=>$G->{$_}{RGB_TO_XYZ}} } qw(bt709 bt2020 p3d65 p3dci);
  my $in="$tmp/in.json";
  open(my $fh,'>',$in) or die $!;
  print $fh PGAutomation::encode_json({gamuts=>\%gamuts,analysis=>$gamut,level=>75,min=>$min,span=>$span});
  close($fh);
  my $page=eval { PGAutomation::decode_json(scalar `"$node" "$WT/t/js/hlg_saturation_wire_codes.js" "$in" 2>&1`) } || {};
  my @diff=grep {
   my $p=$page->{$_}||[]; my $s=$codes_by_gamma{bt1886}{$_};
   !(@$p==3 && !grep { abs($p->[$_]-$s->[$_])>1 } 0..2);
  } sort keys %{$codes_by_gamma{bt1886}};
  ok(!@diff,"$gamut: page and server send the same HLG saturation codes")
   or diag(join("\n",map { "$_ page=@{$page->{$_}||[]} server=@{$codes_by_gamma{bt1886}{$_}}" } @diff));
 }
}
done_testing();
