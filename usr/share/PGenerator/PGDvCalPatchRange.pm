package PGDvCalPatchRange;

# Dolby Vision calibration patch range (GitHub issue #87).
#
# Standard Dolby Vision carries 12-bit source codes inside its RGB tunnel. The
# project has always authored those codes in LEGAL range (black 256, white
# 3760). Reports from 2026 LG OLEDs (webOS 26) say the TV expects FULL range
# codes (0..4095) while it is in Dolby Vision Relative (calibration) mode, and
# legal range in Absolute (verification) mode. Older sets want legal in both.
#
# This module is the single place that decides:
#  - the model year of the connected LG TV (lg_model_year),
#  - what a measured range probe says about the TV (probe_decide), and
#  - which range the Relative-mode calibration patches use (resolve).
# Every caller (the Web UI server, the LG status card, the automation runner,
# the greyscale worker) reuses it so the decision cannot drift between paths.
#
# Auto prefers a measurement over the model list: the greyscale Auto Cal (and
# the manual Detect control) shows code 0, code 256 and legal white in
# Relative mode and reads them. A TV that wants full range shows code 256 as
# a dim grey; a legal-range TV shows it as black. The result is kept per TV
# model and firmware version, so a firmware update that changes the TV's
# behaviour is measured again.

use strict;
use warnings;
use Exporter qw(import);
use File::Basename ();
use JSON::PP ();
use lib File::Basename::dirname(__FILE__);
use PGSignalCode qw(signal_code_policy signal_percent_to_code);

our @EXPORT_OK=qw(
 normalize_setting lg_model_year lg_info_from_clients resolve
 full_range_for_map_mode log_line dv_patch_codes dv_steps_range
 convert_dv_steps probe_steps probe_decide measured_key measured_lookup
 measured_record load_measured_store save_measured_store measured_store_path
);

our @SETTINGS=qw(auto legal full);

# Legal is the established default for every TV that is not a 2026 model.
our %LEGAL=(black=>256,white=>3760,input_max=>4095);
our %FULL=(black=>0,white=>4095,input_max=>4095);

sub normalize_setting {
 my ($value)=@_;
 $value=defined($value) ? lc("$value") : "";
 $value=~s/^\s+|\s+$//g;
 return ($value eq "legal" || $value eq "full") ? $value : "auto";
}

sub _webos26_markers {
 my ($info)=@_;
 return 0 if(ref($info) ne "HASH");
 my $release=defined($info->{webos_release}) ? "$info->{webos_release}" : "";
 return 1 if($release=~/^(\d+)/ && int($1) >= 11);
 my $product=defined($info->{product_name}) ? "$info->{product_name}" : "";
 if($product=~/webostv\s+(\d+)/i) {
  my $major=int($1);
  return 1 if(($major >= 11 && $major < 20) || ($major >= 26 && $major < 100));
 }
 return 0;
}

# Retail OLED names carry a one-character generation suffix (C1, G3, C6...).
# A bare 6 is ambiguous: LG used it in 2016 and again in 2026. It only counts
# as 2026 when the TV also reports webOS 26 release markers, which no 2016 set
# can run; without them the year stays unknown. Mirrors the series parse in
# pgenerator-lg lg_generation_info.
sub _series_year {
 my ($model,$webos26)=@_;
 my $model_lc=lc(defined($model) ? $model : "");
 return 0 if($model_lc !~ /oled\d*([a-z])(\d+|x)/);
 my ($family,$token)=($1,$2);
 $token=substr($token,0,1)
  if($token =~ /^\d{2}$/ && $model_lc =~ /oled\d*[a-z]\d{2}[a-z]{2}(?:[._-]|$)/);
 return 0 if($token !~ /^(?:[1-9]|x)$/);
 my %year_for_suffix=(7=>2017,8=>2018,9=>2019,x=>2020,1=>2021,2=>2022,3=>2023,4=>2024,5=>2025);
 return ($webos26 ? 2026 : 0) if($token eq "6");
 return $year_for_suffix{$token}||0;
}

sub _platform_year {
 my ($info)=@_;
 my $year=int($info->{platform_year}||0);
 return $year if($year >= 2010 && $year < 2100);
 foreach my $key (qw(platform_model model_name)) {
  my $value=defined($info->{$key}) ? "$info->{$key}" : "";
  # The internal platform token (software_info.model_name), e.g. W26H.
  my $pattern=($key eq "platform_model") ? qr/W(\d{2})/i : qr/^\s*W(\d{2})[A-Z]/i;
  return 2000+$1 if($value=~$pattern);
 }
 return 0;
}

