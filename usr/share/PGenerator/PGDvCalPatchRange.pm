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
#  - the model year of the connected LG TV (lg_model_year), and
#  - which range the Relative-mode calibration patches use (resolve).
# Every caller (the Web UI server, the LG status card, the automation runner)
# reuses it so the decision cannot drift between paths.

use strict;
use warnings;
use Exporter qw(import);
use File::Basename ();
use lib File::Basename::dirname(__FILE__);
use PGSignalCode qw(signal_code_policy signal_percent_to_code);

our @EXPORT_OK=qw(
 normalize_setting lg_model_year lg_info_from_clients resolve
 full_range_for_map_mode log_line dv_patch_codes dv_steps_range
 convert_dv_steps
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
 return {
  model_name=>$model,
  platform_model=>$pick->("software_info","model_name"),
  product_name=>$pick->("software_info","product_name"),
  webos_release=>$pick->("hello_info","deviceOSReleaseVersion"),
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

# Resolve the operator setting against the connected TV. auto means full for a
# 2026 (or newer) LG model and legal for anything else, including a TV whose
# model cannot be identified.
sub resolve {
 my ($setting,$info)=@_;
 $setting=normalize_setting($setting);
 my $year=lg_model_year($info);
 my $model=_model_label($info);
 my $lg_2026=($year >= 2026) ? 1 : 0;
 my $range=($setting eq "auto") ? ($lg_2026 ? "full" : "legal") : $setting;
 my $reason;
 if($setting eq "auto") {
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

1;
