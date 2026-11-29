# The SDR LG AutoCal 26-point series must tag every step with the input_max
# of the code domain its r/g/b were built in. On an 8 bpc link the ladder is
# 8-bit (white 235), so a 1023 tag makes the renderer rescale 235 to ~58 and
# every patch of the run lands on the wrong level.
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
 my ($bpc,$range)=@_;
 $main::pgenerator_conf{max_bpc}=$bpc;
 $main::pgenerator_conf{color_format}=0;
 my %before=map { $_=>1 } glob("/tmp/meter_series_steps_*.json");
 my $body=PGAutomation::encode_json({type=>'greyscale',points=>26,lg_autocal_26=>\1,
  display_type=>'lcd',signal_mode=>'sdr',target_gamma=>'2.4',signal_range=>$range,
  color_format=>0,delay_ms=>1000,patch_size=>10});
 my $r=eval { PGAutomation::decode_json(main::webui_meter_series_start($body)) };
 unlink(grep { !$before{$_} } glob("/tmp/meter_series_steps_*.json"));
 return $r;
}

for my $case ([8,"1",255,235],[8,"2",255,255],[10,"1",1023,940],[10,"2",1023,1023]) {
 my ($bpc,$range,$want_max,$want_white)=@$case;
 my $label="max_bpc=$bpc range=".($range eq "1" ? "limited" : "full");
 my $r=run_series($bpc,$range);
 is($r->{status},'started',"$label: series starts") or next;
 my @steps=@{$r->{steps}||[]};
 ok(scalar(@steps) >= 26,"$label: ladder built");
 my ($white)=grep { $_->{name} eq "100%" } @steps;
 is($white->{r},$want_white,"$label: legal white code");
 my @bad=grep { !defined($_->{input_max}) || $_->{input_max} != $want_max } @steps;
 is(scalar(@bad),0,"$label: every step tagged input_max=$want_max")
  or diag(join(", ",map { "$_->{name}=".($_->{input_max}//'undef') } @bad[0..($#bad<4?$#bad:4)]));
 my @over=grep { $_->{r} > $_->{input_max} } @steps;
 is(scalar(@over),0,"$label: no code exceeds its input_max");
}
done_testing();