# Model year of an LG TV from what it reports about itself. Accepts either an
# lg_generation hash (platform_year, platform_model, model_name, product_name,
# webos_release) or the equivalent built by lg_info_from_clients. Evidence
# order: internal platform token, then the retail generation suffix. webOS
# release markers alone do not identify the model year (older sets can be
# upgraded), so they only settle the ambiguous 6 suffix. Returns 0 when the
# year cannot be told.
sub lg_model_year {
 my ($info)=@_;
 return 0 if(ref($info) ne "HASH");
 my $platform_year=_platform_year($info);
 return $platform_year if($platform_year);
 return _series_year($info->{model_name},_webos26_markers($info));
}

# The same identity fields from the saved LG client store (clients.json), as
# written by lg_update_connect_metadata at every connect.
sub lg_info_from_clients {
 my ($clients,$client)=@_;
 $clients={} if(ref($clients) ne "HASH");
 $client={} if(ref($client) ne "HASH");
 my $pick=sub {
  my ($key,$sub)=@_;
  foreach my $source ($client,$clients) {
   my $value=$source->{$key};
   if(defined($sub)) {
    next if(ref($value) ne "HASH");
    $value=$value->{$sub};
   }
   return "$value" if(defined($value) && !ref($value) && $value ne "");
  }
  return "";
 };
 my $model=$pick->("system_info","modelName");
 $model=$pick->("model_name") if($model eq "");
 # Firmware version, the way pgenerator-lg lg_extract_software_version
 # builds it at connect time.
 my $firmware=$pick->("software_version");
 $firmware=$pick->("software_info","software_version") if($firmware eq "");
 $firmware=$pick->("software_info","version") if($firmware eq "");
 if($firmware eq "") {
  my ($major,$minor)=($pick->("software_info","major_ver"),$pick->("software_info","minor_ver"));
  $firmware=$major.".".$minor if($major ne "" && $minor ne "");
 }
 return {
  model_name=>$model,
  platform_model=>$pick->("software_info","model_name"),
  product_name=>$pick->("software_info","product_name"),
  webos_release=>$pick->("hello_info","deviceOSReleaseVersion"),
  software_version=>$firmware,
 };
}

sub _model_label {
 my ($info)=@_;
 return "" if(ref($info) ne "HASH");
 foreach my $key (qw(model_name platform_model)) {
  my $value=defined($info->{$key}) ? "$info->{$key}" : "";
  $value=~s/^\s+|\s+$//g;
  $value=~s/[^A-Za-z0-9 ._+-]//g;
  return $value if($value ne "");
 }
 return "";
}

# Resolve the operator setting against the connected TV. auto uses, in order:
# a measured result for this TV (model and firmware, see measured_lookup),
# then the model year (full for a 2026 or newer LG), then legal, which covers
# a TV whose model cannot be identified. legal and full are used as set; a
# measurement never overrides them. $measured is the entry measured_lookup
# returned, or undef.
sub resolve {
 my ($setting,$info,$measured)=@_;
 $setting=normalize_setting($setting);
 my $year=lg_model_year($info);
 my $model=_model_label($info);
 my $lg_2026=($year >= 2026) ? 1 : 0;
 my $range=($setting eq "auto") ? ($lg_2026 ? "full" : "legal") : $setting;
 my $use_measured=($setting eq "auto" && ref($measured) eq "HASH"
  && defined($measured->{range}) && $measured->{range}=~/^(?:legal|full)$/) ? 1 : 0;
 $range=$measured->{range} if($use_measured);
 my $reason;
 if($use_measured) {
  my $detail=defined($measured->{reason}) ? "$measured->{reason}" : "";
  $detail="measured ".$range if($detail eq "");
  $reason="auto, ".$detail.($model ne "" ? ", LG ".$model : "");
 } elsif($setting eq "auto") {
  if($year) {
   $reason="auto, ".$year." LG".($model ne "" ? " ".$model : "");
  } elsif($model ne "") {
   $reason="auto, model year unknown for LG ".$model;
  } else {
   $reason="auto, TV model unknown";
  }
 } else {
  $reason="set to ".$setting;
 }
 return {
  setting=>$setting,
  range=>$range,
  full=>($range eq "full") ? 1 : 0,
  model=>$model,
  model_year=>$year,
  lg_2026=>$lg_2026,
  measured=>$use_measured,
  reason=>$reason,
 };
}

