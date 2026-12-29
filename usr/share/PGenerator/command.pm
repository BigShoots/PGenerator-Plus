#
# Copyright (c) 2017-2018 Biasiotto Riccardo
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation; either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <http://www.gnu.org/licenses/>.
#
# See the File README and COPYING for more detail about License
#

###############################################
#   Saved Display Mode (KMS)                  #
###############################################
# mode_idx is a position in the connector's mode list, which can come back in
# a different order (another TV or input, a display that was off at boot).
# mode_res keeps the chosen timing with its sync polarity
# ("1920x1080@60.00/pp", "1920x1080i@60.00/pp") so the choice survives a
# reboot. With no choice yet the default is 1080p60, which every picture mode
# accepts (the preferred 4K60 does not), in its +hsync/+vsync CEA form: the
# -/- copy some EDIDs list matches no VIC and Dolby Vision sinks refuse it.

# The connected connector's modes from modetest output:
# [{idx,w,h,interlace,refresh,sync,userdef,base,res}], first connected
# connector only. sync is "pp"/"nn"/"pn"/"np" (h then v, p = positive).
sub pg_mode_list (@) {
 my $text=shift;
 $text=`timeout 3 $modetest 2>/dev/null` if(!defined $text);
 my (@modes,%seen);
 my $found=0;
 foreach my $line (split(/\n/,$text // "")) {
  $found=1 if($line=~/\s+connected/);
  next if(!$found);
  next if($line!~/#(\d+)\s+(\d+)x(\d+)(i?)\s+(\d+(?:\.\d+)?)\s/);
  my ($idx,$w,$h,$i,$refresh)=($1,$2,$3,$4,$5);
  next if($seen{$idx}++);
  my $interlace=($i eq "i" || $line=~/\binterlace\b/) ? 1 : 0;
  my $sync=($line=~/\bnhsync\b/ ? "n" : "p").($line=~/\bnvsync\b/ ? "n" : "p");
  my $base=sprintf("%dx%d%s@%.2f",$w,$h,$interlace ? "i" : "",$refresh);
  push(@modes,{idx=>$idx,w=>$w,h=>$h,interlace=>$interlace,refresh=>$refresh,sync=>$sync,
   userdef=>($line=~/userdef/ ? 1 : 0),base=>$base,res=>"$base/$sync"});
 }
 return @modes;
}

sub pg_mode_res_for_idx (@) {
 my ($idx,@modes)=@_;
 return "" if(!defined $idx || $idx!~/^\d+$/);
 foreach my $m (@modes) { return $m->{res} if($m->{idx} == $idx); }
 return "";
}

# Exact timing and polarity first; a saved timing without polarity, or one
# the display no longer offers in that polarity, takes the same timing with
# +/+ sync first. EDID modes before a user-defined (video=) copy.
sub pg_mode_idx_for_res (@) {
 my ($res,@modes)=@_;
 return "" if(!defined $res || $res eq "");
 my ($base)=split(m{/},$res);
 my @order=(
  sub { $_[0]->{res} eq $res },
  sub { $_[0]->{base} eq $base && $_[0]->{sync} eq "pp" },
  sub { $_[0]->{base} eq $base },
 );
 foreach my $test (@order) {
  foreach my $userdef (0,1) {
   foreach my $m (@modes) { return $m->{idx} if($m->{userdef} == $userdef && $test->($m)); }
  }
 }
 return "";
}

# The mode to use for a short visit to the other class of resolution: 1080p from
# 4K, 4K from anything lower. TVs keep separate picture settings for the two.
# 4K stays at 30 Hz or less, which every bit depth and format fits. Nearest
# refresh rate first. "" when the display has none.
sub pg_other_resolution (@) {
 my ($idx,$res,@modes)=@_;
 my $saved=&pg_mode_idx_for_res($res,@modes);
 $idx=$saved if($saved ne "");
 my $other=&pg_other_resolution_mode_idx($idx,@modes);
 return ("","") if($other eq "");
 return (&pg_mode_res_for_idx($idx,@modes),&pg_mode_res_for_idx($other,@modes));
}

sub pg_other_resolution_mode_idx (@) {
 my ($idx,@modes)=@_;
 my ($now)=grep { "$_->{idx}" eq "".($idx // "") } @modes;
 return "" if(!$now);
 my ($w,$h,$limit)=$now->{h} > 1200 ? (1920,1080,61) : (3840,2160,30.5);
 my @fit=sort { abs($a->{refresh}-$now->{refresh}) <=> abs($b->{refresh}-$now->{refresh}) || ($b->{sync} eq "pp") <=> ($a->{sync} eq "pp") || $a->{idx} <=> $b->{idx} }
  grep { $_->{w} == $w && $_->{h} == $h && !$_->{interlace} && !$_->{userdef} && $_->{refresh} <= $limit } @modes;
 return @fit ? $fit[0]{idx} : "";
}

sub pg_default_mode_idx (@) {
 my @modes=@_;
 foreach my $res ("1920x1080\@60.00/pp","1920x1080\@59.94/pp") {
  my $idx=&pg_mode_idx_for_res($res,@modes);
  return $idx if($idx ne "");
 }
 return "";
}

# The index to store for a requested one. Auto ("-1") is 1080p60, never the
# TV's preferred mode. "" means keep the saved choice: nothing was selected, or
# the display is off and lists no modes (the renderer start then picks it).
# A timing ("1920x1080@24.00/pp") is looked up in the list as it is now: a TV
# can offer another list after it wakes, and then a number means another mode.
sub pg_requested_mode_idx (@) {
 my $idx=shift;
 return "" if(!defined $idx || $idx eq "");
 return &pg_mode_idx_for_res($idx,@_ ? @_ : &pg_mode_list()) if($idx=~/^\d+x\d+i?\@/);
 return $idx if($idx ne "-1");
 my @modes=@_ ? @_ : &pg_mode_list();
 return &pg_default_mode_idx(@modes);
}

# Record the timing behind a newly selected mode_idx.
sub pg_remember_mode_res (@) {
 my $idx=shift;
 my @modes=@_ ? @_ : &pg_mode_list();
 my $res=&pg_mode_res_for_idx($idx,@modes);
 return if($res eq "" || ($pgenerator_conf{"mode_res"} // "") eq $res);
 &sudo("SET_PGENERATOR_CONF","mode_res",$res);
 $pgenerator_conf{"mode_res"}=$res;
}

# Before the renderer starts: point mode_idx back at the saved timing, or at
# 1080p60 when nothing has been chosen. A display that reports no modes (off,
# no EDID) changes nothing, so the choice is still there when it comes back.
sub pg_restore_saved_mode (@) {
 return if(!$is_kms);
 my @modes=&pg_mode_list(@_);
 return if(!@modes);
 my $idx=$pgenerator_conf{"mode_idx"} // "";
 my $res=$pgenerator_conf{"mode_res"} // "";
 if($res ne "") {
  my $want=&pg_mode_idx_for_res($res,@modes);
  return if($want eq "");
  if("$want" ne "$idx") {
   &sudo("SET_PGENERATOR_CONF","mode_idx","$want");
   $pgenerator_conf{"mode_idx"}="$want";
   &log("Display mode: restored $res as mode_idx=$want (was ".($idx eq "" ? "unset" : $idx).")");
  }
  # Store the full form (with sync polarity) of what was matched.
  &pg_remember_mode_res($want,@modes);
  return;
 }
 if($idx=~/^\d+$/) {
  # Chosen before mode_res existed: keep that choice from now on.
  &pg_remember_mode_res($idx,@modes);
  return;
 }
 my $default=&pg_default_mode_idx(@modes);
 return if($default eq "");
 &sudo("SET_PGENERATOR_CONF","mode_idx","$default");
 $pgenerator_conf{"mode_idx"}="$default";
 &pg_remember_mode_res($default,@modes);
 &log("Display mode: no saved choice; defaulting to 1080p60 mode_idx=$default");
}

sub webui_preferred_rgb_quant_range (@) {
 my $quant_range=$webui_rgb_quant_range_preferred;
 $quant_range=$pgenerator_conf{"rgb_quant_range"} if($quant_range eq "");
 $quant_range=2 if($quant_range !~/^[12]$/);
 return $quant_range;
}

sub apply_source_rgb_quant_range (@) {
 my $source=lc(shift || "webui");
 my $quant_range=shift;
 my $owner_changed=0;
 if($source eq "webui") {
  $quant_range=&webui_preferred_rgb_quant_range() if($quant_range !~/^[12]$/);
  $webui_rgb_quant_range_preferred=$quant_range;
  $external_rgb_quant_range_active=0;
 } else {
  $quant_range=2 if($quant_range !~/^[12]$/);
  $webui_rgb_quant_range_preferred=$pgenerator_conf{"rgb_quant_range"} if($webui_rgb_quant_range_preferred eq "");
  $external_rgb_quant_range_active=1;
 }
 return 0 if(($pgenerator_conf{"rgb_quant_range"}||"") eq "$quant_range" && $rgb_quant_range_source eq $source);
 if(($pgenerator_conf{"rgb_quant_range"}||"") eq "$quant_range") {
  $owner_changed=($rgb_quant_range_source ne $source);
  $rgb_quant_range_source=$source;
  &log("Signal range owner: source=$source rgb_quant_range=$quant_range (no restart)");
  &apply_drm_properties() if($owner_changed);
  return 1;
 }
 &sudo("SET_PGENERATOR_CONF","rgb_quant_range","$quant_range");
 $pgenerator_conf{"rgb_quant_range"}="$quant_range";
 $rgb_quant_range_source=$source;
 &log("Signal range owner: source=$source rgb_quant_range=$quant_range");
 &pattern_generator_stop();
 &pattern_generator_start();
 return 1;
}

sub release_source_rgb_quant_range (@) {
 my $source=lc(shift || "");
 return 0 if($source eq "");
 return 0 if($rgb_quant_range_source ne $source && !($source ne "webui" && $external_rgb_quant_range_active));
 return &apply_source_rgb_quant_range("webui",&webui_preferred_rgb_quant_range());
}

sub set_pgenerator_conf_runtime(@) {
 my ($key,$value)=@_;
 &sudo("SET_PGENERATOR_CONF",$key,$value);
 $pgenerator_conf{$key}="$value";
}

# Classic CMD protocol (DeviceControl / custom clients) uses 1.6 wire units for
# MIN_LUMA: integer steps of 0.0001 nits (e.g. 5 = 0.0005 nits). Plus stores
# conf min_luma as nits for the WebUI/renderer, so convert at the CMD boundary.
sub pg_min_luma_cmd_wire_to_nits(@) {
 my ($wire)=@_;
 $wire=0 if(!defined($wire) || $wire eq "");
 $wire=$wire+0;
 $wire=0 if($wire < 0);
 $wire=65535 if($wire > 65535);
 my $nits=$wire * 0.0001;
 return sprintf("%.10g",$nits);
}

sub pg_min_luma_cmd_nits_to_wire(@) {
 my ($nits)=@_;
 $nits=0 if(!defined($nits) || $nits eq "");
 $nits=$nits+0;
 return 0 if($nits <= 0);
 my $wire=int(($nits / 0.0001) + 0.5);
 $wire=0 if($wire < 0);
 $wire=65535 if($wire > 65535);
 return $wire;
}

sub dv_metadata_for_map_mode(@) {
 my $dv_map_mode=shift;
 return "3" if(defined $dv_map_mode && $dv_map_mode eq "1");
 return "4" if(defined $dv_map_mode && $dv_map_mode eq "2");
 return "2";
}

sub dv_map_mode_for_metadata(@) {
 my $dv_metadata=shift;
 return "0" if(defined $dv_metadata && $dv_metadata eq "2");
 return "1" if(defined $dv_metadata && $dv_metadata eq "3");
 return "2" if(defined $dv_metadata && $dv_metadata eq "4");
 return "";
}

sub normalize_dv_transport_conf(@) {
 return if(
  int($pgenerator_conf{"dv_status"} || 0) != 1 &&
  int($pgenerator_conf{"is_ll_dovi"} || 0) != 1 &&
  int($pgenerator_conf{"is_std_dovi"} || 0) != 1
 );
 my $dv_map_mode=$pgenerator_conf{"dv_map_mode"};
 my $dv_metadata=&dv_metadata_for_map_mode($dv_map_mode);
 my $dv_transport=&pg_dv_transport_mode();
 my %wanted=(
  signal_mode=>"dv",
  is_sdr=>"0",
  is_hdr=>"1",
  eotf=>"2",
  dv_transport=>"$dv_transport",
  is_ll_dovi=>&pg_dv_transport_ll_flag($dv_transport),
  is_std_dovi=>&pg_dv_transport_std_flag($dv_transport),
  dv_status=>"1",
  dv_interface=>&pg_dv_transport_interface($dv_transport),
  dv_profile=>"1",
  dv_metadata=>"$dv_metadata",
  dv_color_space=>"0",
  color_format=>&pg_dv_transport_color_format($dv_transport),
  colorimetry=>"9",
  primaries=>"1",
  max_bpc=>&pg_dv_transport_max_bpc($dv_transport),
  rgb_quant_range=>&pg_dv_transport_quant_range($dv_transport)
 );
 for my $key (sort keys %wanted) {
  next if(($pgenerator_conf{$key} || "") eq $wanted{$key});
  &set_pgenerator_conf_runtime($key,$wanted{$key});
 }
}

# Reconcile the legacy, independently-written signal flags at the renderer
# restart boundary. HCFR 4.1 writes IS_HDR, IS_LL_DOVI, IS_STD_DOVI,
# DV_STATUS, and DV_INTERFACE as separate classic-protocol commands. Its DV
# bundle deliberately sets both DV transport flags and does not write the
# newer signal_mode key. normalize_dv_transport_conf() resolves the transport
# conflict from the operator's saved dv_transport preference; this helper also
# keeps signal_mode coherent when entering or leaving DV before the renderer
# binary is selected.
sub normalize_signal_mode_conf(@) {
 if(int($pgenerator_conf{"dv_status"} || 0) == 1 ||
    int($pgenerator_conf{"is_ll_dovi"} || 0) == 1 ||
    int($pgenerator_conf{"is_std_dovi"} || 0) == 1) {
  &normalize_dv_transport_conf();
  return;
 }

 my $signal_mode="sdr";
 if(int($pgenerator_conf{"is_hdr"} || 0) == 1) {
  $signal_mode=(int($pgenerator_conf{"eotf"} || 0) == 3) ? "hlg" : "hdr10";
 }
 &set_pgenerator_conf_runtime("signal_mode",$signal_mode)
  if(($pgenerator_conf{"signal_mode"} || "") ne $signal_mode);
 # HDR10 and HLG are BT.2100 signals and are flagged BT.2020 whatever gamut
 # is measured inside them. Classic clients, gamut commands and an earlier
 # SDR session can leave colorimetry 2 in the conf, and drm_override.so
 # puts the conf value on every commit, so pin it here, at the point every
 # renderer start passes. 10 (BT.2020 YCC) is the same flag and is kept.
 if($signal_mode ne "sdr") {
  my $colorimetry=&hdr_colorimetry($pgenerator_conf{"colorimetry"});
  if($colorimetry ne ($pgenerator_conf{"colorimetry"} // "")) {
   &log("Signal mode $signal_mode: colorimetry ".($pgenerator_conf{"colorimetry"} // "")." -> $colorimetry (BT.2020)");
   &set_pgenerator_conf_runtime("colorimetry",$colorimetry);
  }
 }
}

# The conf colorimetry to use while HDR10/HLG/DV is active: BT.2020, keeping
# 10 (the BT.2020 YCC spelling) if that is what is stored.
sub hdr_colorimetry(@) {
 my $colorimetry=shift;
 return "$colorimetry" if(defined $colorimetry && ("$colorimetry" eq "9" || "$colorimetry" eq "10"));
 return "9";
}

# AVI colorimetry for Standard (TV-led) Dolby Vision: Default (C=0, no
# data), as PGenerator 1.6 and the Murideo SIX-G send it; the tunnel's
# colour matrix is in the embedded DV metadata. An LG C1 measurably shifts
# red/blue/magenta when BT.2020 is flagged here. dv_std_colorimetry=9 puts
# BT.2020 back. The renderer and drm_override.so read the same key. The
# conf colorimetry itself stays 9, so the HDR/DV pinning elsewhere (and
# LLDV, which keeps BT.2020) is unchanged.
sub std_dv_avi_colorimetry(@) {
 my $value=$pgenerator_conf{"dv_std_colorimetry"};
 return (defined $value && "$value" eq "9") ? 9 : 0;
}

###############################################
#  Apply DRM Connector Properties (KMS only)  #
###############################################
sub kms_connector_has_property(@) {
 my $prop_name=shift;
 return 0 if(!$is_kms || $prop_name eq "");
 # Properties created with DRM_MODE_PROP_ATOMIC (e.g. the Pi5 kernel's
 # "output format") are hidden from legacy clients, so list with the
 # atomic cap first and fall back to the legacy listing for older
 # modetest builds (Pi4 BiasiLinux).
 for my $mt_flags ("-a","") {
  open(MT_PROP,"timeout 3 $modetest $mt_flags -c 2>/dev/null|");
  my $seen_any=0;
  while(<MT_PROP>) {
   $seen_any=1;
   if(/^[ \t]*[0-9]+[ \t]+\Q$prop_name\E:/) {
    close(MT_PROP);
    return 1;
   }
  }
  close(MT_PROP);
  last if($seen_any);
 }
 return 0;
}

sub kms_connector_blob_active(@) {
 my $prop_name=shift;
 return 0 if(!$is_kms || $prop_name eq "");
 # Reports whether a connector blob property currently carries a payload
 # (e.g. DOVI_OUTPUT_METADATA after the renderer's first page flip). Same
 # listing strategy as kms_connector_has_property: atomic cap first so
 # DRM_MODE_PROP_ATOMIC properties are visible, then the legacy listing.
 for my $mt_flags ("-a","") {
  open(MT_BLOB,"timeout 3 $modetest $mt_flags -c 2>/dev/null|");
  my $seen_any=0;
  my $in_prop=0;
  my $in_value=0;
  my $active=0;
  while(<MT_BLOB>) {
   $seen_any=1;
   if(/^[ \t]*[0-9]+[ \t]+(\S+):/) {
    # Next property header: if we just left the target property without
    # seeing a value payload, the blob is unset on this connector.
    last if($in_prop);
    $in_prop=($1 eq $prop_name) ? 1 : 0;
    $in_value=0;
    next;
   }
   next if(!$in_prop);
   if(/^[ \t]*value:\s*$/) { $in_value=1; next; }
   if($in_value && /^[ \t]*[0-9a-fA-F]{8,}\s*$/) {
    $active=1;
    last;
   }
  }
  close(MT_BLOB);
  return 1 if($active);
  last if($seen_any);
 }
 return 0;
}

my $modetest_atomic_writes;
sub modetest_connector_write(@) {
 my ($connector_id,$prop_name,$value)=@_;
 return 0 if(!$is_kms || $connector_id eq "" || $prop_name eq "");
 # Platform-keyed write mode, decided once per process:
 # - Bookworm vc4 (Colorspace property, no Colorimetry - Pi5) needs the
 #   atomic API for connector property writes (DRM_MODE_PROP_ATOMIC
 #   properties are invisible/unwritable via the legacy API).
 # - The legacy Pi4 kernel (Colorimetry property) must use legacy
 #   writes: an atomic commit from modetest holds DRM master longer and
 #   can trigger a modeset, which kills a renderer that is starting up
 #   (observed: SDR applies began failing on the Pi4 when these writes
 #   were atomic-first).
 if(!defined $modetest_atomic_writes) {
  $modetest_atomic_writes=(&kms_connector_has_property("Colorspace") && !&kms_connector_has_property("Colorimetry")) ? 1 : 0;
 }
 # The value is read from PGenerator.conf, which network clients can
 # write. Only numeric connector ids/values and plain property names are
 # passed, and modetest runs from an argv list (no shell quoting to break).
 return 0 if(!defined $value || $value!~/\A[0-9]{1,10}\z/);
 return 0 if($connector_id!~/\A[0-9]+\z/ || $prop_name!~/\A[A-Za-z_ ]+\z/);
 my $spec="$connector_id:$prop_name:$value";
 return 1 if(&modetest_write_quiet(($modetest_atomic_writes ? ("-a") : ()),"-w",$spec) == 0);
 return (&modetest_write_quiet(($modetest_atomic_writes ? () : ("-a")),"-w",$spec) == 0) ? 1 : 0;
}

# Runs "timeout 3 $modetest ARGS" without a shell. stderr is silenced in
# the child only (daemon threads share fd 2). Returns the wait status.
sub modetest_write_quiet(@) {
 my @cmd=("timeout","3",split(' ',$modetest),@_);
 my $pid=fork();
 if(!defined $pid) {
  system(@cmd);
  return $?;
 }
 if($pid==0) {
  open(STDOUT,">","/dev/null");
  open(STDERR,">","/dev/null");
  exec { $cmd[0] } @cmd;
  require POSIX;
  POSIX::_exit(127);
 }
 waitpid($pid,0);
 return $?;
}

sub map_kms_colorspace(@) {
 my $colorimetry=shift;
 my $color_fmt=shift;
 $color_fmt=0 if($color_fmt eq "");
 return 0 if($colorimetry eq "" || $colorimetry == 0);
 return 0 if($colorimetry == 2 && $color_fmt == 0);
 return 2 if($colorimetry == 2);
 return 9 if($colorimetry == 9 && $color_fmt == 0);
 return 10 if($colorimetry == 9);
 return $colorimetry;
}

sub map_broadcast_rgb(@) {
 my $quant_range=shift;
 return 0 if($quant_range eq "");
 return 2 if($quant_range == 1);
 return 1 if($quant_range == 2);
 return 0;
}

# RQ3V1 (issue 74): a patched vc4.ko (its srcversion carries the "RQ3V1-"
# prefix stamped by the add-on's modpost hunk) treats "rgb quant range" 3 as
# Limited signalling with a unity CSC. Behind that kernel the renderer's WIRE
# value is 3 while the conf value stays 1, so every conf-driven writer here
# must mirror the renderer's mapping: a raw conf write of 1 landing on a live
# unity renderer re-arms the compress CSC while the renderer keeps drawing
# wire codes, lifting blacks — exactly the drift #74 removes. The writable
# paths make both the marker probe and the mapping testable.
our $vc4_srcversion_path="/sys/module/vc4/srcversion";
our $vc4_unity_marker=-1;   # -1 unknown (probe once), 0 stock, 1 RQ3V1-patched
sub vc4_rgb_limited_unity_kernel(@) {
 if($vc4_unity_marker < 0) {
  my $srcversion="";
  if(open(my $fh,"<",$vc4_srcversion_path)) {
   $srcversion=<$fh>//"";
   close($fh);
  }
  # Stock srcversions are hex digests, so "RQ3V1" can only come from a
  # tagged build — the same marker ofxRPI4Window::rgbLimitedPassthroughSupported
  # gates on.
  $vc4_unity_marker=($srcversion=~/RQ3V1/)?1:0;
 }
 return $vc4_unity_marker==1;
}

# Mirror of ofxRPI4Window::wireRgbQuantRange(): conf Limited (1) maps onto
# wire 3 only with the patched kernel present, the output RGB, and DV off.
# Any other conf value passes through untouched.
sub unity_wire_rgb_quant_range(@) {
 my($conf_range,$color_fmt,$is_dv)=@_;
 return $conf_range unless(defined($conf_range) && $conf_range eq "1");
 return $conf_range if($is_dv || (($color_fmt||0) != 0));
 return &vc4_rgb_limited_unity_kernel()?3:$conf_range;
}

# The "max bpc" value to request for a conf max_bpc / color_format pair.
# vc4 only switches the link to YCbCr 4:2:2 when the connector allows at
# least 10 bpc; with 8 it picks RGB without any error, and the renderer keeps
# drawing 4:2:2 code values into that RGB link (video black 16/128/128 turns
# up cyan). A GCI client can legitimately ask for 4:2:2 at 8 bits, and only
# the WebUI raised max_bpc for 4:2:2, so the request is raised here instead.
# 4:2:2 occupies a fixed 12-bit container at the 8-bit pixel clock either
# way, so the higher request changes the format, nothing else. The conf is
# left as written; drm_override.so applies the same rule to the renderer.
sub drm_max_bpc_for_output(@) {
 my ($max_bpc,$color_fmt)=@_;
 $max_bpc="" if(!defined $max_bpc);
 return "10" if(defined $color_fmt && "$color_fmt" eq "2" && ($max_bpc !~ /^\d+$/ || $max_bpc < 10));
 return $max_bpc;
}

###############################################
#  Apply DRM Connector Properties (KMS only)  #
###############################################
sub apply_drm_properties (@) {
 return if(!$is_kms);
 my $is_dv=int($pgenerator_conf{"dv_status"} || 0);
 # Find connected HDMI connector ID
 my $connector_id="";
 open(MT,"timeout 3 $modetest -c 2>/dev/null|");
 while(<MT>) {
  if(/^(\d+)\s+\d+\s+connected\s+HDMI/) {
   $connector_id=$1;
   last;
  }
 }
 close(MT);
 return if($connector_id eq "");
 my $color_fmt=$pgenerator_conf{"color_format"};
 $color_fmt=0 if($color_fmt eq "");
 # Set max bpc — the binary fails to apply this property
 my $max_bpc=&drm_max_bpc_for_output($pgenerator_conf{"max_bpc"},$color_fmt);
 if($max_bpc ne "" && $max_bpc > 0) {
  &modetest_connector_write($connector_id,"max bpc",$max_bpc);
  my $conf_bpc=$pgenerator_conf{"max_bpc"} // "";
  &log("DRM: Set max bpc=$max_bpc on connector $connector_id".(($max_bpc ne $conf_bpc) ? " (YCbCr 4:2:2; conf max_bpc=$conf_bpc)" : ""));
 }
 # Reset output format — kernel retains previous value across binary
 # restarts.  A previous 10bpc run may have caused a YCbCr 4:2:2
 # fallback that sticks even after switching back to 8bpc RGB.
 &modetest_connector_write($connector_id,"output format",$color_fmt);
 &log("DRM: Set output format=$color_fmt on connector $connector_id");
 # Set quantization range (enums: Default=0 Limited=1 Full=2)
 my $quant_range=$pgenerator_conf{"rgb_quant_range"};
 $quant_range=2 if($is_dv);
 if($quant_range ne "") {
  # Wire and conf diverge on the unity-CSC kernel (3 vs 1): write what the
  # renderer writes, or this write re-arms the compress CSC under it.
  my $wire_range=&unity_wire_rgb_quant_range($quant_range,$color_fmt,$is_dv);
  &modetest_connector_write($connector_id,"rgb quant range",$wire_range);
  my $broadcast_rgb=&map_broadcast_rgb($quant_range);
  &modetest_connector_write($connector_id,"Broadcast RGB",$broadcast_rgb);
  &log("DRM: Set rgb quant range=$wire_range (conf=$quant_range) / Broadcast RGB=$broadcast_rgb on connector $connector_id");
 }
 # Set colorimetry / colorspace.
 # Older vc4 exposes "Colorimetry" while Bookworm exposes "Colorspace".
 my $colorimetry=$pgenerator_conf{"colorimetry"};
 $colorimetry=9 if($is_dv);
 # HDR10/HLG are BT.2020 too (see normalize_signal_mode_conf); this also
 # runs outside a renderer start (the daemon's in-place refresh).
 $colorimetry=&hdr_colorimetry($colorimetry) if(int($pgenerator_conf{"is_hdr"} || 0) == 1);
 # Standard DV is flagged Default (std_dv_avi_colorimetry); the renderer
 # commits the same value, so write it here too or this start-up write
 # would leave BT.2020 on the connector under it.
 my $std_dv_default=($is_dv && int($pgenerator_conf{"is_std_dovi"} || 0) == 1 && &std_dv_avi_colorimetry() == 0) ? 1 : 0;
 if($std_dv_default) {
  &modetest_connector_write($connector_id,"Colorimetry",0);
  &modetest_connector_write($connector_id,"Colorspace",0);
  &log("DRM: Set Colorimetry/Colorspace=0 (Default) for Standard Dolby Vision on connector $connector_id");
 } elsif($colorimetry ne "" && $colorimetry > 0) {
  my $colorspace=&map_kms_colorspace($colorimetry,$color_fmt);
  # The legacy Pi4 Colorimetry property uses the same signal-format specific
  # enums as the newer Colorspace property.
  &modetest_connector_write($connector_id,"Colorimetry",$colorspace);
  &modetest_connector_write($connector_id,"Colorspace",$colorspace);
  &log("DRM: Set Colorimetry=$colorspace / Colorspace=$colorspace on connector $connector_id");
 }
}

# Block until the kernel reports no DRM master on the KMS minor, or $timeout
# seconds elapse. Polls /sys/kernel/debug/dri/<N>/clients; falls back to a
# short sleep if debugfs isn't mounted.
#
# Why this exists: pattern_generator_start() calls &apply_drm_properties()
# which issues up to 6 modetest -w writes (max bpc, output format, rgb
# quant range, Broadcast RGB, Colorimetry, Colorspace). Each modetest
# child opens /dev/dri/card1, takes DRM master, writes its property, and
# releases master on fd close. In practice the kernel's close->release
# handoff is not always visible to a fresh drmSetMaster caller in the
# next few ms - when the renderer was spawned immediately after
# apply_drm_properties() returned, the renderer's first drmSetMaster raced
# the just-closed modetest and got EACCES, killing the renderer before it
# ever drew a frame. On a hot Pi4 boot this race could lose 3+
# consecutive spawns, defeating the daemons's "retry 3 times" loop and
# requiring a service restart to recover. The companion comment in
# modetest_connector_write() describes the same root cause from the
# modetest side ("an atomic commit from modetest holds DRM master longer
# and can trigger a modeset, which kills a renderer that is starting up").
#
# This helper keeps the renderer spawn out of the critical window. The
# Pi4 BiasiLinux image always mounts /sys/kernel/debug, so the polling
# branch is the common path; the sleep fallback is defensive.
sub wait_for_drm_master_unowned (@) {
 # Local import: Fcntl isn't loaded at module level (this is a 'require'd
 # .pm with no use statements) and we need O_RDWR for sysopen().
 require Fcntl;
 import Fcntl qw(O_RDWR);
 my $timeout=shift;
 $timeout=3 if(!defined $timeout || $timeout <= 0);
 # Active probe: open /dev/dri/card1 ourselves (the same node the
 # renderer opens) and call drmSetMaster. If it succeeds, the kernel's
 # drmSetMaster path is observably working right now - drop master and
 # return. If it fails with EACCES, someone else holds master; wait
 # and retry. This is more reliable than polling debugfs because the
 # debugfs view can be stale relative to the actual drmSetMaster
 # state on the Pi4 vc4 driver (2026-06-12 reproduction: debugfs
 # would show 'no master' for seconds while drmSetMaster still
 # returned EACCES - the kernel's close->release handoff is visibly
 # not synchronous with the debugfs seq_file update).
 my $DRM_IOCTL_SET_MASTER=0x641e;   # 32-bit ARM, per AGENTS.md
 my $DRM_IOCTL_DROP_MASTER=0x641f;
 my $dev="/dev/dri/card1";
 if(!-r $dev || !-w $dev) {
  &log("DRM: $dev not accessible from daemon; using 500ms fallback sleep before renderer spawn");
  select(undef,undef,undef,0.5);
  return;
 }
 my $deadline=time() + $timeout;
 my $waited_ms=0;
 while(time() < $deadline) {
  # Open the device, try to take master, drop it, close. Each iteration
  # is a fresh drmSetMaster attempt that exercises the same code path
  # the renderer's first drmSetMaster will hit.
  if(sysopen(my $fh, $dev, O_RDWR)) {
   # Use ioctl() (not syscall()) - syscall() returned ENOSYS because
   # the proper entry point on Linux for ioctls goes through the
   # architecture's ioctl multiplexer, which Perl's syscall() doesn't
   # route correctly. ioctl() does the right thing.
   my $set_arg = 0;
   if(ioctl($fh, $DRM_IOCTL_SET_MASTER, $set_arg) == 0) {
    # We have master; drop it immediately. The kernel will fully
    # release by the time the next ioctl returns.
    my $drop_arg = 0;
    ioctl($fh, $DRM_IOCTL_DROP_MASTER, $drop_arg);
    close($fh);
    # Settle: even though ioctl(DROP_MASTER) returned 0, the
    # kernel's master release is visibly not synchronous with the
    # next open() on a hot Pi4 vc4 boot. The renderer's
    # drmSetMaster was returning EBUSY (Device or resource busy)
    # even 500ms after the drop; 2s is empirically enough.
    select(undef,undef,undef,2);
    last;
   }
   if($waited_ms == 0) {
    &log(sprintf("DRM: probe drmSetMaster failed on first try: errno=%d (%s); will retry",
      $!, $!));
   }
   close($fh);
  } else {
   if($waited_ms == 0) {
    &log(sprintf("DRM: probe sysopen(%s) failed: %s", $dev, $!));
   }
  }
  $waited_ms+=50;
  select(undef,undef,undef,0.05);
 }
 &log(sprintf("DRM: master probe took %dms (timeout=%ds)", $waited_ms, $timeout));
}

# Return true if the pattern renderer (PGeneratord) currently holds DRM master
# on the KMS minor. Reads /sys/kernel/debug/dri/<N>/clients and looks for a row
# whose command is the renderer and whose master column is 'y'. This is the
# positive, stable signal that pattern_generator_start() gates the post-spawn
# connector reprogramming on: once the renderer owns master its fd is
# was_master=true, so the brief master steals by the root helpers are safe -
# the renderer re-acquires master after each helper drops it.
sub pattern_generator_has_drm_master (@) {
 # debugfs clients columns: command pid dev master a uid magic
 foreach my $clients (glob("/sys/kernel/debug/dri/*/clients")) {
  open(my $fh, '<', $clients) or next;
  while(my $line=<$fh>) {
   next if($line =~ /^\s*command\s+pid\b/);
   my @f=split(' ', $line);
   next if(@f < 4);
   if($f[0] =~ /PGeneratord/ && $f[3] eq 'y') {
    close($fh);
    return 1;
   }
  }
  close($fh);
 }
 return 0;
}

# Block until the renderer holds DRM master, or $timeout seconds elapse. The
# renderer drops master transiently during its own EGL/GBM init and re-acquires
# it, so poll rather than sample once. Returns 1 if it became master, 0 on
# timeout (caller proceeds anyway).
sub wait_for_renderer_drm_master (@) {
 my $timeout=shift;
 $timeout=8 if(!defined $timeout || $timeout <= 0);
 my $deadline=time() + $timeout;
 my $waited_ms=0;
 while(time() < $deadline) {
  if(&pattern_generator_has_drm_master()) {
   &log(sprintf("DRM: renderer holds master after %dms", $waited_ms));
   return 1;
  }
  $waited_ms+=50;
  select(undef,undef,undef,0.05);
 }
 &log(sprintf("DRM: renderer did not take master within %ds; proceeding (helpers may race)", $timeout));
 return 0;
}

sub apply_hdr_metadata_helper (@) {
 my $helper="/usr/bin/pgsethdr";
 return if(!$is_kms || !-x $helper);
 if(int($pgenerator_conf{"dv_status"} || 0) == 1 || int($pgenerator_conf{"is_ll_dovi"} || 0) == 1 || int($pgenerator_conf{"is_std_dovi"} || 0) == 1) {
  &log("DRM: skipping HDR metadata helper while Dolby Vision metadata is active");
  return;
 }
 # pgsethdr is a pre-set safety net for when NO renderer is alive (boot,
 # idle). Since commit 84ed1cc7 the renderer reads the HDR conf on every
 # updateHDR_Infoframe() call and owns the wire blob, so running pgsethdr
 # alongside a renderer is pointless - and running it while a renderer is
 # INITIALIZING steals DRM master at the exact moment the renderer calls
 # drmSetMaster, killing it. This was the root cause of "Pattern renderer
 # failed to start" on every WebUI HDR apply (SDR applies never call this
 # helper, which is why they always survived). A/B-proven on the Pi4:
 # with pgsethdr disabled the HDR apply succeeds on the first attempt.
 if(&pattern_generator_is_running()) {
  &log("DRM: skipping pgsethdr while the renderer is running (renderer owns the HDR blob)");
  return;
 }
 my $output=`timeout 5 $helper 2>&1`;
 chomp($output);
 if($? != 0) {
  &log("DRM: pgsethdr failed".($output ne "" ? " — $output" : ""));
  return;
 }
 &log("DRM: $output") if($output ne "");
}

###############################################
#        Renderer Start/Stop Serialisation    #
###############################################
# Lock files must not live where clean_files() deletes: once a held lock file
# is unlinked, the next opener creates a new inode and "acquires" it while the
# first holder still runs, so two renderer starts overlap on one CRTC (the vc4
# driver has oopsed on exactly that). remove_files() only unlinks plain files,
# so a subdirectory of $var_dir survives every clean.
our $renderer_lock_timeout=120;
sub pgen_lock_path (@) {
 my $name=shift;
 my $dir="$var_dir/locks";
 mkdir($dir) if(!-d $dir);
 return "$dir/$name";
}

# Exclusive flock on locks/$name, polled so a wedged holder cannot block the
# caller forever. Returns the handle (closing it releases the lock), or undef
# after $timeout seconds or when the file cannot be opened. In list context
# the second value says why it failed: "timeout" or "open".
sub pgen_lock_acquire (@) {
 my ($name,$timeout)=@_;
 require Fcntl;
 my $path=&pgen_lock_path($name);
 my $fh;
 if(!open($fh,'>>',$path)) {
  &log("Lock: cannot open $path: $!");
  return wantarray ? (undef,"open") : undef;
 }
 my $deadline=time()+$timeout;
 while(!flock($fh,Fcntl::LOCK_EX()|Fcntl::LOCK_NB())) {
  if(time() >= $deadline) {
   close($fh);
   return wantarray ? (undef,"timeout") : undef;
  }
  select(undef,undef,undef,0.1);
 }
 return wantarray ? ($fh,"") : $fh;
}

# Identifies the current holder context. Lexical state is copied into every
# new ithread and into forked children; a copy that does not match the
# context that took the lock is not a lock this context owns.
sub pgen_lock_owner_id () {
 my $tid=defined(&threads::tid) ? threads->tid() : 0;
 return "$$/$tid";
}

# The renderer lock is re-entrant within one thread (stop -> video_program_stop
# -> start, start -> get_pattern -> load_new_pattern_file -> start) and
# exclusive across threads and processes (each acquire is its own open file
# description, which is what flock arbitrates).
my $renderer_lock_fh;
my $renderer_lock_depth=0;
my $renderer_lock_owner="";
sub renderer_lock () {
 my $me=&pgen_lock_owner_id();
 if($renderer_lock_owner ne $me) {
  # Inherited copy (new thread or fork): dropping our duplicate descriptor
  # does not release the original holder's lock.
  undef $renderer_lock_fh;
  $renderer_lock_depth=0;
  $renderer_lock_owner=$me;
 }
 if($renderer_lock_depth > 0) {
  $renderer_lock_depth++;
  return 1;
 }
 my ($fh,$why)=&pgen_lock_acquire("renderer.lock",$renderer_lock_timeout);
 if(!$fh && $why eq "open") {
  # An unusable lock directory (wrong owner, read-only, full) must not
  # turn into "the renderer can never start again": fall back to the old
  # unserialised behaviour and say so.
  &log("Renderer: lock file unavailable; continuing without start/stop serialisation");
  $renderer_lock_depth=1;
  return 1;
 }
 return 0 if(!$fh);
 $renderer_lock_fh=$fh;
 $renderer_lock_depth=1;
 return 1;
}

sub renderer_unlock () {
 return if($renderer_lock_owner ne &pgen_lock_owner_id() || $renderer_lock_depth <= 0);
 return if(--$renderer_lock_depth > 0);
 close($renderer_lock_fh) if($renderer_lock_fh);
 undef $renderer_lock_fh;
}

# A child forked from a threaded daemon inherits every descriptor of every
# thread, including locks other threads hold. flock locks belong to the open
# file description, so such a child keeps them held after their owner closes,
# and blocks on them itself. Long-lived non-exec children call this first.
sub pgen_drop_inherited_locks () {
 require POSIX;
 (my $dir=&pgen_lock_path(""))=~s{/+$}{};
 $dir=~s{/+}{/}g;
 if(opendir(my $fds,"/proc/self/fd")) {
  my @fds=grep { /^\d+$/ && $_ > 2 } readdir($fds);
  closedir($fds);
  for my $fd (@fds) {
   my $target=readlink("/proc/self/fd/$fd");
   next if(!defined $target);
   $target=~s{/+}{/}g;
   POSIX::close($fd) if(index($target,"$dir/") == 0);
  }
 }
 undef $renderer_lock_fh;
 $renderer_lock_depth=0;
 $renderer_lock_owner=&pgen_lock_owner_id();
}

###############################################
#       Pattern Generator Start Function      #
###############################################
# Serialised entry point: only one renderer start or stop runs at a time, and
# a start that finds a renderer already running (another caller won the race
# while this one waited) does nothing instead of spawning a second one.
sub pattern_generator_start(@) {
 my @args=@_;
 if(!&renderer_lock()) {
  &log("Renderer: start refused, another start/stop still holds the renderer lock after ${renderer_lock_timeout}s");
  return;
 }
 my $ok=eval {
  my $stuck;
  if(&pattern_generator_is_running()) {
   &log("Renderer: start skipped, a renderer is already running");
  } elsif(($stuck=&renderer_stuck_in_kernel()) ne "") {
   # A new renderer would block on the modeset lock the stuck one holds.
   &log("Renderer: start refused, renderer pid $stuck is stuck in the display driver; reboot to recover");
  } else {
   &pattern_generator_start_unlocked(@args);
  }
  1;
 };
 my $err=$@;
 &renderer_unlock();
 die $err if(!$ok);
}

sub pattern_generator_start_unlocked(@) {
 my $no_clean_files = shift;
 my $use_drm_override=1;
 my $has_dovi_metadata=1;
 &clean_files() if(!$no_clean_files);
 mkdir("$var_dir/running/tmp") if(!-d "$var_dir/running/tmp");
 if(-e "$var_dir/operations.txt" && !-l "$var_dir/operations.txt") {
  unlink("$var_dir/operations.txt");
 }
 symlink("running/operations.txt","$var_dir/operations.txt") if(!-e "$var_dir/operations.txt");
 if(!-e "$command_file") {
  open(OPS,">$command_file");
  close(OPS);
 }
 # Treat restart as the transaction boundary for classic clients which write
 # mode flags one command at a time. In particular this turns HCFR 4.1's
 # contradictory DV flag bundle into one coherent Standard-DV configuration
 # (LLDV is retired; see pg_dv_transport_mode()) before choosing PGeneratord
 # vs PGeneratord.dv.
 &normalize_signal_mode_conf();
 &pg_restore_saved_mode();
 &apply_drm_properties();
 # apply_drm_properties() above issued up to 6 modetest -w writes; wait for
 # the kernel to release DRM master before spawning the renderer (see
 # wait_for_drm_master_unowned() for the full root-cause story). Without
 # this, the renderer's first drmSetMaster races the just-closed modetest
 # and exits with EACCES - "Pattern renderer failed to start" on the WebUI.
 &wait_for_drm_master_unowned(3);
 &get_hdmi_info();
 # get_hdmi_info() has just settled $w_s/$h_s and normalize_signal_mode_conf()
 # has settled the conf, so the idle frame is authored for the mode the
 # renderer is about to come up in. Seeding is unconditional: every renderer
 # start goes through here, including the $no_clean_files retry ladder in
 # load_new_pattern_file() that a WebUI apply uses, which is exactly the path
 # that used to leave the file empty and the screen green on YPbPr.
 &seed_idle_pattern_file();
 if($is_kms && &kms_connector_has_property("Colorspace") && !&kms_connector_has_property("Colorimetry")) {
  $use_drm_override=0;
  &log("DRM: Colorspace-based kernel detected; starting renderer without drm_override.so");
 }
 if($is_kms && !&kms_connector_has_property("DOVI_OUTPUT_METADATA")) {
  $has_dovi_metadata=0;
 }
 # Select the DV binary when dv_status=1 — the .dv binary has native DOVI
 # metadata support that triggers DV mode on compatible TVs.
 # drm_override.so (LD_PRELOAD) provides additional overrides for max_bpc,
 # Colorimetry, output_format, and keeps the DOVI blob alive on subsequent
 # atomic commits.
 my $binary=$pattern_generator;
 if($pgenerator_conf{"dv_status"} eq "1" && -f "${pattern_generator}.dv" && $has_dovi_metadata) {
  $binary="${pattern_generator}.dv";
  &log("DV mode: using $binary (drm_override provides property overrides)");
 } elsif($pgenerator_conf{"dv_status"} eq "1" && !$has_dovi_metadata) {
  &log("DV mode requested but DOVI_OUTPUT_METADATA is unavailable on this kernel; falling back to $binary");
 }
 # Use Mesa EGL (not Broadcom) on KMS — Broadcom EGL needs dispmanx/VCHIQ
 # which is unavailable with vc4-kms-v3d. LD_LIBRARY_PATH=/usr/lib forces
 # Mesa libEGL.so + libGLESv2.so so the binary uses DRM/GBM rendering.
 # LD_PRELOAD overrides DRM property calls to fix max_bpc setting.
 # MALLOC_CHECK_=0 suppresses a benign glibc double-free abort that fires
 # right after GBM init in the SOURCE_RANGE-aware renderer; without it the
 # renderer dies before any IMAGE pattern can be drawn (diagnostics break).
  # Keep the renderer's own output: when a start fails, the renderer's
  # last words (e.g. "failed to set drm master: Device or resource busy")
  # are the only direct evidence of the cause. The renderer runs at
  # OF_LOG_VERBOSE and spews a DRM notice line on EVERY page flip
  # (~180 KB/s), so a plain redirect would fill the root disk (~15 GB/day)
  # while a single renderer instance stays alive. Cap it: keep the first
  # 512 KB (more than enough for startup diagnostics) then drain the rest
  # to /dev/null. The `exec cat >/dev/null` keeps the pipe's read end open
  # so the renderer never gets SIGPIPE once the cap is reached.
  if($use_drm_override) {
   system("MALLOC_CHECK_=0 LD_PRELOAD=/usr/lib/drm_override.so LD_LIBRARY_PATH=/usr/lib $binary $w_s $h_s 2>&1 | ( head -c 524288 > /tmp/renderer-spawn.log; exec cat >/dev/null ) &");
  } else {
   system("MALLOC_CHECK_=0 LD_LIBRARY_PATH=/usr/lib $binary $w_s $h_s 2>&1 | ( head -c 524288 > /tmp/renderer-spawn.log; exec cat >/dev/null ) &");
  }
 usleep(250000);
   # Some displays miss the first pre-launch RGB/colorspace programming and stay
   # on the splash screen until a later format toggle forces HDMI state back in.
   # Reapply connector properties once the renderer OWNS DRM MASTER so the first
   # pattern push lands on the intended format without requiring a manual YCbCr
   # detour.
   #
   # CRITICAL ORDERING (DRM master race root cause): apply_drm_properties() and
   # apply_hdr_metadata_helper() below run root modetest/pgsethdr children that
   # each take DRM master. The unprivileged renderer opens /dev/dri/card1, is
   # auto-promoted to master, then DROPS master during its EGL/GBM init and
   # re-acquires it before its first atomic commit. If any root helper holds
   # master during that init window, the renderer's open lands as a non-master
   # client (drmSetMaster -> EACCES) or its re-acquire collides with the helper
   # (drmSetMaster -> EBUSY); either way the renderer dies ("failed to set drm
   # master" / "failed to authorize drm magic") and the WebUI reports "Pattern
   # renderer failed to start". Gating on pattern_generator_is_running() (the
   # process merely EXISTS) is not enough - the process exists throughout that
   # init window. Wait until the renderer is observably the DRM master (debugfs
   # clients: PGeneratord row with master=='y'). Once it is master its fd is
   # was_master=true, so the brief master steals by the helpers below are safe.
   for(my $i=0;$i<40 && !&pattern_generator_is_running();$i++) {
    usleep(250000);
   }
   my $renderer_is_master=0;
   $renderer_is_master=&wait_for_renderer_drm_master(8) if(&pattern_generator_is_running());
 # Post-spawn connector reprogramming exists for sinks that miss the
 # pre-launch programming. But once the renderer holds DRM master it already
 # sets output format / Colorimetry / rgb quant range / max bpc / COLOR_RANGE
 # itself on every updateAVI_Infoframe() atomic commit (renderer is the wire
 # source of truth). Running apply_drm_properties() then is not just
 # redundant: each modetest -w has to grab DRM master while the renderer
 # floods 60fps atomic commits, so every write hits its 3s timeout (x2
 # legacy+atomic paths, x~6 props, x2 invocations) and blocks PGeneratord for
 # up to ~70s per HDR apply - the "WebUI showed for a minute then went
 # offline" symptom. Skip it when the renderer owns master; mirrors the
 # pgsethdr skip in apply_hdr_metadata_helper().
 if($renderer_is_master) {
  &log("DRM: skipping post-spawn apply_drm_properties (renderer holds master and owns connector properties)");
 } else {
   &apply_drm_properties();
 my $startup_color_fmt=$pgenerator_conf{"color_format"};
 $startup_color_fmt=0 if($startup_color_fmt eq "");
 if($is_kms && ($pgenerator_conf{"dv_status"}||"0") ne "1" && $startup_color_fmt == 0) {
  # Some monitor-class RGB sinks take longer than TVs to latch the connector
  # state after the renderer grabs DRM master. Retry once more after the link
  # has been stable a bit longer so a manual YCbCr toggle is not needed.
  usleep(1000000);
  &apply_drm_properties();
 }
 }
 &apply_hdr_metadata_helper();
 unlink("$info_dir/GET_PGENERATOR_IS_EXECUTED.info");
 &get_pattern($test_template_command,"$pattern_start","$rgb","pattern_generator_start") if(!$no_clean_files);
}

###############################################
#      Pattern Generator Stop Function        #
###############################################
sub pattern_generator_stop {
 # Wait for a start in flight: killing a renderer during its DRM init is the
 # window the start lock protects. A holder that never lets go must not wedge
 # stop as well, so on timeout stop proceeds (killing is safe to overlap).
 my $locked=&renderer_lock();
 &log("Renderer: stop proceeding without the renderer lock (held for over ${renderer_lock_timeout}s)") if(!$locked);
 my $ok=eval { &pattern_generator_stop_unlocked(); 1; };
 my $err=$@;
 &renderer_unlock() if($locked);
 die $err if(!$ok);
}

# How long stop keeps asking with SIGTERM before SIGKILL, and how long it then
# waits for the kill to land before giving up.
our $renderer_stop_term_secs=5;
our $renderer_stop_kill_secs=3;

# Pids of live renderer processes (plain and .dv binary).
sub renderer_pids () {
 my @pids=split(/ /,&process_pid("$pattern_generator","get"));
 push @pids,split(/ /,&process_pid("${pattern_generator}.dv","get")) if(-x "${pattern_generator}.dv");
 return grep { /^\d+$/ } @pids;
}

sub pattern_generator_stop_unlocked {
 &video_program_stop("$program_video_to_kill");
 &process_pid("$pattern_generator","kill");
 # Also kill the .dv variant in case we're switching modes
 &process_pid("${pattern_generator}.dv","kill") if(-x "${pattern_generator}.dv");
 usleep(500000);
 # Bounded: this used to re-send SIGTERM forever, so a renderer that ignored
 # it, or one stuck in uninterruptible kernel sleep (seen after vc4 driver
 # errors), hung the calling daemon thread and everything queued behind the
 # renderer lock.
 my @left;
 for(my $i=0; $i < $renderer_stop_term_secs*2 && (@left=&renderer_pids()); $i++) {
  kill('TERM',@left);
  usleep(500000);
 }
 if(@left=&renderer_pids()) {
  &log("Renderer: pid ".join(",",@left)." still running ${renderer_stop_term_secs}s after SIGTERM; sending SIGKILL");
  kill('KILL',@left);
  for(my $i=0; $i < $renderer_stop_kill_secs*10 && (@left=&renderer_pids()); $i++) {
   usleep(100000);
  }
 }
 if(@left=&renderer_pids()) {
  my $stuck=&renderer_stuck_in_kernel();
  &log("Renderer: stop gave up on pid ".join(",",@left)." after SIGKILL".
       ($stuck ne "" ? "; pid $stuck is stuck in the display driver and only a reboot will clear it" : ""));
 }
 &clean_files();
}

# Pid of a renderer stuck in uninterruptible sleep inside the DRM driver, ""
# otherwise. Such a process survives SIGKILL and keeps the modeset lock, so a
# new renderer would hang behind it. Matched on comm because an exiting
# process can already have an empty cmdline. The state must hold on two
# samples so a normal short D-state wait is not mistaken for a stuck one.
sub renderer_stuck_in_kernel (@) {
 my ($proc,$settle_us)=@_;
 $proc="/proc" if(!defined $proc || $proc eq "");
 $settle_us=500000 if(!defined $settle_us);
 my $scan=sub {
  my %hit;
  opendir(my $dh,$proc) or return %hit;
  my @pids=grep { /^\d+$/ } readdir($dh);
  closedir($dh);
  for my $pid (@pids) {
   my $comm="";
   if(open(my $fh,"<","$proc/$pid/comm")) { $comm=<$fh>; close($fh); }
   next if(!defined $comm || $comm!~/^PGeneratord(?:\.dv)?\s*$/);
   my $stat="";
   if(open(my $fh,"<","$proc/$pid/stat")) { $stat=<$fh>; close($fh); }
   next if(!defined $stat || $stat!~/\)\s+D\s/);
   my $wchan="";
   if(open(my $fh,"<","$proc/$pid/wchan")) { $wchan=<$fh>; close($fh); }
   $hit{$pid}=1 if(defined $wchan && $wchan=~/drm|vc4/);
  }
  return %hit;
 };
 my %first=$scan->();
 return "" if(!%first);
 usleep($settle_us) if($settle_us > 0);
 my %second=$scan->();
 for my $pid (sort { $a <=> $b } keys %first) {
  return $pid if($second{$pid});
 }
 return "";
}

###############################################
#          Video Program Stop Function        #
###############################################
sub video_program_stop {
 my $program = shift;
 if($program ne "") {
  &sudo("STOP_VIDEO","$program") if($program =~ /(^|\/)(?:omxplayer(?:\.bin)?|pg_diag_video_player)$/);
  &process_pid("$program","kill");
  &pattern_generator_start(1) if(!&pattern_generator_is_running());
 }
}

###############################################
#      Perl descriptor-count table presize    #
###############################################
# Perl keeps one process-wide table of per-descriptor reference counts. When a
# handle lands on a descriptor past the end of that table, perl realloc()s it
# while holding its PerlIO mutex. fork() runs the registered atfork prepare
# handlers: glibc's malloc handler locks the arenas, perl's handler locks the
# PerlIO mutex. If one daemon thread forks (every backtick/system()) while
# another is growing the table, each holds what the other wants and the daemon
# stops answering for good, /api/ping included. Restricting malloc to one
# arena does not help (the main arena is enough to deadlock), and on the
# device MALLOC_ARENA_MAX is not even honoured: perl is started with a file
# capability, so glibc runs it in secure-execution mode and skips the MALLOC_*
# environment.
#
# Growing the table once, before any thread exists, to cover every descriptor
# the process may open removes the only allocation perl makes under that
# mutex (the table never shrinks). A descriptor near the soft limit is
# registered through a perl handle and closed again; nothing stays open and no
# descriptor in use is touched (F_DUPFD picks a free one). Returns the
# descriptor the table now reaches, or -1.
our $perlio_fd_table_reaches=-1;
sub perlio_fd_table_presize (@) {
 my $limit=shift;
 require POSIX;
 require Fcntl;
 $limit=eval { POSIX::sysconf(POSIX::_SC_OPEN_MAX()) } if(!defined $limit);
 return -1 if(!defined $limit || $limit !~ /^\d+$/ || $limit < 1);
 # A table for 2^20 descriptors is already 4 MiB; do not go further.
 $limit=1048576 if($limit > 1048576);
 open(my $src,'<','/dev/null') or return -1;
 my $reached=-1;
 for(my $want=$limit-1; $want >= 0 && $want > $limit-65; $want--) {
  my $fd=fcntl($src,Fcntl::F_DUPFD(),$want);
  next if(!defined $fd);
  $fd=int($fd);
  if(open(my $h,'<&=',$fd)) {
   $reached=$fd;
   close($h);
  } else {
   POSIX::close($fd);
  }
  last;
 }
 close($src);
 return $reached;
}

sub pattern_generator_is_running () {
 return 1 if((&process_pid("$pattern_generator","get")) ne "");
 return 1 if(-x "${pattern_generator}.dv" && (&process_pid("${pattern_generator}.dv","get")) ne "");
 return 0;
}

###############################################
#              Kill Pid Function              #
###############################################
sub process_pid(@) {
 my $process = shift;
 my $action = shift;
 my @dir = "";
 my ($pid,$proc_file,$el_pid,$cmd) = "";
 opendir(PROC,"/proc");
 @dir=readdir(PROC);
 closedir(PROC);
 for(@dir) {
  next if(/[^0-9]/);
  $pid=$_;
  $proc_file="/proc/$pid/cmdline";
  if(-f "$proc_file"){
   open(CMD_PROC,"$proc_file");
   $cmd=<CMD_PROC>;
   close(CMD_PROC);
   $el_pid.="$pid "  if($cmd =~/$process/  && $action eq "get_with_pattern");
   $cmd=~s/\0.*//g;
   next if($cmd eq "");
   kill("TERM",$pid) if($cmd eq "$process" && $action eq "kill");
   $el_pid.="$pid "  if($cmd eq "$process" && $action eq "get");
  }
 }
 $el_pid=~s/ $//;
 return $el_pid;
}

###############################################
#        Pattern Clean Files Function         #
###############################################
sub clean_files(@) {
 # Meter settings are durable user preferences (meter ports, custom series,
 # grey profiles). The blanket $var_dir wipe below deleted the persist copy on
 # EVERY daemon restart, so settings only survived when an open browser tab
 # happened to re-save them. Carry the file across the wipe.
 my $keep_meter_settings="";
 if(open(my $ms,"<","$var_dir/meter_settings.json")) { local $/; $keep_meter_settings=<$ms>; close($ms); }
 &remove_files("$var_dir",".*");
 &remove_files("$var_dir/frames/",".*");
 &remove_files("$var_dir/running/",".*");
 if($keep_meter_settings ne "" && open(my $ms,">","$var_dir/meter_settings.json")) { print $ms $keep_meter_settings; close($ms); }
 opendir(TMP,"$var_dir/tmp");
 @dir=readdir(TMP);
 closedir(TMP);
 for(@dir) {
  next if ($_ eq "." || $_ eq "..");
  next if($_ eq $pattern_dynamic || $_ eq $pattern_profile || $_ eq $pattern_position || $_ eq $pattern_screensaver || $_ eq $pattern_start);
  next if($_ eq $pattern_calman1 || $_ eq $pattern_calman2 || $_ eq $pattern_calman3  || $_ eq $pattern_calman4);
  $deletable=1;
  open(PATTERN,"$var_dir/tmp/$_");
  $deletable=0 if(($row=<PATTERN>) =~/^PERMANENT=yes/);
  close(PATTERN);
  next if(!$deletable);
  unlink("$var_dir/tmp/$_");
 }
 rmdir("$var_dir/pattern") if(-d "$var_dir/pattern");
}


###############################################
#                CMD Function                 #
###############################################
sub pgenerator_cmd (@) {
 my $cmd = shift;
 my $response = "";
 my $ip="";
 #
 # Get CMD from cache or not
 #
 if(-f "$info_dir/$cmd.info") {
  open(INFO,"$info_dir/$cmd.info");
  while(<INFO>) {
   $response.=$_;
  }
  return $response;
 }
 $response=&get_cmd_generic($cmd);
 # 
 # Set CMD
 #
 &sudo("SET_DTOVERLAY","$1")         if($cmd =~/SET_DTOVERLAY:(.*)/);
 &sudo("SET_BOOT_CONFIG","$1")       if($cmd =~/SET_BOOT_CONFIG:(.*)/);
 &sudo("SET_GPU_MEMORY","$1")        if($cmd =~/SET_GPU_MEMORY:(.*)/);
 &sudo("SET_CMA_MEMORY","$1")        if($cmd =~/SET_CMA_MEMORY:(.*)/);
 if($cmd =~/SET_BOOT_MEMORY:(\d+),(\w+)/) {
  &sudo("SET_BOOT_MEMORY",$1,$2);
 }
 &sudo("SET_OUTPUT_RANGE","$1")      if($cmd =~/SET_OUTPUT_RANGE:(.*)/);
 if($cmd =~/SET_DISCOVERABLE:(.*)/) {
  unlink("$info_dir/GET_DISCOVERABLE.info");
  &sudo("SET_DISCOVERABLE","$1");
 }
 if($cmd =~/SET_PGENERATOR_CONF_(IS_SDR|IS_HDR|IS_LL_DOVI|IS_STD_DOVI|EOTF|PRIMARIES|MAX_LUMA|MIN_LUMA|MAX_CLL|MAX_FALL|COLOR_FORMAT|COLORIMETRY|RGB_QUANT_RANGE|MAX_BPC|DV_STATUS|DV_INTERFACE|DV_PROFILE|DV_MAP_MODE|DV_MINPQ|DV_MAXPQ|DV_DIAGONAL|MODE_IDX|DV_METADATA|DV_COLOR_SPACE|DV_TRANSPORT|SIGNAL_MODE|CALMAN_MODE_IDX):(.*)/) {
  my $conf_key=lc($1);
  my $conf_value=$2;
  # 1.6 compatibility: CMD MIN_LUMA is wire units (0.0001 nits), conf is nits.
  if($conf_key eq "min_luma") {
   $conf_value=&pg_min_luma_cmd_wire_to_nits($conf_value);
  }
  &sudo("SET_PGENERATOR_CONF",$conf_key,$conf_value);
  $pgenerator_conf{$conf_key}=$conf_value;
  if($conf_key eq "dv_metadata") {
   my $map_mode=&dv_map_mode_for_metadata($conf_value);
   if($map_mode ne "" && (($pgenerator_conf{"dv_map_mode"} || "") ne $map_mode)) {
    &sudo("SET_PGENERATOR_CONF","dv_map_mode",$map_mode);
    $pgenerator_conf{"dv_map_mode"}=$map_mode;
   }
  } elsif($conf_key eq "dv_map_mode") {
   my $metadata=&dv_metadata_for_map_mode($conf_value);
   if(($pgenerator_conf{"dv_metadata"} || "") ne $metadata) {
    &sudo("SET_PGENERATOR_CONF","dv_metadata",$metadata);
    $pgenerator_conf{"dv_metadata"}=$metadata;
   }
  }
  if(($conf_key eq "dv_status" && $conf_value eq "1") ||
     ($conf_key=~/^(is_ll_dovi|is_std_dovi)$/ && $conf_value eq "1") ||
     ($conf_key=~/^(max_bpc|color_format|rgb_quant_range|dv_interface|dv_transport)$/ && int($pgenerator_conf{"dv_status"} || 0) == 1)) {
   &normalize_dv_transport_conf();
  }
  unlink("$info_dir/GET_PGENERATOR_CONF_".uc($1).".info");
  unlink("$info_dir/GET_PGENERATOR_CONF_ALL.info");
 }
 if($cmd =~/SET_HOSTNAME:(.*)/) {
  &sudo("SET_HOSTNAME","$1");
  unlink("$info_dir/GET_HOSTNAME.info");
 }
 if($cmd =~/SET_SCALING_GOVERNOR:(.*)/) {
  &sudo("SET_SCALING_GOVERNOR","$1");
  unlink("$info_dir/GET_SCALING_GOVERNOR.info");
  unlink("$info_dir/GET_SCALING_GOVERNOR_CUR_FREQ.info");
  unlink("$info_dir/GET_CORE_VOLTAGE.info");
 }
 if($cmd =~/SET_NET_TO_USE:(.*)/) {
  $set_net_to_use=$1;
  ($net_start,$net_subclass,$net_to_use)=split("-",$set_net_to_use);
  # Octets only; the root helper checks again. What it writes is sourced
  # by init scripts at boot.
  if($set_net_to_use=~/\A[0-9]{1,3}-[0-9]{1,3}(?:,[0-9]{1,3}){2,3}-[0-9]{1,3}\z/ && !grep { $_>255 } split(/[-,]/,$set_net_to_use)) {
   &sudo("SET_NET_TO_USE","$net_start",$net_subclass,$net_to_use);
  } else {
   &log("CMD: SET_NET_TO_USE refused (octets only)");
   $response=$error_response;
  }
 }
 if($cmd =~/SET_WIFI_AP_APPLY_CONF:(.*)/) {
  $response=wpa_cli("WIFI_AP_APPLYCONF:$1");
  unlink("$info_dir/GET_WIFI_STATUS.info");
  unlink("$info_dir/GET_WIFI_NET_CONFIGURED.info");
  &remove_files("$info_dir","GET_IP\-.*\.info\$");
 }
 if($cmd =~/SET_WIFI_APPLY_CONF:(.*)/) {
  $response=wpa_cli("WIFI_APPLYCONF:$1");
  unlink("$info_dir/GET_WIFI_STATUS.info");
  unlink("$info_dir/GET_WIFI_NET_CONFIGURED.info");
  &remove_files("$info_dir","GET_IP\-.*\.info\$");
 }
 if($cmd =~/(SET_MODE|SET_CEA_DMT):(.*)/) {
  if(!$is_kms && $tvservice_is_working) {
   open(CMD_TVSERVICE,"timeout 3 $tvservice -e \"$2\" 2>/dev/null|");
   $response=<CMD_TVSERVICE>;
   close(CMD_TVSERVICE);
   sleep(1);
   #unlink("$info_dir/GET_CEA_DMT.info"); # system reboot, not necessary
   &sudo("SET_PGENERATOR_CONF","mode_idx","");
   $pgenerator_conf{"mode_idx"}="";
   &sudo("SET_CEA_DMT","$2");
  # Start for RPI p4
  } else {
   my $set_idx=$2;
   if($set_idx=~/^\d+$/) {
    my $set_twin=&pg_mode_userdef_twins(scalar(`timeout 3 $modetest 2>/dev/null`))->{$set_idx};
    $set_idx=$set_twin if(defined $set_twin);
   }
   &pg_store_mode_idx($set_idx);
  }
  # End for RPI p4
  &pattern_generator_stop();
  &pattern_generator_start();
 }
 if($cmd =~/SET_REFRESH:(.*)/) {
  if(!$is_kms && $tvservice_is_working) {
   open(CMD_TVSERVICE,"timeout 3 $tvservice -e \"CEA $1\" 2>/dev/null|");
   $response=<CMD_TVSERVICE>;
   close(CMD_TVSERVICE);
   sleep(1);
   unlink("$info_dir/GET_HDMI_INFO.info");
   unlink("$info_dir/GET_REFRESH.info");
   &sudo("SET_REFRESH","CEA $1");
   &pattern_generator_stop();
   &pattern_generator_start();
  # Start for RPI p4
  } else {
    $response="$error_response:Error with tvservice";;
  }
  # End for RPI p4
 }
 &sudo("REBOOT") if($cmd eq "REBOOT");
 &sudo("HALT")   if($cmd eq "HALT");
 #
 # return
 #
 return "$response";
}

###############################################
#              GET TEMPERATURE                #
###############################################
sub get_temperature () {
 my $temp=&read_from_file("$temperature_file");
 return int($temp/1000);
}

###############################################
#              GET DTOVERLAY                  #
###############################################
sub get_dtoverlay () {
 my $dt = "";
 for(split("\n",&read_from_file($bootloader_file))) {
  next if(!/dtoverlay=(.*)/);
  $dt.="$1\n";
 }
 return $dt;
}

###############################################
#                    GET CPU                  #
###############################################
my $_cpu_idle_prev = 0;
my $_cpu_total_prev = 0;
sub get_cpu () {
 open ($STAT,"/proc/stat");
 while (<$STAT>) {
  next unless ("$_" =~ m/^cpu\s+/);
  my @cpu_time_info = split (/\s+/, "$_");
  shift @cpu_time_info;
  my $total = sum(@cpu_time_info);
  my $idle = $cpu_time_info[3];
  my $del_total = $total - $_cpu_total_prev;
  my $del_idle = $idle - $_cpu_idle_prev;
  $usage = ($del_total > 0) ? 100 * (($del_total - $del_idle)/$del_total) : 0;
  $_cpu_idle_prev = $idle;
  $_cpu_total_prev = $total;
 }
 close ($STAT);
 return int($usage)."%";
}

###############################################
#                GET AL IP/MAC                #
###############################################
sub get_all_ipmac () {
 %info_var=();
 my ($addr,$mac)="";
 open(CMD_IP,"timeout 3 ip a|");
 my $response=$none;
 while(<CMD_IP>) {
  my @field=split(" ",$_);
  if($_=~/ mtu /) {
   ($int_name=$field[1])=~s/://;
   $int_name=~s/\@.*//;
  }
  if($_=~/link\/ether (.*) brd/) {
   $mac=$1;
   $info_var{$int_name}{mac}=uc($mac);
  }
  if($_=~/inet (.*)/) {
   ($addr=$1)=~s/ .*//;
   $addr=~s/\/.*//;
   $info_var{$int_name}{addr}=$addr;
   if($int_name eq "$bt_interface") {
    open(CMD_BT,"timeout 3 $hcitool dev|");
    while(<CMD_BT>) {
     @row_response=split(" ",$_);
     $mac_bt=$row_response[1] if(/$hci_interface/);
    }
    $mac_bt=$none if($mac_bt eq "");
    chomp($mac_bt);
    $info_var{$int_name}{mac}="$mac_bt";
    close(CMD_BT);
   }
  }
  $info_var{$int_name}{addr}=$none if($info_var{$int_name}{addr} eq "");
 }
 close(CMD_IP);
 return $response;
}

###############################################
#                   GET IP                    #
###############################################
sub get_ip (@) {
 my $interface = shift;
 my $response=$none;
 my $addr="";
 open(CMD_IP,"timeout 3 $ip addr show dev $interface|");
 while(<CMD_IP>) {
  if($_=~/inet (.*)\/(.*) /) {
  ($addr=$1)=~s/ //g;
   close(CMD_IP);
   return $addr;
  }
 }
 close(CMD_IP);
 return $none;
}

###############################################
#                  GET MAC                    #
###############################################
sub get_mac (@) {
 my $interface = shift;
 my $response=$none;
 if($interface eq "$bt_interface") {
  open(CMD_BT,"timeout 3 $hcitool dev|");
  while(<CMD_BT>) {
   @row_response=split(" ",$_);
   if(/$hci_interface/) {
     close(CMD_BT);
     return $row_response[1];
   }
  }
  close(CMD);
  return $none;
 }
 open(CMD_IP,"timeout 3 $ip addr show dev $interface|");
 while(<CMD_IP>) {
  if($_=~/link\/ether (.*) /) {
   ($mac=$1)=~s/ //g;
   close(CMD_IP);
   return uc($mac);
  }
 }
 close(CMD_IP);
 return $none;
}

###############################################
#                    WPA CLI                  #
###############################################
sub wpa_cli () {
 my $cmd = shift;
 my $interface = "wlan0";
 my @el=split(":",$cmd,2);
 return &sudo("$el[0]","$interface") if($el[0] eq "WIFI_SCAN" || $el[0] eq "GET_WIFI_STATUS");
 if($el[0] eq "GETNETCONFIGURED") {
  return "" if(!-f $wifi_conf);
  open(CONF,"$wifi_conf");
  while(<CONF>) {
   next if($_=~/^#/);
   return $1 if($_=~/ssid=\"(.*)\"/);
  }
  close(CONF);
 }
 if($el[0] eq "WIFI_AP_APPLYCONF") {
  # Colon-payload carrier (pgenerator_cmd SET_WIFI_AP_APPLYCONF:ssid:pass).
  # Split at the LAST colon: a colon-bearing SSID survives, a colon-bearing
  # passphrase does not (the bare wire format is ambiguous with one
  # separator). The chosen tradeoff is explicit: with one separator the last
  # colon is the boundary, so a passphrase containing ':' mangles the SSID
  # (its tail becomes the pass) — colon-bearing passphrases are unsupported
  # on this carrier; colon-bearing SSIDs are supported. Same defect class as
  # #66's regex capture; the direct webui->sudo leg decodes JSON instead of
  # splitting on colons.
  @info=&_split_ssid_psk($el[1]);
  return "ERR:SSID and password must not contain control characters" if(&_wifi_has_ctrl(@info));
  return &sudo("$el[0]",$info[0],$info[1]);
 }
 return &sudo("$el[0]","$interface") if($el[0] eq "WIFI_AP_STATUS" || $el[0] eq "WIFI_AP_ENABLE" || $el[0] eq "WIFI_AP_DISABLE");
 if($el[0] eq "WIFI_APPLYCONF") {
  # Last-colon split for the same reason as WIFI_AP_APPLYCONF above.
  @info=&_split_ssid_psk($el[1]);
  return "ERR:SSID and password must not contain control characters" if(&_wifi_has_ctrl(@info));
  return &sudo("$el[0]",$interface,$info[0],$info[1]);
 }
 sleep(1);
 return "";
}

# SSIDs and passphrases are single-line text: refuse control bytes at the
# carrier entry so this leg fails fast with the same reason as the root
# side (oldman #98) instead of round-tripping through sudo.
sub _wifi_has_ctrl (@) {
 foreach my $v (@_) { return 1 if(defined $v && $v=~/[\x00-\x1f\x7f]/); }
 return 0;
}

# Split a "ssid:pass" colon carrier at the LAST colon so a colon-bearing
# SSID survives (the first-colon split truncated it at the colon). The
# tradeoff: a passphrase with a colon is unsupported — the boundary lands
# on its last colon and mangles the SSID tail. The root side re-validates
# (SSID required, >=8 chars), so a colon-less payload yields an empty
# pass, not undef.
sub _split_ssid_psk (@) {
 my $payload=shift;
 my $i=rindex($payload,":");
 return ($payload,"") if($i<0);
 return (substr($payload,0,$i),substr($payload,$i+1));
}

###############################################
#          PGenerator Is Executed? CLI        #
###############################################
sub pgenerator_is_executed(@) {
 my $response="Not executed";
 my $ps_proc=&process_pid("$pattern_generator","get");
 $ps_proc=&process_pid("${pattern_generator}.dv","get") if(!$ps_proc && -x "${pattern_generator}.dv");
 $response="Pid $ps_proc" if($ps_proc);
 chomp($response);
 return $response;
}

###############################################
#            Get Generic function             #
###############################################
sub get_cmd_generic(@) {
 my $cmd = shift;
 my ($response,$response_tmp)="";

 $response=&get_all_ipmac() if($cmd =~/(^GET_ALL_IPMAC|^WIFI^BT|^ETH|^GET_IP|^GET_MAC)/);
 $response=$status                                                                            if($cmd eq "GET_STATUS");
 chomp($response=&read_from_file("$scaling_file"))                                            if($cmd eq "GET_SCALING_GOVERNOR");
 chomp($response=&read_from_file("$scaling_available_file"))                                  if($cmd eq "GET_SCALING_GOVERNOR_AVAILABLE");
 chomp($response=&read_from_file("$scaling_freq_file"))                                       if($cmd eq "GET_SCALING_GOVERNOR_CUR_FREQ");
 chomp($response=&read_from_file("$proc_device_model"))                                       if($cmd eq "GET_DEVICE_MODEL");
 chomp($response=&read_from_file("$hostname_file"))                                           if($cmd eq "GET_HOSTNAME");
 $response=$device_model                                                                      if($cmd eq "GET_DEVICE_MODEL");
 $response=&stats("READ")                                                                     if($cmd eq "STATSGET" || $cmd eq "GET_STATS");
 $response=&pgenerator_is_executed()                                                          if($cmd eq "PGENERATORISEXECUTED" || $cmd eq "GET_PGENERATOR_IS_EXECUTED");
 $response=$version                                                                           if($cmd eq "GET_PGENERATOR_VERSION");
 $response=&get_temperature()                                                                 if($cmd eq "GET_TEMPERATURE");
 $response=&get_cpu()                                                                         if($cmd eq "GET_CPU");
 $response=encode_base64(&get_dtoverlay(),"")                                                 if($cmd eq "GET_DTOVERLAY");
 $response=encode_base64(&read_from_file($bootloader_file),"")                                if($cmd eq "GET_BOOT_CONFIG");
 $response=&get_ip("$wlan_interface")                                                         if($cmd eq "WIFI");
 $response=&get_mac("$wlan_interface")                                                        if($cmd eq "WIFIMAC");
 $response=&get_ip("$bt_interface")                                                           if($cmd eq "BT");
 $response=&get_mac("$bt_interface")                                                          if($cmd eq "BTMAC");
 $response=&get_ip("$eth_interface")                                                          if($cmd eq "ETH");
 $response=&get_mac("$eth_interface")                                                         if($cmd eq "ETHMAC");
 $response=&wpa_cli("GETNETCONFIGURED")                                                       if($cmd eq "GETWIFINETCONFIGURED" || $cmd eq "GET_WIFI_NET_CONFIGURED");
 $response=encode_base64(&wpa_cli("GET_WIFI_STATUS"),"")                                      if($cmd eq "GET_WIFI_STATUS");
 if($cmd =~/(^GET_CPU_INFO|^GET_CPU_HARDWARE|^GET_CPU_REVISION|^GET_CPU_SERIAL)/) {
  $response="";
  $cpu_info=&read_from_file("$cpu_file");
  @el_cpu_info=split("\n",$cpu_info);
  for(@el_cpu_info) {
   $response.="$1 " if(/Hardware.*: (.*)/);
   $response.="$1 " if(/Revision.*: (.*)/);
   $response.="$1 " if(/Serial.*: (.*)/);
  }
  $response=~s/ $//;
  chomp($response);
  @el_cpu_info=split(" ",$response);
 }
 if($cmd =~/^(GET_MODES_AVAILABLE|GET_CEA_DMT_AVAILABLE)/) {
  $response="";
  foreach my $key (reverse sort { $a <=> $b} keys %hash_mode) {
   chomp($hash_mode{$key});
   @row=split("\n",$hash_mode{$key});
   for(@row) {$response.="$_\n";}
  }
  chomp($response);
  $response=~s/\n$//;
  $response=encode_base64($response,"");
 }
 if($cmd =~/^(GET_MODE|GET_CEA_DMT)$/) {
  $response="";
  $response=$preferred_mode if($preferred_mode ne "");
  chomp($response);
 }
 if($cmd =~/GET_PGENERATOR_CONF_(.*)/) {
  $response=$none;
  $all_pgenerator_conf="";
  $conf_var=lc($1);
  foreach my $key (keys(%pgenerator_conf)) {
   next if($key ne $conf_var && $conf_var ne "all");
   $response=$pgenerator_conf{$key};
   # 1.6 compatibility: CMD MIN_LUMA is wire units; conf stores nits.
   if($key eq "min_luma") {
    $response=&pg_min_luma_cmd_nits_to_wire($response);
   }
   $all_pgenerator_conf.="$key:$response\n";
  }
  $response=encode_base64($all_pgenerator_conf,"") if($conf_var eq "all");
 }
 if($cmd =~/(^GET_EDID_INFO)/) {
  $response="";
  if(!$is_kms && $tvservice_is_working) {
   open(TVSERVICE,"timeout 3 $tvservice -l 2>/dev/null|");
   while(<TVSERVICE>) {
    next if(!/Display Number (\d+), type (.*)/);
    system("timeout 3 $tvservice -v $1 -d $info_dir/GET_EDID_INFO_$1.tmp &>/dev/null");
    $response.="$2\n".&parse_edid("$info_dir/GET_EDID_INFO_$1.tmp")."\n\n";
   }
   close(TVSERVICE);
   chomp($response);
  } else {
  # Start for RPI p4
   &get_edid(0,"$hdmi_1","$info_dir/GET_EDID_INFO_$hdmi_1.tmp");
   &get_edid(0,"$hdmi_2","$info_dir/GET_EDID_INFO_$hdmi_2.tmp");
   &get_edid(1,"$hdmi_1","$info_dir/GET_EDID_INFO_$hdmi_1.tmp");
   &get_edid(1,"$hdmi_2","$info_dir/GET_EDID_INFO_$hdmi_2.tmp");
   $response.="$hdmi_1\n".&parse_edid("$info_dir/GET_EDID_INFO_$hdmi_1.tmp");
   $response.="\n\n$hdmi_2\n".&parse_edid("$info_dir/GET_EDID_INFO_$hdmi_2.tmp");
  }
  # End for RPI p4
  chomp($response);
  $response=$no_info_available if($response eq "");
  $response=encode_base64($response,"");
 }
 if($cmd =~/(^GET_HDMI_INFO|^GET_REFRESH|^GET_OUTPUT_RANGE|^GET_RESOLUTION)$/) {
  &get_hdmi_info();
  # state 0x12000a [HDMI CEA (32) RGB full 16:9], 1920x1080 @ 24.00Hz, progressive
  $response=$hdmi_info;
  @el_hdmi_info=split(" ",$response);
  $response=~s/state.*\.*\[HDMI //;
  $response=~s/\]//;
  chomp($response);
 }
 if($cmd eq "FREE_DISK" || $cmd eq "GET_FREE_DISK") {
  open(CMD_DF,"timeout 3 $df -kh|");
  while(<CMD_DF>) {
   @row_response=split(" ",$_);
   $response=$row_response[3] if(/\/$/);
  }
  close(CMD_DF);
 }
 if($cmd eq "GET_DISCOVERABLE") {
  $response=1;
  $response=0 if(-f "$discoverable_disabled_file");
 }
 if($cmd eq "GET_GPU_MEMORY") {
  open(CMD_VCGENCMD,"timeout 3 $vcgencmd get_mem gpu 2>/dev/null|");
  chomp($response=<CMD_VCGENCMD>);
  close(CMD_VCGENCMD);
  $response=~s/gpu=//g;
 }
 if($cmd eq "GET_BOOT_MEMORY") {
  my $gpu="128";
  my $cma="default";
  if(open(my $fh,"<",$bootloader_file)) {
   while(<$fh>) {
    chomp;
    $gpu=$1 if(/^gpu_mem=(\d+)/);
    $cma=$1 if(/dtoverlay=vc4-kms-v3d,cma-(\d+)/);
   }
   close($fh);
  }
  $response="$gpu,$cma";
 }
 if($cmd eq "GET_CORE_VOLTAGE") {
  open(CMD_VCGENCMD,"timeout 3 $vcgencmd measure_volts core 2>/dev/null|");
  chomp($response=<CMD_VCGENCMD>);
  close(CMD_VCGENCMD);
  $response=~s/volt=//g;
 }
 if($cmd =~/(^GET_IP|^GET_MAC)-(.*)/) {
  $cmd_tmp=$1;
  $interface=$2;
  $response=$info_var{$interface}{addr} if($cmd_tmp =~/IP/);
  $response=$info_var{$interface}{mac}  if($cmd_tmp =~/MAC/);
  $response=$none if($response eq "");
 }
 ($response=$el_hdmi_info[4])=~s/\(|\)//g          if($cmd eq "GET_REFRESH");
 $response="$el_hdmi_info[5] $el_hdmi_info[6]"     if($cmd eq "GET_OUTPUT_RANGE");
 if($cmd eq "GET_RESOLUTION") {
  $response="$el_hdmi_info[8]";
  @el_response=split("x",$response);
  if($el_response[0] && $el_response[1] && ($w_s != $el_response[0] || $h_s != $el_response[1])) {
   $w_s=$el_response[0];
   $h_s=$el_response[1];
   $max_x=$w_s;
   $max_y=$h_s;
   &pattern_generator_stop();
   &pattern_generator_start();
  }
 }
 $response=$el_cpu_info[0]                         if($cmd eq "GET_CPU_HARDWARE");
 $response=$el_cpu_info[1]                         if($cmd eq "GET_CPU_REVISION");
 $response=$el_cpu_info[2]                         if($cmd eq "GET_CPU_SERIAL");
 if($cmd eq "GET_UP_FROM" || $cmd eq "UP_FROM") {
  $response_tmp=&read_from_file($uptime_file);
  @el_uptime=split(" ",$response_tmp);
  $response=int($el_uptime[0]);
  $final=" seconds" if($response < 60);
  if($response < 3600 && $response >=60) {
   $response=int(($response/60));
   $final=" minutes";
  }
  if($response >= 3600 && $response <86400) {
   $response=int(($response/3600));
   $final=" hours";
  }
  if($response >= 86400) {
   $response=int(($response/86400));
   $final=" days";
  }
  $response.=" $final";
 }
 if($cmd eq "GET_LA" || $cmd eq "LA") {
  $response_tmp=&read_from_file($load_avg_file);
  @el_avg=split(" ",$response_tmp);
  $response=$el_avg[0];
 }
 if($cmd eq "FREE_MEM" || $cmd eq "GET_FREE_MEM") {
  $response_tmp=&read_from_file("$mem_info_file");
  @el_response=split("\n",$response_tmp);
  for(@el_response) {
   @row_response=split(" ",$_);
   $response=int($row_response[1]/1024) if(/MemFree:/);
  }
  $response.="M";
 }
 if($cmd eq "WIFINET" || $cmd eq "GET_WIFI_NET") {
  while($doing_wifi_scan) { usleep(500000); }
  $doing_wifi_scan=1;
  $wifi=&wpa_cli("WIFI_SCAN");
  $response="";
  my @el=split("\n",$wifi);
  shift(@el);
  for(@el) {
   @el_field=split(" ",$_,5);
   $response.="$el_field[$#el_field]\n";
  }
  chomp($response);
  $response=encode_base64($response,"");
  $doing_wifi_scan=0;
 }
 if($cmd =~/^GET_DMESG/) {
  $response="";
  open(DMESG,"timeout 3 $dmesg 2>/dev/null|");
  $response.=$_ while(<DMESG>);
  close(DMESG);
  $response=encode_base64($response,"");
 }
 return $response;
}

###############################################
#                Stats function               #
###############################################
sub stats(@) {
 my $key = shift;
 my $value = shift;
 my $stat_content="";
 if($key eq "READ" && $value eq "") {
  foreach my $key (keys(%info)) {
   $stat_content.="$key: $info{$key},";
  }
  $stat_content=~s/,$//;
  return $stat_content;
 }
 $info{$key}+=$value;
 %info=() if($key eq "RESET" && $value eq "");
 unlink("$info_dir/GET_STATS.info");
}

###############################################
#                Sudo function                #
###############################################
# Shell fragment that runs the root helper with the given arguments.
# The base64 alphabet (A-Z a-z 0-9 + / =) is inert inside single quotes,
# and the request travels on stdin, so the helper's environment is what
# sudo's env_reset leaves and nothing more.
sub pg_root_helper_shell(@) {
 my ($timeout,@args)=@_;
 my $words=join(" ",map { encode_base64(defined $_ ? $_ : "","") } @args);
 return "printf '%s\\n' '$words' | ".($timeout ? "timeout $timeout " : "").$sudo_cmd;
}

sub sudo(@) {
 my $cmd=&pg_root_helper_shell(15,@_);
 return `$cmd`;
}

###############################################
#              Sync function                  #
###############################################
sub sync(@) {
 system("timeout 3 $sync");
}

###############################################
#         Get Hdmi Info function              #
###############################################
my $_hdmi_info_cache_time = 0;
# Save the output mode without touching the output. The next renderer start
# uses it. SET_MODE restarts straight away; a connecting client's mode waits
# for the signal the client is about to ask for.
sub pg_store_mode_idx (@) {
 my $idx=&pg_requested_mode_idx(shift);
 if($idx ne "") {
  &sudo("SET_PGENERATOR_CONF","mode_idx",$idx);
  $pgenerator_conf{"mode_idx"}=$idx;
  &pg_remember_mode_res($idx);
 }
 &pg_forget_mode_info();
 return $idx;
}

# Drop everything cached about the current mode.
sub pg_forget_mode_info () {
 unlink("$info_dir/$_.info") foreach (qw(GET_MODES_AVAILABLE GET_MODE GET_HDMI_INFO GET_REFRESH GET_OUTPUT_RANGE GET_RESOLUTION));
 &invalidate_hdmi_info_cache();
}

sub invalidate_hdmi_info_cache() {
 $_hdmi_info_cache_time=0;
 $hdmi_info="";
}

sub get_hdmi_info() {
 # Cache for 3 seconds to avoid redundant modetest calls within the same info cycle
 if(time() - $_hdmi_info_cache_time < 3 && $hdmi_info ne "") {
  return $hdmi_info;
 }
 $_hdmi_info_cache_time = time();
 my ($response,$res_mode,$selected_mode,$userdef_mode,$range,$output,$ratio,$type)=("");
 my @field=();
 %hash_mode=();
 $preferred_mode="";
 $found=$found_range=$found_output=0;
 if(!$is_kms && $tvservice_is_working) {
  open(CMD_TVSERVICE,"timeout 3 $tvservice -s 2>/dev/stdout|");
  ($response=<CMD_TVSERVICE>)=~s/ x[0-9]\]/\]/;
  close(CMD_TVSERVICE);
  open(CMD_TVSERVICE,"timeout 3 $tvservice -m CEA 2>/dev/null|");
  while(<CMD_TVSERVICE>) {
   next if(!/mode \d+/);
   /mode (\d+): (.*)/;
   $res_mode="CEA $1"."[CEA $2]";
   $preferred_mode="$res_mode\n" if(/\(prefer\)/);
   my @el_cea_dmt=split(" ",$res_mode);
   /(\d+)x(\d+)/;
   $hash_mode{"$1"}.="$res_mode\n";
  }
  close(CMD_TVSERVICE);
  open(CMD_TVSERVICE,"timeout 3 $tvservice -m DMT 2>/dev/null|");
  while(<CMD_TVSERVICE>) {
   next if(!/mode \d+/);
   /mode (\d+): (.*)/;
   $res_mode="DMT $1"."[DMT $2]";
   $preferred_mode="$res_mode\n" if(/\(prefer\)/);
   /(\d+)x(\d+)/;
   $hash_mode{"$1"}.="$res_mode\n";
  }
  close(CMD_TVSERVICE);
 # Start for RPI p4
 } else {
  open(CMD_MODETEST,"timeout 3 $modetest 2>/dev/null|");
  my @modetest_lines=<CMD_MODETEST>;
  close(CMD_MODETEST);
  # User-defined modes with an EDID twin are hidden, and a saved mode_idx
  # pointing at one moves to the twin (see pg_mode_userdef_twins).
  my $mode_twins=&pg_mode_userdef_twins(join("",@modetest_lines));
  my ($userdef_twin_idx,$twin_mode)=("","");
  my @twinned_userdef=sort { $a <=> $b } keys %{$mode_twins};
  $userdef_twin_idx=$mode_twins->{$twinned_userdef[0]} if(@twinned_userdef);
  my $conf_mode_idx=$pgenerator_conf{"mode_idx"};
  if(defined $conf_mode_idx && $conf_mode_idx=~/^\d+$/ && defined $mode_twins->{$conf_mode_idx}) {
   $conf_mode_idx=$mode_twins->{$conf_mode_idx};
   &sudo("SET_PGENERATOR_CONF","mode_idx","$conf_mode_idx");
   $pgenerator_conf{"mode_idx"}="$conf_mode_idx";
   &log("Display mode: user-defined mode replaced by EDID mode_idx=$conf_mode_idx with identical timing");
  }
  foreach (@modetest_lines) { 
   $found=1           if(/\s+connected/);
   next               if(!$found);
   $found_range=1     if(/quant range/);   
   $found_output=1    if(/active color format/);   
   $range=$1          if($range  eq "" && $found_range && /value:(.*)/);
   $output=$1         if($output eq "" && $found_output && /value:(.*)/);
   next               if(!/#(\d+) (\d+)x(\d+)(.*)/);
   next               if($range ne "" && $output ne "");
   next               if(exists $mode_twins->{$1});
   my @res_field=split(" ","$2x$3$4");
   $hash_mode{"$2"}.=(($res_mode=$1."[$res_field[0] $res_field[1]Hz ".sprintf("%.2f",($res_field[10]/1000))."MHz ".$res_field[12].$res_field[13]=~tr/;,//dr."]"))."\n";
   $selected_mode=$res_mode  if($selected_mode eq "" && $pgenerator_conf{"mode_idx"} ne "" && $1 == $pgenerator_conf{"mode_idx"});
   $userdef_mode=$res_mode   if(/#(\d+).*userdef/);
   $twin_mode=$res_mode      if($userdef_twin_idx ne "" && $1 == $userdef_twin_idx);
   $preferred_mode=$res_mode if(/#(\d+).*preferred/);
  }
  $preferred_mode=$selected_mode if($selected_mode ne "");
  $preferred_mode=$userdef_mode  if($userdef_mode ne "" && $preferred_mode eq "");
  $preferred_mode=$twin_mode     if($twin_mode ne "" && $preferred_mode eq "");
  # state 0xa [HDMI CEA (32) RGB full 16:9], 1920x1080 @ 24.00Hz, progressive
  #0 3840x2160 30.00 3840 4016 4104 4400 2160 2168 2178 2250 297000 flags: phsync, pvsync; type: preferred, driver
  # enums: RGB444=0 YCrCb444=1 YCrCb422=2 YCrCb420=3
  # enums: Default=0 Limited [16-235]=1 Full [0-255]=2 Reserved=3
  my $hdmi_output="RGB";
  $hdmi_output="YCbCr444" if($output == 1);
  $hdmi_output="YCbCr422" if($output == 2);
  $hdmi_output="YCbCr420" if($output == 3);
  my $hdmi_range="default";
  # 3: Limited without the vc4 CSC (patched vc4, renderer RGB Limited passthrough)
  $hdmi_range="limited"   if($range == 1 || $range == 3);
  $hdmi_range="full"      if($range == 2);
  my @field=$preferred_mode=~/(\d+)\[(\d+x\w+) (.*Hz) (.*MHz) (.*)\]/;
  my $type="progressive";
  $type="interlaced"      if($field[1] =~/i/);
  my ($m_w,$m_h)=split("x",$field[1]);
  $m_h=int($m_h);
  my $ratio="16:9";
  $ratio="4:3" if($m_h != 0 && ($m_w/$m_h) == (4/3));
  $field[0]=~s/#//g;
  $response="state 0xa [HDMI MODETEST (".int($field[0]).") $hdmi_output $hdmi_range $ratio], $m_w"."x$m_h \@ $field[2]Hz, $type";
 }
 # End for RPI p4
 $response=~s/CUSTOM/CUSTOM ()/g; # done for compatibility with old tvservice output
 $hdmi_info=$response;
 ($w_s_t,$h_s_t)=$response=~/(\d+)x(\d+)/;
 if($w_s_t && $h_s_t) {
  $w_s=$w_s_t;
  $h_s=$h_s_t;
  $max_x=$w_s;
  $max_y=$h_s;
 }
 return $response;
}

###############################################
#             Get EDID function               #
###############################################
sub get_edid(@) {
 my $id = shift;
 my $name = shift;
 my $file = shift;
 my $edid_file="$edid_prefix/card$id/card$id-$name/edid";
 return if(!-f $edid_file);
 &write_file("$file.TMP","$file",&read_from_file("$edid_file"));
}

###############################################
#            Parse EDID function              #
###############################################
sub parse_edid(@) {
 my $file = shift;
 my $content="";
 my @arr_edid=();
 return $no_info_available if(!-e $file);
 open(CMD_PARSER,"timeout 3 $edidparser $file 2>/dev/null|");
 push(@arr_edid,$_) while(<CMD_PARSER>);
 close(CMD_PARSER);
 shift @arr_edid for 1..2;
 pop(@arr_edid);
 $content.= $_ for @arr_edid;
 unlink("$file");
 chomp($content);
 $content=$no_info_available if($content eq "");
 return $content;
}

return 1;