sub log_line {
 my ($resolved)=@_;
 return "" if(ref($resolved) ne "HASH");
 return "DV calibration patch range: ".($resolved->{range}||"legal")." (".($resolved->{reason}||"").")";
}

# Full range applies only while the TV is in Dolby Vision Relative map mode
# (dv_map_mode 2), the calibration state. Absolute (1) and Perceptual (0) keep
# legal range.
sub full_range_for_map_mode {
 my ($range,$map_mode)=@_;
 $range=$range->{range} if(ref($range) eq "HASH");
 $map_mode=defined($map_mode) ? "$map_mode" : "";
 $map_mode=~s/^\s+|\s+$//g;
 return (defined($range) && $range eq "full" && $map_mode eq "2") ? 1 : 0;
}

sub dv_patch_codes {
 my ($full)=@_;
 return $full ? {%FULL} : {%LEGAL};
}

my %_POLICY_CACHE;
sub _dv_policy {
 my ($full,$interface)=@_;
 $interface=defined($interface) && $interface ne "" ? $interface : "standard";
 my $key=($full ? 1 : 0).":".$interface;
 $_POLICY_CACHE{$key}||=signal_code_policy({
  signal_mode=>"dv",pattern_range=>"limited",transport_range=>"limited",
  dv_series=>1,dv_series_code_bits=>12,dv_series_full_range=>($full ? 1 : 0),
  dv_interface=>$interface,
 });
 return $_POLICY_CACHE{$key};
}

sub _step_channel_percent {
 my ($step,$channel)=@_;
 foreach my $key ("signal_".$channel."_pct","stimulus","ire") {
  my $value=$step->{$key};
  next if(!defined($value) || ref($value) || $value !~ /^-?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?$/);
  $value+=0;
  $value=0 if($value < 0);
  $value=100 if($value > 100);
  return $value;
 }
 return undef;
}

sub _is_dv_source_step {
 my ($step)=@_;
 return 0 if(ref($step) ne "HASH");
 return 0 if(!defined($step->{input_max}) || $step->{input_max} !~ /^\d+$/ || int($step->{input_max}) != 4095);
 foreach my $channel (qw(r g b)) {
  return 0 if(!defined($step->{$channel}) || ref($step->{$channel}) || $step->{$channel} !~ /^\d+$/);
 }
 return 1;
}

sub _code_for {
 my ($full,$interface,$pct)=@_;
 my $encoded=signal_percent_to_code(_dv_policy($full,$interface),$pct);
 return (ref($encoded) eq "HASH") ? int($encoded->{code}) : undef;
}

# Which range a 12-bit DV step list was authored in: "full", "legal", or ""
# when it holds no 12-bit DV source steps. Each channel code is compared with
# the code its own signal percentage gives in either range, so a step list
# built by any caller is classified by what it actually carries.
sub dv_steps_range {
 my ($steps,$interface)=@_;
 return "" if(ref($steps) ne "ARRAY");
 my ($legal_hits,$full_hits,$seen)=(0,0,0);
 foreach my $step (@{$steps}) {
  next if(!_is_dv_source_step($step));
  foreach my $channel (qw(r g b)) {
   my $code=int($step->{$channel});
   $seen++;
   my $pct=_step_channel_percent($step,$channel);
   if(defined($pct)) {
    my $legal=_code_for(0,$interface,$pct);
    my $full=_code_for(1,$interface,$pct);
    $legal_hits++ if(defined($legal) && $legal == $code);
    $full_hits++ if(defined($full) && $full == $code);
   }
   # Codes outside 256..3760 exist only in full range.
   $full_hits++ if($code < $LEGAL{black} || $code > $LEGAL{white});
  }
 }
 return "" if(!$seen);
 return ($full_hits > $legal_hits) ? "full" : "legal";
}

# Re-encode the 12-bit DV source codes of a step list into the requested range,
# only when the list was authored in the other one (see dv_steps_range). A list
# already in the requested range is left untouched, so a legal run built legal
# is never rewritten. Each channel keeps its signal percentage: the step's own
# percentage when its code matches it, otherwise the percentage its code
# stands for in the source range. Returns the number of steps changed.
sub convert_dv_steps {
 my ($steps,$full,$interface)=@_;
 my $current=dv_steps_range($steps,$interface);
 return 0 if($current eq "" || $current eq ($full ? "full" : "legal"));
 my $source_full=($current eq "full") ? 1 : 0;
 my $source=$source_full ? \%FULL : \%LEGAL;
 my $changed=0;
 foreach my $step (@{$steps}) {
  next if(!_is_dv_source_step($step));
  my $touched=0;
  foreach my $channel (qw(r g b)) {
   my $code=int($step->{$channel});
   my $pct=_step_channel_percent($step,$channel);
   my $source_code=defined($pct) ? _code_for($source_full,$interface,$pct) : undef;
   if(!defined($pct) || !defined($source_code) || $source_code != $code) {
    $pct=($code-$source->{black})*100/($source->{white}-$source->{black});
    $pct=0 if($pct < 0);
    $pct=100 if($pct > 100);
   }
   my $new=_code_for($full,$interface,$pct);
   next if(!defined($new) || $new == $code);
   $step->{$channel}=$new;
   $step->{$channel."_code"}=$new if(exists($step->{$channel."_code"}));
   $touched=1;
  }
  if($touched) {
   $step->{autocal_code}=$step->{g} if(exists($step->{autocal_code}));
   $changed++;
  }
 }
 return $changed;
}

# ---------------------------------------------------------------------------
# Measured range probe.
#
# Three patches, read in Relative map mode with the same window size and
# pattern insertion as the calibration reads, and a code 0 surround so the
# surround cannot light the meter:
#  - code 0, below legal black: black on every TV;
#  - code 256, legal black: black on a legal-range TV, 6.25% signal on a TV
#    that wants full range;
#  - code 3760, legal white: the scale for the threshold.
# Both black patches are sent as 0% (the legal meaning of code 256), so the
# meter session treats an all-zero read of either as true black and does not
# re-measure it. Blacks are read before white so no afterglow from white is
# carried into them.
our @PROBE=(
 {role=>"black",code=>0,ire=>0,name=>"DV range check: code 0"},
 {role=>"legal_black",code=>256,ire=>0,name=>"DV range check: code 256"},
 {role=>"white",code=>3760,ire=>100,name=>"DV range check: code 3760"},
);

sub probe_steps {
 return map {
  my $p=$_;
  {
   name=>$p->{name},r=>$p->{code},g=>$p->{code},b=>$p->{code},input_max=>4095,
   ire=>$p->{ire},stimulus=>$p->{ire},
   signal_r_pct=>$p->{ire},signal_g_pct=>$p->{ire},signal_b_pct=>$p->{ire},
   dv_range_probe=>$p->{role},
  }
 } @PROBE;
}

# Thresholds (cd/m2 and fractions of the white read above code 0).
#
# What a full-range TV shows: the DV Relative greyscale target is a plain 2.2
# power curve. Code 256 is 6.25% signal there, 0.0625^2.2 = 0.22% of peak,
# and legal white (code 3760, 91.8% signal) is 82.9% of peak, so code 256
# reads about 0.27% of the white read: 1.5 cd/m2 on a 560 cd/m2 white. Even
# a strong shadow roll-off (an effective 2.6 power) leaves 0.09%.
#
# What a legal-range TV shows: code 256 and code 0 are both black, so the
# difference is meter noise. A colorimeter on OLED black repeats to a few
# thousandths of a cd/m2 (and may return all zeros). LCD black is 0.02 to
# 0.15 cd/m2 and two black reads a few seconds apart agree to about 0.005;
# local dimming sees two black windows the same way.
#
# FULL needs code 256 at least max(0.05 cd/m2, 0.05% of white) above code 0:
# 5x below the 2.2 expectation and about 10x above LCD black read-to-read
# noise. LEGAL needs it within max(0.02 cd/m2, 0.02% of white). Anything in
# between, below zero by more than the legal margin, or brighter than 5% of
# white (a 6.25% signal cannot get that bright on any sensible curve, so the
# wrong patch was measured) is inconclusive. White must read at least
# 5 cd/m2 above code 0 or the probe did not see the patches at all. ABL only
# lowers white for a window patch, which raises the ratio, and the absolute
# floor still applies.
our %PROBE_LIMITS=(
 full_abs=>0.05, full_rel=>0.0005,
 legal_abs=>0.02, legal_rel=>0.0002,
 max_rel=>0.05, min_white=>5,
);

sub _probe_value {
 my ($value,$null_is_black)=@_;
 return (undef,"failed") if(!defined($value));
 if(ref($value) eq "HASH") {
  return (undef,"failed") if($value->{failed} || $value->{error});
  return ($null_is_black ? (0,"null") : (undef,"null")) if($value->{null_read});
  $value=defined($value->{luminance}) ? $value->{luminance} : $value->{Y};
  return (undef,"failed") if(!defined($value));
 }
 if(!ref($value) && lc("$value") eq "null") {
  return $null_is_black ? (0,"null") : (undef,"null");
 }
 return (undef,"failed") if(ref($value) || "$value"!~/^\s*-?(?:\d+\.?\d*|\.\d+)(?:[eE][-+]?\d+)?\s*$/);
 $value+=0;
 # A meter offset can read black slightly below zero.
 $value=0 if($value < 0);
 return ($value,"ok");
}

sub _cd { return sprintf("%.3f",$_[0]); }
sub _pct { return sprintf("%.3f%%",$_[0]*100); }

# Decide from the probe reads. Each value is a luminance in cd/m2, undef for
# a read that failed, the string "null" (or {null_read=>1}) for an all-zero
# read, or a reading hash. An all-zero read of either black means no light,
# which is the right answer for black. An optional mid value (code 128) is a
# consistency check: it must sit between the two blacks' readings on a
# full-range TV and read as black on a legal-range TV.
# Returns {result=>full|legal|inconclusive, conclusive, range, reason, ...}.
sub probe_decide {
 my ($reads,$limits)=@_;
 $reads={} if(ref($reads) ne "HASH");
 my %lim=(%PROBE_LIMITS,(ref($limits) eq "HASH" ? %{$limits} : ()));
 my ($y0,$s0)=_probe_value($reads->{black},1);
 my ($y256,$s256)=_probe_value($reads->{legal_black},1);
 my ($white,$sw)=_probe_value($reads->{white},0);
 my $has_mid=exists($reads->{mid}) ? 1 : 0;
 my ($ymid,$smid)=$has_mid ? _probe_value($reads->{mid},1) : (undef,"absent");
 my %out=(
  result=>"inconclusive",conclusive=>0,range=>undef,
  y0=>$y0,y256=>$y256,white=>$white,
  limits=>{%lim},
 );
 $out{ymid}=$ymid if($has_mid);
 my $inconclusive=sub {
  $out{reason}="range check inconclusive: ".$_[0];
  return \%out;
 };
 my @failed;
 push @failed,"code 0" if($s0 eq "failed");
 push @failed,"code 256" if($s256 eq "failed");
 push @failed,"code 3760" if(!defined($white));
 push @failed,"code 128" if($has_mid && $smid eq "failed");
 return $inconclusive->("the ".join(", ",@failed)." read".(@failed > 1 ? "s" : "")." failed") if(@failed);
 my $scale=$white-$y0;
 return $inconclusive->("white read "._cd($white)." cd/m2 is not at least ".$lim{min_white}." cd/m2 above code 0 ("._cd($y0).")")
  if($scale < $lim{min_white});
 my $delta=$y256-$y0;
 my $ratio=$delta/$scale;
 my $full_at=$lim{full_abs} > $lim{full_rel}*$scale ? $lim{full_abs} : $lim{full_rel}*$scale;
 my $legal_at=$lim{legal_abs} > $lim{legal_rel}*$scale ? $lim{legal_abs} : $lim{legal_rel}*$scale;
 @out{qw(delta ratio full_threshold legal_threshold)}=($delta,$ratio,$full_at,$legal_at);
 my $numbers="Y(256)-Y(0) "._cd($delta)." cd/m2, "._pct($ratio)." of white "._cd($scale)." cd/m2";
 return $inconclusive->("code 256 reads brighter than a 6.25% signal can ($numbers)") if($ratio > $lim{max_rel});
 return $inconclusive->("code 0 reads brighter than code 256 ($numbers)") if($delta < -$legal_at);
 my $result;
 if($delta >= $full_at) {
  $result="full";
 } elsif($delta <= $legal_at) {
  $result="legal";
 } else {
  return $inconclusive->("$numbers, between the legal limit "._cd($legal_at)." and the full limit "._cd($full_at));
 }
 if($has_mid) {
  my $mid_delta=$ymid-$y0;
  if($result eq "full" && ($mid_delta < -$legal_at || $ymid > $y256+$legal_at)) {
   return $inconclusive->("code 128 ("._cd($ymid)." cd/m2) does not sit between code 0 and code 256 ($numbers)");
  }
  if($result eq "legal" && $mid_delta > $legal_at) {
   return $inconclusive->("code 128 lifts "._cd($mid_delta)." cd/m2 while code 256 reads as black ($numbers)");
  }
 }
 $out{result}=$result;
 $out{range}=$result;
 $out{conclusive}=1;
 $out{reason}="measured ".$result.": ".$numbers.($result eq "full"
  ? ", above the full limit "._cd($full_at)
  : ", within the legal limit "._cd($legal_at));
 return \%out;
}

# Measured results are kept per TV in one small JSON file. An entry carries
# the model and the firmware version it was measured on; a different
# firmware version on the same model means the TV must be measured again.
our $MEASURED_STORE_DEFAULT="/var/lib/PGenerator/lg/dv-cal-patch-range.json";

sub measured_store_path {
 my $path=$ENV{PGEN_DV_CAL_PATCH_RANGE_STORE};
 return (defined($path) && $path ne "") ? $path : $MEASURED_STORE_DEFAULT;
}

# Returns (store key, firmware version, model as the TV reports it).
sub measured_key {
 my ($info)=@_;
 my $label=_model_label($info);
 my $firmware=(ref($info) eq "HASH" && defined($info->{software_version})) ? "$info->{software_version}" : "";
 $firmware=~s/^\s+|\s+$//g;
 $firmware=~s/[^A-Za-z0-9 ._+-]//g;
 return (lc($label),$firmware,$label);
}

sub measured_lookup {
 my ($store,$info)=@_;
 return undef if(ref($store) ne "HASH" || ref($store->{entries}) ne "HASH");
 my ($model,$firmware)=measured_key($info);
 return undef if($model eq "");
 my $entry=$store->{entries}{$model};
 return undef if(ref($entry) ne "HASH" || !defined($entry->{range}) || $entry->{range}!~/^(?:legal|full)$/);
 my $entry_firmware=defined($entry->{firmware}) ? "$entry->{firmware}" : "";
 # Both versions known and different: measured on other firmware.
 return undef if($firmware ne "" && $entry_firmware ne "" && lc($firmware) ne lc($entry_firmware));
 return $entry;
}

sub measured_record {
 my ($store,$info,$decision,$extra)=@_;
 $store={} if(ref($store) ne "HASH");
 $store->{version}=1;
 $store->{entries}={} if(ref($store->{entries}) ne "HASH");
 return $store if(ref($decision) ne "HASH" || !$decision->{conclusive});
 my ($model,$firmware)=measured_key($info);
 return $store if($model eq "");
 my %entry=(
  model=>_model_label($info),
  firmware=>$firmware,
  range=>$decision->{range},
  reason=>$decision->{reason},
  measured_at=>time(),
 );
 foreach my $key (qw(y0 y256 white delta ratio)) {
  $entry{$key}=0+sprintf("%.6f",$decision->{$key}) if(defined($decision->{$key}));
 }
 if(ref($extra) eq "HASH") {
  foreach my $key (keys %{$extra}) {
   $entry{$key}=$extra->{$key} if(defined($extra->{$key}) && !ref($extra->{$key}));
  }
 }
 $store->{entries}{$model}=\%entry;
 return $store;
}

sub load_measured_store {
 my ($path)=@_;
 $path=measured_store_path() if(!defined($path) || $path eq "");
 my $raw="";
 if(open(my $fh,"<",$path)) { local $/; $raw=<$fh>; close($fh); }
 my $store=eval { JSON::PP->new->decode($raw) };
 return (ref($store) eq "HASH") ? $store : {version=>1,entries=>{}};
}

sub save_measured_store {
 my ($path,$store)=@_;
 $path=measured_store_path() if(!defined($path) || $path eq "");
 return 0 if(ref($store) ne "HASH");
 my $text=eval { JSON::PP->new->canonical(1)->encode($store) };
 return 0 if(!defined($text));
 my $tmp=$path.".tmp.".$$;
 my $fh;
 return 0 if(!open($fh,">",$tmp));
 my $ok=(print {$fh} $text) ? 1 : 0;
 $ok=0 if(!close($fh));
 if(!$ok || !rename($tmp,$path)) {
  unlink($tmp);
  return 0;
 }
 return 1;
}

1;
